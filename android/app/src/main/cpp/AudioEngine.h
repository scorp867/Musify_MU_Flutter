#pragma once

#include <atomic>
#include <condition_variable>
#include <cstdint>
#include <functional>
#include <memory>
#include <mutex>
#include <string>
#include <thread>
#include <vector>

#include <oboe/Oboe.h>

#include "DataSource.h"
#include "NativeDecoder.h"
#include "RingBuffer.h"

/// Single-decoder native audio engine orchestrating:
///   IAudioDataSource -> NativeDecoder -> RingBuffer -> Oboe real-time output
///
/// State machine: Uninitialized -> Idle -> Loading -> Prebuffering -> Playing <-> Paused -> Stopped
///                                                                  | (on fault)
///                                                                  v
///                                                               Faulted
class AudioEngine : public oboe::AudioStreamDataCallback,
                    public oboe::AudioStreamErrorCallback {
public:
    using EosCallback = std::function<void()>;
    using StreamFailureCallback = std::function<void(const std::string& reason)>;
    using StateCallback = std::function<void(EngineState state)>;

    /// Scoped, reference-counted cancellation token per track load session.
    class LoadSessionToken final : public std::enable_shared_from_this<LoadSessionToken> {
    public:
        void cancel() noexcept {
            mCancelled.store(true, std::memory_order_release);
            std::lock_guard<std::mutex> lock(mMutex);
            if (mOpeningSource) {
                mOpeningSource->cancel();
            }
        }

        [[nodiscard]] bool isCancelled() const noexcept {
            return mCancelled.load(std::memory_order_acquire);
        }

        void bindOpeningSource(IAudioDataSource* source) noexcept {
            std::lock_guard<std::mutex> lock(mMutex);
            mOpeningSource = source;
            if (source && mCancelled.load(std::memory_order_acquire)) {
                source->cancel();
            }
        }

        [[nodiscard]] spotify::network::CancelPredicate asCancelPredicate() {
            auto self = shared_from_this();
            return [self]() -> bool {
                return self->isCancelled();
            };
        }

    private:
        std::atomic<bool> mCancelled{false};
        std::mutex mMutex;
        IAudioDataSource* mOpeningSource{nullptr};
    };

    enum class StartPolicy : uint8_t {
        AutoPlayOnWatermark = 0,
        HoldPausedOnWatermark = 1,
    };

    enum class DurationAuthority : uint8_t {
        Estimated = 0,
        ContainerVerified = 1,
    };

    enum class DecoderStreamState : uint8_t {
        Decoding = 0,
        EndOfStreamReached = 1,
    };

    enum class UnderrunRecoveryState : uint8_t {
        Normal = 0,
        NeedsRampUp = 1,
    };

    enum class EosNotificationState : uint8_t {
        Pending = 0,
        Dispatched = 1,
    };

    enum class MonitorLifecycle : uint8_t {
        Idle = 0,
        Running = 1,
        StopRequested = 2,
    };

    enum class EosDispatcherState : uint8_t {
        Idle = 0,
        Pending = 1,
        Stopping = 2,
    };

    AudioEngine();
    ~AudioEngine();

    AudioEngine(const AudioEngine&) = delete;
    AudioEngine& operator=(const AudioEngine&) = delete;

    /// Register callback invoked when playback naturally finishes and ring buffer drains (EOS).
    void setEosCallback(EosCallback cb);

    /// Register callback invoked when deferred stream setup (PlayPlay / storage-resolve / CDN)
    /// fails asynchronously after head playback has started.
    void setStreamFailureCallback(StreamFailureCallback cb);

    /// Register callback invoked on state transitions so upper layers sync without polling lag.
    void setStateCallback(StateCallback cb);

    /// Configure whether reaching the prebuffer watermark automatically starts Oboe output.
    void setAutoPlay(bool autoPlay);

    /// Stop active decoder, pause/flush Oboe stream, and reset state to Idle.
    void stop();

    /// Silence hardware output immediately prior to joining caller worker threads on track switch.
    void quiesceOutputForTransition(EngineState nextState = EngineState::Loading);

    /// Signal any in-flight source open or background resolution to abort immediately.
    void cancelPendingLoads();

    /// Load a local audio file or direct unencrypted HTTP URL (with optional CDN fallbacks).
    EngineStatus loadLocal(const char* filePath,
                           std::vector<std::string> fallbackUrls = {},
                           spotify::network::UrlRefreshCallback urlRefreshCb = nullptr);

    /// Load a unified Ogg Vorbis + PlayPlay track using one single decoder.
    /// Starts immediately from cleartext `headPath` (when non-empty) and defers
    /// `resolveBodyCb` until after playback starts so TTFA is unaffected.
    EngineStatus loadOggPlayPlayTrack(std::string fileIdHex,
                                      std::string headPath,
                                      int64_t trackDurationMs,
                                      OggBodyResolveCallback resolveBodyCb);

    /// Resume / start playback. Transitions: Paused / Stopped -> Playing.
    EngineStatus play();

    /// Pause playback. Transitions: Playing -> Paused.
    EngineStatus pause();

    /// Seek to an absolute position in milliseconds.
    EngineStatus seekMs(int64_t positionMs);

    // -----------------------------------------------------------------------
    // Telemetry API
    // -----------------------------------------------------------------------

    int64_t getPositionMs() const;
    int64_t getDurationMs() const;
    bool hasAuthoritativeDuration() const {
        return mDurationAuthority.load(std::memory_order_acquire) ==
               DurationAuthority::ContainerVerified;
    }
    int32_t getState() const;
    int32_t getUnderrunCount() const;

    // -----------------------------------------------------------------------
    // Oboe callbacks
    // -----------------------------------------------------------------------

    oboe::DataCallbackResult onAudioReady(
        oboe::AudioStream* stream,
        void* audioData,
        int32_t numFrames) override;

    void onErrorAfterClose(
        oboe::AudioStream* stream,
        oboe::Result error) override;

private:
    std::shared_ptr<LoadSessionToken> beginNewLoadSession();
    void cancelActiveLoadSession();
    void silenceAndResetTelemetry(EngineState targetState) noexcept;
    bool quiesceAndFlushOboeStream(const std::shared_ptr<oboe::AudioStream>& stream);
    void stopPlayback(EngineState targetState = EngineState::Idle);
    void closeOboeStream();
    void wakeMonitor() noexcept;
    void cancelAllActiveSources();
    void joinMonitorThread();
    void waitUntilSeekWorkerIdle();
    void clearPendingSeekLocked();
    void seekWorkerFunc();
    void eosDispatcherFunc();
    void notifyStateChanged(EngineState state);
    void onAsyncStreamFailure(const std::shared_ptr<LoadSessionToken>& sessionToken,
                              const std::string& reason);
    EngineStatus loadSource(std::shared_ptr<IAudioDataSource> source);
    EngineStatus loadSourceInternal(std::shared_ptr<IAudioDataSource> source,
                                    std::shared_ptr<LoadSessionToken> sessionToken,
                                    int64_t fallbackDurationMs);
    EngineStatus openOboeStream();
    EngineStatus openOboeStreamLocked();
    oboe::Result startOrReopenOboeStream(std::shared_ptr<oboe::AudioStream>* outStream = nullptr);
    void decoderMonitorFunc();

    // --- State ---
    std::atomic<EngineState> mState{EngineState::Uninitialized};
    std::atomic<StartPolicy> mStartPolicy{StartPolicy::AutoPlayOnWatermark};

    // --- Audio pipeline components ---
    RingBuffer mRingBuffer;
    std::mutex mPipelineMutex;
    std::mutex mSourceCancelMutex;
    std::shared_ptr<LoadSessionToken> mActiveLoadSession;
    std::shared_ptr<IAudioDataSource> mDataSource;
    std::mutex mStreamLifecycleMutex;
    mutable std::mutex mStreamMutex;
    std::shared_ptr<oboe::AudioStream> mStream;
    int32_t mStreamSampleRate{0};
    std::unique_ptr<NativeDecoder> mDecoder;

    // --- Format info ---
    int32_t mSampleRate{48000};
    int32_t mSourceChannelCount{2};
    std::atomic<int64_t> mDurationMs{0};
    std::atomic<DurationAuthority> mDurationAuthority{DurationAuthority::Estimated};

    // --- Position tracking ---
    std::atomic<int64_t> mFramesConsumedByHardware{0};
    std::atomic<int64_t> mSeekPositionMs{0};
    std::atomic<uint64_t> mSeekGeneration{0};

    // --- Telemetry ---
    std::atomic<int32_t> mUnderrunCount{0};

    // --- Decoder-to-Oboe watermark handoff ---
    std::atomic<DecoderStreamState> mDecoderStreamState{DecoderStreamState::Decoding};
    std::mutex mMonitorMutex;
    std::condition_variable mMonitorCv;
    std::thread mMonitorThread;
    std::atomic<MonitorLifecycle> mMonitorLifecycle{MonitorLifecycle::Idle};
    UnderrunRecoveryState mUnderrunRecovery{UnderrunRecoveryState::Normal};

    // --- Asynchronous seek reopen ---
    std::mutex mSeekMutex;
    std::condition_variable mSeekCv;
    std::condition_variable mSeekDoneCv;
    std::thread mSeekThread;
    bool mSeekWorkerStopping{false};
    bool mSeekPending{false};
    bool mSeekRunning{false};
    std::atomic<bool> mAsyncSeekInProgress{false};
    std::shared_ptr<IAudioDataSource> mPendingSeekSource;
    std::shared_ptr<LoadSessionToken> mPendingSeekToken;
    std::shared_ptr<IAudioDataSource> mActiveSeekSource;

    // --- EOS & State Notification Callbacks ---
    std::mutex mEosMutex;
    std::condition_variable mEosCv;
    std::thread mEosDispatcherThread;
    EosCallback mEosCallback;
    StreamFailureCallback mStreamFailureCallback;
    StateCallback mStateCallback;
    std::atomic<EosNotificationState> mEosNotificationState{EosNotificationState::Pending};
    EosDispatcherState mEosDispatcherState{EosDispatcherState::Idle};
};
