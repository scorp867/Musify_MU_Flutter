#pragma once

#include <atomic>
#include <cstdint>
#include <functional>
#include <mutex>
#include <string>
#include <vector>

#include <oboe/Oboe.h>

#include "DataSource.h"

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

    AudioEngine();
    ~AudioEngine();

    AudioEngine(const AudioEngine&) = delete;
    AudioEngine& operator=(const AudioEngine&) = delete;

    void setEosCallback(EosCallback cb);
    void setStreamFailureCallback(StreamFailureCallback cb);
    void setDetailedStreamFailureCallback(DetailedStreamFailureCallback cb);
    void setStateCallback(StateCallback cb);
    void setSeekLandedCallback(SeekLandedCallback cb);
    void setTrackTransitionCallback(TrackTransitionCallback cb);
    void setBodyAuthorizedCallback(BodyAuthorizedCallback cb);

    void setAutoPlay(bool autoPlay);
    void stop();
    void quiesceOutputForTransition(EngineState nextState = EngineState::Loading);
    void cancelPendingLoads();

    EngineStatus loadLocal(const char* filePath,
                           std::vector<std::string> fallbackUrls = {},
                           spotify::network::UrlRefreshCallback urlRefreshCb = nullptr,
                           int64_t trackDurationMs = -1,
                           uint64_t* outTrackToken = nullptr);

    EngineStatus loadOggPlayPlayTrack(std::string fileIdHex,
                                      std::string headPath,
                                      int64_t trackDurationMs,
                                      OggBodyResolveCallback resolveBodyCb,
                                      bool holdPlayUntilAuthorized = false,
                                      uint64_t* outTrackToken = nullptr);

    EngineStatus prepareNextLocal(const char* filePath,
                                  std::vector<std::string> fallbackUrls = {},
                                  spotify::network::UrlRefreshCallback urlRefreshCb = nullptr,
                                  uint64_t* outNextToken = nullptr,
                                  int64_t trackDurationMs = -1);

    EngineStatus prepareNextOggPlayPlayTrack(std::string fileIdHex,
                                             std::string headPath,
                                             int64_t trackDurationMs,
                                             OggBodyResolveCallback resolveBodyCb,
                                             uint64_t* outNextToken = nullptr,
                                             bool holdPlayUntilAuthorized = true);

    EngineStatus queueNext(uint64_t expectedNextToken = 0);
    EngineStatus switchToPreparedNext(uint64_t expectedNextToken = 0);
    void clearNext();

    void setCrossfadeDurationMs(int32_t durationMs);
    [[nodiscard]] int32_t getCrossfadeDurationMs() const noexcept;

    EngineStatus setPlaybackSpeed(double speed);
    [[nodiscard]] double getPlaybackSpeed() const noexcept;

    void setDuckGain(float gain) noexcept;
    [[nodiscard]] float getDuckGain() const noexcept;

    void notifyAudioBecomingNoisy();

    EngineStatus play();
    EngineStatus pause();
    EngineStatus seekMs(int64_t positionMs);

    int64_t getPositionMs() const;
    int64_t getDurationMs() const;
    bool hasAuthoritativeDuration() const;
    int32_t getState() const;
    int32_t getUnderrunCount() const;
    [[nodiscard]] uint64_t getActiveTrackToken() const noexcept;

    oboe::DataCallbackResult onAudioReady(
        oboe::AudioStream* stream,
        void* audioData,
        int32_t numFrames) override;

    void onErrorAfterClose(
        oboe::AudioStream* stream,
        oboe::Result error) override;
};
