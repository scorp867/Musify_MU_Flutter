// ============================================================================
// 1:1 Replicated Spotify ContextPlayerImpl & Connect Bidirectional Hooks
// Sources (`liborbit-jni-spotify.so` arm64):
// - ContextPlayerImpl command/state dispatcher & Connect state sync
// - ELF FileDescriptorProto `player.proto` (`0x635f80`)
// - `transfer_state.proto` (`0x60c1c4`), `playback.proto` (`0x60a6c0`),
//   `session.proto` (`0x60ba78`), `queue.proto` (`0x60a8d4`),
//   `sleep_timer.proto` (`0x60be60`)
// - LocalPlaybackIntentContextPlayer (`0x1090200..0x10924a8`)
// - ConnectProxyPlayer (`vtable 0x162da80`: `setLocalActive` @ `0xdaa404`,
//   `becomeActive` @ `0xdaa144`, `becomeInactive` @ `0xdaaa2c`,
//   `updateRemotePlayerState` @ `0xdaaab4..0xdaaae8`, `pause` @ `0xda73a0`,
//   `&not_playing_locally` @ `0xdaa08c` / `0x449ae0`)
// - ConnectStateImpl::onClusterChanged (`0xdb6740..0xdb7060`)
// - ConnectManager::onClusterUpdate (`0xdb3260..0xdb329c`), adjustTimestamps (`0xdb28c0..0xdb2968`)
// - ConnectProxyPlayer::currentPlayerState (`0xda97a0..0xda97b4`), parseClusterProto (`0xdc7958..0xdc7d00`)
// - `player.arch = "3"` Dual-Chain Architecture (`0x10873e8`):
//   - Object A / Chain 1 (`0x108a878`, `0x10d7004`) -> Connect `[ConnectState + 0x378]` (`0xd94764`)
//   - Object B / Chain 2 (`0x108ad38`, `ExtendedMetadataDecorator` `0x10da59c -> 0x10dc214`) -> Esperanto (`0x11281d0`)
//   - Base `toPlayerState` (`0x10d77c0..0x10d8f80`), `queue_revision` hash (`0x10d8168..0x10d825c`)
//   - `ListPlayerConfig` (`0x127f480..0x127f4c8`: `full_load_clip_prev = 20`, `full_load_clip_next = 80`
//     -> `0x108a0c8` -> `ListState` @ `0x10abac4`)
// - Restrictions builder (`0xf85e5c`: `"not_paused"` @ `0xf84ebc`, `"not_supported_by_content_type"` @ `0xf852c4`,
//   `"already_set"` @ `0xf856f8`)
// - core-context-track-exts `max_fetch_batch_size = 100` (`0xf3d6c0..0xf3d6e4`)
// ============================================================================

#pragma once

#include <atomic>
#include <condition_variable>
#include <cstdint>
#include <deque>
#include <functional>
#include <future>
#include <memory>
#include <mutex>
#include <optional>
#include <string>
#include <thread>
#include <unordered_map>
#include <unordered_set>
#include <vector>

#include "../ContextProcessor.h"
#include "../ContextViewEntry.h"
#include "../ProtobufWireHelper.h"
#include "../metadata/TrackInfoProvider.h"
#include "../rendering/CosmosTrackPlayer.h"
#include "../rendering/TrackPlayer.h"
#include "ContextResolveClient.h"
#include "RemotePlaybackDelegate.h"
#include "RestrictionsEngine.h"
#include "StateEmitter.h"

namespace spotify::player {

/// Single source of truth for whether `ContextPlayerImpl` is driving local audio
/// rendering (`kLocal`) or mirroring a remote Spotify Connect cluster's active
/// `PlayerState` into Dart UI streams (`kRemoteMirrored`).
enum class PlaybackOrigin : uint8_t {
    kLocal = 0,
    kRemoteMirrored = 1,
};

enum class EsperantoResponseError : int32_t {
    Ok = 0,
    Restricted = 1,
    Ignoring = 2,
    Failed = 3,
};

struct EsperantoCommandResult {
    bool ok{false};
    bool command_accepted{false};
    std::vector<uint8_t> payload;
    std::string error_message;
};

using AsyncCommandCallback = std::function<void(EsperantoCommandResult)>;

/// 1:1 replica of spotify.player.esperanto.proto.ContextPlayer / ContextPlayerImpl
/// Command dispatcher and session/queue orchestrator in liborbit-jni-spotify.so.
/// Delegates all local audio playback rendering to `rendering::TrackPlayer` (`RoutingTrackPlayer`),
/// and delegates outbound remote player commands to `IRemotePlaybackDelegate` when a remote
/// Spotify Connect device is active and `CommandOptions.only_for_local_device` is false.
class ContextPlayerImpl {
public:
    /// Exhaustive session playback state machine replacing loose booleans
    /// (`is_playing_`, `is_paused_`, `is_buffering_`).
    enum class SessionPlaybackPhase : uint8_t {
        Idle = 0,
        BufferingPlay = 1,
        BufferingPaused = 2,
        Playing = 3,
        Paused = 4,
        Halted = 5
    };

    /// Exhaustive session repeat mode replacing loose booleans
    /// (`repeating_context_`, `repeating_track_`).
    enum class SessionRepeatMode : uint8_t {
        Off = 0,
        Context = 1,
        Track = 2
    };

    /// Exhaustive sleep timer mode matching `es_set_sleep_timer_request.proto`
    /// and `spotify.player.proto.transfer.SleepTimer`.
    enum class SleepTimerMode : uint8_t {
        kOff = 0,
        kDuration = 1,
        kEndOfTrack = 2
    };

    struct SleepTimerState {
        SleepTimerMode mode{SleepTimerMode::kOff};
        int64_t expires_at_ms{0};
    };

    /// 1:1 with `liborbit-jni-spotify.so` `video_switch_node.proto` & `video_persistence_state.proto`.
    enum class PersistedMediaType : uint8_t {
        kUnknown = 0,
        kAudio = 1,
        kVideo = 2,
    };

    enum class VideoContextType : uint8_t {
        kNone = 1,
        kIsVideoFirst = 2,
        kPlaylistVideoToggle = 3,
        kIsSingleTrackVideoContent = 4,
    };

    struct VideoSwitchNode {
        bool switched_to_audio{false};
        PersistedMediaType persisted_media_type{PersistedMediaType::kUnknown};
    };

    struct MusicVideoNode {
        std::string video_gid;
        std::string associated_audio;
        std::string associated_video;
        std::string switched_to_track;
        std::string original_track_uri;
        std::string original_track_uid;
        std::string original_manifest_id;
        std::string original_media_type;
        bool unmapped_switched_to_audio{false};
        bool did_query{false};
        bool did_transitionmap_query{false};
        bool audio_is_filtered{false};
        bool video_is_filtered{false};
    };

    struct VideoPersistenceState {
        PersistedMediaType current_media_type{PersistedMediaType::kAudio};
        VideoContextType video_context_type{VideoContextType::kNone};
    };

    /// Policy gates corresponding to `[x20 + 472]` (mixed_video_enabled) and
    /// `[x20 + 456]` (video_network_available) in `liborbit-jni-spotify.so` `0x0e62ed8`.
    struct VideoPolicyState {
        bool mixed_video_enabled{true};
        bool video_network_available{true};
    };

    /// Callback invoked when ContextPlayerState changes, sending protobuf-encoded bytes
    using StateChangedCallback = std::function<void(const uint8_t* data, size_t len)>;

    /// Callback invoked when the Queue changes, sending protobuf-encoded bytes
    using QueueChangedCallback = std::function<void(const uint8_t* data, size_t len)>;

    /// Callback invoked when an error occurs
    using ErrorCallback = std::function<void(const std::string& error_code, const std::string& message)>;

    /// Provider queried during state emission to stamp authoritative audio quality telemetry.
    using PlaybackQualityProvider = std::function<PlaybackQualityData()>;

    /// `liborbit-jni-spotify.so` `player.arch = "3"` (`core-list-player`) full-load clip limits:
    /// - `ListPlayerConfig` @ `0x127f4b0` (`full_load_clip_prev_item_limit = 0x14` = 20)
    /// - `ListPlayerConfig` @ `0x127f4c8` (`full_load_clip_next_item_limit = 0x50` = 80)
    /// - Copied via `0x108a0c8` (`ldr q0, [x26, #0x100]`) -> `ListState` (`0x10abac4`).
    static constexpr size_t kConnectMaxPrevTracks = 20;
    static constexpr size_t kConnectMaxNextTracks = 80;

    /// Owning snapshot of local player state formatted for Connect PutState translation.
    struct ConnectPlayerSnapshot {
        int64_t timestamp_ms{0};
        std::string context_uri;
        std::string context_url;
        std::string playback_id;
        std::string session_id;
        std::string session_command_id;
        std::string interaction_id;
        std::string page_instance_id;
        std::string last_command_sent_by_device_id;
        uint32_t last_command_message_id{0};
        uint64_t queue_revision{1};

        SessionPlaybackPhase playback_phase{SessionPlaybackPhase::Idle};
        SessionRepeatMode repeat_mode{SessionRepeatMode::Off};
        bool shuffling{false};
        double playback_speed{1.0};
        bool has_playback_speed_override{false};
        int64_t position_ms{0};
        int64_t duration_ms{0};
        uint32_t page_index{0};
        int32_t track_index{0};

        std::optional<context_view::Entry> current_track;
        std::vector<context_view::Entry> prev_tracks;
        std::vector<context_view::Entry> next_tracks;
        std::vector<uint8_t> restrictions_bytes;
        PlayOriginData play_origin;
        std::unordered_map<std::string, std::string> context_metadata;
        std::unordered_map<std::string, std::string> page_metadata;
        std::unordered_map<std::string, std::string> modes;
        std::vector<std::string> signals;
        SleepTimerState sleep_timer;
        PlaybackQualityData playback_quality;
        bool has_player_state{false};
    };

    class PlayerStateListener {
    public:
        virtual ~PlayerStateListener() = default;
        virtual void on_player_state_changed(
            const ConnectPlayerSnapshot& snapshot,
            bool track_changed) = 0;
    };

    explicit ContextPlayerImpl(
        std::shared_ptr<rendering::TrackPlayer> track_player = nullptr,
        metadata::TrackInfoProvider* track_info_provider = nullptr);
    ~ContextPlayerImpl();

    ContextPlayerImpl(const ContextPlayerImpl&) = delete;
    ContextPlayerImpl& operator=(const ContextPlayerImpl&) = delete;
    ContextPlayerImpl(ContextPlayerImpl&&) = delete;
    ContextPlayerImpl& operator=(ContextPlayerImpl&&) = delete;

    void set_track_player(std::shared_ptr<rendering::TrackPlayer> track_player);
    [[nodiscard]] std::shared_ptr<rendering::TrackPlayer> get_track_player() const;

    void set_cosmos_track_player(std::shared_ptr<rendering::CosmosTrackPlayer> cosmos_player);
    [[nodiscard]] std::shared_ptr<rendering::CosmosTrackPlayer> get_cosmos_track_player() const;

    /// Updates mixed-video audio-only policy (`[x20 + 472]`) and video network gate (`[x20 + 456]`).
    /// If an active local track's classification changes as a result, triggers `RoutingTrackPlayer` handover.
    void set_video_policy(bool mixed_video_enabled, bool video_network_available);
    [[nodiscard]] VideoPolicyState get_video_policy() const;

    /// Updates runtime video config (`audio.episode.speed`, `video.subtitles`, `video.subtitles_cc`)
    /// and forwards a `CONFIG` command to `CosmosTrackPlayer`.
    void set_video_config(float playback_speed, const std::string& subtitle_lang, bool closed_captions);

    /// 1:1 Spotify native track classifier (`liborbit-jni-spotify.so` @ `0x0e62ed8`).
    /// Returns `"audio"`, `"video"`, or `""` for non-classifiable sentinel entries (`spotify:meta:null`).
    [[nodiscard]] std::string classify_track_player(const context_view::Entry& track) const;

    [[nodiscard]] VideoSwitchNode get_video_switch_node() const;
    [[nodiscard]] MusicVideoNode get_music_video_node() const;
    [[nodiscard]] VideoPersistenceState get_video_persistence_state() const;

    /// Callback registration
    void set_state_changed_callback(StateChangedCallback cb);
    void set_queue_changed_callback(QueueChangedCallback cb);
    void set_error_callback(ErrorCallback cb);
    void set_playback_quality_provider(PlaybackQualityProvider provider);

    /// Connect subsystem bidirectional hooks (listener/delegate must outlive registration
    /// or detach before destruction).
    void add_player_state_listener(PlayerStateListener* listener);
    void remove_player_state_listener(PlayerStateListener* listener);
    [[nodiscard]] ConnectPlayerSnapshot snapshot_for_connect() const;
    bool apply_connect_remote_command(
        const std::string& endpoint,
        const std::string& command_json,
        const std::string& sent_by_device_id,
        uint32_t message_id,
        uint32_t target_alias_id = 0);
    void set_session_command_id(const std::string& command_id);

    /// Frozen Wave 1/Wave 2 remote playback mirroring and delegation contract (#47 sec 3)
    void set_remote_playback_delegate(IRemotePlaybackDelegate* delegate);
    void apply_remote_mirrored_state(const MirroredRemotePlaybackState& state);
    void clear_remote_mirrored_state();
    void clear_remote_mirrored_state_async();
    void pause_for_remote_takeover();

    /// Dynamic spclient base URL forwarded to owned ContextResolveClient
    void set_spclient_base_url(const std::string& url);
    [[nodiscard]] std::string spclient_base_url() const;

    /// Current playback origin SSOT (`kLocal` vs `kRemoteMirrored`)
    [[nodiscard]] PlaybackOrigin playback_origin() const;

    /// Current sleep timer state
    [[nodiscard]] SleepTimerState sleep_timer_state() const;

    /// Main Esperanto RPC command dispatcher matching Spotify method routing
    bool handle_command(const std::string& method, const uint8_t* payload, size_t payload_len);

    /// Async non-blocking Esperanto command dispatcher executed serially on the ContextPlayer actor.
    void submit_command_async(std::string method,
                              std::vector<uint8_t> payload,
                              AsyncCommandCallback on_complete);

    /// Synchronously executes an Esperanto command on the actor and returns serialized ResponseWithReasons
    /// or SessionResponse payload bytes.
    [[nodiscard]] EsperantoCommandResult handle_command_with_result(
        const std::string& method, const uint8_t* payload, size_t payload_len);

    /// Handles Android AUDIO_BECOMING_NOISY safely via the serialized actor without touching remote playback.
    void notify_becoming_noisy();

    /// Stops internal worker threads and detaches player callbacks deterministically.
    void shutdown();

    /// 1:1 Spotify command entry points
    bool play(const uint8_t* payload, size_t len);
    bool pause();
    bool resume();
    bool seek_to(int64_t position_ms);
    bool seek_to(const uint8_t* payload, size_t len);
    bool skip_next(const uint8_t* payload = nullptr, size_t len = 0);
    bool skip_prev(const uint8_t* payload = nullptr, size_t len = 0);

    bool set_options(const uint8_t* payload, size_t len);
    bool set_shuffling_context(const uint8_t* payload, size_t len);
    bool set_repeating_context(const uint8_t* payload, size_t len);
    bool set_repeating_track(const uint8_t* payload, size_t len);

    void set_shuffling_context(bool shuffling);
    void set_repeating_context(bool repeating);
    void set_repeating_track(bool repeating);

    bool add_to_queue(const uint8_t* payload, size_t len);
    bool set_queue(const uint8_t* payload, size_t len);
    bool play_as_next_in_queue(const uint8_t* payload, size_t len);

    bool stop();
    bool prepare_play(const uint8_t* payload, size_t len);
    bool play_prepared(const uint8_t* payload, size_t len);

    bool update_context(const uint8_t* payload, size_t len);
    bool update_track(const uint8_t* payload, size_t len);
    bool update_page(const uint8_t* payload, size_t len);
    bool update_view_uri(const uint8_t* payload, size_t len);

    bool signal(const uint8_t* payload, size_t len);
    bool set_sleep_timer(const uint8_t* payload, size_t len);
    bool delete_session(const uint8_t* payload, size_t len);

    /// ContextPlayerImpl.advanceToNextTrack - called on TrackPlayer AdvanceCallback
    void advance_to_next_track(rendering::AdvanceReason reason = rendering::AdvanceReason::EndOfTrack);

    /// State and Queue query methods returning cached binary protobuf bytes
    [[nodiscard]] const uint8_t* get_state(size_t* out_len) const;
    [[nodiscard]] std::vector<uint8_t> get_state() const;
    [[nodiscard]] const uint8_t* get_queue(size_t* out_len) const;
    [[nodiscard]] std::vector<uint8_t> get_queue() const;
    [[nodiscard]] std::string get_error() const;

    /// Direct access to owned ContextProcessor
    [[nodiscard]] ContextProcessor& get_context_processor() noexcept { return context_processor_; }
    [[nodiscard]] const ContextProcessor& get_context_processor() const noexcept { return context_processor_; }

    /// Direct access to RestrictionsEngine
    [[nodiscard]] RestrictionsEngine& get_restrictions_engine() noexcept { return restrictions_engine_; }
    [[nodiscard]] const RestrictionsEngine& get_restrictions_engine() const noexcept { return restrictions_engine_; }

    /// Direct access to ContextResolveClient
    [[nodiscard]] ContextResolveClient& get_context_resolve_client() noexcept {
        return context_resolve_client_;
    }
    [[nodiscard]] const ContextResolveClient& get_context_resolve_client() const noexcept {
        return context_resolve_client_;
    }

private:
    static constexpr bool is_phase_playing(SessionPlaybackPhase phase) noexcept {
        return phase == SessionPlaybackPhase::Playing ||
               phase == SessionPlaybackPhase::BufferingPlay;
    }

    static constexpr bool is_phase_paused(SessionPlaybackPhase phase) noexcept {
        return phase == SessionPlaybackPhase::Paused ||
               phase == SessionPlaybackPhase::BufferingPaused;
    }

    static constexpr bool is_phase_buffering(SessionPlaybackPhase phase) noexcept {
        return phase == SessionPlaybackPhase::BufferingPlay ||
               phase == SessionPlaybackPhase::BufferingPaused;
    }

    static SessionPlaybackPhase map_track_player_state_to_phase(
        const rendering::TrackPlayerState& state) noexcept;
    void apply_repeat_overrides_locked(
        std::optional<bool> repeating_context,
        std::optional<bool> repeating_track) noexcept;
    void begin_track_transition_locked(
        const context_view::Entry& track,
        SessionPlaybackPhase initial_phase);
    void transition_to_local_locked() noexcept;

    bool skip_next_impl(bool override_restrictions, const context_view::Entry& target_track);
    bool skip_prev_impl(
        bool override_restrictions,
        bool allow_seeking,
        const context_view::Entry& target_track);
    bool apply_signal_value(const std::string& signal_id, const std::string& parameters);
    void apply_sleep_timer_state(const SleepTimerState& next_timer);
    void ensure_sleep_timer_thread_locked();
    void stop_sleep_timer_thread();
    void sleep_timer_worker_loop();

    struct OutboundForwardOutcome {
        bool intercepted{false};
        bool ok{false};
    };

    OutboundForwardOutcome try_forward_remote_command(
        const std::string& method_name,
        const uint8_t* payload,
        size_t payload_len);

    bool handle_connect_transfer_command(
        const json::JsonValue& parsed,
        const std::string& sent_by_device_id,
        uint32_t message_id,
        uint32_t target_alias_id);

    void bind_track_player_callbacks(const std::shared_ptr<rendering::TrackPlayer>& tp);
    void on_track_player_state_changed(const rendering::TrackPlayerState& state);
    void on_track_metadata_resolved(const std::string& uri, const metadata::TrackInfo& info);
    void on_tracks_metadata_resolved(
        const std::vector<std::pair<std::string, metadata::TrackInfo>>& updates);
    void on_track_player_error(int32_t code, const std::string& message);

    struct TrackPlayerSnapshot {
        bool has_track{false};
        std::optional<context_view::Entry> track;
        rendering::TrackPlayerState state;
    };

    [[nodiscard]] TrackPlayerSnapshot snapshot_track_player_unlocked() const;
    void invalidate_next_track_unlocked() const;

    void start_actor_thread();
    void stop_actor_thread();
    void actor_worker_loop();
    void post_actor_task(std::function<void()> task, std::function<void()> on_cancel = {});
    void run_on_actor_sync(std::function<void()> task);

    [[nodiscard]] EsperantoCommandResult handle_command_actor(
        const std::string& method, const uint8_t* payload, size_t payload_len);
    [[nodiscard]] EsperantoCommandResult make_response_result(
        bool command_accepted,
        EsperantoResponseError err,
        const std::string& reasons) const;
    [[nodiscard]] EsperantoCommandResult make_session_response_result(
        const std::string& session_id) const;

    bool play_actor(const uint8_t* payload, size_t len);
    EsperantoResponseError pause_actor(std::string& out_reason);
    bool resume_actor(std::string& out_reason);
    bool seek_to_actor(int64_t position_ms);
    bool seek_to_payload_actor(const uint8_t* payload, size_t len, std::string& out_reason);
    EsperantoResponseError skip_next_impl_actor(
        bool override_restrictions,
        const context_view::Entry& target_track,
        std::string& out_reason);
    EsperantoResponseError skip_prev_impl_actor(
        bool override_restrictions,
        bool allow_seeking,
        const context_view::Entry& target_track,
        std::string& out_reason);
    EsperantoResponseError add_to_queue_actor(
        const uint8_t* payload, size_t len, std::string& out_reason);
    EsperantoResponseError set_queue_actor(
        const uint8_t* payload, size_t len, std::string& out_reason);
    EsperantoResponseError play_as_next_in_queue_actor(
        const uint8_t* payload, size_t len, std::string& out_reason);
    EsperantoResponseError stop_actor(std::string& out_reason);
    void clear_remote_mirrored_state_actor();
    bool prepare_play_actor(const uint8_t* payload, size_t len);
    EsperantoResponseError play_prepared_actor(
        const uint8_t* payload, size_t len, std::string& out_reason);
    void set_shuffling_context_actor(bool shuffling);
    void set_repeating_context_actor(bool repeating);
    void set_repeating_track_actor(bool repeating);
    bool set_options_actor(const uint8_t* payload, size_t len);
    bool update_context_actor(const uint8_t* payload, size_t len);
    bool update_track_actor(const uint8_t* payload, size_t len);
    bool update_page_actor(const uint8_t* payload, size_t len);
    bool update_view_uri_actor(const uint8_t* payload, size_t len);
    bool signal_actor(const uint8_t* payload, size_t len);
    bool set_sleep_timer_actor(const uint8_t* payload, size_t len);
    bool delete_session_actor(const uint8_t* payload, size_t len);

    void advance_to_next_track_actor(rendering::AdvanceReason reason,
                                     uint64_t event_command_seq = 0);
    void on_track_player_state_changed_actor(const rendering::TrackPlayerState& state);
    void on_tracks_metadata_resolved_actor(
        const std::vector<std::pair<std::string, metadata::TrackInfo>>& updates);
    void on_track_player_error_actor(int32_t code,
                                     const std::string& message,
                                     uint64_t event_command_seq = 0);
    void handle_sleep_timer_expired_actor(int64_t target_ms);

    [[nodiscard]] std::vector<std::string> evaluate_disallow_reasons_locked(
        uint32_t restrictions_field_number) const;

    void emit_state_locked(bool sync_player_position = true,
                           const TrackPlayerSnapshot* player_snap = nullptr);
    void emit_queue_locked();
    void update_position_and_duration_locked(bool sync_position = true,
                                             const TrackPlayerSnapshot* player_snap = nullptr);
    void bump_queue_revision_locked() noexcept;
    static bool apply_track_info_locked(
        context_view::Entry& track,
        const metadata::TrackInfo& info);

    [[nodiscard]] std::string classify_track_player_locked(const context_view::Entry& track) const;
    void classify_and_stamp_track_locked(context_view::Entry& track) const;
    [[nodiscard]] std::optional<rendering::VideoStartContext> build_video_start_context_locked(
        const context_view::Entry& track,
        std::string_view start_reason_override = {}) const;
    void evaluate_video_signals_and_restrictions_locked(
        std::vector<std::string>& out_signals,
        std::unordered_map<std::string, std::vector<std::string>>& out_disallow_signals) const;
    bool handle_video_switch_signal(bool switch_to_video);

    struct PendingMetadataRequest {
        std::string uri;
        network::AcquisitionIntent intent{network::AcquisitionIntent::BackgroundPrefetch};
    };

    bool decorate_entry_locked(
        context_view::Entry& entry,
        network::AcquisitionIntent intent,
        std::unordered_set<std::string>& seen_uris,
        std::vector<PendingMetadataRequest>& out_misses);
    void decorate_mirrored_state_locked(std::vector<PendingMetadataRequest>& out_misses);
    void decorate_local_queue_locked(std::vector<PendingMetadataRequest>& out_misses);
    void dispatch_metadata_requests(const std::vector<PendingMetadataRequest>& requests) const;

    struct ConnectDispatchBundle {
        std::vector<PlayerStateListener*> listeners;
        ConnectPlayerSnapshot snapshot;
        bool track_changed{false};
    };

    void capture_connect_dispatch_locked(ConnectDispatchBundle& out);
    static void dispatch_connect_listeners(const ConnectDispatchBundle& bundle);

    mutable std::mutex mutex_;

    std::shared_ptr<rendering::TrackPlayer> track_player_;
    std::shared_ptr<rendering::CosmosTrackPlayer> cosmos_track_player_;
    metadata::TrackInfoProvider* track_info_provider_{nullptr};
    int32_t metadata_listener_id_{0};
    std::shared_ptr<std::atomic<bool>> alive_flag_{std::make_shared<std::atomic<bool>>(true)};
    ContextProcessor context_processor_;
    RestrictionsEngine restrictions_engine_;
    ContextResolveClient context_resolve_client_;

    PlaybackOrigin origin_{PlaybackOrigin::kLocal};
    bool paused_for_remote_takeover_{false};
    IRemotePlaybackDelegate* remote_delegate_{nullptr};
    MirroredRemotePlaybackState mirrored_state_;

    std::string context_uri_;
    std::string context_url_;
    std::unordered_map<std::string, std::string> context_metadata_;
    std::unordered_map<std::string, std::string> page_metadata_;
    PlayOriginData play_origin_;

    SessionPlaybackPhase playback_phase_{SessionPlaybackPhase::Idle};
    SessionRepeatMode repeat_mode_{SessionRepeatMode::Off};
    bool shuffling_{false};
    double playback_speed_{1.0};

    int64_t position_ms_{0};
    int64_t duration_ms_{0};
    uint64_t command_seq_{1};
    int64_t last_connect_emitted_position_ms_{-1};
    int64_t last_connect_emitted_timestamp_ms_{0};

    std::optional<context_view::Entry> current_track_;
    std::vector<context_view::Entry> user_queue_;
    std::optional<std::vector<context_view::Entry>> explicit_prev_tracks_;
    uint64_t queue_revision_{1};
    uint64_t queue_mutation_counter_{0};

    std::string playback_id_;
    std::string last_emitted_playback_id_;
    std::string session_id_;
    std::string session_interaction_id_;
    std::string session_page_instance_id_;
    std::string session_command_id_;
    std::string last_command_sent_by_device_id_;
    uint32_t last_command_message_id_{0};
    uint32_t last_command_target_alias_id_{0};
    std::string view_uri_;
    std::vector<std::string> signals_;
    std::unordered_map<std::string, std::string> modes_;
    std::string last_error_;

    VideoPolicyState video_policy_;
    VideoSwitchNode video_switch_node_;
    MusicVideoNode music_video_node_;
    VideoPersistenceState video_persistence_state_;

    SleepTimerState sleep_timer_;
    std::mutex sleep_timer_mutex_;
    SleepTimerState sleep_timer_mirror_;
    std::condition_variable sleep_timer_cv_;
    bool sleep_timer_stop_{false};
    uint64_t sleep_timer_epoch_{0};
    std::thread sleep_timer_thread_;

    struct ActorQueueItem {
        std::function<void()> run;
        std::function<void()> on_cancel;
    };
    std::mutex actor_mutex_;
    std::condition_variable actor_cv_;
    std::deque<ActorQueueItem> actor_queue_;
    bool actor_stop_{false};
    std::thread actor_thread_;
    std::atomic<std::thread::id> actor_thread_id_{};

    std::vector<uint8_t> cached_state_bytes_;
    std::vector<uint8_t> cached_queue_bytes_;
    ConnectPlayerSnapshot latest_connect_snapshot_;

    StateChangedCallback state_changed_callback_;
    QueueChangedCallback queue_changed_callback_;
    ErrorCallback error_callback_;
    PlaybackQualityProvider playback_quality_provider_;
    std::vector<PlayerStateListener*> player_state_listeners_;
};

}  // namespace spotify::player
