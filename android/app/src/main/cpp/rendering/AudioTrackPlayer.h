#pragma once

#include "../metadata/TrackInfoProvider.h"
#include "CoreAudioTrackPlayer.h"
#include "TrackPlayer.h"

#include <atomic>
#include <cstdint>
#include <memory>
#include <mutex>
#include <optional>
#include <string>

namespace spotify::player::rendering {

/// Coordinates `TrackInfoProvider` metadata/file-ID availability, atomic generation-tagged pending
/// track startup on cache miss, gapless Slot 2 advancing, and `CoreAudioTrackPlayer` execution.
class AudioTrackPlayer final : public TrackPlayer {
public:
    enum class PlaybackStartMode : uint8_t {
        AutoPlay = 0,
        StartPaused = 1,
    };

    AudioTrackPlayer(std::shared_ptr<CoreAudioTrackPlayer> core_player,
                     metadata::TrackInfoProvider& track_info_provider);
    ~AudioTrackPlayer() override;

    AudioTrackPlayer(const AudioTrackPlayer&) = delete;
    AudioTrackPlayer& operator=(const AudioTrackPlayer&) = delete;

    void setCallbacks(TrackPlayerCallbacks callbacks) override;

    bool start(const context_view::Entry& track,
               StartReason reason,
               int64_t start_position_ms,
               bool start_paused) override;

    bool advance(const context_view::Entry& next_track,
                 int64_t start_position_ms) override;

    void stop(StopReason reason) override;
    bool pause() override;
    [[nodiscard]] bool canPause() const override;
    bool resume() override;
    bool seek(int64_t position_ms, SeekOrigin origin) override;
    void setPlaybackSpeed(double speed) override;

    [[nodiscard]] int64_t getPosition() const override;
    [[nodiscard]] int64_t getDuration() const override;
    [[nodiscard]] bool canPlay(const context_view::Entry& track) const override;
    [[nodiscard]] TrackPlayerState getState() const override;
    [[nodiscard]] std::optional<context_view::Entry> getCurrentTrack() const override;
    [[nodiscard]] bool isPlaying() const override;
    [[nodiscard]] StartReason getLastStartReason() const override;
    void injectLastStartReason(StartReason reason) override;
    void setCommandSequence(uint64_t command_seq) override;
    void invalidateNext() override;

private:
    struct PendingStart {
        uint64_t gen{0};
        context_view::Entry track;
        StartReason reason{StartReason::PlayCommand};
        int64_t position_ms{0};
        PlaybackStartMode start_mode{PlaybackStartMode::AutoPlay};
        uint64_t command_seq{0};
    };

    void onMetadataUpdated(const std::string& uri, const metadata::TrackInfo& info);
    void onMetadataResolutionFailed(const std::string& uri,
                                    int32_t error_code,
                                    const std::string& message);
    void handleCoreStateChanged(const TrackPlayerState& core_state);
    void emitStateChanged(TrackPlayerEventReason reason = TrackPlayerEventReason::Lifecycle);
    void handleUnplayablePending(const context_view::Entry& track,
                                 const metadata::TrackInfo& info,
                                 const std::function<void(const std::string&, const metadata::TrackInfo&)>& meta_cb,
                                 uint64_t command_seq);

    [[nodiscard]] static bool isTerminalUnplayable(const metadata::TrackInfo& info) noexcept;
    [[nodiscard]] static bool isLocalEntry(const context_view::Entry& track);
    [[nodiscard]] static std::string extractLocalPath(const context_view::Entry& track);
    [[nodiscard]] static int64_t extractDurationHintMs(const context_view::Entry& track);

    std::shared_ptr<CoreAudioTrackPlayer> core_player_;
    metadata::TrackInfoProvider& track_info_provider_;
    std::shared_ptr<std::atomic<bool>> alive_flag_{std::make_shared<std::atomic<bool>>(true)};
    int32_t metadata_listener_id_{0};
    int32_t metadata_failure_listener_id_{0};

    mutable std::mutex mutex_;
    TrackPlayerCallbacks callbacks_;
    std::optional<context_view::Entry> current_track_;
    std::optional<PendingStart> pending_start_;
    uint64_t pending_gen_{0};
    StartReason last_start_reason_{StartReason::PlayCommand};
    double playback_speed_{1.0};
    uint64_t pending_command_seq_{0};
    uint64_t command_seq_{0};
};

} // namespace spotify::player::rendering
