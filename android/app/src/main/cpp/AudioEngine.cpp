#include "AudioEngine.h"
#include "network/NativeTrafficController.h"

#include <android/log.h>
#include <poll.h>
#include <sys/eventfd.h>
#include <unistd.h>

#include <algorithm>
#include <chrono>
#include <cmath>
#include <cstring>

#define LOG_TAG "MusifyEngine"
#define LOGI(...) __android_log_print(ANDROID_LOG_INFO,  LOG_TAG, __VA_ARGS__)
#define LOGW(...) __android_log_print(ANDROID_LOG_WARN,  LOG_TAG, __VA_ARGS__)
#define LOGE(...) __android_log_print(ANDROID_LOG_ERROR, LOG_TAG, __VA_ARGS__)

namespace {

constexpr double kHalfPi = 1.57079632679489661923;
constexpr size_t kRingLowWaterReadFrames = 49152; // Wake decoder when < 75% full (~1.0s at 48kHz)
constexpr int32_t kMinUnderrunsForStall = 2;

} // namespace

// ===========================================================================
// Construction / Destruction
// ===========================================================================

AudioEngine::AudioEngine() {
    mWakeEventFd = ::eventfd(0, EFD_NONBLOCK | EFD_CLOEXEC);
    if (mWakeEventFd < 0) {
        LOGE("AudioEngine: eventfd creation failed");
    }
    mSonic.configure(mMixerSampleRate.load(std::memory_order_relaxed));
    mState.store(EngineState::Idle, std::memory_order_release);
    mEosDispatcherThread = std::thread(&AudioEngine::eosDispatcherFunc, this);
}

AudioEngine::~AudioEngine() {
    mMonitorLifecycle.store(MonitorLifecycle::StopRequested, std::memory_order_release);
    wakeMonitor();
    {
        std::lock_guard<std::mutex> lock(mCallbackMutex);
        mEosCallback = nullptr;
        mStreamFailureCallback = nullptr;
        mDetailedStreamFailureCallback = nullptr;
        mStateCallback = nullptr;
        mSeekLandedCallback = nullptr;
        mTrackTransitionCallback = nullptr;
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
    stopPlayback(EngineState::Idle);
    closeOboeStream();
    if (mWakeEventFd >= 0) {
        ::close(mWakeEventFd);
        mWakeEventFd = -1;
    }
}

std::shared_ptr<AudioEngine::LoadSessionToken> AudioEngine::beginNewLoadSession() {
    std::shared_ptr<LoadSessionToken> prevActive;
    std::shared_ptr<LoadSessionToken> prevNext;
    auto next = std::make_shared<LoadSessionToken>();
    {
        std::lock_guard<std::mutex> lock(mSourceCancelMutex);
        prevActive = std::move(mActiveLoadSession);
        prevNext = std::move(mNextLoadSession);
        mActiveLoadSession = next;
    }
    if (prevActive) {
        prevActive->cancel();
    }
    if (prevNext) {
        prevNext->cancel();
    }
    return next;
}

std::shared_ptr<AudioEngine::LoadSessionToken> AudioEngine::beginNewNextLoadSession() {
    std::shared_ptr<LoadSessionToken> prevNext;
    auto next = std::make_shared<LoadSessionToken>();
    {
        std::lock_guard<std::mutex> lock(mSourceCancelMutex);
        prevNext = std::move(mNextLoadSession);
        mNextLoadSession = next;
    }
    if (prevNext) {
        prevNext->cancel();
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

void AudioEngine::cancelNextLoadSession() {
    std::shared_ptr<LoadSessionToken> next;
    {
        std::lock_guard<std::mutex> lock(mSourceCancelMutex);
        next = mNextLoadSession;
    }
    if (next) {
        next->cancel();
    }
}

void AudioEngine::wakeMonitor() noexcept {
    if (mWakeEventFd >= 0) {
        const uint64_t one = 1;
        const ssize_t r = ::write(mWakeEventFd, &one, sizeof(one));
        (void)r;
    }
}

void AudioEngine::eosDispatcherFunc() {
    while (true) {
        EosCallback cb;
        {
            std::unique_lock<std::mutex> lock(mCallbackMutex);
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

void AudioEngine::startMonitorThread() {
    joinMonitorThread();
    mMonitorLifecycle.store(MonitorLifecycle::Running, std::memory_order_release);
    mMonitorThread = std::thread(&AudioEngine::decoderMonitorFunc, this);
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

// ===========================================================================
// Callbacks
// ===========================================================================

void AudioEngine::setEosCallback(EosCallback cb) {
    std::lock_guard<std::mutex> lock(mCallbackMutex);
    mEosCallback = std::move(cb);
}

void AudioEngine::setStreamFailureCallback(StreamFailureCallback cb) {
    std::lock_guard<std::mutex> lock(mCallbackMutex);
    mStreamFailureCallback = std::move(cb);
}

void AudioEngine::setDetailedStreamFailureCallback(DetailedStreamFailureCallback cb) {
    std::lock_guard<std::mutex> lock(mCallbackMutex);
    mDetailedStreamFailureCallback = std::move(cb);
}

void AudioEngine::setStateCallback(StateCallback cb) {
    std::lock_guard<std::mutex> lock(mCallbackMutex);
    mStateCallback = std::move(cb);
}

void AudioEngine::setSeekLandedCallback(SeekLandedCallback cb) {
    std::lock_guard<std::mutex> lock(mCallbackMutex);
    mSeekLandedCallback = std::move(cb);
}

void AudioEngine::setTrackTransitionCallback(TrackTransitionCallback cb) {
    std::lock_guard<std::mutex> lock(mCallbackMutex);
    mTrackTransitionCallback = std::move(cb);
}

void AudioEngine::setBodyAuthorizedCallback(BodyAuthorizedCallback cb) {
    std::lock_guard<std::mutex> lock(mCallbackMutex);
    mBodyAuthorizedCallback = std::move(cb);
}

void AudioEngine::notifyStateChanged(EngineState state) {
    StateCallback cb;
    {
        std::lock_guard<std::mutex> lock(mCallbackMutex);
        cb = mStateCallback;
    }
    if (cb) {
        cb(state);
    }
}

void AudioEngine::notifySeekLanded(int64_t landedMs) {
    SeekLandedCallback cb;
    {
        std::lock_guard<std::mutex> lock(mCallbackMutex);
        cb = mSeekLandedCallback;
    }
    if (cb) {
        cb(landedMs);
    }
}

void AudioEngine::notifyTrackTransition(uint64_t token, int64_t durationMs) {
    TrackTransitionCallback cb;
    {
        std::lock_guard<std::mutex> lock(mCallbackMutex);
        cb = mTrackTransitionCallback;
    }
    if (cb) {
        cb(token, durationMs);
    }
}

int AudioEngine::findSlotBySessionTokenLocked(
    const std::shared_ptr<LoadSessionToken>& sessionToken) const noexcept {
    if (!sessionToken) {
        return -1;
    }
    for (int i = 0; i < 2; ++i) {
        if (mSlots[static_cast<size_t>(i)].sessionToken == sessionToken) {
            return i;
        }
    }
    return -1;
}

void AudioEngine::onSessionStreamAuthorized(
    const std::shared_ptr<LoadSessionToken>& sessionToken) {
    if (!sessionToken || sessionToken->isCancelled()) {
        return;
    }
    bool updated = false;
    uint64_t authorizedTrackToken = 0;
    {
        std::lock_guard<std::mutex> pipeLock(mPipelineMutex);
        if (sessionToken->isCancelled()) {
            return;
        }
        const int slotIdx = findSlotBySessionTokenLocked(sessionToken);
        if (slotIdx >= 0) {
            auto& slot = mSlots[static_cast<size_t>(slotIdx)];
            slot.authorized.store(true, std::memory_order_release);
            authorizedTrackToken = slot.token.load(std::memory_order_acquire);
            updated = true;
        }
    }
    if (updated) {
        wakeMonitor();
        BodyAuthorizedCallback cb;
        {
            std::lock_guard<std::mutex> cbLock(mCallbackMutex);
            cb = mBodyAuthorizedCallback;
        }
        if (cb && authorizedTrackToken != 0) {
            cb(authorizedTrackToken);
        }
    }
}

void AudioEngine::onSessionStreamFailure(
    const std::shared_ptr<LoadSessionToken>& sessionToken,
    EngineStatus status,
    const std::string& reason) {
    if (!sessionToken || sessionToken->isCancelled()) {
        return;
    }

    bool isActiveSlot = false;
    bool shouldNotifyCallbacks = false;
    size_t matchedIdx = 0;
    {
        std::lock_guard<std::mutex> pipeLock(mPipelineMutex);
        if (sessionToken->isCancelled()) {
            return;
        }
        const int slotIdx = findSlotBySessionTokenLocked(sessionToken);
        if (slotIdx < 0) {
            return;
        }
        matchedIdx = static_cast<size_t>(slotIdx);
        TrackSlot& slot = mSlots[matchedIdx];
        slot.authFailureStatus.store(status, std::memory_order_release);
        slot.authFailureMessage = reason;
        slot.authFailed.store(true, std::memory_order_release);
        slot.phase.store(SlotPhase::Faulted, std::memory_order_release);

        isActiveSlot = (activeSlotIdx() == matchedIdx);
        if (!isActiveSlot) {
            // Pre-cued Next slot auth failure must NOT interrupt Active playback.
            slot.queuedForTransition.store(false, std::memory_order_release);
        } else {
            shouldNotifyCallbacks = !slot.authFailureNotified.exchange(true, std::memory_order_acq_rel);
        }
    }

    if (!isActiveSlot) {
        LOGW("Next slot (%zu) async setup failed (status=%d): %s",
             matchedIdx, static_cast<int>(status), reason.c_str());
        wakeMonitor();
        return;
    }

    LOGE("Active slot (%zu) async stream failure (status=%d): %s",
         matchedIdx, static_cast<int>(status), reason.c_str());
    wakeMonitor();

    if (shouldNotifyCallbacks) {
        StreamFailureCallback legacyCb;
        DetailedStreamFailureCallback detailedCb;
        {
            std::lock_guard<std::mutex> lock(mCallbackMutex);
            legacyCb = mStreamFailureCallback;
            detailedCb = mDetailedStreamFailureCallback;
        }
        if (detailedCb) {
            detailedCb(status, reason);
        }
        if (legacyCb) {
            legacyCb(reason);
        }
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
    mSonicResetGen.fetch_add(1, std::memory_order_release);
    mCrossfadeCancelGen.fetch_add(1, std::memory_order_release);
    mRtSonicBufferedMediaFrames.store(0, std::memory_order_release);
    mSeekPositionMs.store(0, std::memory_order_release);
    mPausedPositionMs.store(0, std::memory_order_release);
    mPausedPositionToken.store(0, std::memory_order_release);
    mResumeFloorMs.store(0, std::memory_order_release);
    mResumeFloorToken.store(0, std::memory_order_release);
    mLastLatencyCompensationMs.store(0, std::memory_order_release);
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
    cancelNextLoadSession();
    cancelAllActiveSources();
    spotify::network::NativeTrafficController::instance().notifyAllWaiters();
}

void AudioEngine::cancelAllActiveSources() {
    std::shared_ptr<LoadSessionToken> activeSession;
    std::shared_ptr<LoadSessionToken> nextSession;
    std::shared_ptr<IAudioByteStream> openingActive;
    std::shared_ptr<IAudioByteStream> openingNext;
    {
        std::lock_guard<std::mutex> lock(mSourceCancelMutex);
        activeSession = mActiveLoadSession;
        nextSession = mNextLoadSession;
        openingActive = mActiveOpeningStream;
        openingNext = mNextOpeningStream;
    }
    if (activeSession) activeSession->cancel();
    if (nextSession) nextSession->cancel();
    if (openingActive) openingActive->cancel();
    if (openingNext) openingNext->cancel();
}

void AudioEngine::closeOboeStream() {
    std::shared_ptr<oboe::AudioStream> streamToClose;
    {
        std::lock_guard<std::mutex> lifecycleLock(mStreamLifecycleMutex);
        std::lock_guard<std::mutex> lock(mStreamMutex);
        streamToClose = std::move(mStream);
    }
    if (streamToClose) {
        streamToClose->requestStop();
        streamToClose->close();
    }
}

void AudioEngine::resetSlot(size_t idx) {
    TrackSlot& slot = mSlots[idx];
    slot.phase.store(SlotPhase::Empty, std::memory_order_release);
    slot.token.store(0, std::memory_order_release);
    slot.queuedForTransition.store(false, std::memory_order_release);
    slot.holdUntilAuthorized.store(false, std::memory_order_release);
    slot.authorized.store(true, std::memory_order_release);
    slot.decoderEos.store(false, std::memory_order_release);
    slot.authFailed.store(false, std::memory_order_release);
    slot.authFailureNotified.store(false, std::memory_order_release);
    slot.authFailureStatus.store(EngineStatus::Ok, std::memory_order_release);
    slot.seekPositionMs.store(0, std::memory_order_release);
    slot.seekBaseFrames.store(0, std::memory_order_release);
    slot.framesPulledByMixer.store(0, std::memory_order_release);
    slot.durationMs.store(0, std::memory_order_release);
    slot.authoritativeDuration.store(false, std::memory_order_release);

    if (slot.runner) {
        slot.runner->stop();
        slot.runner.reset();
    }
    if (slot.decoder) {
        slot.decoder->close();
        slot.decoder.reset();
    }
    slot.sessionToken.reset();
    slot.authFailureMessage.clear();
    slot.ringBuffer.reset();
}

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
            }
        }
    }
    if (dirtyStreamToClose) {
        dirtyStreamToClose->requestStop();
        dirtyStreamToClose->close();
    }

    joinMonitorThread();

    {
        std::lock_guard<std::mutex> pipeLock(mPipelineMutex);
        const uint64_t nextGen = unpackNextGen(mSlotControl.load(std::memory_order_acquire)) + 1;
        mSlotControl.store(packSlotControl(0, nextGen), std::memory_order_release);
        resetSlot(0);
        resetSlot(1);
    }

    {
        std::lock_guard<std::mutex> lock(mCallbackMutex);
        if (mEosDispatcherState == EosDispatcherState::Pending) {
            mEosDispatcherState = EosDispatcherState::Idle;
        }
    }

    mSeekPositionMs.store(0, std::memory_order_release);
    mPausedPositionMs.store(0, std::memory_order_release);
    mPausedPositionToken.store(0, std::memory_order_release);
    mResumeFloorMs.store(0, std::memory_order_release);
    mResumeFloorToken.store(0, std::memory_order_release);
    mLastLatencyCompensationMs.store(0, std::memory_order_release);
    if (targetState == EngineState::Idle) {
        mDurationMs.store(0, std::memory_order_release);
        mDurationAuthority.store(DurationAuthority::Estimated, std::memory_order_release);
    }
    mEosDispatchedToken.store(0, std::memory_order_release);
    mUnderrunRecovery = UnderrunRecoveryState::Normal;
    mConsecutiveUnderruns = 0;
}

// ===========================================================================
// Control: loadLocal, loadOggPlayPlayTrack, and 2-Slot Pre-cue APIs
// ===========================================================================

EngineStatus AudioEngine::loadLocal(const char* filePath,
                                    std::vector<std::string> fallbackUrls,
                                    spotify::network::UrlRefreshCallback urlRefreshCb,
                                    int64_t trackDurationMs,
                                    uint64_t* outTrackToken) {
    if (!filePath || filePath[0] == '\0') {
        return EngineStatus::ErrorInvalidArg;
    }

    stopPlayback(EngineState::Loading);
    auto sessionToken = beginNewLoadSession();

    const int64_t knownDurationUs = (trackDurationMs > 0) ? (trackDurationMs * 1000LL) : 0LL;
    std::shared_ptr<IAudioByteStream> stream;
    if (std::strncmp(filePath, "http://", 7) == 0 || std::strncmp(filePath, "https://", 8) == 0) {
        std::vector<std::string> urls;
        urls.reserve(1 + fallbackUrls.size());
        urls.emplace_back(filePath);
        for (auto& u : fallbackUrls) {
            if (!u.empty() && u != urls.front()) {
                urls.push_back(std::move(u));
            }
        }
        stream = std::make_shared<HttpByteStream>(
            std::move(urls), std::move(urlRefreshCb), knownDurationUs);
    } else {
        stream = std::make_shared<LocalFileByteStream>(filePath, knownDurationUs);
    }

    return loadActiveStream(
        std::move(stream),
        /*forceOggVorbis=*/false,
        std::move(sessionToken),
        trackDurationMs,
        /*holdPlayUntilAuthorized=*/false,
        outTrackToken);
}

EngineStatus AudioEngine::loadOggPlayPlayTrack(std::string fileIdHex,
                                               std::string headPath,
                                               int64_t trackDurationMs,
                                               OggBodyResolveCallback resolveBodyCb,
                                               bool holdPlayUntilAuthorized,
                                               uint64_t* outTrackToken) {
    if (fileIdHex.empty() && headPath.empty()) {
        return EngineStatus::ErrorInvalidArg;
    }

    stopPlayback(EngineState::Loading);
    auto sessionToken = beginNewLoadSession();

    const int64_t knownDurationUs =
        (trackDurationMs > 0) ? (trackDurationMs * 1000LL) : 0LL;

    auto stream = std::make_shared<OggPlayPlayByteStream>(
        std::move(fileIdHex),
        std::move(headPath),
        knownDurationUs,
        std::move(resolveBodyCb),
        [this, sessionToken](EngineStatus st, const std::string& msg) {
            onSessionStreamFailure(sessionToken, st, msg);
        },
        [this, sessionToken](bool ok, EngineStatus /*st*/, const std::string& /*msg*/) {
            if (ok) {
                onSessionStreamAuthorized(sessionToken);
            }
        },
        /*isBackgroundPrefetch=*/false);

    return loadActiveStream(
        std::move(stream),
        /*forceOggVorbis=*/true,
        std::move(sessionToken),
        trackDurationMs,
        holdPlayUntilAuthorized,
        outTrackToken);
}

EngineStatus AudioEngine::loadActiveStream(std::shared_ptr<IAudioByteStream> byteStream,
                                           bool forceOggVorbis,
                                           std::shared_ptr<LoadSessionToken> sessionToken,
                                           int64_t fallbackDurationMs,
                                           bool holdPlayUntilAuthorized,
                                           uint64_t* outTrackToken) {
    if (!byteStream || !sessionToken) {
        return EngineStatus::ErrorInvalidArg;
    }

    mState.store(EngineState::Loading, std::memory_order_release);
    notifyStateChanged(EngineState::Loading);

    {
        std::lock_guard<std::mutex> lock(mSourceCancelMutex);
        mActiveOpeningStream = byteStream;
    }
    sessionToken->bindOpeningStream(byteStream.get());

    EngineStatus openErr = EngineStatus::Ok;
    std::string openErrMsg;
    std::shared_ptr<IAudioStreamDecoder> decoder = createAudioStreamDecoder(
        byteStream, forceOggVorbis, &openErr, &openErrMsg);
    if (!decoder) {
        sessionToken->bindOpeningStream(nullptr);
        {
            std::lock_guard<std::mutex> lock(mSourceCancelMutex);
            mActiveOpeningStream.reset();
        }
        if (sessionToken->isCancelled()) {
            byteStream->close();
            mState.store(EngineState::Idle, std::memory_order_release);
            return EngineStatus::ErrorInvalidState;
        }
        mState.store(EngineState::Faulted, std::memory_order_release);
        notifyStateChanged(EngineState::Faulted);
        return (openErr != EngineStatus::Ok) ? openErr : EngineStatus::ErrorIO;
    }

    sessionToken->bindOpeningDecoder(decoder.get());
    const EngineStatus decOpenSt = decoder->open(&openErrMsg);
    sessionToken->bindOpeningDecoder(nullptr);
    sessionToken->bindOpeningStream(nullptr);
    {
        std::lock_guard<std::mutex> lock(mSourceCancelMutex);
        mActiveOpeningStream.reset();
    }

    if (sessionToken->isCancelled()) {
        decoder->close();
        mState.store(EngineState::Idle, std::memory_order_release);
        return EngineStatus::ErrorInvalidState;
    }

    if (decOpenSt != EngineStatus::Ok) {
        LOGE("Stream decoder open failed (%d): %s",
             static_cast<int>(decOpenSt), openErrMsg.c_str());
        decoder->close();
        mState.store(EngineState::Faulted, std::memory_order_release);
        notifyStateChanged(EngineState::Faulted);
        return decOpenSt;
    }

    // Open Oboe ONCE at negotiated device mixer sample rate; never reopens between 44.1<->48kHz tracks.
    const EngineStatus oboeSt = ensureOboeStreamOpened();
    if (oboeSt != EngineStatus::Ok) {
        LOGE("Oboe stream open failed: %d", static_cast<int>(oboeSt));
        decoder->close();
        mState.store(EngineState::Faulted, std::memory_order_release);
        notifyStateChanged(EngineState::Faulted);
        return oboeSt;
    }

    const int32_t mixerRate = mMixerSampleRate.load(std::memory_order_acquire);
    const int64_t decDurMs = decoder->getDurationUs() / 1000LL;
    const int64_t durMs = (decDurMs > 0) ? decDurMs : std::max<int64_t>(0, fallbackDurationMs);
    const bool authDur = decoder->hasAuthoritativeDuration() && (decDurMs > 0);
    const uint64_t trackToken = mNextTrackToken.fetch_add(1, std::memory_order_relaxed);
    if (outTrackToken) {
        *outTrackToken = trackToken;
    }

    LOGI("Active stream opened: codec=%s srcSr=%d mixerSr=%d cc=%d dur=%lldms authDur=%d holdAuth=%d",
         decoder->getCodecName(),
         decoder->getSampleRate(),
         mixerRate,
         decoder->getChannelCount(),
         static_cast<long long>(durMs),
         authDur ? 1 : 0,
         holdPlayUntilAuthorized ? 1 : 0);

    EngineStatus runnerStartSt = EngineStatus::Ok;
    {
        std::lock_guard<std::mutex> pipeLock(mPipelineMutex);
        if (sessionToken->isCancelled()) {
            decoder->close();
            mState.store(EngineState::Idle, std::memory_order_release);
            return EngineStatus::ErrorInvalidState;
        }

        const uint64_t nextGen = unpackNextGen(mSlotControl.load(std::memory_order_acquire)) + 1;
        mSlotControl.store(packSlotControl(0, nextGen), std::memory_order_release);
        resetSlot(0);
        resetSlot(1);

        TrackSlot& slot = mSlots[0];
        slot.token.store(trackToken, std::memory_order_release);
        slot.holdUntilAuthorized.store(holdPlayUntilAuthorized, std::memory_order_release);
        slot.authorized.store(
            !holdPlayUntilAuthorized || byteStream->isAuthorized(),
            std::memory_order_release);
        slot.queuedForTransition.store(false, std::memory_order_release);
        slot.decoderEos.store(false, std::memory_order_release);
        slot.authFailed.store(false, std::memory_order_release);
        slot.authFailureNotified.store(false, std::memory_order_release);
        slot.seekPositionMs.store(0, std::memory_order_release);
        slot.seekBaseFrames.store(0, std::memory_order_release);
        slot.framesPulledByMixer.store(0, std::memory_order_release);
        slot.durationMs.store(durMs, std::memory_order_release);
        slot.authoritativeDuration.store(authDur, std::memory_order_release);
        slot.decoder = decoder;
        slot.sessionToken = sessionToken;
        slot.runner = std::make_unique<musify::audio::DecoderSlotRunner>(
            slot.ringBuffer,
            decoder,
            mixerRate,
            [this]() { wakeMonitor(); });
        slot.phase.store(SlotPhase::Prebuffering, std::memory_order_release);

        mDurationMs.store(durMs, std::memory_order_release);
        mDurationAuthority.store(
            authDur ? DurationAuthority::ContainerVerified : DurationAuthority::Estimated,
            std::memory_order_release);
        mSeekPositionMs.store(0, std::memory_order_release);
        mPausedPositionMs.store(0, std::memory_order_release);
        mPausedPositionToken.store(trackToken, std::memory_order_release);
        mResumeFloorMs.store(0, std::memory_order_release);
        mResumeFloorToken.store(trackToken, std::memory_order_release);
        mLastLatencyCompensationMs.store(0, std::memory_order_release);
        mUnderrunCount.store(0, std::memory_order_relaxed);
        mEosDispatchedToken.store(0, std::memory_order_release);
        mSonicResetGen.fetch_add(1, std::memory_order_release);
        mCrossfadeCancelGen.fetch_add(1, std::memory_order_release);
        mLowWaterWakeArmed.store(true, std::memory_order_release);

        runnerStartSt = slot.runner->start();
        if (runnerStartSt != EngineStatus::Ok) {
            resetSlot(0);
            mState.store(EngineState::Faulted, std::memory_order_release);
        } else {
            mState.store(EngineState::Prebuffering, std::memory_order_release);
        }
    }

    if (runnerStartSt != EngineStatus::Ok) {
        notifyStateChanged(EngineState::Faulted);
        return runnerStartSt;
    }

    // Never hold mPipelineMutex across StateCallback notifications or startBackgroundSetup().
    notifyStateChanged(EngineState::Prebuffering);
    if (sessionToken->isCancelled()) {
        return EngineStatus::ErrorInvalidState;
    }

    // Kick off background PlayPlay / StorageResolve immediately when auth-gating is active
    // so entitlement resolves in parallel with Chunk 0 decoding.
    if (holdPlayUntilAuthorized) {
        decoder->startBackgroundSetup();
    }

    startMonitorThread();
    return EngineStatus::Ok;
}

EngineStatus AudioEngine::prepareNextLocal(const char* filePath,
                                           std::vector<std::string> fallbackUrls,
                                           spotify::network::UrlRefreshCallback urlRefreshCb,
                                           uint64_t* outNextToken,
                                           int64_t trackDurationMs) {
    if (!filePath || filePath[0] == '\0') {
        return EngineStatus::ErrorInvalidArg;
    }

    auto sessionToken = beginNewNextLoadSession();
    const int64_t knownDurationUs = (trackDurationMs > 0) ? (trackDurationMs * 1000LL) : 0LL;

    std::shared_ptr<IAudioByteStream> stream;
    if (std::strncmp(filePath, "http://", 7) == 0 || std::strncmp(filePath, "https://", 8) == 0) {
        std::vector<std::string> urls;
        urls.reserve(1 + fallbackUrls.size());
        urls.emplace_back(filePath);
        for (auto& u : fallbackUrls) {
            if (!u.empty() && u != urls.front()) {
                urls.push_back(std::move(u));
            }
        }
        stream = std::make_shared<HttpByteStream>(
            std::move(urls), std::move(urlRefreshCb), knownDurationUs);
    } else {
        stream = std::make_shared<LocalFileByteStream>(filePath, knownDurationUs);
    }

    return prepareNextStream(
        std::move(stream),
        /*forceOggVorbis=*/false,
        std::move(sessionToken),
        trackDurationMs,
        /*holdPlayUntilAuthorized=*/false,
        outNextToken);
}

EngineStatus AudioEngine::prepareNextOggPlayPlayTrack(std::string fileIdHex,
                                                      std::string headPath,
                                                      int64_t trackDurationMs,
                                                      OggBodyResolveCallback resolveBodyCb,
                                                      uint64_t* outNextToken,
                                                      bool holdPlayUntilAuthorized) {
    if (fileIdHex.empty() && headPath.empty()) {
        return EngineStatus::ErrorInvalidArg;
    }

    auto sessionToken = beginNewNextLoadSession();
    const int64_t knownDurationUs =
        (trackDurationMs > 0) ? (trackDurationMs * 1000LL) : 0LL;

    auto stream = std::make_shared<OggPlayPlayByteStream>(
        std::move(fileIdHex),
        std::move(headPath),
        knownDurationUs,
        std::move(resolveBodyCb),
        [this, sessionToken](EngineStatus st, const std::string& msg) {
            onSessionStreamFailure(sessionToken, st, msg);
        },
        [this, sessionToken](bool ok, EngineStatus /*st*/, const std::string& /*msg*/) {
            if (ok) {
                onSessionStreamAuthorized(sessionToken);
            }
        },
        /*isBackgroundPrefetch=*/true);

    return prepareNextStream(
        std::move(stream),
        /*forceOggVorbis=*/true,
        std::move(sessionToken),
        trackDurationMs,
        holdPlayUntilAuthorized,
        outNextToken);
}

EngineStatus AudioEngine::prepareNextStream(std::shared_ptr<IAudioByteStream> byteStream,
                                            bool forceOggVorbis,
                                            std::shared_ptr<LoadSessionToken> sessionToken,
                                            int64_t fallbackDurationMs,
                                            bool holdPlayUntilAuthorized,
                                            uint64_t* outNextToken) {
    if (!byteStream || !sessionToken) {
        return EngineStatus::ErrorInvalidArg;
    }

    const EngineState engState = mState.load(std::memory_order_acquire);
    if (engState == EngineState::Uninitialized || engState == EngineState::Idle) {
        return EngineStatus::ErrorInvalidState;
    }

    {
        std::lock_guard<std::mutex> lock(mSourceCancelMutex);
        mNextOpeningStream = byteStream;
    }
    sessionToken->bindOpeningStream(byteStream.get());

    EngineStatus openErr = EngineStatus::Ok;
    std::string openErrMsg;
    std::shared_ptr<IAudioStreamDecoder> decoder = createAudioStreamDecoder(
        byteStream, forceOggVorbis, &openErr, &openErrMsg);
    if (!decoder) {
        sessionToken->bindOpeningStream(nullptr);
        {
            std::lock_guard<std::mutex> lock(mSourceCancelMutex);
            mNextOpeningStream.reset();
        }
        return (openErr != EngineStatus::Ok) ? openErr : EngineStatus::ErrorIO;
    }

    sessionToken->bindOpeningDecoder(decoder.get());
    const EngineStatus decOpenSt = decoder->open(&openErrMsg);
    sessionToken->bindOpeningDecoder(nullptr);
    sessionToken->bindOpeningStream(nullptr);
    {
        std::lock_guard<std::mutex> lock(mSourceCancelMutex);
        mNextOpeningStream.reset();
    }

    if (sessionToken->isCancelled()) {
        decoder->close();
        return EngineStatus::ErrorInvalidState;
    }
    if (decOpenSt != EngineStatus::Ok) {
        decoder->close();
        return decOpenSt;
    }

    const int32_t mixerRate = mMixerSampleRate.load(std::memory_order_acquire);
    const int64_t decDurMs = decoder->getDurationUs() / 1000LL;
    const int64_t durMs = (decDurMs > 0) ? decDurMs : std::max<int64_t>(0, fallbackDurationMs);
    const bool authDur = decoder->hasAuthoritativeDuration() && (decDurMs > 0);
    const uint64_t nextToken = mNextTrackToken.fetch_add(1, std::memory_order_relaxed);
    if (outNextToken) {
        *outNextToken = nextToken;
    }

    {
        std::lock_guard<std::mutex> pipeLock(mPipelineMutex);
        if (sessionToken->isCancelled()) {
            decoder->close();
            return EngineStatus::ErrorInvalidState;
        }
        uint64_t ctrl = mSlotControl.load(std::memory_order_acquire);
        size_t nextIdx = 0;
        while (true) {
            const size_t curActive = unpackActiveIdx(ctrl);
            nextIdx = 1 - curActive;
            const uint64_t nextCtrl = packSlotControl(curActive, unpackNextGen(ctrl) + 1);
            if (mSlotControl.compare_exchange_weak(ctrl, nextCtrl, std::memory_order_acq_rel)) {
                break;
            }
        }
        mCrossfadeCancelGen.fetch_add(1, std::memory_order_release);
        resetSlot(nextIdx);

        TrackSlot& nextSlot = mSlots[nextIdx];
        nextSlot.token.store(nextToken, std::memory_order_release);
        nextSlot.holdUntilAuthorized.store(holdPlayUntilAuthorized, std::memory_order_release);
        nextSlot.authorized.store(
            !holdPlayUntilAuthorized || byteStream->isAuthorized(),
            std::memory_order_release);
        nextSlot.queuedForTransition.store(false, std::memory_order_release);
        nextSlot.decoderEos.store(false, std::memory_order_release);
        nextSlot.authFailed.store(false, std::memory_order_release);
        nextSlot.authFailureNotified.store(false, std::memory_order_release);
        nextSlot.seekPositionMs.store(0, std::memory_order_release);
        nextSlot.seekBaseFrames.store(0, std::memory_order_release);
        nextSlot.framesPulledByMixer.store(0, std::memory_order_release);
        nextSlot.durationMs.store(durMs, std::memory_order_release);
        nextSlot.authoritativeDuration.store(authDur, std::memory_order_release);
        nextSlot.decoder = decoder;
        nextSlot.sessionToken = sessionToken;
        nextSlot.runner = std::make_unique<musify::audio::DecoderSlotRunner>(
            nextSlot.ringBuffer,
            decoder,
            mixerRate,
            [this]() { wakeMonitor(); });
        nextSlot.phase.store(SlotPhase::Prebuffering, std::memory_order_release);

        const EngineStatus startSt = nextSlot.runner->start();
        if (startSt != EngineStatus::Ok) {
            resetSlot(nextIdx);
            return startSt;
        }
    }

    if (!sessionToken->isCancelled()) {
        decoder->startBackgroundSetup();
    }
    wakeMonitor();
    LOGI("Prepared Next slot token=%llu codec=%s srcSr=%d dur=%lldms",
         static_cast<unsigned long long>(nextToken),
         decoder->getCodecName(),
         decoder->getSampleRate(),
         static_cast<long long>(durMs));
    return EngineStatus::Ok;
}

EngineStatus AudioEngine::queueNext(uint64_t expectedNextToken) {
    std::lock_guard<std::mutex> pipeLock(mPipelineMutex);
    const size_t nextIdx = 1 - activeSlotIdx();
    TrackSlot& nextSlot = mSlots[nextIdx];
    const SlotPhase ph = nextSlot.phase.load(std::memory_order_acquire);
    const uint64_t tok = nextSlot.token.load(std::memory_order_acquire);
    if (tok == 0 || ph == SlotPhase::Empty || ph == SlotPhase::Faulted || ph == SlotPhase::Ended) {
        return EngineStatus::ErrorInvalidState;
    }
    if (expectedNextToken != 0 && tok != expectedNextToken) {
        return EngineStatus::ErrorInvalidArg;
    }
    nextSlot.queuedForTransition.store(true, std::memory_order_release);
    wakeMonitor();
    return EngineStatus::Ok;
}

EngineStatus AudioEngine::switchToPreparedNext(uint64_t expectedNextToken) {
    // Validate candidate outside mStreamLifecycleMutex first so we do not flush Oboe
    // on an invalid call or an already-promoted gapless slot.
    {
        std::lock_guard<std::mutex> pipeLock(mPipelineMutex);
        const size_t curIdx = activeSlotIdx();
        const TrackSlot& curSlot = mSlots[curIdx];
        if (expectedNextToken != 0 &&
            curSlot.token.load(std::memory_order_acquire) == expectedNextToken) {
            return EngineStatus::Ok;
        }

        const size_t nextIdx = 1 - curIdx;
        const TrackSlot& nextSlot = mSlots[nextIdx];
        const uint64_t tok = nextSlot.token.load(std::memory_order_acquire);
        const SlotPhase nextPh = nextSlot.phase.load(std::memory_order_acquire);
        if (tok == 0 || nextPh == SlotPhase::Empty || nextPh == SlotPhase::Faulted ||
            nextPh == SlotPhase::Ended) {
            return EngineStatus::ErrorInvalidState;
        }
        if (expectedNextToken != 0 && tok != expectedNextToken) {
            return EngineStatus::ErrorInvalidArg;
        }
        if (nextSlot.authFailed.load(std::memory_order_acquire)) {
            return nextSlot.authFailureStatus.load(std::memory_order_acquire);
        }
    }

    // Flush/quiesce Oboe hardware buffer strictly before mPipelineMutex (no lock-order inversion).
    std::shared_ptr<oboe::AudioStream> dirtyStreamToClose;
    {
        std::lock_guard<std::mutex> lifecycleLock(mStreamLifecycleMutex);
        std::shared_ptr<oboe::AudioStream> streamSnapshot;
        {
            std::lock_guard<std::mutex> slk(mStreamMutex);
            streamSnapshot = mStream;
        }
        if (streamSnapshot && !quiesceAndFlushOboeStream(streamSnapshot)) {
            std::lock_guard<std::mutex> slk(mStreamMutex);
            if (mStream == streamSnapshot) {
                dirtyStreamToClose = std::move(mStream);
            }
        }
    }
    if (dirtyStreamToClose) {
        dirtyStreamToClose->requestStop();
        dirtyStreamToClose->close();
    }

    uint64_t promotedToken = 0;
    int64_t promotedDurMs = 0;
    EngineState targetState = EngineState::Prebuffering;
    bool needStartOboe = false;
    {
        std::lock_guard<std::mutex> pipeLock(mPipelineMutex);
        const size_t curIdx = activeSlotIdx();
        const TrackSlot& curSlot = mSlots[curIdx];
        if (expectedNextToken != 0 &&
            curSlot.token.load(std::memory_order_acquire) == expectedNextToken) {
            // Promoted gaplessly by onAudioReady right before Oboe quiesced.
            return EngineStatus::Ok;
        }

        const size_t nextIdx = 1 - curIdx;
        TrackSlot& nextSlot = mSlots[nextIdx];
        const uint64_t tok = nextSlot.token.load(std::memory_order_acquire);
        const SlotPhase nextPh = nextSlot.phase.load(std::memory_order_acquire);
        if (tok == 0 || nextPh == SlotPhase::Empty || nextPh == SlotPhase::Faulted ||
            nextPh == SlotPhase::Ended) {
            return EngineStatus::ErrorInvalidState;
        }
        if (expectedNextToken != 0 && tok != expectedNextToken) {
            return EngineStatus::ErrorInvalidArg;
        }
        if (nextSlot.authFailed.load(std::memory_order_acquire)) {
            return nextSlot.authFailureStatus.load(std::memory_order_acquire);
        }

        mSonicResetGen.fetch_add(1, std::memory_order_release);
        mCrossfadeCancelGen.fetch_add(1, std::memory_order_release);
        mRtSonicBufferedMediaFrames.store(0, std::memory_order_release);

        uint64_t ctrl = mSlotControl.load(std::memory_order_acquire);
        while (true) {
            const uint64_t nextCtrl = packSlotControl(nextIdx, unpackNextGen(ctrl) + 1);
            if (mSlotControl.compare_exchange_weak(ctrl, nextCtrl, std::memory_order_acq_rel)) {
                break;
            }
        }
        resetSlot(curIdx);

        promotedToken = tok;
        promotedDurMs = nextSlot.durationMs.load(std::memory_order_acquire);
        mDurationMs.store(promotedDurMs, std::memory_order_release);
        mDurationAuthority.store(
            nextSlot.authoritativeDuration.load(std::memory_order_acquire)
                ? DurationAuthority::ContainerVerified
                : DurationAuthority::Estimated,
            std::memory_order_release);
        mSeekPositionMs.store(0, std::memory_order_release);
        mPausedPositionMs.store(0, std::memory_order_release);
        mPausedPositionToken.store(promotedToken, std::memory_order_release);
        mResumeFloorMs.store(0, std::memory_order_release);
        mResumeFloorToken.store(promotedToken, std::memory_order_release);
        mLastLatencyCompensationMs.store(0, std::memory_order_release);
        mEosDispatchedToken.store(0, std::memory_order_release);

        const bool authReady =
            !nextSlot.holdUntilAuthorized.load(std::memory_order_acquire) ||
            nextSlot.authorized.load(std::memory_order_acquire);
        const bool isReady = (nextPh == SlotPhase::Ready) && authReady;
        if (isReady && mStartPolicy.load(std::memory_order_acquire) == StartPolicy::AutoPlayOnWatermark) {
            targetState = EngineState::Playing;
            needStartOboe = true;
        } else if (isReady) {
            targetState = EngineState::Paused;
        } else {
            targetState = EngineState::Prebuffering;
        }
        mState.store(targetState, std::memory_order_release);
    }

    if (needStartOboe) {
        const oboe::Result res = startOrReopenOboeStream();
        if (res != oboe::Result::OK) {
            mState.store(EngineState::Faulted, std::memory_order_release);
            notifyStateChanged(EngineState::Faulted);
            return EngineStatus::ErrorStream;
        }
    }

    wakeMonitor();
    notifyStateChanged(targetState);
    notifyTrackTransition(promotedToken, promotedDurMs);
    return EngineStatus::Ok;
}

void AudioEngine::clearNext() {
    cancelNextLoadSession();
    {
        std::lock_guard<std::mutex> lock(mSourceCancelMutex);
        if (mNextOpeningStream) {
            mNextOpeningStream->cancel();
        }
    }
    std::lock_guard<std::mutex> pipeLock(mPipelineMutex);
    uint64_t ctrl = mSlotControl.load(std::memory_order_acquire);
    size_t nextIdx = 0;
    while (true) {
        const size_t curActive = unpackActiveIdx(ctrl);
        nextIdx = 1 - curActive;
        const uint64_t nextCtrl = packSlotControl(curActive, unpackNextGen(ctrl) + 1);
        if (mSlotControl.compare_exchange_weak(ctrl, nextCtrl, std::memory_order_acq_rel)) {
            break;
        }
    }
    mCrossfadeCancelGen.fetch_add(1, std::memory_order_release);
    resetSlot(nextIdx);
}

void AudioEngine::setCrossfadeDurationMs(int32_t durationMs) {
    const int32_t clamped = std::clamp(durationMs, 0, 12000);
    mCrossfadeDurationMs.store(clamped, std::memory_order_release);
}

int32_t AudioEngine::getCrossfadeDurationMs() const noexcept {
    return mCrossfadeDurationMs.load(std::memory_order_acquire);
}

EngineStatus AudioEngine::setPlaybackSpeed(double speed) {
    if (!std::isfinite(speed) ||
        speed < musify::audio::SonicTimeStretcher::kMinSpeed ||
        speed > musify::audio::SonicTimeStretcher::kMaxSpeed) {
        return EngineStatus::ErrorInvalidArg;
    }
    mPlaybackSpeed.store(speed, std::memory_order_release);
    return EngineStatus::Ok;
}

double AudioEngine::getPlaybackSpeed() const noexcept {
    return mPlaybackSpeed.load(std::memory_order_acquire);
}

void AudioEngine::setDuckGain(float gain) noexcept {
    if (!std::isfinite(gain)) {
        return;
    }
    mTargetDuckGain.store(std::clamp(gain, 0.0f, 1.0f), std::memory_order_release);
}

float AudioEngine::getDuckGain() const noexcept {
    return mTargetDuckGain.load(std::memory_order_acquire);
}

void AudioEngine::notifyAudioBecomingNoisy() {
    (void)pause();
}

uint64_t AudioEngine::getActiveTrackToken() const noexcept {
    const size_t idx = activeSlotIdx();
    return mSlots[idx].token.load(std::memory_order_acquire);
}

// ===========================================================================
// Monitor thread: eventfd-driven (zero polling sleeps!)
// ===========================================================================

void AudioEngine::handleMonitorTrackTransition() {
    uint64_t newToken = 0;
    int64_t newDurMs = 0;
    {
        std::lock_guard<std::mutex> pipeLock(mPipelineMutex);
        const size_t activeIdx = activeSlotIdx();
        const size_t oldIdx = 1 - activeIdx;
        if (mSlots[oldIdx].phase.load(std::memory_order_acquire) == SlotPhase::Ended) {
            resetSlot(oldIdx);
        }

        TrackSlot& active = mSlots[activeIdx];
        newToken = active.token.load(std::memory_order_acquire);
        newDurMs = active.durationMs.load(std::memory_order_acquire);
        const bool authDur = active.authoritativeDuration.load(std::memory_order_acquire);

        mDurationMs.store(newDurMs, std::memory_order_release);
        mDurationAuthority.store(
            authDur ? DurationAuthority::ContainerVerified : DurationAuthority::Estimated,
            std::memory_order_release);

        // Preserve post-promotion seek/pause telemetry if the control thread already acted
        // on the promoted track before the monitor processed this transition.
        const bool hasPostPromotionUpdate =
            (active.seekPositionMs.load(std::memory_order_acquire) != 0) ||
            (newToken != 0 &&
             (mPausedPositionToken.load(std::memory_order_acquire) == newToken ||
              mResumeFloorToken.load(std::memory_order_acquire) == newToken));
        if (!hasPostPromotionUpdate && newToken != 0) {
            mSeekPositionMs.store(0, std::memory_order_release);
            mPausedPositionMs.store(0, std::memory_order_release);
            mPausedPositionToken.store(newToken, std::memory_order_release);
            mResumeFloorMs.store(0, std::memory_order_release);
            mResumeFloorToken.store(newToken, std::memory_order_release);
            mLastLatencyCompensationMs.store(0, std::memory_order_release);
        }
    }

    if (newToken != 0) {
        LOGI("Gapless/crossfade track transition completed -> token=%llu dur=%lldms",
             static_cast<unsigned long long>(newToken),
             static_cast<long long>(newDurMs));
        notifyTrackTransition(newToken, newDurMs);
    }
}

void AudioEngine::handleMonitorRouteDisconnect() {
    const EngineState current = mState.load(std::memory_order_acquire);
    if (current == EngineState::Playing) {
        // Safely pause on route disconnect rather than blindly restarting onto speaker before
        // ACTION_AUDIO_BECOMING_NOISY arrives.
        const size_t activeIdx = activeSlotIdx();
        const uint64_t tok = mSlots[activeIdx].token.load(std::memory_order_acquire);
        const int64_t latchedPos = computeRawLatencyCompensatedPosMs(mSlots[activeIdx], false);
        mPausedPositionMs.store(latchedPos, std::memory_order_release);
        mPausedPositionToken.store(tok, std::memory_order_release);
        mResumeFloorMs.store(latchedPos, std::memory_order_release);
        mResumeFloorToken.store(tok, std::memory_order_release);
        mStartPolicy.store(StartPolicy::HoldPausedOnWatermark, std::memory_order_release);
        mState.store(EngineState::Paused, std::memory_order_release);
        LOGI("Audio route disconnected while Playing -> Paused cleanly at %lldms",
             static_cast<long long>(latchedPos));
        notifyStateChanged(EngineState::Paused);
    }
}

void AudioEngine::decoderMonitorFunc() {
    while (mMonitorLifecycle.load(std::memory_order_acquire) == MonitorLifecycle::Running) {
        // 1. Drain eventfd before checking state so events arriving during processing aren't lost
        if (mWakeEventFd >= 0) {
            uint64_t drained = 0;
            while (::read(mWakeEventFd, &drained, sizeof(drained)) > 0) {
            }
        }

        // 2. Check RT route-disconnect / stream error events
        if (mRouteDisconnectedPending.exchange(false, std::memory_order_acq_rel)) {
            handleMonitorRouteDisconnect();
        }
        if (mStreamErrorPending.exchange(false, std::memory_order_acq_rel)) {
            mState.store(EngineState::Faulted, std::memory_order_release);
            notifyStateChanged(EngineState::Faulted);
            StreamFailureCallback legacyCb;
            DetailedStreamFailureCallback detailedCb;
            {
                std::lock_guard<std::mutex> lock(mCallbackMutex);
                legacyCb = mStreamFailureCallback;
                detailedCb = mDetailedStreamFailureCallback;
            }
            if (detailedCb) detailedCb(EngineStatus::ErrorStream, "Oboe audio stream faulted");
            if (legacyCb) legacyCb("Oboe audio stream faulted");
        }

        // 3. Handle RT gapless/crossfade slot promotion
        const uint64_t rtTrans = mRtTransitionCount.load(std::memory_order_acquire);
        while (mMonitorHandledTransitions < rtTrans) {
            ++mMonitorHandledTransitions;
            handleMonitorTrackTransition();
        }

        // 4. Inspect active & next decoder runners: wake space, propagate EOS/errors/seek landings
        EngineStatus activeFatalSt = EngineStatus::Ok;
        std::string activeFatalMsg;
        bool activeFatalAlreadyNotified = false;
        std::shared_ptr<IAudioStreamDecoder> activeFatalDecToCancel;
        std::unique_ptr<musify::audio::DecoderSlotRunner> activeFatalRunnerToStop;
        std::unique_ptr<musify::audio::DecoderSlotRunner> nextFatalRunnerToStop;
        int64_t landedSeekMs = -1;
        bool activeSlotEndedEos = false;
        size_t activeRingAvail = 0;
        bool activeAuthorized = true;
        bool activeSeekPending = false;

        {
            std::lock_guard<std::mutex> pipeLock(mPipelineMutex);
            const size_t activeIdx = activeSlotIdx();
            const size_t nextIdx = 1 - activeIdx;

            for (size_t i = 0; i < 2; ++i) {
                TrackSlot& slot = mSlots[i];
                const bool authFailed = slot.authFailed.load(std::memory_order_acquire);
                if (!slot.runner && !(i == activeIdx && authFailed &&
                                     slot.phase.load(std::memory_order_acquire) != SlotPhase::Faulted &&
                                     slot.token.load(std::memory_order_acquire) != 0)) {
                    continue;
                }

                if (slot.runner) {
                    // Re-arm low-water wake BEFORE waking producer so no edge wakeup is missed
                    if (i == activeIdx) {
                        mLowWaterWakeArmed.store(true, std::memory_order_release);
                    }
                    if (slot.ringBuffer.availableToWrite() >= 512) {
                        slot.runner->notifyRingSpaceAvailable();
                    }
                }

                // Sync authorization state
                if (!slot.authorized.load(std::memory_order_acquire) &&
                    slot.decoder && slot.decoder->byteStream() &&
                    slot.decoder->byteStream()->isAuthorized()) {
                    slot.authorized.store(true, std::memory_order_release);
                }

                // Check fatal decoder or async PlayPlay/StorageResolve auth error
                EngineStatus errSt = EngineStatus::Ok;
                std::string errMsg;
                const bool runnerFatal = slot.runner && slot.runner->hasFatalError(&errSt, &errMsg);
                if (runnerFatal || authFailed) {
                    if (!runnerFatal || errSt == EngineStatus::Ok) {
                        errSt = slot.authFailureStatus.load(std::memory_order_acquire);
                        if (errSt == EngineStatus::Ok) {
                            errSt = EngineStatus::ErrorAuth;
                        }
                        errMsg = slot.authFailureMessage;
                    }
                    slot.phase.store(SlotPhase::Faulted, std::memory_order_release);
                    if (i == activeIdx) {
                        activeFatalSt = errSt;
                        activeFatalMsg = errMsg;
                        activeFatalAlreadyNotified =
                            authFailed && slot.authFailureNotified.exchange(true, std::memory_order_acq_rel);
                        activeFatalDecToCancel = slot.decoder;
                        activeFatalRunnerToStop = std::move(slot.runner);
                    } else {
                        LOGW("Next slot decoder/auth error (%d): %s",
                             static_cast<int>(errSt), errMsg.c_str());
                        slot.queuedForTransition.store(false, std::memory_order_release);
                        nextFatalRunnerToStop = std::move(slot.runner);
                    }
                    continue;
                }

                if (!slot.runner) {
                    continue;
                }

                // Sync container duration if discovered lazily (e.g. on first Ogg seek)
                if (slot.decoder && slot.decoder->hasAuthoritativeDuration()) {
                    const int64_t decDurMs = slot.decoder->getDurationUs() / 1000LL;
                    if (decDurMs > 0) {
                        slot.durationMs.store(decDurMs, std::memory_order_release);
                        slot.authoritativeDuration.store(true, std::memory_order_release);
                        if (i == activeIdx) {
                            mDurationMs.store(decDurMs, std::memory_order_release);
                            mDurationAuthority.store(
                                DurationAuthority::ContainerVerified, std::memory_order_release);
                        }
                    }
                }

                // Check seek landing on active slot, discarding superseded seek generations
                if (i == activeIdx) {
                    int64_t seekLand = -1;
                    uint64_t seekGen = 0;
                    if (slot.runner->consumeActualSeekResult(&seekLand, &seekGen) &&
                        seekGen == mSeekGeneration.load(std::memory_order_acquire)) {
                        landedSeekMs = seekLand;
                        const int32_t mixerRate = mMixerSampleRate.load(std::memory_order_acquire);
                        mSeekPositionMs.store(seekLand, std::memory_order_release);
                        mPausedPositionMs.store(seekLand, std::memory_order_release);
                        mPausedPositionToken.store(
                            slot.token.load(std::memory_order_acquire), std::memory_order_release);
                        mResumeFloorMs.store(seekLand, std::memory_order_release);
                        mResumeFloorToken.store(
                            slot.token.load(std::memory_order_acquire), std::memory_order_release);
                        slot.seekPositionMs.store(seekLand, std::memory_order_release);
                        slot.seekBaseFrames.store(
                            (seekLand * static_cast<int64_t>(mixerRate)) / 1000LL,
                            std::memory_order_release);
                        slot.framesPulledByMixer.store(0, std::memory_order_release);
                    }
                }

                const bool eos = slot.runner->isEndOfStream();
                slot.decoderEos.store(eos, std::memory_order_release);

                // Update Next slot Ready watermark
                if (i == nextIdx &&
                    slot.phase.load(std::memory_order_acquire) == SlotPhase::Prebuffering) {
                    const int32_t mixerRate = mMixerSampleRate.load(std::memory_order_acquire);
                    const size_t watermark = static_cast<size_t>(mixerRate) * 25 / 1000;
                    const size_t avail = slot.ringBuffer.availableToRead();
                    const bool authReady =
                        !slot.holdUntilAuthorized.load(std::memory_order_acquire) ||
                        slot.authorized.load(std::memory_order_acquire);
                    if (authReady && !slot.runner->hasPendingSeek() &&
                        (avail >= watermark || (eos && avail > 0))) {
                        slot.phase.store(SlotPhase::Ready, std::memory_order_release);
                    }
                }
            }

            TrackSlot& active = mSlots[activeIdx];
            activeSlotEndedEos = active.decoderEos.load(std::memory_order_acquire);
            activeRingAvail = active.ringBuffer.availableToRead();
            activeAuthorized =
                !active.holdUntilAuthorized.load(std::memory_order_acquire) ||
                active.authorized.load(std::memory_order_acquire);
            activeSeekPending = active.runner ? active.runner->hasPendingSeek() : false;
        }

        if (nextFatalRunnerToStop) {
            nextFatalRunnerToStop->stop();
            nextFatalRunnerToStop.reset();
        }

        if (landedSeekMs >= 0) {
            notifySeekLanded(landedSeekMs);
        }

        if (activeFatalSt != EngineStatus::Ok) {
            LOGE("Active slot fatal decoder/auth error (%d): %s",
                 static_cast<int>(activeFatalSt), activeFatalMsg.c_str());
            if (activeFatalDecToCancel) {
                activeFatalDecToCancel->cancel();
            }
            if (activeFatalRunnerToStop) {
                activeFatalRunnerToStop->stop();
                activeFatalRunnerToStop.reset();
            }
            {
                std::lock_guard<std::mutex> lifecycleLock(mStreamLifecycleMutex);
                std::shared_ptr<oboe::AudioStream> streamSnapshot;
                {
                    std::lock_guard<std::mutex> lock(mStreamMutex);
                    streamSnapshot = mStream;
                }
                if (streamSnapshot) {
                    (void)quiesceAndFlushOboeStream(streamSnapshot);
                }
            }
            mState.store(EngineState::Faulted, std::memory_order_release);
            notifyStateChanged(EngineState::Faulted);

            if (!activeFatalAlreadyNotified) {
                StreamFailureCallback legacyCb;
                DetailedStreamFailureCallback detailedCb;
                {
                    std::lock_guard<std::mutex> lock(mCallbackMutex);
                    legacyCb = mStreamFailureCallback;
                    detailedCb = mDetailedStreamFailureCallback;
                }
                if (detailedCb) detailedCb(activeFatalSt, activeFatalMsg);
                if (legacyCb) legacyCb(activeFatalMsg);
            }
        }

        // 5. Log underruns from monitor thread (never from RT onAudioReady!)
        const int32_t totalUnderruns = mUnderrunCount.load(std::memory_order_relaxed);
        if (totalUnderruns > mMonitorLoggedUnderruns) {
            mMonitorLoggedUnderruns = totalUnderruns;
            LOGW("AudioEngine underrun #%d (avail=%zu, eos=%d)",
                 totalUnderruns, activeRingAvail, activeSlotEndedEos ? 1 : 0);
        }

        // 6. Prebuffering -> Playing / Paused watermark & authorization handoff
        const EngineState curState = mState.load(std::memory_order_acquire);
        if (curState == EngineState::Prebuffering) {
            const int32_t mixerRate = mMixerSampleRate.load(std::memory_order_acquire);
            const size_t watermark = static_cast<size_t>(mixerRate) * 25 / 1000;
            if (!activeSeekPending && activeAuthorized &&
                (activeRingAvail >= watermark || (activeSlotEndedEos && activeRingAvail > 0))) {
                const StartPolicy policy = mStartPolicy.load(std::memory_order_acquire);
                const EngineState target =
                    (policy == StartPolicy::AutoPlayOnWatermark)
                        ? EngineState::Playing
                        : EngineState::Paused;
                EngineState expected = EngineState::Prebuffering;
                if (mState.compare_exchange_strong(expected, target, std::memory_order_acq_rel)) {
                    const size_t activeIdx = activeSlotIdx();
                    mSlots[activeIdx].phase.store(SlotPhase::Ready, std::memory_order_release);

                    if (target == EngineState::Playing) {
                        const oboe::Result res = startOrReopenOboeStream();
                        if (res != oboe::Result::OK) {
                            LOGE("Oboe startOrReopenOboeStream failed: %d", static_cast<int>(res));
                            mState.store(EngineState::Faulted, std::memory_order_release);
                            notifyStateChanged(EngineState::Faulted);
                        } else {
                            std::shared_ptr<IAudioStreamDecoder> dec;
                            {
                                std::lock_guard<std::mutex> pipeLock(mPipelineMutex);
                                dec = mSlots[activeIdx].decoder;
                            }
                            if (dec) {
                                dec->startBackgroundSetup();
                            }
                            LOGI("Playback started/resumed (buffered=%zu frames)", activeRingAvail);
                            notifyStateChanged(EngineState::Playing);
                        }
                    } else {
                        std::shared_ptr<IAudioStreamDecoder> dec;
                        {
                            std::lock_guard<std::mutex> pipeLock(mPipelineMutex);
                            dec = mSlots[activeIdx].decoder;
                        }
                        if (dec) {
                            dec->startBackgroundSetup();
                        }
                        LOGI("Prebuffer watermark reached in paused state (%zu frames)", activeRingAvail);
                        notifyStateChanged(EngineState::Paused);
                    }
                }
            }
        }

        // 7. Stall recovery (Playing -> Prebuffering when consecutive underruns exhausted ring)
        if (mState.load(std::memory_order_acquire) == EngineState::Playing &&
            activeRingAvail == 0 && !activeSlotEndedEos &&
            mConsecutiveUnderruns >= kMinUnderrunsForStall) {
            const size_t curActive = activeSlotIdx();
            const uint64_t curTok = mSlots[curActive].token.load(std::memory_order_acquire);
            const int64_t latchedPos = computeRawLatencyCompensatedPosMs(mSlots[curActive], true);
            EngineState expected = EngineState::Playing;
            if (mState.compare_exchange_strong(
                    expected, EngineState::Prebuffering, std::memory_order_acq_rel)) {
                mPausedPositionMs.store(latchedPos, std::memory_order_release);
                mPausedPositionToken.store(curTok, std::memory_order_release);
                mResumeFloorMs.store(latchedPos, std::memory_order_release);
                mResumeFloorToken.store(curTok, std::memory_order_release);
                mConsecutiveUnderruns = 0;
                std::shared_ptr<oboe::AudioStream> streamSnapshot;
                {
                    std::lock_guard<std::mutex> lock(mStreamMutex);
                    streamSnapshot = mStream;
                }
                if (streamSnapshot) {
                    streamSnapshot->requestPause();
                }
                LOGW("Playback stalled waiting on buffered frames -> Prebuffering (%lldms)",
                     static_cast<long long>(latchedPos));
                notifyStateChanged(EngineState::Prebuffering);
            }
        }

        // 8. EOS hardware drain completion
        const EngineState afterState = mState.load(std::memory_order_acquire);
        if (afterState == EngineState::Stopped) {
            const uint64_t eosTok =
                mSlots[activeSlotIdx()].token.load(std::memory_order_acquire);
            if (eosTok != 0) {
                uint64_t prevDispatched = mEosDispatchedToken.load(std::memory_order_acquire);
                if (prevDispatched != eosTok &&
                    mEosDispatchedToken.compare_exchange_strong(
                        prevDispatched, eosTok, std::memory_order_acq_rel)) {
                    std::shared_ptr<oboe::AudioStream> streamSnapshot;
                    {
                        std::lock_guard<std::mutex> lock(mStreamMutex);
                        streamSnapshot = mStream;
                    }
                    if (streamSnapshot) {
                        streamSnapshot->requestPause();
                    }

                    LOGI("AudioEngine: EOS reached for token=%llu, scheduling EOS dispatcher",
                         static_cast<unsigned long long>(eosTok));
                    bool hasEosCallback = false;
                    {
                        std::lock_guard<std::mutex> lock(mCallbackMutex);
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
            }
        }

        if (afterState == EngineState::Faulted || afterState == EngineState::Idle) {
            break;
        }
        if (mMonitorLifecycle.load(std::memory_order_acquire) != MonitorLifecycle::Running) {
            break;
        }

        // Pure event-driven sleep on kernel eventfd (0% CPU, zero 2/4ms polling loops!)
        if (mWakeEventFd >= 0) {
            struct pollfd pfd{};
            pfd.fd = mWakeEventFd;
            pfd.events = POLLIN;
            (void)::poll(&pfd, 1, -1);
        }
    }
}

// ===========================================================================
// Oboe stream setup & warm reuse (PowerSaving + Shared, fixed mixer rate)
// ===========================================================================

EngineStatus AudioEngine::ensureOboeStreamOpened() {
    std::lock_guard<std::mutex> lifecycleLock(mStreamLifecycleMutex);
    return openOboeStreamLocked();
}

EngineStatus AudioEngine::openOboeStreamLocked() {
    std::shared_ptr<oboe::AudioStream> candidateStream;
    {
        std::lock_guard<std::mutex> lock(mStreamMutex);
        candidateStream = mStream;
    }

    if (candidateStream && quiesceAndFlushOboeStream(candidateStream)) {
        std::lock_guard<std::mutex> lock(mStreamMutex);
        if (mStream == candidateStream) {
            return EngineStatus::Ok;
        }
    }

    std::shared_ptr<oboe::AudioStream> staleStream;
    {
        std::lock_guard<std::mutex> lock(mStreamMutex);
        if (mStream == candidateStream) {
            staleStream = std::move(mStream);
        }
    }
    if (staleStream) {
        staleStream->requestStop();
        staleStream->close();
    }

    oboe::AudioStreamBuilder builder;
    builder.setDirection(oboe::Direction::Output)
           ->setPerformanceMode(oboe::PerformanceMode::LowLatency)
           ->setSharingMode(oboe::SharingMode::Shared)
           ->setFormat(oboe::AudioFormat::Float)
           ->setChannelCount(oboe::ChannelCount::Stereo)
           ->setSampleRate(oboe::Unspecified)
           ->setUsage(oboe::Usage::Media)
           ->setContentType(oboe::ContentType::Music)
           ->setSampleRateConversionQuality(oboe::SampleRateConversionQuality::Medium)
           ->setFormatConversionAllowed(true)
           ->setDataCallback(this)
           ->setErrorCallback(this);

    std::shared_ptr<oboe::AudioStream> newStream;
    const oboe::Result result = builder.openStream(newStream);
    if (result != oboe::Result::OK || !newStream) {
        LOGE("Oboe openStream failed: %d", static_cast<int>(result));
        return EngineStatus::ErrorStream;
    }

    const int32_t negotiatedRate = (newStream->getSampleRate() > 0)
                                       ? newStream->getSampleRate()
                                       : 48000;
    const int32_t burst = newStream->getFramesPerBurst();
    const int32_t cap = newStream->getBufferCapacityInFrames();
    if (cap > 0 && burst > 0) {
        const int32_t targetBuf = std::min(cap, std::max(burst * 2, negotiatedRate / 100));
        (void)newStream->setBufferSizeInFrames(targetBuf);
    }

    mMixerSampleRate.store(negotiatedRate, std::memory_order_release);
    mSonic.configure(negotiatedRate);
    mSonic.setSpeed(mPlaybackSpeed.load(std::memory_order_acquire));

    LOGI("Oboe stream opened (LowLatency+Shared): mixerSr=%d burst=%d bufSize=%d cap=%d",
         negotiatedRate,
         burst,
         newStream->getBufferSizeInFrames(),
         cap);

    {
        std::lock_guard<std::mutex> lock(mStreamMutex);
        mStream = std::move(newStream);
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
        bool authReady = true;
        bool seekPending = false;
        uint64_t tok = 0;
        int64_t seekPos = 0;
        std::shared_ptr<IAudioStreamDecoder> dec;
        {
            std::lock_guard<std::mutex> pipeLock(mPipelineMutex);
            const size_t activeIdx = activeSlotIdx();
            TrackSlot& active = mSlots[activeIdx];
            authReady =
                !active.holdUntilAuthorized.load(std::memory_order_acquire) ||
                active.authorized.load(std::memory_order_acquire);
            seekPending = active.runner && active.runner->hasPendingSeek();
            tok = active.token.load(std::memory_order_acquire);
            seekPos = active.seekPositionMs.load(std::memory_order_acquire);
            dec = active.decoder;
        }

        if (!authReady || seekPending) {
            // Stay silent in Prebuffering until entitlement resolves and pending seek lands.
            mState.store(EngineState::Prebuffering, std::memory_order_release);
            if (dec) {
                dec->startBackgroundSetup();
            }
            wakeMonitor();
            notifyStateChanged(EngineState::Prebuffering);
            return EngineStatus::Ok;
        }

        const int64_t resumePos =
            (mPausedPositionToken.load(std::memory_order_acquire) == tok)
                ? mPausedPositionMs.load(std::memory_order_acquire)
                : seekPos;
        mResumeFloorMs.store(resumePos, std::memory_order_release);
        mResumeFloorToken.store(tok, std::memory_order_release);
        mState.store(EngineState::Playing, std::memory_order_release);
        startOrReopenOboeStream();
        if (dec) {
            dec->startBackgroundSetup();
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
        const size_t activeIdx = activeSlotIdx();
        const uint64_t tok = mSlots[activeIdx].token.load(std::memory_order_acquire);
        // Snapshot exact latency-compensated position BEFORE transitioning to Paused so
        // getPositionMs() never jumps forward when Oboe pauses.
        const int64_t latchedPos = computeRawLatencyCompensatedPosMs(mSlots[activeIdx], true);
        mPausedPositionMs.store(latchedPos, std::memory_order_release);
        mPausedPositionToken.store(tok, std::memory_order_release);
        mResumeFloorMs.store(latchedPos, std::memory_order_release);
        mResumeFloorToken.store(tok, std::memory_order_release);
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

    // Flush Oboe hardware buffer so pre-seek audio never leaks post-seek.
    {
        std::lock_guard<std::mutex> lifecycleLock(mStreamLifecycleMutex);
        std::shared_ptr<oboe::AudioStream> streamSnapshot;
        {
            std::lock_guard<std::mutex> lock(mStreamMutex);
            streamSnapshot = mStream;
        }
        if (streamSnapshot) {
            (void)quiesceAndFlushOboeStream(streamSnapshot);
        }
    }

    EngineState notifyState = current;
    {
        std::lock_guard<std::mutex> pipeLock(mPipelineMutex);
        const size_t activeIdx = activeSlotIdx();
        const size_t nextIdx = 1 - activeIdx;
        TrackSlot& activeSlot = mSlots[activeIdx];
        if (!activeSlot.runner) {
            return EngineStatus::ErrorInvalidState;
        }

        const int32_t mixerRate = mMixerSampleRate.load(std::memory_order_acquire);
        mSonicResetGen.fetch_add(1, std::memory_order_release);
        mCrossfadeCancelGen.fetch_add(1, std::memory_order_release);
        mRtSonicBufferedMediaFrames.store(0, std::memory_order_release);

        const uint64_t activeTok = activeSlot.token.load(std::memory_order_acquire);
        mSeekPositionMs.store(positionMs, std::memory_order_release);
        mPausedPositionMs.store(positionMs, std::memory_order_release);
        mPausedPositionToken.store(activeTok, std::memory_order_release);
        mResumeFloorMs.store(positionMs, std::memory_order_release);
        mResumeFloorToken.store(activeTok, std::memory_order_release);
        mLastLatencyCompensationMs.store(0, std::memory_order_release);

        activeSlot.seekPositionMs.store(positionMs, std::memory_order_release);
        activeSlot.seekBaseFrames.store(
            (positionMs * static_cast<int64_t>(mixerRate)) / 1000LL,
            std::memory_order_release);
        activeSlot.framesPulledByMixer.store(0, std::memory_order_release);
        activeSlot.decoderEos.store(false, std::memory_order_release);
        mEosDispatchedToken.store(0, std::memory_order_release);
        mConsecutiveUnderruns = 0;

        // If a crossfade had already begun reading Slot 2, rewind Slot 2 cleanly back to 0.
        if (mSlots[nextIdx].runner &&
            mSlots[nextIdx].framesPulledByMixer.load(std::memory_order_acquire) > 0) {
            mSlots[nextIdx].framesPulledByMixer.store(0, std::memory_order_release);
            mSlots[nextIdx].seekBaseFrames.store(0, std::memory_order_release);
            mSlots[nextIdx].phase.store(SlotPhase::Prebuffering, std::memory_order_release);
            mSlots[nextIdx].runner->requestSeek(0);
        }

        const uint64_t nextSeekGen = mSeekGeneration.fetch_add(1, std::memory_order_acq_rel) + 1;
        activeSlot.runner->requestSeek(positionMs * 1000LL, nextSeekGen);

        if (current == EngineState::Playing ||
            (current == EngineState::Stopped &&
             mStartPolicy.load(std::memory_order_acquire) == StartPolicy::AutoPlayOnWatermark)) {
            notifyState = EngineState::Prebuffering;
            mState.store(notifyState, std::memory_order_release);
        } else if (current == EngineState::Stopped) {
            notifyState = EngineState::Paused;
            mState.store(notifyState, std::memory_order_release);
        } else {
            notifyState = current;
        }
    }

    wakeMonitor();
    notifyStateChanged(notifyState);
    return EngineStatus::Ok;
}

// ===========================================================================
// Telemetry
// ===========================================================================

int64_t AudioEngine::computeRawLatencyCompensatedPosMs(const TrackSlot& slot,
                                                     bool allowQueryOboe) const {
    const int32_t mixerRate = mMixerSampleRate.load(std::memory_order_acquire);
    const int64_t seekBaseMs = slot.seekPositionMs.load(std::memory_order_acquire);
    if (mixerRate <= 0) {
        return seekBaseMs;
    }

    const uint64_t slotTok = slot.token.load(std::memory_order_acquire);
    const int64_t seekBaseFrames = slot.seekBaseFrames.load(std::memory_order_acquire);
    const int64_t pulledFrames = slot.framesPulledByMixer.load(std::memory_order_acquire);
    const int64_t sonicLag = mRtSonicBufferedMediaFrames.load(std::memory_order_acquire);
    const int64_t totalMediaFrames =
        seekBaseFrames + std::max<int64_t>(0, pulledFrames - sonicLag);
    const int64_t rawPosMs = (totalMediaFrames * 1000LL) / static_cast<int64_t>(mixerRate);

    int64_t latencyMediaMs = mLastLatencyCompensationMs.load(std::memory_order_acquire);
    if (allowQueryOboe) {
        std::shared_ptr<oboe::AudioStream> streamSnapshot;
        {
            std::lock_guard<std::mutex> lock(mStreamMutex);
            streamSnapshot = mStream;
        }
        if (streamSnapshot) {
            const auto latency = streamSnapshot->calculateLatencyMillis();
            if (latency && latency.value() > 0.0 && latency.value() < 2000.0) {
                const double speed = mPlaybackSpeed.load(std::memory_order_acquire);
                latencyMediaMs = static_cast<int64_t>(latency.value() * speed);
                mLastLatencyCompensationMs.store(latencyMediaMs, std::memory_order_release);
            }
        }
    }

    int64_t posMs = std::max(seekBaseMs, rawPosMs - latencyMediaMs);
    if (mResumeFloorToken.load(std::memory_order_acquire) == slotTok) {
        const int64_t floorMs = mResumeFloorMs.load(std::memory_order_acquire);
        if (posMs < floorMs) {
            posMs = floorMs;
        }
    }

    const int64_t slotDurMs = slot.durationMs.load(std::memory_order_acquire);
    const int64_t durMs = (slotDurMs > 0) ? slotDurMs : mDurationMs.load(std::memory_order_acquire);
    if (slot.authoritativeDuration.load(std::memory_order_acquire) &&
        durMs > 0 && posMs > durMs) {
        posMs = durMs;
    }
    return posMs;
}

int64_t AudioEngine::getPositionMs() const {
    const EngineState st = mState.load(std::memory_order_acquire);
    if (st == EngineState::Uninitialized || st == EngineState::Idle) {
        return 0;
    }
    const size_t activeIdx = activeSlotIdx();
    const TrackSlot& slot = mSlots[activeIdx];
    const uint64_t slotTok = slot.token.load(std::memory_order_acquire);
    if (st == EngineState::Paused) {
        if (mPausedPositionToken.load(std::memory_order_acquire) == slotTok) {
            return mPausedPositionMs.load(std::memory_order_acquire);
        }
        return slot.seekPositionMs.load(std::memory_order_acquire);
    }
    if (st == EngineState::Loading) {
        return slot.seekPositionMs.load(std::memory_order_acquire);
    }
    if (st == EngineState::Prebuffering) {
        const int64_t pos = computeRawLatencyCompensatedPosMs(slot, false);
        if (mPausedPositionToken.load(std::memory_order_acquire) == slotTok) {
            return std::max(pos, mPausedPositionMs.load(std::memory_order_acquire));
        }
        return pos;
    }

    return computeRawLatencyCompensatedPosMs(slot, st == EngineState::Playing);
}

int64_t AudioEngine::getDurationMs() const {
    if (mState.load(std::memory_order_acquire) == EngineState::Idle) {
        return 0;
    }
    const size_t activeIdx = activeSlotIdx();
    if (mSlots[activeIdx].token.load(std::memory_order_acquire) != 0) {
        const int64_t slotDur = mSlots[activeIdx].durationMs.load(std::memory_order_acquire);
        if (slotDur > 0) {
            return slotDur;
        }
    }
    return mDurationMs.load(std::memory_order_acquire);
}

int32_t AudioEngine::getState() const {
    return static_cast<int32_t>(mState.load(std::memory_order_acquire));
}

int32_t AudioEngine::getUnderrunCount() const {
    return mUnderrunCount.load(std::memory_order_relaxed);
}

// ===========================================================================
// Real-time Oboe audio callback (100% lock-free, allocation-free, log-free)
// ===========================================================================

size_t AudioEngine::pullMixedSlotFramesRT(float* dstStereo,
                                          size_t wantFrames,
                                          bool* outNoMoreAudio) noexcept {
    *outNoMoreAudio = false;
    if (!dstStereo || wantFrames == 0) {
        return 0;
    }

    const uint64_t cfCancelGen = mCrossfadeCancelGen.load(std::memory_order_acquire);
    if (cfCancelGen != mObservedCrossfadeCancelGen) {
        mObservedCrossfadeCancelGen = cfCancelGen;
        mCrossfadeActive = false;
        mCrossfadeProgressFrames = 0;
        mCrossfadeTotalFrames = 0;
    }

    const uint64_t ctrlSnapshot = mSlotControl.load(std::memory_order_acquire);
    const size_t activeIdx = unpackActiveIdx(ctrlSnapshot);
    const size_t nextIdx = 1 - activeIdx;
    TrackSlot& cur = mSlots[activeIdx];
    TrackSlot& nxt = mSlots[nextIdx];

    const bool nextReady =
        nxt.queuedForTransition.load(std::memory_order_acquire) &&
        nxt.authorized.load(std::memory_order_acquire) &&
        nxt.phase.load(std::memory_order_acquire) == SlotPhase::Ready &&
        (mSlotControl.load(std::memory_order_acquire) == ctrlSnapshot);

    const int32_t mixerRate = mMixerSampleRate.load(std::memory_order_acquire);
    const int32_t cfMs = mCrossfadeDurationMs.load(std::memory_order_acquire);
    const int64_t cfFrames =
        (cfMs > 0 && mixerRate > 0)
            ? (static_cast<int64_t>(cfMs) * static_cast<int64_t>(mixerRate)) / 1000LL
            : 0;

    if (!mCrossfadeActive && cfFrames > 0 && nextReady) {
        const size_t curAvail = cur.ringBuffer.availableToRead();
        const bool curEos = cur.decoderEos.load(std::memory_order_acquire);
        bool triggerCrossfade = false;
        int64_t remainingEst = cfFrames;

        if (curEos && curAvail <= static_cast<size_t>(cfFrames)) {
            triggerCrossfade = true;
            remainingEst = static_cast<int64_t>(curAvail);
        } else if (cur.durationMs.load(std::memory_order_acquire) > 0) {
            const int64_t totalDurFrames =
                (cur.durationMs.load(std::memory_order_acquire) * static_cast<int64_t>(mixerRate)) /
                1000LL;
            const int64_t curPosFrames =
                cur.seekBaseFrames.load(std::memory_order_acquire) +
                cur.framesPulledByMixer.load(std::memory_order_acquire);
            if (totalDurFrames > curPosFrames && (totalDurFrames - curPosFrames) <= cfFrames) {
                triggerCrossfade = true;
                remainingEst = totalDurFrames - curPosFrames;
            }
        }

        if (triggerCrossfade && remainingEst > 0) {
            mCrossfadeActive = true;
            mCrossfadeProgressFrames = 0;
            mCrossfadeTotalFrames = std::max<int64_t>(1, std::min(cfFrames, remainingEst));
        }
    }

    if (mCrossfadeActive && nextReady) {
        const size_t chunkWant = std::min(wantFrames, kRtChunkFrames);
        const size_t readA = cur.ringBuffer.read(dstStereo, chunkWant);
        cur.framesPulledByMixer.fetch_add(static_cast<int64_t>(readA), std::memory_order_relaxed);
        const size_t readB = nxt.ringBuffer.read(mRtNextBuf.data(), chunkWant);

        // Verify clearNext()/prepareNextStream() did not invalidate nextIdx while reading readB.
        if (mSlotControl.load(std::memory_order_acquire) != ctrlSnapshot) {
            mCrossfadeActive = false;
            mCrossfadeProgressFrames = 0;
            mCrossfadeTotalFrames = 0;
            if (readA < wantFrames &&
                cur.decoderEos.load(std::memory_order_acquire) &&
                cur.ringBuffer.availableToRead() == 0) {
                *outNoMoreAudio = true;
            }
            return readA;
        }

        nxt.framesPulledByMixer.fetch_add(static_cast<int64_t>(readB), std::memory_order_relaxed);
        const size_t mixFrames = std::max(readA, readB);
        const double invTotal = 1.0 / static_cast<double>(std::max<int64_t>(1, mCrossfadeTotalFrames));

        for (size_t i = 0; i < mixFrames; ++i) {
            const double t = std::clamp(
                static_cast<double>(mCrossfadeProgressFrames) * invTotal, 0.0, 1.0);
            const float gOut = (t >= 1.0) ? 0.0f : static_cast<float>(std::cos(t * kHalfPi));
            const float gIn = (t >= 1.0) ? 1.0f : static_cast<float>(std::sin(t * kHalfPi));

            const float aL = (i < readA) ? dstStereo[i * 2] : 0.0f;
            const float aR = (i < readA) ? dstStereo[i * 2 + 1] : 0.0f;
            const float bL = (i < readB) ? mRtNextBuf[i * 2] : 0.0f;
            const float bR = (i < readB) ? mRtNextBuf[i * 2 + 1] : 0.0f;

            dstStereo[i * 2] = aL * gOut + bL * gIn;
            dstStereo[i * 2 + 1] = aR * gOut + bR * gIn;
            ++mCrossfadeProgressFrames;
        }

        const bool curFinished =
            (cur.decoderEos.load(std::memory_order_acquire) && cur.ringBuffer.availableToRead() == 0);
        const bool nxtFinished =
            (nxt.decoderEos.load(std::memory_order_acquire) && nxt.ringBuffer.availableToRead() == 0);

        // Keep ramping Slot B smoothly to 1.0f even if curFinished happened early; promote
        // only when the crossfade curve reaches 1.0f (or both streams reached EOS).
        if (mCrossfadeProgressFrames >= mCrossfadeTotalFrames || (curFinished && nxtFinished)) {
            uint64_t expectedCtrl = ctrlSnapshot;
            const uint64_t promotedCtrl = packSlotControl(nextIdx, unpackNextGen(ctrlSnapshot) + 1);
            if (mSlotControl.compare_exchange_strong(
                    expectedCtrl, promotedCtrl, std::memory_order_acq_rel)) {
                cur.phase.store(SlotPhase::Ended, std::memory_order_release);
                mRtTransitionCount.fetch_add(1, std::memory_order_release);
                wakeMonitor();
            } else if (curFinished) {
                *outNoMoreAudio = true;
            }
            mCrossfadeActive = false;
            mCrossfadeProgressFrames = 0;
            mCrossfadeTotalFrames = 0;
        }
        if (mixFrames < wantFrames && curFinished && nxtFinished) {
            *outNoMoreAudio = true;
        }
        return mixFrames;
    }

    // Standard / sample-accurate gapless pull
    const size_t readA = cur.ringBuffer.read(dstStereo, wantFrames);
    cur.framesPulledByMixer.fetch_add(static_cast<int64_t>(readA), std::memory_order_relaxed);

    if (cur.ringBuffer.availableToRead() < kRingLowWaterReadFrames &&
        !cur.decoderEos.load(std::memory_order_acquire)) {
        if (mLowWaterWakeArmed.exchange(false, std::memory_order_acq_rel)) {
            wakeMonitor();
        }
    }

    if (readA == wantFrames) {
        return readA;
    }

    const bool curAtEos =
        cur.decoderEos.load(std::memory_order_acquire) && cur.ringBuffer.availableToRead() == 0;
    if (!curAtEos) {
        return readA;
    }

    if (nextReady) {
        // Atomically promote nextIdx BEFORE pulling its RingBuffer so concurrent
        // clearNext()/prepareNextStream() either observes promotion and spares nextIdx,
        // or invalidates nextGen first and causes this CAS to safely refuse promotion.
        uint64_t expectedCtrl = ctrlSnapshot;
        const uint64_t promotedCtrl = packSlotControl(nextIdx, unpackNextGen(ctrlSnapshot) + 1);
        if (mSlotControl.compare_exchange_strong(
                expectedCtrl, promotedCtrl, std::memory_order_acq_rel)) {
            cur.phase.store(SlotPhase::Ended, std::memory_order_release);
            mRtTransitionCount.fetch_add(1, std::memory_order_release);
            wakeMonitor();

            const size_t remain = wantFrames - readA;
            const size_t readB =
                nxt.ringBuffer.read(dstStereo + readA * RingBuffer::kChannelCount, remain);
            nxt.framesPulledByMixer.fetch_add(static_cast<int64_t>(readB), std::memory_order_relaxed);

            if (readA + readB < wantFrames &&
                nxt.decoderEos.load(std::memory_order_acquire) &&
                nxt.ringBuffer.availableToRead() == 0) {
                *outNoMoreAudio = true;
            }
            return readA + readB;
        }
    }

    *outNoMoreAudio = true;
    return readA;
}

oboe::DataCallbackResult AudioEngine::onAudioReady(
        oboe::AudioStream* /*stream*/,
        void* audioData,
        int32_t numFrames) {
    if (!audioData || numFrames <= 0) {
        return oboe::DataCallbackResult::Continue;
    }

    auto* output = static_cast<float*>(audioData);
    const size_t requestedFrames = static_cast<size_t>(numFrames);

    const uint64_t sonicGen = mSonicResetGen.load(std::memory_order_acquire);
    if (sonicGen != mObservedSonicResetGen) {
        mObservedSonicResetGen = sonicGen;
        mSonic.reset();
    }

    const EngineState state = mState.load(std::memory_order_acquire);
    if (state != EngineState::Playing) {
        std::memset(output, 0, requestedFrames * RingBuffer::kChannelCount * sizeof(float));
        return oboe::DataCallbackResult::Continue;
    }

    const double speed = mPlaybackSpeed.load(std::memory_order_acquire);
    mSonic.setSpeed(speed);

    size_t produced = 0;
    bool hitFinalEos = false;

    if (mSonic.isBypass()) {
        while (produced < requestedFrames) {
            const size_t chunk = std::min(requestedFrames - produced, kRtChunkFrames);
            bool noMore = false;
            const size_t got = pullMixedSlotFramesRT(
                output + produced * RingBuffer::kChannelCount, chunk, &noMore);
            produced += got;
            if (noMore) {
                hitFinalEos = true;
                break;
            }
            if (got < chunk) {
                break;
            }
        }
        mRtSonicBufferedMediaFrames.store(0, std::memory_order_release);
    } else {
        while (produced < requestedFrames) {
            const size_t drained = mSonic.readOutput(
                output + produced * RingBuffer::kChannelCount, requestedFrames - produced);
            produced += drained;
            if (produced >= requestedFrames) {
                break;
            }

            const size_t spaceIn = mSonic.availableInputSpace();
            if (spaceIn == 0) {
                mSonic.process();
                if (mSonic.availableOutputFrames() == 0) {
                    break;
                }
                continue;
            }

            const size_t wantPull = std::min(spaceIn, kRtChunkFrames);
            bool noMore = false;
            const size_t pulled = pullMixedSlotFramesRT(mRtMixBuf.data(), wantPull, &noMore);
            if (pulled > 0) {
                (void)mSonic.writeInput(mRtMixBuf.data(), pulled);
                mSonic.process();
            }
            if (noMore) {
                mSonic.flush();
                const size_t tail = mSonic.readOutput(
                    output + produced * RingBuffer::kChannelCount, requestedFrames - produced);
                produced += tail;
                if (mSonic.availableOutputFrames() == 0 && mSonic.queuedInputFrames() == 0) {
                    hitFinalEos = true;
                }
                break;
            }
            if (pulled == 0 && mSonic.availableOutputFrames() == 0) {
                break;
            }
        }
        mRtSonicBufferedMediaFrames.store(
            mSonic.bufferedInputMediaFrames(), std::memory_order_release);
    }

    if (mUnderrunRecovery == UnderrunRecoveryState::NeedsRampUp && produced > 0) {
        constexpr size_t kRampUpFrames = 64;
        const size_t ramp = std::min(kRampUpFrames, produced);
        for (size_t i = 0; i < ramp; ++i) {
            const float gain = static_cast<float>(i + 1) / static_cast<float>(ramp);
            const size_t idx = i * RingBuffer::kChannelCount;
            output[idx]     *= gain;
            output[idx + 1] *= gain;
        }
        mUnderrunRecovery = UnderrunRecoveryState::Normal;
    }

    if (produced < requestedFrames) {
        if (hitFinalEos) {
            std::memset(output + produced * RingBuffer::kChannelCount, 0,
                        (requestedFrames - produced) * RingBuffer::kChannelCount * sizeof(float));
            mConsecutiveUnderruns = 0;
            mState.store(EngineState::Stopped, std::memory_order_release);
            wakeMonitor();
        } else {
            constexpr size_t kRampFrames = 64;
            if (produced > kRampFrames) {
                const size_t rampStart = produced - kRampFrames;
                for (size_t i = 0; i < kRampFrames; ++i) {
                    const float gain =
                        1.0f - static_cast<float>(i + 1) / static_cast<float>(kRampFrames);
                    const size_t idx = (rampStart + i) * RingBuffer::kChannelCount;
                    output[idx]     *= gain;
                    output[idx + 1] *= gain;
                }
            } else if (produced > 0) {
                for (size_t i = 0; i < produced; ++i) {
                    const float gain =
                        1.0f - static_cast<float>(i + 1) / static_cast<float>(produced);
                    const size_t idx = i * RingBuffer::kChannelCount;
                    output[idx]     *= gain;
                    output[idx + 1] *= gain;
                }
            }
            std::memset(output + produced * RingBuffer::kChannelCount, 0,
                        (requestedFrames - produced) * RingBuffer::kChannelCount * sizeof(float));
            mUnderrunRecovery = UnderrunRecoveryState::NeedsRampUp;
            ++mConsecutiveUnderruns;
            mUnderrunCount.fetch_add(1, std::memory_order_relaxed);
            wakeMonitor();
        }
    } else {
        mConsecutiveUnderruns = 0;
    }

    // Apply smooth ~180ms hardware duck gain ramp lock-free
    const float targetDuck = mTargetDuckGain.load(std::memory_order_acquire);
    if (std::abs(mCurrentDuckGain - targetDuck) < 1e-5f) {
        mCurrentDuckGain = targetDuck;
        if (mCurrentDuckGain < 0.9999f) {
            const size_t totalSamples = requestedFrames * RingBuffer::kChannelCount;
            for (size_t i = 0; i < totalSamples; ++i) {
                output[i] *= mCurrentDuckGain;
            }
        }
    } else {
        const int32_t mixerRate = mMixerSampleRate.load(std::memory_order_acquire);
        const float step = 1.0f / std::max(1.0f, 0.18f * static_cast<float>(mixerRate));
        for (size_t i = 0; i < requestedFrames; ++i) {
            if (mCurrentDuckGain < targetDuck) {
                mCurrentDuckGain = std::min(targetDuck, mCurrentDuckGain + step);
            } else {
                mCurrentDuckGain = std::max(targetDuck, mCurrentDuckGain - step);
            }
            const size_t idx = i * RingBuffer::kChannelCount;
            output[idx]     *= mCurrentDuckGain;
            output[idx + 1] *= mCurrentDuckGain;
        }
    }

    return oboe::DataCallbackResult::Continue;
}

// ===========================================================================
// Oboe error callback (zero mStreamLifecycleMutex inversion, no blind restart)
// ===========================================================================

void AudioEngine::onErrorAfterClose(
        oboe::AudioStream* stream,
        oboe::Result error) {
    // Only acquire leaf lock mStreamMutex; NEVER acquire mStreamLifecycleMutex here!
    std::shared_ptr<oboe::AudioStream> retiredStream;
    {
        std::lock_guard<std::mutex> lock(mStreamMutex);
        if (mStream.get() != stream) {
            return;
        }
        retiredStream = std::move(mStream);
    }
    retiredStream.reset();

    if (error == oboe::Result::ErrorDisconnected) {
        mRouteDisconnectedPending.store(true, std::memory_order_release);
    } else {
        mStreamErrorPending.store(true, std::memory_order_release);
    }
    wakeMonitor();
}
