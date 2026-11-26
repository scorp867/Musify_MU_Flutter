// ============================================================================
// 1:1 Replicated Spotify Native CosmosTrackPlayer (`sp://videoplayer/v1`)
// Sources (`liborbit-jni-spotify.so` arm64):
// - `CosmosTrackPlayer` vtable @ `0x1648448`, inner vtable @ `0x1648508`
// - Instantiated in `PlayerRenderingSetupImpl` @ `0x0f4a37c..0x0f4a3c8`
//   bound to Cosmos route `sp://videoplayer/v1` (`0x3a26db` @ `0x0f4a3b0`)
// - `canPlay` @ `0x0f4e018` (`track.metadata["track_player"] == "video"`)
// - `@SUB sp://videoplayer/v1/commands` @ `0x0f4a650`
// - `@POST sp://videoplayer/v1/state` @ `0x0f4b15c` (`tps0`/`ips0` 17 fields)
// - `@POST sp://videoplayer/v1/advance` @ `0x0f4aeb8` (`lsg1`/`jsg1`, `koe1` 13 tokens)
// - `@POST sp://videoplayer/v1/error` @ `0x0f4b4c8` (`uns0`/`sns0`)
// - `@POST sp://videoplayer/v1/event` @ `0x0f4b4a0` (no-op `ret` @ `0x0f4b4c4`)
// ============================================================================

#pragma once

#include "../player/StateEmitter.h"
#include "TrackPlayer.h"

#include <cstdint>
#include <functional>
#include <mutex>
#include <optional>
#include <string>
#include <string_view>
#include <vector>

namespace spotify::player::rendering {

/// Exact `spotify.player.esperanto.proto.ContextPlayerError.ErrorCode` values
/// mapped by `CosmosTrackPlayer::postError` (matching `es_context_player_error.proto`).
enum class VideoContextPlayerErrorCode : int32_t {
    PlaybackStuck = 1,
    OneTrackUnplayable = 19,
    VideoPlaybackError = 24,
    VideoGeographicallyRestricted = 25,
    VideoUnsupportedPlatformVersion = 26,
    VideoUnsupportedClientVersion = 27,
    VideoUnsupportedKeySystem = 28,
    VideoManifestDeleted = 29,
    VideoCountryRestricted = 30,
    VideoUnavailable = 31,
    VideoCatalogueRestricted = 32,
    Timeout = 34,
};

struct VideoPlayerConfig {
    double playback_speed{1.0};
    std::string subtitle_language;
    bool closed_captions{false};
};

struct VideoPlayerOptions {
    bool shuffling_context{false};
    bool repeating_context{false};
    bool repeating_track{false};
};

struct VideoMarker {
    std::string name;
    std::optional<int32_t> alignment;
    std::optional<int32_t> offset;
    std::optional<int32_t> period;
};

struct VideoStartContext {
    std::string playback_id;
    std::string context_uri;
    std::string session_id;
    PlayOriginData play_origin;
    VideoPlayerOptions player_options;
    std::vector<context_view::Entry> future_tracks;
    bool client_offline{false};
    bool system_initiated{false};
    std::string start_reason_override;
    std::optional<int64_t> end_position_ms;
    std::optional<int64_t> stop_position_ms;
    bool is_list_player{false};
    bool automatically_sync_to_live_head{true};
};

struct VideoTelemetrySnapshot {
    int64_t timestamp_ms{0};
    std::string playback_id;
    std::string session_id;
    int64_t position_ms{0};
    int64_t duration_ms{0};
    std::optional<int64_t> former_position_ms;
    double playback_speed{1.0};
    bool is_buffering{false};
    bool is_paused{false};
    bool is_video_on{false};
    bool is_background{false};
    bool is_picture_in_picture{false};
    std::optional<int32_t> audio_bitrate;
    std::vector<int32_t> available_audio_bitrates;
    std::string marker_name;
    std::string video_surface;
    std::string streaming_type;
    std::string playback_stack;
};

/// 1:1 replica of `liborbit-jni-spotify.so` `CosmosTrackPlayer` (`0x1648448`):
/// Bridges native `ContextPlayer` / `RoutingTrackPlayer` to the Dart Betamax video engine
/// over `sp://videoplayer/v1/{commands,state,advance,error,event}`.
class CosmosTrackPlayer final : public TrackPlayer {
public:
    using CommandSink = std::function<void(const std::string& json_utf8)>;

    CosmosTrackPlayer() = default;
    ~CosmosTrackPlayer() override = default;

    CosmosTrackPlayer(const CosmosTrackPlayer&) = delete;
    CosmosTrackPlayer& operator=(const CosmosTrackPlayer&) = delete;

    // --- Command Sink & Subscription Lifecycle (`sp://videoplayer/v1/commands`) ---

    void setCommandSink(CommandSink sink);

    /// Triggers initial subscription handshake from Dart (emits `SUBSCRIBED` command
    /// carrying current `config`, plus any active track `START` command if playback
    /// started prior to subscription).
    void subscribe();

    /// Supplies contextual metadata for the next `start()` / `advance()` invocation.
    void setNextStartContext(VideoStartContext context);

    /// Updates runtime video config and emits `CONFIG` command JSON.
    void setConfig(const VideoPlayerConfig& config);
    [[nodiscard]] VideoPlayerConfig getConfig() const;

    /// Emits `SET_STOP_POSITION` command JSON.
    void setStopPosition(std::optional<int64_t> stop_position_ms);

    /// Emits `SET_MARKERS` command JSON.
    void setMarkers(std::optional<int64_t> boundary_start_ms,
                    std::optional<int64_t> boundary_end_ms,
                    const std::vector<VideoMarker>& markers);

    /// Emits `PREFETCH_TRACKS` command JSON.
    void prefetchTracks(const std::vector<context_view::Entry>& tracks);

    // --- Dart -> Native Ingestion (`sp://videoplayer/v1/{state,advance,error,event}`) ---

    /// POST `sp://videoplayer/v1/state` (17 exact `tps0`/`ips0` fields).
    /// Returns 0 on success, -1 on invalid JSON, -2 on `playback_id` mismatch.
    [[nodiscard]] int32_t postState(std::string_view json_utf8);

    /// POST `sp://videoplayer/v1/advance` (`lsg1`/`jsg1` + 13 `koe1` tokens).
    /// Returns 0 on success, -1 on invalid JSON/unknown reason, -2 on `playback_id` mismatch.
    [[nodiscard]] int32_t postAdvance(std::string_view json_utf8);

    /// POST `sp://videoplayer/v1/error` (`uns0`/`sns0`).
    /// Returns 0 on success, -1 on invalid JSON/missing type.
    [[nodiscard]] int32_t postError(std::string_view json_utf8);

    /// POST `sp://videoplayer/v1/event` (no-op matching native `ret` @ `0x0f4b4c4`).
    [[nodiscard]] int32_t postEvent(std::string_view json_utf8) const noexcept;

    [[nodiscard]] std::string getActivePlaybackId() const;
    [[nodiscard]] VideoTelemetrySnapshot getTelemetrySnapshot() const;

    // --- TrackPlayer Interface ---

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

    /// Helper: validates whether `token` is one of Spotify's exact 13 `koe1` unplayable reasons.
    [[nodiscard]] static bool isValidUnplayableReason(std::string_view token) noexcept;

    /// Helper: maps `sp://videoplayer/v1/error` `"type"` to `VideoContextPlayerErrorCode`.
    [[nodiscard]] static VideoContextPlayerErrorCode mapErrorTypeToCode(
        std::string_view error_type) noexcept;

private:
    void emitCommandJson(const std::string& json_payload, const CommandSink& sink) const;
    void emitStateChanged(const TrackPlayerState& snapshot,
                          const std::function<void(const TrackPlayerState&)>& cb) const;

    [[nodiscard]] std::string buildSubscribedJsonLocked() const;
    [[nodiscard]] std::string buildConfigJsonLocked() const;
    [[nodiscard]] std::string buildStartJsonLocked(const context_view::Entry& track,
                                                   StartReason reason,
                                                   int64_t start_position_ms,
                                                   bool start_paused,
                                                   const VideoStartContext& ctx) const;
    [[nodiscard]] std::string buildSimpleCommandJsonLocked(const char* type,
                                                           bool system_initiated) const;
    [[nodiscard]] std::string buildSeekToJsonLocked(int64_t position_ms,
                                                    bool system_initiated) const;
    [[nodiscard]] std::string buildSetStopPositionJsonLocked(
        std::optional<int64_t> stop_position_ms) const;
    [[nodiscard]] std::string buildSetMarkersJsonLocked(
        std::optional<int64_t> boundary_start_ms,
        std::optional<int64_t> boundary_end_ms,
        const std::vector<VideoMarker>& markers) const;
    [[nodiscard]] std::string buildPrefetchTracksJsonLocked(
        const std::vector<context_view::Entry>& tracks) const;

    [[nodiscard]] TrackPlayerState buildStateLocked() const noexcept;
    [[nodiscard]] int64_t extrapolatedPositionLocked(int64_t now_ms) const noexcept;
    [[nodiscard]] static int64_t nowEpochMs() noexcept;

    static int64_t extractDurationHintMs(const context_view::Entry& track) noexcept;
    static std::optional<int64_t> extractInt64Metadata(const context_view::Entry& track,
                                                       const char* key) noexcept;
    static const char* mapStartReasonToWireString(StartReason reason) noexcept;
    static std::string generateFallbackPlaybackId();

    mutable std::mutex mutex_;
    TrackPlayerCallbacks callbacks_;
    CommandSink command_sink_;
    bool subscribed_{false};
    std::string pending_start_json_;

    VideoPlayerConfig config_;
    std::optional<VideoStartContext> next_start_context_;
    std::optional<context_view::Entry> current_track_;
    std::string active_playback_id_;
    std::string active_context_uri_;
    std::string active_session_id_;
    bool is_list_player_{false};
    bool automatically_sync_to_live_head_{true};

    TrackPlayerPhase phase_{TrackPlayerPhase::Idle};
    StartReason last_start_reason_{StartReason::PlayCommand};
    VideoTelemetrySnapshot telemetry_;
};

}  // namespace spotify::player::rendering
