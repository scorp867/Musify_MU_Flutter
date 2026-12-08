#include "AudioEngine.h"
#include "network/NativeTrafficController.h"

#include <algorithm>
#include <chrono>
#include <cmath>
#include <cstring>

#include <android/log.h>

#define LOG_TAG "MusifyEngine"
#define LOGI(...) __android_log_print(ANDROID_LOG_INFO,  LOG_TAG, __VA_ARGS__)
#define LOGW(...) __android_log_print(ANDROID_LOG_WARN,  LOG_TAG, __VA_ARGS__)
#define LOGE(...) __android_log_print(ANDROID_LOG_ERROR, LOG_TAG, __VA_ARGS__)

// ===========================================================================
// Construction / Destruction
// ===========================================================================

AudioEngine::AudioEngine() {
    mState.store(EngineState::Idle, std::memory_order_release);
    mSeekThread = std::thread(&AudioEngine::seekWorkerFunc, this);
    mEosDispatcherThread = std::thread(&AudioEngine::eosDispatcherFunc, this);
}

AudioEngine::~AudioEngine() {
    mMonitorLifecycle.store(MonitorLifecycle::StopRequested, std::memory_order_release);
    wakeMonitor();
    {
        std::lock_guard<std::mutex> lock(mEosMutex);
        mEosCallback = nullptr;
        mStreamFailureCallback = nullptr;
        mStateCallback = nullptr;
        mEosDispatcherState = EosDispatcherState::Stopping;
    }
    mEosCv.notify_all();
    if (mEosDispatcherThread.joinable()) {
        if (mEosDispatcherThread.get_id() != std::this_thread::get_id()) {
            mEosDispatcherThread.join();
        } else {
            LOGE("AudioEngine: Refusing self-join on mEosDispatcherThread in destructor");
        }
    }
    stopPlayback();
    {
        std::lock_guard<std::mutex> lock(mSeekMutex);
        mSeekWorkerStopping = true;
        mSeekPending = false;
        mPendingSeekSource.reset();
        mPendingSeekToken.reset();
    }
    mSeekCv.notify_all();
    if (mSeekThread.joinable()) {
        if (mSeekThread.get_id() != std::this_thread::get_id()) {
            mSeekThread.join();
        } else {
            LOGE("AudioEngine: Refusing self-join on mSeekThread in destructor");
        }
    }
    closeOboeStream();
}

std::shared_ptr<AudioEngine::LoadSessionToken> AudioEngine::beginNewLoadSession() {
    std::shared_ptr<LoadSessionToken> prev;
    auto next = std::make_shared<LoadSessionToken>();
    {
        std::lock_guard<std::mutex> lock(mSourceCancelMutex);
        prev = std::move(mActiveLoadSession);
        mActiveLoadSession = next;
    }
    if (prev) {
        prev->cancel();
    }
    return next;
}

void AudioEngine::cancelActiveLoadSession() {
    std::shared_ptr<LoadSessionToken> active;
    {
        std::lock_guard<std::mutex> lock(mSourceCancelMutex);
        active = mActiveLoadSession;
    }
    if (active) {
        active->cancel();
    }
}

void AudioEngine::wakeMonitor() noexcept {
    mMonitorCv.notify_all();
}

void AudioEngine::eosDispatcherFunc() {
    while (true) {
        EosCallback cb;
        {
            std::unique_lock<std::mutex> lock(mEosMutex);
            mEosCv.wait(lock, [this]() {
                return mEosDispatcherState != EosDispatcherState::Idle;
            });
            if (mEosDispatcherState == EosDispatcherState::Stopping) {
                break;
            }
            mEosDispatcherState = EosDispatcherState::Idle;
            cb = mEosCallback;
        }
        if (cb) {
            cb();
        }
    }
}

void AudioEngine::joinMonitorThread() {
    mMonitorLifecycle.store(MonitorLifecycle::StopRequested, std::memory_order_release);
    wakeMonitor();
    if (mMonitorThread.joinable()) {
        if (mMonitorThread.get_id() == std::this_thread::get_id()) {
            LOGE("AudioEngine: Refusing self-join on mMonitorThread");
        } else {
            mMonitorThread.join();
        }
    }
    mMonitorLifecycle.store(MonitorLifecycle::Idle, std::memory_order_release);
}

void AudioEngine::setEosCallback(EosCallback cb) {
    std::lock_guard<std::mutex> lock(mEosMutex);
    mEosCallback = std::move(cb);
}

void AudioEngine::setStreamFailureCallback(StreamFailureCallback cb) {
    std::lock_guard<std::mutex> lock(mEosMutex);
    mStreamFailureCallback = std::move(cb);
}

void AudioEngine::setStateCallback(StateCallback cb) {
    std::lock_guard<std::mutex> lock(mEosMutex);
    mStateCallback = std::move(cb);
}

void AudioEngine::notifyStateChanged(EngineState state) {
    StateCallback cb;
    {
        std::lock_guard<std::mutex> lock(mEosMutex);
        cb = mStateCallback;
    }
    if (cb) {
        cb(state);
    }
}

void AudioEngine::onAsyncStreamFailure(const std::shared_ptr<LoadSessionToken>& sessionToken,
                                       const std::string& reason) {
    LOGE("Async stream failure: %s", reason.c_str());
    if (sessionToken && sessionToken->isCancelled()) {
        return;
    }
    StreamFailureCallback cb;
    {
        std::lock_guard<std::mutex> lock(mEosMutex);
        cb = mStreamFailureCallback;
    }
    if (cb) {
        cb(reason);
    }
}

void AudioEngine::setAutoPlay(bool autoPlay) {
    mStartPolicy.store(
        autoPlay ? StartPolicy::AutoPlayOnWatermark : StartPolicy::HoldPausedOnWatermark,
        std::memory_order_release);
}

void AudioEngine::silenceAndResetTelemetry(EngineState targetState) noexcept {
    mMonitorLifecycle.store(MonitorLifecycle::StopRequested, std::memory_order_release);
    mState.store(targetState, std::memory_order_release);
    mRingBuffer.reset();
    mFramesConsumedByHardware.store(0, std::memory_order_release);
    mSeekPositionMs.store(0, std::memory_order_release);
    if (targetState == EngineState::Idle) {
        mDurationMs.store(0, std::memory_order_release);
        mDurationAuthority.store(DurationAuthority::Estimated, std::memory_order_release);
    }
    wakeMonitor();
}

bool AudioEngine::quiesceAndFlushOboeStream(const std::shared_ptr<oboe::AudioStream>& stream) {
    if (!stream) {
        return false;
    }

    constexpr int64_t kTransitionTimeoutNs = 150LL * oboe::kNanosPerMillisecond;
    oboe::StreamState st = stream->getState();
    if (st == oboe::StreamState::Closed ||
        st == oboe::StreamState::Closing ||
        st == oboe::StreamState::Disconnected) {
        return false;
    }

    if (st == oboe::StreamState::Starting ||
        st == oboe::StreamState::Started ||
        st == oboe::StreamState::Pausing) {
        if (st == oboe::StreamState::Starting || st == oboe::StreamState::Started) {
            const oboe::Result pauseReq = stream->requestPause();
            if (pauseReq != oboe::Result::OK &&
                pauseReq != oboe::Result::ErrorInvalidState) {
                LOGW("Oboe requestPause returned %d", static_cast<int>(pauseReq));
            }
        }

        oboe::StreamState nextState = stream->getState();
        const auto deadline =
            std::chrono::steady_clock::now() + std::chrono::milliseconds(150);
        while (nextState == oboe::StreamState::Starting ||
               nextState == oboe::StreamState::Started ||
               nextState == oboe::StreamState::Pausing) {
            const auto remaining = std::chrono::duration_cast<std::chrono::nanoseconds>(
                deadline - std::chrono::steady_clock::now());
            if (remaining.count() <= 0) {
                LOGW("Oboe timed out waiting for Paused state (cur=%d)", static_cast<int>(nextState));
                return false;
            }
            oboe::StreamState observed = oboe::StreamState::Unknown;
            const oboe::Result waitRes = stream->waitForStateChange(
                nextState,
                &observed,
                std::min<int64_t>(kTransitionTimeoutNs, static_cast<int64_t>(remaining.count())));
            if (waitRes != oboe::Result::OK) {
                LOGW("Oboe waitForStateChange(pause) failed: %d (observed=%d)",
                     static_cast<int>(waitRes), static_cast<int>(observed));
                return false;
            }
            nextState = observed;
        }
        st = nextState;
    }

    if (st == oboe::StreamState::Stopping) {
        oboe::StreamState observed = oboe::StreamState::Unknown;
        (void)stream->waitForStateChange(st, &observed, kTransitionTimeoutNs);
        st = observed;
    }

    if (st == oboe::StreamState::Closed ||
        st == oboe::StreamState::Closing ||
        st == oboe::StreamState::Disconnected) {
        return false;
    }

    if (st == oboe::StreamState::Flushing) {
        oboe::StreamState observed = oboe::StreamState::Unknown;
        const oboe::Result waitRes = stream->waitForStateChange(st, &observed, kTransitionTimeoutNs);
        st = (waitRes == oboe::Result::OK) ? observed : oboe::StreamState::Unknown;
    } else if (st == oboe::StreamState::Paused ||
               st == oboe::StreamState::Open ||
               st == oboe::StreamState::Stopped) {
        const oboe::Result flushRes = stream->flush(kTransitionTimeoutNs);
        if (flushRes != oboe::Result::OK) {
            LOGW("Oboe flush failed: %d (state=%d)",
                 static_cast<int>(flushRes), static_cast<int>(stream->getState()));
            return false;
        }
        st = stream->getState();
    }

    return st == oboe::StreamState::Flushed ||
           st == oboe::StreamState::Paused ||
           st == oboe::StreamState::Open ||
           st == oboe::StreamState::Stopped;
}

void AudioEngine::quiesceOutputForTransition(EngineState nextState) {
    silenceAndResetTelemetry(nextState);
    cancelPendingLoads();
    {
        std::lock_guard<std::mutex> slk(mSeekMutex);
        clearPendingSeekLocked();
    }

    std::shared_ptr<oboe::AudioStream> dirtyStreamToClose;
    {
        std::lock_guard<std::mutex> lifecycleLock(mStreamLifecycleMutex);
        std::shared_ptr<oboe::AudioStream> streamSnapshot;
        {
            std::lock_guard<std::mutex> lock(mStreamMutex);
            streamSnapshot = mStream;
        }
        if (streamSnapshot && !quiesceAndFlushOboeStream(streamSnapshot)) {
            std::lock_guard<std::mutex> lock(mStreamMutex);
            if (mStream == streamSnapshot) {
                dirtyStreamToClose = std::move(mStream);
                mStreamSampleRate = 0;
            }
        }
    }
    if (dirtyStreamToClose) {
        dirtyStreamToClose->requestStop();
        dirtyStreamToClose->close();
    }
}

void AudioEngine::stop() {
    stopPlayback(EngineState::Idle);
}

void AudioEngine::cancelPendingLoads() {
    cancelActiveLoadSession();
    cancelAllActiveSources();
    spotify::network::NativeTrafficController::instance().notifyAllWaiters();
}

void AudioEngine::cancelAllActiveSources() {
    std::shared_ptr<LoadSessionToken> activeSession;
    std::shared_ptr<IAudioDataSource> dataSrc;
    {
        std::lock_guard<std::mutex> lock(mSourceCancelMutex);
        activeSession = mActiveLoadSession;
        dataSrc = mDataSource;
    }
    if (activeSession) {
        activeSession->cancel();
    }
    if (dataSrc) {
        dataSrc->cancel();
    }
}

void AudioEngine::closeOboeStream() {
    std::shared_ptr<oboe::AudioStream> streamToClose;
    {
        std::lock_guard<std::mutex> lifecycleLock(mStreamLifecycleMutex);
        std::lock_guard<std::mutex> lock(mStreamMutex);
        streamToClose = std::move(mStream);
        mStreamSampleRate = 0;
    }
    if (streamToClose) {
        streamToClose->requestStop();
        streamToClose->close();
    }
}

// ===========================================================================
// Internal: stop all playback components (preserving warm Oboe stream)
// ===========================================================================

void AudioEngine::stopPlayback(EngineState targetState) {
    silenceAndResetTelemetry(targetState);
    cancelPendingLoads();

    std::shared_ptr<oboe::AudioStream> dirtyStreamToClose;
    {
        std::lock_guard<std::mutex> lifecycleLock(mStreamLifecycleMutex);
        std::shared_ptr<oboe::AudioStream> streamSnapshot;
        {
            std::lock_guard<std::mutex> lock(mStreamMutex);
            streamSnapshot = mStream;
        }
        if (streamSnapshot && !quiesceAndFlushOboeStream(streamSnapshot)) {
            std::lock_guard<std::mutex> lock(mStreamMutex);
            if (mStream == streamSnapshot) {
                dirtyStreamToClose = std::move(mStream);
                mStreamSampleRate = 0;
            }
        }
    }
    if (dirtyStreamToClose) {
        dirtyStreamToClose->requestStop();
        dirtyStreamToClose->close();
    }

    waitUntilSeekWorkerIdle();

    std::lock_guard<std::mutex> pipeLock(mPipelineMutex);
    joinMonitorThread();

    if (mDecoder) {
        mDecoder->stop();
        mDecoder.reset();
    }

    {
        std::lock_guard<std::mutex> lock(mEosMutex);
        if (mEosDispatcherState == EosDispatcherState::Pending) {
            mEosDispatcherState = EosDispatcherState::Idle;
        }
    }

    std::shared_ptr<IAudioDataSource> dataSrc;
    {
        std::lock_guard<std::mutex> lock(mSourceCancelMutex);
        dataSrc = std::move(mDataSource);
    }
    if (dataSrc) {
        dataSrc->close();
    }

    mRingBuffer.reset();

    mFramesConsumedByHardware.store(0, std::memory_order_release);
    mSeekPositionMs.store(0, std::memory_order_release);
    if (targetState == EngineState::Idle) {
        mDurationMs.store(0, std::memory_order_release);
        mDurationAuthority.store(DurationAuthority::Estimated, std::memory_order_release);
    }
    mDecoderStreamState.store(DecoderStreamState::Decoding, std::memory_order_release);
    mEosNotificationState.store(EosNotificationState::Pending, std::memory_order_relaxed);
}

// ===========================================================================
// Control: loadLocal & loadOggPlayPlayTrack
// ===========================================================================

EngineStatus AudioEngine::loadLocal(const char* filePath,
                                    std::vector<std::string> fallbackUrls,
                                    spotify::network::UrlRefreshCallback urlRefreshCb) {
    if (!filePath || filePath[0] == '\0') {
        return EngineStatus::ErrorInvalidArg;
    }

    stopPlayback(EngineState::Loading);

    std::shared_ptr<IAudioDataSource> source;
    if (std::strncmp(filePath, "http://", 7) == 0 || std::strncmp(filePath, "https://", 8) == 0) {
        std::vector<std::string> urls;
        urls.reserve(1 + fallbackUrls.size());
        urls.emplace_back(filePath);
        for (auto& u : fallbackUrls) {
            if (!u.empty() && u != urls.front()) {
                urls.push_back(std::move(u));
            }
        }
        source = std::make_shared<HttpMediaDataSource>(
            std::move(urls), std::move(urlRefreshCb));
    } else {
        source = std::make_shared<LocalFileDataSource>(filePath);
    }
    return loadSource(std::move(source));
}

EngineStatus AudioEngine::loadOggPlayPlayTrack(std::string fileIdHex,
                                               std::string headPath,
                                               int64_t trackDurationMs,
                                               OggBodyResolveCallback resolveBodyCb) {
    if (fileIdHex.empty() && headPath.empty()) {
        return EngineStatus::ErrorInvalidArg;
    }

    stopPlayback(EngineState::Loading);
    auto sessionToken = beginNewLoadSession();

    const int64_t knownDurationUs =
        (trackDurationMs > 0) ? (trackDurationMs * 1000LL) : 0LL;

    auto source = std::make_shared<OggPlayPlayDataSource>(
        std::move(fileIdHex),
        std::move(headPath),
        knownDurationUs,
        std::move(resolveBodyCb),
        [this, sessionToken](EngineStatus /*st*/, const std::string& msg) {
            onAsyncStreamFailure(sessionToken, msg);
        });

    return loadSourceInternal(std::move(source), std::move(sessionToken), trackDurationMs);
}

EngineStatus AudioEngine::loadSource(std::shared_ptr<IAudioDataSource> source) {
    if (!source) {
        return EngineStatus::ErrorInvalidArg;
    }
    stopPlayback(EngineState::Loading);
    auto sessionToken = beginNewLoadSession();
    return loadSourceInternal(std::move(source), std::move(sessionToken), -1);
}

EngineStatus AudioEngine::loadSourceInternal(std::shared_ptr<IAudioDataSource> source,
                                             std::shared_ptr<LoadSessionToken> sessionToken,
                                             int64_t fallbackDurationMs) {
    if (!source || !sessionToken) {
        return EngineStatus::ErrorInvalidArg;
    }

    std::lock_guard<std::mutex> pipeLock(mPipelineMutex);
    mState.store(EngineState::Loading, std::memory_order_release);

    sessionToken->bindOpeningSource(source.get());
    EngineStatus status = source->open();
    sessionToken->bindOpeningSource(nullptr);

    if (sessionToken->isCancelled()) {
        source->close();
        mState.store(EngineState::Idle, std::memory_order_release);
        return EngineStatus::ErrorIO;
    }

    if (status != EngineStatus::Ok) {
        LOGE("Data source open failed: %d", static_cast<int>(status));
        mState.store(EngineState::Faulted, std::memory_order_release);
        return status;
    }

    mSampleRate = source->getSampleRate();
    mSourceChannelCount = source->getChannelCount();
    const int64_t sourceDurMs = source->getDurationUs() / 1000LL;
    const int64_t durMs = (sourceDurMs > 0) ? sourceDurMs : std::max<int64_t>(0, fallbackDurationMs);
    mDurationMs.store(durMs, std::memory_order_release);
    mDurationAuthority.store(
        durMs > 0 ? DurationAuthority::ContainerVerified : DurationAuthority::Estimated,
        std::memory_order_release);

    if (mSampleRate <= 0 || mSourceChannelCount <= 0) {
        LOGE("Invalid format: sr=%d cc=%d", mSampleRate, mSourceChannelCount);
        source->close();
        mState.store(EngineState::Faulted, std::memory_order_release);
        return EngineStatus::ErrorCodec;
    }

    LOGI("Source opened: sr=%d cc=%d dur=%lldms mime=%s",
         mSampleRate, mSourceChannelCount,
         static_cast<long long>(durMs), source->getMimeType());
    notifyStateChanged(mState.load(std::memory_order_acquire));

    auto decoder = std::make_unique<NativeDecoder>(
        mRingBuffer,
        source->getExtractor(),
        source->getMimeType(),
        source->getTrackFormat(),
        mSourceChannelCount,
        [this]() { wakeMonitor(); });

    status = decoder->configure();
    if (status != EngineStatus::Ok) {
        LOGE("Decoder configure failed: %d", static_cast<int>(status));
        source->close();
        mState.store(EngineState::Faulted, std::memory_order_release);
        return status;
    }

    {
        std::lock_guard<std::mutex> lock(mSourceCancelMutex);
        mDataSource = std::move(source);
    }
    mDecoder = std::move(decoder);

    status = openOboeStream();
    if (status != EngineStatus::Ok) {
        LOGE("Oboe stream open failed: %d", static_cast<int>(status));
        mDecoder->stop();
        mDecoder.reset();
        std::shared_ptr<IAudioDataSource> dataToClose;
        {
            std::lock_guard<std::mutex> lock(mSourceCancelMutex);
            dataToClose = std::move(mDataSource);
        }
        if (dataToClose) dataToClose->close();
        mState.store(EngineState::Faulted, std::memory_order_release);
        return status;
    }

    mRingBuffer.reset();
    mFramesConsumedByHardware.store(0, std::memory_order_relaxed);
    mSeekPositionMs.store(0, std::memory_order_relaxed);
    mUnderrunCount.store(0, std::memory_order_relaxed);
    mDecoderStreamState.store(DecoderStreamState::Decoding, std::memory_order_relaxed);

    if (sessionToken->isCancelled()) {
        if (mDecoder) {
            mDecoder->stop();
            mDecoder.reset();
        }
        std::shared_ptr<IAudioDataSource> dataToClose;
        {
            std::lock_guard<std::mutex> lock(mSourceCancelMutex);
            dataToClose = std::move(mDataSource);
        }
        if (dataToClose) dataToClose->close();
        mState.store(EngineState::Idle, std::memory_order_release);
        return EngineStatus::ErrorIO;
    }

    mState.store(EngineState::Prebuffering, std::memory_order_release);
    notifyStateChanged(EngineState::Prebuffering);

    status = mDecoder->start();
    if (status != EngineStatus::Ok) {
        LOGE("Decoder start failed: %d", static_cast<int>(status));
        closeOboeStream();
        mDecoder.reset();
        std::shared_ptr<IAudioDataSource> dataToClose;
        {
            std::lock_guard<std::mutex> lock(mSourceCancelMutex);
            dataToClose = std::move(mDataSource);
        }
        if (dataToClose) dataToClose->close();
        mState.store(EngineState::Faulted, std::memory_order_release);
        return status;
    }

    joinMonitorThread();
    mMonitorLifecycle.store(MonitorLifecycle::Running, std::memory_order_release);
    mMonitorThread = std::thread(&AudioEngine::decoderMonitorFunc, this);

    return EngineStatus::Ok;
}

// ===========================================================================
// Monitor thread: watermark detection, stall/resume sync & EOS
// ===========================================================================

void AudioEngine::decoderMonitorFunc() {
    size_t emptyRingTicks = 0;

    while (mMonitorLifecycle.load(std::memory_order_acquire) == MonitorLifecycle::Running) {
        if (mRingBuffer.availableToWrite() > 0 && mDecoder) {
            mDecoder->notifyRingSpaceAvailable();
        }

        const EngineState currentState = mState.load(std::memory_order_acquire);

        // 1. Prebuffering watermark detection (initial load, seek, or stall recovery)
        if (currentState == EngineState::Prebuffering &&
            !mAsyncSeekInProgress.load(std::memory_order_acquire)) {
            emptyRingTicks = 0;
            const size_t available = mRingBuffer.availableToRead();
            const bool eos = mDecoder && mDecoder->isEndOfStream();
            const size_t watermark = static_cast<size_t>(mSampleRate) * 25 / 1000;

            if (available >= watermark || (eos && available > 0)) {
                if (mDecoder) {
                    const int64_t landedSeekMs = mDecoder->consumeActualSeekMs();
                    if (landedSeekMs >= 0) {
                        const int64_t requestedMs = mSeekPositionMs.load(std::memory_order_acquire);
                        if (std::abs(landedSeekMs - requestedMs) > 120) {
                            mSeekPositionMs.store(landedSeekMs, std::memory_order_release);
                        }
                    }
                }
                const StartPolicy policy = mStartPolicy.load(std::memory_order_acquire);
                const EngineState targetState =
                    (policy == StartPolicy::AutoPlayOnWatermark)
                        ? EngineState::Playing
                        : EngineState::Paused;
                EngineState expected = EngineState::Prebuffering;
                if (mState.compare_exchange_strong(expected, targetState, std::memory_order_acq_rel)) {
                    if (targetState == EngineState::Playing) {
                        const oboe::Result result = startOrReopenOboeStream();
                        if (result != oboe::Result::OK) {
                            LOGE("Oboe startOrReopenOboeStream failed: %d", static_cast<int>(result));
                            mState.store(EngineState::Faulted, std::memory_order_release);
                            notifyStateChanged(EngineState::Faulted);
                        } else {
                            LOGI("Playback started/resumed (buffered=%zu frames)", available);
                            // Fire deferred StorageResolve + PlayPlay queries AFTER playback starts.
                            std::shared_ptr<IAudioDataSource> dataSrc;
                            {
                                std::lock_guard<std::mutex> lock(mSourceCancelMutex);
                                dataSrc = mDataSource;
                            }
                            if (dataSrc) {
                                dataSrc->startBackgroundSetup();
                            }
                            notifyStateChanged(EngineState::Playing);
                        }
                    } else {
                        std::shared_ptr<IAudioDataSource> dataSrc;
                        {
                            std::lock_guard<std::mutex> lock(mSourceCancelMutex);
                            dataSrc = mDataSource;
                        }
                        if (dataSrc) {
                            dataSrc->startBackgroundSetup();
                        }
                        LOGI("Prebuffer watermark reached in paused state (%zu frames)", available);
                        notifyStateChanged(EngineState::Paused);
                    }
                }
            }
        }

        // 2. Propagate EOS state to Oboe callback
        const bool singleEos = mDecoder && mDecoder->isEndOfStream();
        mDecoderStreamState.store(
            singleEos ? DecoderStreamState::EndOfStreamReached : DecoderStreamState::Decoding,
            std::memory_order_release);

        // 3. Mid-stream stall detection
        if (mState.load(std::memory_order_acquire) == EngineState::Playing) {
            if (mRingBuffer.availableToRead() == 0 &&
                mDecoderStreamState.load(std::memory_order_acquire) !=
                    DecoderStreamState::EndOfStreamReached) {
                if (++emptyRingTicks >= 8) {
                    EngineState expected = EngineState::Playing;
                    if (mState.compare_exchange_strong(
                            expected, EngineState::Prebuffering, std::memory_order_acq_rel)) {
                        std::shared_ptr<oboe::AudioStream> streamSnapshot;
                        {
                            std::lock_guard<std::mutex> lock(mStreamMutex);
                            streamSnapshot = mStream;
                        }
                        if (streamSnapshot) {
                            streamSnapshot->requestPause();
                        }
                        LOGW("Playback stalled waiting on buffered frames -> Prebuffering");
                        notifyStateChanged(EngineState::Prebuffering);
                    }
                    emptyRingTicks = 0;
                }
            } else {
                emptyRingTicks = 0;
            }
        }

        // 4. Handle EOS hardware drain completion
        const EngineState afterState = mState.load(std::memory_order_acquire);
        if (afterState == EngineState::Stopped) {
            if (mEosNotificationState.exchange(
                    EosNotificationState::Dispatched, std::memory_order_acq_rel) ==
                EosNotificationState::Pending) {
                std::shared_ptr<oboe::AudioStream> streamSnapshot;
                {
                    std::lock_guard<std::mutex> lock(mStreamMutex);
                    streamSnapshot = mStream;
                }
                if (streamSnapshot) {
                    streamSnapshot->requestPause();
                }

                LOGI("AudioEngine: EOS reached, scheduling EOS dispatcher");
                bool hasEosCallback = false;
                {
                    std::lock_guard<std::mutex> lock(mEosMutex);
                    hasEosCallback = static_cast<bool>(mEosCallback);
                    if (mEosDispatcherState == EosDispatcherState::Idle) {
                        mEosDispatcherState = EosDispatcherState::Pending;
                    }
                }
                if (!hasEosCallback) {
                    notifyStateChanged(EngineState::Stopped);
                }
                mEosCv.notify_one();
            }
            std::unique_lock<std::mutex> lock(mMonitorMutex);
            mMonitorCv.wait_for(lock, std::chrono::milliseconds(20));
            continue;
        }

        if (afterState == EngineState::Faulted || afterState == EngineState::Idle) {
            break;
        }

        std::unique_lock<std::mutex> lock(mMonitorMutex);
        mMonitorCv.wait_for(
            lock,
            std::chrono::milliseconds(afterState == EngineState::Prebuffering ? 2 : 4));
    }
}

// ===========================================================================
// Oboe stream setup & warm reuse
// ===========================================================================

EngineStatus AudioEngine::openOboeStream() {
    std::lock_guard<std::mutex> lifecycleLock(mStreamLifecycleMutex);
    return openOboeStreamLocked();
}

EngineStatus AudioEngine::openOboeStreamLocked() {
    std::shared_ptr<oboe::AudioStream> candidateStream;
    bool sampleRateMatches = false;
    {
        std::lock_guard<std::mutex> lock(mStreamMutex);
        candidateStream = mStream;
        sampleRateMatches = (mStreamSampleRate == mSampleRate);
    }

    if (candidateStream && sampleRateMatches && quiesceAndFlushOboeStream(candidateStream)) {
        std::lock_guard<std::mutex> lock(mStreamMutex);
        if (mStream == candidateStream && mStreamSampleRate == mSampleRate) {
            return EngineStatus::Ok;
        }
    }

    std::shared_ptr<oboe::AudioStream> staleStream;
    {
        std::lock_guard<std::mutex> lock(mStreamMutex);
        if (mStream == candidateStream || !sampleRateMatches) {
            staleStream = std::move(mStream);
            mStreamSampleRate = 0;
        }
    }
    if (staleStream) {
        staleStream->requestStop();
        staleStream->close();
    }

    oboe::AudioStreamBuilder builder;
    builder.setDirection(oboe::Direction::Output)
           ->setPerformanceMode(oboe::PerformanceMode::LowLatency)
           ->setSharingMode(oboe::SharingMode::Exclusive)
           ->setFormat(oboe::AudioFormat::Float)
           ->setChannelCount(oboe::ChannelCount::Stereo)
           ->setSampleRate(mSampleRate)
           ->setUsage(oboe::Usage::Media)
           ->setContentType(oboe::ContentType::Music)
           ->setSampleRateConversionQuality(oboe::SampleRateConversionQuality::Medium)
           ->setFormatConversionAllowed(true)
           ->setDataCallback(this)
           ->setErrorCallback(this);

    std::shared_ptr<oboe::AudioStream> newStream;
    oboe::Result result = builder.openStream(newStream);
    if (result != oboe::Result::OK) {
        LOGE("openStream failed: %d", static_cast<int>(result));
        return EngineStatus::ErrorStream;
    }

    newStream->setBufferSizeInFrames(newStream->getFramesPerBurst() * 2);

    LOGI("Oboe stream opened: sr=%d burst=%d bufSize=%d",
         newStream->getSampleRate(),
         newStream->getFramesPerBurst(),
         newStream->getBufferSizeInFrames());

    {
        std::lock_guard<std::mutex> lock(mStreamMutex);
        mStream = std::move(newStream);
        mStreamSampleRate = mSampleRate;
    }
    return EngineStatus::Ok;
}

oboe::Result AudioEngine::startOrReopenOboeStream(std::shared_ptr<oboe::AudioStream>* outStream) {
    std::lock_guard<std::mutex> lifecycleLock(mStreamLifecycleMutex);
    std::shared_ptr<oboe::AudioStream> streamSnapshot;
    {
        std::lock_guard<std::mutex> lock(mStreamMutex);
        streamSnapshot = mStream;
    }

    if (!streamSnapshot ||
        streamSnapshot->getState() == oboe::StreamState::Closed ||
        streamSnapshot->getState() == oboe::StreamState::Closing ||
        streamSnapshot->getState() == oboe::StreamState::Disconnected) {
        if (openOboeStreamLocked() != EngineStatus::Ok) {
            return oboe::Result::ErrorClosed;
        }
        std::lock_guard<std::mutex> lock(mStreamMutex);
        streamSnapshot = mStream;
    }

    if (!streamSnapshot) {
        return oboe::Result::ErrorClosed;
    }

    if (streamSnapshot->getState() == oboe::StreamState::Started) {
        if (outStream) {
            *outStream = std::move(streamSnapshot);
        }
        return oboe::Result::OK;
    }

    oboe::Result result = streamSnapshot->requestStart();
    if (result == oboe::Result::ErrorClosed || result == oboe::Result::ErrorDisconnected) {
        std::shared_ptr<oboe::AudioStream> staleStream;
        {
            std::lock_guard<std::mutex> lock(mStreamMutex);
            if (mStream == streamSnapshot) {
                staleStream = std::move(mStream);
                mStreamSampleRate = 0;
            }
        }
        if (staleStream) {
            staleStream->requestStop();
            staleStream->close();
        }
        if (openOboeStreamLocked() == EngineStatus::Ok) {
            std::lock_guard<std::mutex> lock(mStreamMutex);
            streamSnapshot = mStream;
            if (streamSnapshot) {
                result = streamSnapshot->requestStart();
            }
        }
    }

    if (outStream) {
        *outStream = std::move(streamSnapshot);
    }
    return result;
}

// ===========================================================================
// Control: play / pause / seekMs
// ===========================================================================

EngineStatus AudioEngine::play() {
    mStartPolicy.store(StartPolicy::AutoPlayOnWatermark, std::memory_order_release);
    const EngineState current = mState.load(std::memory_order_acquire);
    if (current == EngineState::Paused || current == EngineState::Stopped) {
        mState.store(EngineState::Playing, std::memory_order_release);
        startOrReopenOboeStream();
        std::shared_ptr<IAudioDataSource> dataSrc;
        {
            std::lock_guard<std::mutex> lock(mSourceCancelMutex);
            dataSrc = mDataSource;
        }
        if (dataSrc) {
            dataSrc->startBackgroundSetup();
        }
        wakeMonitor();
        notifyStateChanged(EngineState::Playing);
        return EngineStatus::Ok;
    }
    if (current == EngineState::Playing ||
        current == EngineState::Prebuffering ||
        current == EngineState::Loading) {
        wakeMonitor();
        return EngineStatus::Ok;
    }
    return EngineStatus::ErrorInvalidState;
}

EngineStatus AudioEngine::pause() {
    mStartPolicy.store(StartPolicy::HoldPausedOnWatermark, std::memory_order_release);
    const EngineState current = mState.load(std::memory_order_acquire);
    if (current == EngineState::Playing) {
        mState.store(EngineState::Paused, std::memory_order_release);
        std::shared_ptr<oboe::AudioStream> streamSnapshot;
        {
            std::lock_guard<std::mutex> lock(mStreamMutex);
            streamSnapshot = mStream;
        }
        if (streamSnapshot) {
            streamSnapshot->requestPause();
        }
        wakeMonitor();
        notifyStateChanged(EngineState::Paused);
        return EngineStatus::Ok;
    }
    if (current == EngineState::Paused ||
        current == EngineState::Stopped ||
        current == EngineState::Prebuffering ||
        current == EngineState::Loading) {
        return EngineStatus::Ok;
    }
    return EngineStatus::ErrorInvalidState;
}

void AudioEngine::clearPendingSeekLocked() {
    mSeekPending = false;
    mPendingSeekSource.reset();
    mPendingSeekToken.reset();
}

void AudioEngine::waitUntilSeekWorkerIdle() {
    std::unique_lock<std::mutex> slk(mSeekMutex);
    clearPendingSeekLocked();
    if (mSeekThread.get_id() != std::this_thread::get_id()) {
        mSeekDoneCv.wait(slk, [this]() { return !mSeekRunning; });
    }
    mAsyncSeekInProgress.store(false, std::memory_order_release);
}

void AudioEngine::seekWorkerFunc() {
    while (true) {
        std::shared_ptr<IAudioDataSource> source;
        std::shared_ptr<LoadSessionToken> sessionToken;
        {
            std::unique_lock<std::mutex> lock(mSeekMutex);
            mSeekCv.wait(lock, [this]() {
                return mSeekPending || mSeekWorkerStopping;
            });
            if (mSeekWorkerStopping) {
                break;
            }
            source = std::move(mPendingSeekSource);
            sessionToken = std::move(mPendingSeekToken);
            mSeekPending = false;
            mSeekRunning = true;
            mActiveSeekSource = source;
        }

        auto finishSeekRun = [&](bool& cleared) {
            if (!cleared) {
                std::lock_guard<std::mutex> lock(mSeekMutex);
                mSeekRunning = false;
                mAsyncSeekInProgress.store(false, std::memory_order_release);
                mActiveSeekSource.reset();
                mSeekDoneCv.notify_all();
                cleared = true;
            }
        };

        bool cleared = false;
        if (!source || (sessionToken && sessionToken->isCancelled())) {
            finishSeekRun(cleared);
            continue;
        }

        // Step A: tear down old monitor & decoder cleanly before pausing Oboe under mPipelineMutex.
        bool staleSource = false;
        {
            std::lock_guard<std::mutex> pipeLock(mPipelineMutex);
            if ((sessionToken && sessionToken->isCancelled()) || source != mDataSource) {
                staleSource = true;
            } else {
                joinMonitorThread();
                mState.store(EngineState::Prebuffering, std::memory_order_release);
                if (mDecoder) {
                    mDecoder->stop();
                    mDecoder.reset();
                }
                mRingBuffer.reset();
                {
                    std::shared_ptr<oboe::AudioStream> streamSnapshot;
                    {
                        std::lock_guard<std::mutex> lock(mStreamMutex);
                        streamSnapshot = mStream;
                    }
                    if (streamSnapshot) {
                        streamSnapshot->requestPause();
                    }
                }
            }
        }
        if (staleSource) {
            finishSeekRun(cleared);
            continue;
        }

        // Step B: reopen extractor with full known size outside mPipelineMutex so
        // UI calls and cancellation remain completely non-blocking.
        source->onSeek();
        const EngineStatus reopenSt = source->prepareAndReopenExtractorForSeek();
        if (reopenSt != EngineStatus::Ok ||
            (sessionToken && sessionToken->isCancelled())) {
            LOGW("Extractor reopen for seek canceled/failed: %d", static_cast<int>(reopenSt));
            finishSeekRun(cleared);
            if (!(sessionToken && sessionToken->isCancelled())) {
                std::lock_guard<std::mutex> pipeLock(mPipelineMutex);
                if (source == mDataSource) {
                    mState.store(EngineState::Faulted, std::memory_order_release);
                    notifyStateChanged(EngineState::Faulted);
                }
            }
            continue;
        }

        // Step C: mount reconfigured extractor + decoder at the latest coalesced target.
        bool faulted = false;
        {
            std::lock_guard<std::mutex> pipeLock(mPipelineMutex);
            if ((sessionToken && sessionToken->isCancelled()) || source != mDataSource) {
                finishSeekRun(cleared);
                continue;
            }

            uint64_t appliedGen = 0;
            int64_t targetMs = 0;
            {
                std::lock_guard<std::mutex> slk(mSeekMutex);
                appliedGen = mSeekGeneration.load(std::memory_order_acquire);
                targetMs = mSeekPositionMs.load(std::memory_order_acquire);
            }

            auto decoder = std::make_unique<NativeDecoder>(
                mRingBuffer,
                source->getExtractor(),
                source->getMimeType(),
                source->getTrackFormat(),
                source->getChannelCount(),
                [this]() { wakeMonitor(); });

            const EngineStatus cfgSt = decoder->configure();
            if (cfgSt != EngineStatus::Ok) {
                LOGE("Decoder reconfigure failed during seek reopen: %d", static_cast<int>(cfgSt));
                faulted = true;
            } else {
                mRingBuffer.reset();
                decoder->requestSeek(targetMs * 1000LL);
                const EngineStatus startSt = decoder->start();
                if (startSt != EngineStatus::Ok) {
                    LOGE("Decoder restart failed during seek reopen: %d", static_cast<int>(startSt));
                    faulted = true;
                } else {
                    mDecoder = std::move(decoder);

                    {
                        std::lock_guard<std::mutex> slk(mSeekMutex);
                        const uint64_t latestGen = mSeekGeneration.load(std::memory_order_acquire);
                        if (latestGen != appliedGen) {
                            const int64_t newerMs = mSeekPositionMs.load(std::memory_order_acquire);
                            mDecoder->requestSeek(newerMs * 1000LL);
                            mRingBuffer.reset();
                            source->onSeek();
                        }
                        mSeekRunning = false;
                        mAsyncSeekInProgress.store(false, std::memory_order_release);
                        mActiveSeekSource.reset();
                        mSeekDoneCv.notify_all();
                        cleared = true;
                    }

                    mMonitorLifecycle.store(MonitorLifecycle::Running, std::memory_order_release);
                    mMonitorThread = std::thread(&AudioEngine::decoderMonitorFunc, this);
                }
            }

            if (faulted) {
                mState.store(EngineState::Faulted, std::memory_order_release);
                notifyStateChanged(EngineState::Faulted);
            }
        }

        if (faulted) {
            finishSeekRun(cleared);
        } else {
            wakeMonitor();
        }
    }
}

EngineStatus AudioEngine::seekMs(int64_t positionMs) {
    const EngineState current = mState.load(std::memory_order_acquire);
    if (current != EngineState::Playing &&
        current != EngineState::Paused &&
        current != EngineState::Stopped &&
        current != EngineState::Prebuffering) {
        return EngineStatus::ErrorInvalidState;
    }

    if (positionMs < 0) {
        return EngineStatus::ErrorInvalidArg;
    }

    const int64_t knownDurMs = mDurationMs.load(std::memory_order_acquire);
    if (knownDurMs > 0 && positionMs > knownDurMs) {
        return EngineStatus::ErrorInvalidArg;
    }

    std::shared_ptr<IAudioDataSource> dataSrc;
    std::shared_ptr<LoadSessionToken> sessionToken;
    {
        std::lock_guard<std::mutex> lock(mSourceCancelMutex);
        dataSrc = mDataSource;
        sessionToken = mActiveLoadSession;
    }

    bool shouldNotifyAsyncReopen = false;
    bool notifyWorker = false;
    {
        std::lock_guard<std::mutex> slk(mSeekMutex);
        mSeekGeneration.fetch_add(1, std::memory_order_acq_rel);
        mSeekPositionMs.store(positionMs, std::memory_order_release);
        mFramesConsumedByHardware.store(0, std::memory_order_release);
        mDecoderStreamState.store(DecoderStreamState::Decoding, std::memory_order_release);
        mEosNotificationState.store(EosNotificationState::Pending, std::memory_order_release);

        const bool activeReopen =
            (mSeekRunning && mActiveSeekSource == dataSrc) ||
            (mSeekPending && mPendingSeekSource == dataSrc);
        const bool needReopen =
            activeReopen || (dataSrc && dataSrc->needsExtractorReopenForSeek());

        if (needReopen) {
            mAsyncSeekInProgress.store(true, std::memory_order_release);
            mState.store(EngineState::Prebuffering, std::memory_order_release);
            if (!activeReopen) {
                mPendingSeekSource = dataSrc;
                mPendingSeekToken = sessionToken;
                mSeekPending = true;
                notifyWorker = true;
            }
            shouldNotifyAsyncReopen = true;
        }
    }

    if (shouldNotifyAsyncReopen) {
        if (notifyWorker) {
            mSeekCv.notify_one();
        }
        notifyStateChanged(EngineState::Prebuffering);
        return EngineStatus::Ok;
    }

    if (current == EngineState::Playing) {
        mState.store(EngineState::Prebuffering, std::memory_order_release);
    }

    std::lock_guard<std::mutex> pipeLock(mPipelineMutex);
    if (dataSrc != mDataSource) {
        return EngineStatus::Ok;
    }

    if (mDecoder) {
        mDecoder->requestSeek(positionMs * 1000LL);
    }

    mRingBuffer.reset();
    if (dataSrc) {
        dataSrc->onSeek();
    }

    wakeMonitor();

    if (current == EngineState::Stopped) {
        const EngineState next =
            (mStartPolicy.load(std::memory_order_acquire) == StartPolicy::AutoPlayOnWatermark)
                ? EngineState::Prebuffering
                : EngineState::Paused;
        mState.store(next, std::memory_order_release);
        notifyStateChanged(next);
    } else if (current == EngineState::Playing) {
        notifyStateChanged(EngineState::Prebuffering);
    } else {
        notifyStateChanged(current);
    }

    return EngineStatus::Ok;
}

// ===========================================================================
// Telemetry
// ===========================================================================

int64_t AudioEngine::getPositionMs() const {
    const int64_t consumed = mFramesConsumedByHardware.load(std::memory_order_acquire);
    const int64_t seekBase = mSeekPositionMs.load(std::memory_order_acquire);
    if (mSampleRate <= 0) return seekBase;

    const int64_t playedSinceSeekMs = (consumed * 1000LL) / mSampleRate;
    int64_t posMs = seekBase + playedSinceSeekMs;

    if (mState.load(std::memory_order_acquire) == EngineState::Playing) {
        std::shared_ptr<oboe::AudioStream> streamSnapshot;
        {
            std::lock_guard<std::mutex> lock(mStreamMutex);
            streamSnapshot = mStream;
        }
        if (streamSnapshot) {
            const auto latency = streamSnapshot->calculateLatencyMillis();
            if (latency && latency.value() > 0.0 && latency.value() < 2000.0) {
                const int64_t latencyMs = static_cast<int64_t>(latency.value());
                posMs = seekBase + std::max<int64_t>(0, playedSinceSeekMs - latencyMs);
            }
        }
    }

    const int64_t durMs = mDurationMs.load(std::memory_order_acquire);
    if (mDurationAuthority.load(std::memory_order_acquire) == DurationAuthority::ContainerVerified &&
        durMs > 0 && posMs > durMs) {
        posMs = durMs;
    }
    return posMs;
}

int64_t AudioEngine::getDurationMs() const {
    return mDurationMs.load(std::memory_order_acquire);
}

int32_t AudioEngine::getState() const {
    return static_cast<int32_t>(mState.load(std::memory_order_acquire));
}

int32_t AudioEngine::getUnderrunCount() const {
    return mUnderrunCount.load(std::memory_order_relaxed);
}

// ===========================================================================
// Oboe real-time audio callback
// ===========================================================================

oboe::DataCallbackResult AudioEngine::onAudioReady(
        oboe::AudioStream* /*stream*/,
        void* audioData,
        int32_t numFrames) {

    auto* output = static_cast<float*>(audioData);
    const size_t requestedFrames = static_cast<size_t>(numFrames);

    const EngineState state = mState.load(std::memory_order_acquire);

    if (state != EngineState::Playing) {
        std::memset(output, 0, requestedFrames * RingBuffer::kChannelCount * sizeof(float));
        return oboe::DataCallbackResult::Continue;
    }

    const size_t framesRead = mRingBuffer.read(output, requestedFrames);

    if (mUnderrunRecovery == UnderrunRecoveryState::NeedsRampUp && framesRead > 0) {
        constexpr size_t kRampUpFrames = 64;
        const size_t ramp = std::min(kRampUpFrames, framesRead);
        for (size_t i = 0; i < ramp; ++i) {
            const float gain = static_cast<float>(i + 1) / static_cast<float>(ramp);
            const size_t idx = i * RingBuffer::kChannelCount;
            output[idx]     *= gain;
            output[idx + 1] *= gain;
        }
        mUnderrunRecovery = UnderrunRecoveryState::Normal;
    }

    if (framesRead < requestedFrames) {
        const bool eos =
            mDecoderStreamState.load(std::memory_order_acquire) ==
            DecoderStreamState::EndOfStreamReached;

        if (eos && mRingBuffer.availableToRead() == 0) {
            std::memset(output + framesRead * RingBuffer::kChannelCount, 0,
                        (requestedFrames - framesRead) * RingBuffer::kChannelCount * sizeof(float));
            mFramesConsumedByHardware.fetch_add(
                static_cast<int64_t>(framesRead), std::memory_order_relaxed);
            mState.store(EngineState::Stopped, std::memory_order_release);
            mMonitorCv.notify_one();
            return oboe::DataCallbackResult::Continue;
        }

        constexpr size_t kRampFrames = 64;
        if (framesRead > kRampFrames) {
            const size_t rampStart = framesRead - kRampFrames;
            for (size_t i = 0; i < kRampFrames; ++i) {
                const float gain = 1.0f - static_cast<float>(i + 1)
                                        / static_cast<float>(kRampFrames);
                const size_t idx = (rampStart + i) * RingBuffer::kChannelCount;
                output[idx]     *= gain;
                output[idx + 1] *= gain;
            }
        } else if (framesRead > 0) {
            for (size_t i = 0; i < framesRead; ++i) {
                const float gain = 1.0f - static_cast<float>(i + 1)
                                        / static_cast<float>(framesRead);
                const size_t idx = i * RingBuffer::kChannelCount;
                output[idx]     *= gain;
                output[idx + 1] *= gain;
            }
        }

        std::memset(output + framesRead * RingBuffer::kChannelCount, 0,
                    (requestedFrames - framesRead) * RingBuffer::kChannelCount * sizeof(float));

        mUnderrunRecovery = UnderrunRecoveryState::NeedsRampUp;
        int32_t count = mUnderrunCount.fetch_add(1, std::memory_order_relaxed) + 1;
        mMonitorCv.notify_one();
        LOGW("AudioEngine underrun #%d: read only %zu of %zu frames (avail=%zu, eos=%d)",
             count, framesRead, requestedFrames, mRingBuffer.availableToRead(), eos ? 1 : 0);
    }

    mFramesConsumedByHardware.fetch_add(
        static_cast<int64_t>(framesRead), std::memory_order_relaxed);

    return oboe::DataCallbackResult::Continue;
}

// ===========================================================================
// Oboe error callback
// ===========================================================================

void AudioEngine::onErrorAfterClose(
        oboe::AudioStream* /*stream*/,
        oboe::Result error) {

    if (error == oboe::Result::ErrorDisconnected) {
        LOGI("Audio route disconnected - re-opening stream");

        const EngineState current = mState.load(std::memory_order_acquire);

        closeOboeStream();
        EngineStatus status = openOboeStream();
        if (status != EngineStatus::Ok) {
            LOGE("Stream re-open failed: %d", static_cast<int>(status));
            mState.store(EngineState::Faulted, std::memory_order_release);
            return;
        }

        if (current == EngineState::Playing) {
            std::shared_ptr<oboe::AudioStream> streamSnapshot;
            {
                std::lock_guard<std::mutex> lock(mStreamMutex);
                streamSnapshot = mStream;
            }
            if (streamSnapshot) {
                streamSnapshot->requestStart();
            }
        }
    }
}
