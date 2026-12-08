#pragma once

#include <array>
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
#include "SonicTimeStretcher.h"

/// 2-Slot Native Audio Engine orchestrating:
///   IAudioByteStream -> IAudioStreamDecoder (OggVorbis / MediaCodec fallback)
///     -> AudioResampler (to fixed mixer SR) -> RingBuffer (65,536 frames / ~1.36s)
///     -> Lock-free 2-Slot Gapless / Crossfade Mixer -> SonicTimeStretcher
///     -> Duck Gain Ramp -> Oboe (LowLatency + Shared) real-time output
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
    using DetailedStreamFailureCallback =
        std::function<void(EngineStatus status, const std::string& reason)>;
    using StateCallback = std::function<void(EngineState state)>;
    using SeekLandedCallback = std::function<void(int64_t landedMs)>;
    using TrackTransitionCallback =
        std::function<void(uint64_t newTrackToken, int64_t durationMs)>;
    using BodyAuthorizedCallback = std::function<void(uint64_t trackToken)>;

    /// Scoped, reference-counted cancellation token per track load session.
    class LoadSessionToken final : public std::enable_shared_from_this<LoadSessionToken> {
    public:
        void cancel() noexcept {
            mCancelled.store(true, std::memory_order_release);
            std::lock_guard<std::mutex> lock(mMutex);
            if (mOpeningStream) {
                mOpeningStream->cancel();
            }
            if (mOpeningDecoder) {
                mOpeningDecoder->cancel();
            }
        }

        [[nodiscard]] bool isCancelled() const noexcept {
            return mCancelled.load(std::memory_order_acquire);
        }

        void bindOpeningStream(IAudioByteStream* stream) noexcept {
            std::lock_guard<std::mutex> lock(mMutex);
            mOpeningStream = stream;
            if (stream && mCancelled.load(std::memory_order_acquire)) {
                stream->cancel();
            }
        }

        void bindOpeningDecoder(IAudioStreamDecoder* decoder) noexcept {
            std::lock_guard<std::mutex> lock(mMutex);
            mOpeningDecoder = decoder;
            if (decoder && mCancelled.load(std::memory_order_acquire)) {
                decoder->cancel();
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
        IAudioByteStream* mOpeningStream{nullptr};
        IAudioStreamDecoder* mOpeningDecoder{nullptr};
    };

    enum class StartPolicy : uint8_t {
        AutoPlayOnWatermark = 0,
        HoldPausedOnWatermark = 1,
    };

    enum class DurationAuthority : uint8_t {
        Estimated = 0,
        ContainerVerified = 1,
    };

    enum class SlotPhase : uint8_t {
        Empty = 0,
        Preparing = 1,
        Prebuffering = 2,
        Ready = 3,
        Ended = 4,
        Faulted = 5,
    };

    enum class UnderrunRecoveryState : uint8_t {
        Normal = 0,
        NeedsRampUp = 1,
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

    // -----------------------------------------------------------------------
    // Callbacks
    // -----------------------------------------------------------------------

    void setEosCallback(EosCallback cb);
    void setStreamFailureCallback(StreamFailureCallback cb);
    void setDetailedStreamFailureCallback(DetailedStreamFailureCallback cb);
    void setStateCallback(StateCallback cb);
    void setSeekLandedCallback(SeekLandedCallback cb);
    void setTrackTransitionCallback(TrackTransitionCallback cb);
    void setBodyAuthorizedCallback(BodyAuthorizedCallback cb);

    // -----------------------------------------------------------------------
    // Playback & Lifecycle Control
    // -----------------------------------------------------------------------

    void setAutoPlay(bool autoPlay);
    void stop();
    void quiesceOutputForTransition(EngineState nextState = EngineState::Loading);
    void cancelPendingLoads();

    /// Load a local file or direct HTTP pass-through URL into the Active slot.
    EngineStatus loadLocal(const char* filePath,
                           std::vector<std::string> fallbackUrls = {},
                           spotify::network::UrlRefreshCallback urlRefreshCb = nullptr,
                           int64_t trackDurationMs = -1,
                           uint64_t* outTrackToken = nullptr);

    /// Load a unified Ogg Vorbis + PlayPlay track into the Active slot.
    /// When `holdPlayUntilAuthorized` is true, keeps output silent in `Prebuffering` until
    /// `resolveBodyCb` verifies entitlement & key (preventing audible pre-auth Chunk 0 sound).
    EngineStatus loadOggPlayPlayTrack(std::string fileIdHex,
                                      std::string headPath,
                                      int64_t trackDurationMs,
                                      OggBodyResolveCallback resolveBodyCb,
                                      bool holdPlayUntilAuthorized = false,
                                      uint64_t* outTrackToken = nullptr);

    // -----------------------------------------------------------------------
    // 2-Slot Gapless & Crossfade Pre-cue API
    // -----------------------------------------------------------------------

    /// Opens and prebuffers a local/HTTP track into the inactive Next slot without
    /// interrupting Active playback. Call `queueNext()` to arm automatic gapless/crossfade handoff.
    EngineStatus prepareNextLocal(const char* filePath,
                                  std::vector<std::string> fallbackUrls = {},
                                  spotify::network::UrlRefreshCallback urlRefreshCb = nullptr,
                                  uint64_t* outNextToken = nullptr,
                                  int64_t trackDurationMs = -1);

    /// Opens and prebuffers an Ogg PlayPlay track into the inactive Next slot (auth-gated).
    EngineStatus prepareNextOggPlayPlayTrack(std::string fileIdHex,
                                             std::string headPath,
                                             int64_t trackDurationMs,
                                             OggBodyResolveCallback resolveBodyCb,
                                             uint64_t* outNextToken = nullptr,
                                             bool holdPlayUntilAuthorized = true);

    /// Arms the prepared Next slot for automatic gapless/crossfade transition at Active EOS.
    EngineStatus queueNext(uint64_t expectedNextToken = 0);

    /// Immediately promotes a prepared Next slot to Active (or succeeds as no-op if already promoted).
    EngineStatus switchToPreparedNext(uint64_t expectedNextToken = 0);

    /// Cancels and releases any prepared/queued Next slot without affecting Active playback.
    void clearNext();

    /// Configures crossfade overlap in ms (`0` = sample-accurate gapless, clamped `[0, 12000]`).
    void setCrossfadeDurationMs(int32_t durationMs);
    [[nodiscard]] int32_t getCrossfadeDurationMs() const noexcept;

    /// Configures pitch-preserving Sonic/WSOLA playback speed (`0.25..4.0`), persisted across tracks.
    EngineStatus setPlaybackSpeed(double speed);
    [[nodiscard]] double getPlaybackSpeed() const noexcept;

    /// Lock-free hardware duck gain (`[0.0f, 1.0f]`) smoothly ramped inside `onAudioReady`.
    void setDuckGain(float gain) noexcept;
    [[nodiscard]] float getDuckGain() const noexcept;

    /// Cleanly pauses playback on Android `ACTION_AUDIO_BECOMING_NOISY`.
    void notifyAudioBecomingNoisy();

    EngineStatus play();
    EngineStatus pause();
    EngineStatus seekMs(int64_t positionMs);

    // -----------------------------------------------------------------------
    // Telemetry API
    // -----------------------------------------------------------------------

    int64_t getPositionMs() const;
    int64_t getDurationMs() const;
    bool hasAuthoritativeDuration() const {
        if (mState.load(std::memory_order_acquire) == EngineState::Idle) {
            return false;
        }
        const size_t idx = activeSlotIdx();
        if (mSlots[idx].token.load(std::memory_order_acquire) != 0) {
            return mSlots[idx].authoritativeDuration.load(std::memory_order_acquire);
        }
        return mDurationAuthority.load(std::memory_order_acquire) ==
               DurationAuthority::ContainerVerified;
    }
    int32_t getState() const;
    int32_t getUnderrunCount() const;
    [[nodiscard]] uint64_t getActiveTrackToken() const noexcept;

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
    struct TrackSlot {
        RingBuffer ringBuffer;

        // Lock-free atomics accessed by real-time onAudioReady() and telemetry
        std::atomic<SlotPhase> phase{SlotPhase::Empty};
        std::atomic<uint64_t> token{0};
        std::atomic<bool> holdUntilAuthorized{false};
        std::atomic<bool> authorized{true};
        std::atomic<bool> queuedForTransition{false};
        std::atomic<bool> decoderEos{false};
        std::atomic<bool> authFailed{false};
        std::atomic<bool> authFailureNotified{false};
        std::atomic<EngineStatus> authFailureStatus{EngineStatus::Ok};
        std::atomic<int64_t> seekPositionMs{0};
        std::atomic<int64_t> seekBaseFrames{0};
        std::atomic<int64_t> framesPulledByMixer{0};
        std::atomic<int64_t> durationMs{0};
        std::atomic<bool> authoritativeDuration{false};

        // Control-thread state protected by mPipelineMutex
        std::shared_ptr<IAudioStreamDecoder> decoder;
        std::unique_ptr<musify::audio::DecoderSlotRunner> runner;
        std::shared_ptr<LoadSessionToken> sessionToken;
        std::string authFailureMessage;
    };

    std::shared_ptr<LoadSessionToken> beginNewLoadSession();
    std::shared_ptr<LoadSessionToken> beginNewNextLoadSession();
    void cancelActiveLoadSession();
    void cancelNextLoadSession();
    void silenceAndResetTelemetry(EngineState targetState) noexcept;
    bool quiesceAndFlushOboeStream(const std::shared_ptr<oboe::AudioStream>& stream);
    void stopPlayback(EngineState targetState = EngineState::Idle);
    void closeOboeStream();
    void resetSlot(size_t idx);
    void wakeMonitor() noexcept;
    void cancelAllActiveSources();
    void startMonitorThread();
    void joinMonitorThread();
    void eosDispatcherFunc();
    void notifyStateChanged(EngineState state);
    void notifySeekLanded(int64_t landedMs);
    void notifyTrackTransition(uint64_t token, int64_t durationMs);
    void onSessionStreamFailure(const std::shared_ptr<LoadSessionToken>& sessionToken,
                                EngineStatus status,
                                const std::string& reason);
    void onSessionStreamAuthorized(const std::shared_ptr<LoadSessionToken>& sessionToken);
    [[nodiscard]] int findSlotBySessionTokenLocked(
        const std::shared_ptr<LoadSessionToken>& sessionToken) const noexcept;

    static constexpr uint64_t packSlotControl(size_t activeIdx, uint64_t nextGen) noexcept {
        return (nextGen << 1) | (static_cast<uint64_t>(activeIdx) & 1ULL);
    }
    static constexpr size_t unpackActiveIdx(uint64_t ctrl) noexcept {
        return static_cast<size_t>(ctrl & 1ULL);
    }
    static constexpr uint64_t unpackNextGen(uint64_t ctrl) noexcept {
        return ctrl >> 1;
    }
    [[nodiscard]] size_t activeSlotIdx() const noexcept {
        return unpackActiveIdx(mSlotControl.load(std::memory_order_acquire));
    }

    EngineStatus loadActiveStream(std::shared_ptr<IAudioByteStream> byteStream,
                                  bool forceOggVorbis,
                                  std::shared_ptr<LoadSessionToken> sessionToken,
                                  int64_t fallbackDurationMs,
                                  bool holdPlayUntilAuthorized,
                                  uint64_t* outTrackToken);

    EngineStatus prepareNextStream(std::shared_ptr<IAudioByteStream> byteStream,
                                   bool forceOggVorbis,
                                   std::shared_ptr<LoadSessionToken> sessionToken,
                                   int64_t fallbackDurationMs,
                                   bool holdPlayUntilAuthorized,
                                   uint64_t* outNextToken);

    EngineStatus ensureOboeStreamOpened();
    EngineStatus openOboeStreamLocked();
    oboe::Result startOrReopenOboeStream(std::shared_ptr<oboe::AudioStream>* outStream = nullptr);
    void decoderMonitorFunc();
    int64_t computeRawLatencyCompensatedPosMs(const TrackSlot& slot, bool allowQueryOboe) const;
    size_t pullMixedSlotFramesRT(float* dstStereo, size_t wantFrames, bool* outNoMoreAudio) noexcept;
    void handleMonitorTrackTransition();
    void handleMonitorRouteDisconnect();

    // --- State ---
    std::atomic<EngineState> mState{EngineState::Uninitialized};
    std::atomic<StartPolicy> mStartPolicy{StartPolicy::AutoPlayOnWatermark};

    // --- 2-Slot pipeline ---
    std::array<TrackSlot, 2> mSlots;
    std::atomic<uint64_t> mSlotControl{packSlotControl(0, 1)};
    std::atomic<uint64_t> mNextTrackToken{1};

    mutable std::mutex mPipelineMutex;
    std::mutex mSourceCancelMutex;
    std::shared_ptr<LoadSessionToken> mActiveLoadSession;
    std::shared_ptr<LoadSessionToken> mNextLoadSession;
    std::shared_ptr<IAudioByteStream> mActiveOpeningStream;
    std::shared_ptr<IAudioByteStream> mNextOpeningStream;

    // --- Oboe hardware stream (opened once at native mixer SR, never reopened across 44.1<->48kHz) ---
    std::mutex mStreamLifecycleMutex;
    mutable std::mutex mStreamMutex;
    std::shared_ptr<oboe::AudioStream> mStream;
    std::atomic<int32_t> mMixerSampleRate{48000};
    std::atomic<bool> mRouteDisconnectedPending{false};
    std::atomic<bool> mStreamErrorPending{false};

    // --- Speed / Crossfade / Duck DSP (RT state exclusively owned by onAudioReady after configure) ---
    std::atomic<double> mPlaybackSpeed{1.0};
    std::atomic<int32_t> mCrossfadeDurationMs{0};
    std::atomic<float> mTargetDuckGain{1.0f};
    std::atomic<uint64_t> mSonicResetGen{0};
    std::atomic<uint64_t> mCrossfadeCancelGen{0};
    std::atomic<int64_t> mRtSonicBufferedMediaFrames{0};

    musify::audio::SonicTimeStretcher mSonic;
    static constexpr size_t kRtChunkFrames = 2048;
    std::array<float, kRtChunkFrames * RingBuffer::kChannelCount> mRtMixBuf{};
    std::array<float, kRtChunkFrames * RingBuffer::kChannelCount> mRtNextBuf{};
    float mCurrentDuckGain{1.0f};
    uint64_t mObservedSonicResetGen{0};
    uint64_t mObservedCrossfadeCancelGen{0};
    bool mCrossfadeActive{false};
    int64_t mCrossfadeProgressFrames{0};
    int64_t mCrossfadeTotalFrames{0};

    // --- Position & duration tracking ---
    std::atomic<int64_t> mDurationMs{0};
    std::atomic<DurationAuthority> mDurationAuthority{DurationAuthority::Estimated};
    std::atomic<int64_t> mSeekPositionMs{0};
    std::atomic<uint64_t> mSeekGeneration{0};
    std::atomic<int64_t> mPausedPositionMs{0};
    std::atomic<uint64_t> mPausedPositionToken{0};
    std::atomic<int64_t> mResumeFloorMs{0};
    std::atomic<uint64_t> mResumeFloorToken{0};
    mutable std::atomic<int64_t> mLastLatencyCompensationMs{0};

    // --- Telemetry ---
    std::atomic<int32_t> mUnderrunCount{0};
    std::atomic<bool> mLowWaterWakeArmed{true};
    std::atomic<uint64_t> mRtTransitionCount{0};
    uint64_t mMonitorHandledTransitions{0};
    int32_t mMonitorLoggedUnderruns{0};
    int32_t mConsecutiveUnderruns{0};

    // --- Eventfd-driven monitor (zero polling sleeps, zero locks/CVs in onAudioReady) ---
    int mWakeEventFd{-1};
    std::thread mMonitorThread;
    std::atomic<MonitorLifecycle> mMonitorLifecycle{MonitorLifecycle::Idle};
    UnderrunRecoveryState mUnderrunRecovery{UnderrunRecoveryState::Normal};

    // --- Callbacks & EOS dispatcher ---
    std::mutex mCallbackMutex;
    std::condition_variable mEosCv;
    std::thread mEosDispatcherThread;
    EosCallback mEosCallback;
    StreamFailureCallback mStreamFailureCallback;
    DetailedStreamFailureCallback mDetailedStreamFailureCallback;
    StateCallback mStateCallback;
    SeekLandedCallback mSeekLandedCallback;
    TrackTransitionCallback mTrackTransitionCallback;
    BodyAuthorizedCallback mBodyAuthorizedCallback;
    std::atomic<uint64_t> mEosDispatchedToken{0};
    EosDispatcherState mEosDispatcherState{EosDispatcherState::Idle};
};
