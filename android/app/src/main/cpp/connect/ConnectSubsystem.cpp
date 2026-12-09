// ============================================================================
// Replicated from liborbit-jni-spotify.so (ConnectSubsystem bidirectional
// engine orchestrator + IRemotePlaybackDelegate bridge):
// - Binary symbols / offsets (`liborbit-jni-spotify.so` arm64):
//   - DealerWebSocketClient (0xdb4d9c..0xdb50c0),
//   - ConnectStateClientImpl (0xdc1b80..0xdc6310),
//   - PutStateBackoff (0xdc5e8c..0xdc6310),
//   - VolumeThrottler (0xdca2d4..0xdca6fc),
//   - ConnectDevicesImpl (0xdac4e0..0xdbddaa),
//   - TransferManager (0xdf16e8..0xdf4cf8),
//   - GroupDataEnricher (0xd9f810..0xda1818),
//   - StateRestoreController (`LoadLastTransferBlob` @ 0xdb4758, 5000ms @ 0xdb9e10),
//   - LocalDeviceReporter (0xdc3b90..0xdc42bc, 0xdcf304..0xdd232c, 0xdedec0..0xdeffff),
//   - ConnectStateImpl::onClusterChanged (0xdb6740..0xdb7060, stale check 0xdb6984..0xdb69f4 -> 0xdf0074),
//   - ConnectProxyPlayer (0x162da80: becomeInactive @ 0xdaaa2c, updateRemotePlayerState @ 0xdaaab4),
//   - ConnectManager::sendPutState (0xdb2088..0xdb26f8), PutState race guard (0xdb2e84..0xdb3154),
//   - ConnectManager::onClusterUpdate (0xdb3260..0xdb329c), adjustTimestamps (0xdb28c0..0xdb2968),
//   - `player.arch = "3"` Dual-Chain Architecture (0x10873e8):
//     - Object A / Chain 1 (0x108a878) -> Connect `[ConnectState + 0x378]` (0xd94764),
//       base `toPlayerState` (0x10d77c0..0x10d8f80), `restrictions` (0xf85e5c),
//       `playback_quality` (0x10d7f00..0x10d8078),
//     - Object B / Chain 2 (0x108ad38, ExtendedMetadataDecorator 0x10da59c -> 0x10dc214) -> Esperanto (0x11281d0),
//   - `ListPlayerConfig` full-load clip limits (0x127f4b0: prev=20, 0x127f4c8: next=80 -> 0x108a0c8 -> ListState 0x10abac4),
//   - `spirc_version = "3.2.6"` (0xd92cb8), `metadata_map` (`debug_level`/`device_address_mask` @ 0xdb81d4..0xdb81fc),
//   - enable_player_state_stripping (0xdb232c..0xdb24dc, 0x3e0778, 0x341adf, 0x449e08, 0x449e20, 0x1582d50),
//   - encodeProvidedTrack (0xdc6bc0..0xdc6c94), ListPlayer delimiter metadata (0xe61068..0xe61560),
//   - EsRestrictions wire contract (0x175be00, 0x1765f00, 0x178d200; EsRestrictions$Restrictions.java:23-55),
//   - ConnectApiImpl outbound remote command forward (0xda66f0..0xda96ac).
// - Esperanto service contracts:
//   - ConnectService (.so @ 0x3a20cd), ConnectVolumeService (.so @ 0x343b80),
//     DodoService (.so @ 0x36a9f8)
// - Java / Esperanto counterparts:
//   - com/spotify/core/corefullimpl/NativeFullAuthenticatedScopeImpl.java
//   - p199p/s77.java, p199p/c8k.java, p199p/C2086nd.java, p199p/a0f1.java, p199p/lw51.java
// ============================================================================

#include "ConnectSubsystem.h"

#include <algorithm>
#include <charconv>
#include <cstdio>
#include <utility>

#include "../network/NativeLog.h"
#include "../player/SpotifyPlaybackPolicy.h"
#include "dealer/DealerMessageParser.h"
#include "dealer/WsCodec.h"

namespace spotify::connectstate {

namespace {

uint64_t current_epoch_ms() {
    const auto now = std::chrono::system_clock::now();
    return static_cast<uint64_t>(
        std::chrono::duration_cast<std::chrono::milliseconds>(now.time_since_epoch()).count());
}

bool is_active_playing_phase(player::ContextPlayerImpl::SessionPlaybackPhase phase) {
    return phase == player::ContextPlayerImpl::SessionPlaybackPhase::Playing ||
           phase == player::ContextPlayerImpl::SessionPlaybackPhase::BufferingPlay;
}

/// Formats a bare IPv4 address with `/24` mask for `DeviceInfo.metadata_map["device_address_mask"]`
/// (`liborbit` `0x3e1070` @ `0xdb81d4..0xdb81fc`, e.g. `"192.168.1.21/24"`).
std::string format_device_address_mask(const std::string& public_ip) {
    if (public_ip.empty() || public_ip.find('/') != std::string::npos) {
        return public_ip;
    }
    if (public_ip.find('.') != std::string::npos && public_ip.find(':') == std::string::npos) {
        return public_ip + "/24";
    }
    return public_ip;
}

/// 1:1 with `liborbit-jni-spotify.so` `player.arch = "3"` Dual-Chain Architecture (`0x10873e8`):
/// Connect sits at `[ConnectState + 0x378]` (`0xd94764`) receiving Object A (`0x108a878`,
/// base `toPlayerState` `0x10d77c0..0x10d8f80` + Chain 1 ONLY — ZERO Chain 2
/// `ExtendedMetadataDecorator` UI display keys).
/// - `prev_tracks[i]` / `next_tracks[i]` (`0x10d8af8..0x10d8f78`): exact 5 base keys
///   (`requested_uri`, `context_uri`, `interaction_id`, `page_instance_id`, `provider`)
///   + `is_queued = "true"` ONLY when queued (`0x10d8b80: cbz w8`, never `"false"`).
/// - Active `track` (`0x10d7d38..0x10d7ea4`): exact 5 base keys (+ `is_queued` if queued)
///   PLUS 5 active-playback keys (`playback_speed` `%.6f`, `duration`, `position`,
///   `media.type`, `track_player`).
/// - `spotify:delimiter` (`0xe61068..0xe61560`): `uri = "spotify:delimiter"`,
///   `provider = "delimiter"`, `metadata = {"hidden": "true"}` (+ boundary keys when present).
ProvidedTrack build_base_provided_track(
    const player::context_view::Entry& entry,
    const player::ContextPlayerImpl::ConnectPlayerSnapshot& snapshot,
    bool is_active_track,
    int64_t active_duration_ms,
    int64_t active_position_ms,
    float active_playback_speed) {
    ProvidedTrack pt;
    pt.uid = entry.uid;
    if (player::ContextProcessor::is_delimiter(entry.uri)) {
        pt.uri = "spotify:delimiter";
        pt.provider =
            (!entry.provider.empty() && entry.provider != "context")
                ? entry.provider
                : "delimiter";
        pt.metadata["hidden"] = "true";
        for (const char* boundary_key : {
                 "is_boundary",
                 "actions.advancing_past_track",
                 "actions.skipping_next_past_track",
             }) {
            const auto it = entry.metadata.find(boundary_key);
            if (it != entry.metadata.end() && !it->second.empty()) {
                pt.metadata[boundary_key] = it->second;
            }
        }
        return pt;
    }

    auto pick_meta = [&entry](const char* key, const std::string& fallback) -> std::string {
        const auto it = entry.metadata.find(key);
        if (it != entry.metadata.end() && !it->second.empty()) {
            return it->second;
        }
        return fallback;
    };

    const auto it_queued = entry.metadata.find("is_queued");
    const bool is_queued =
        (entry.provider == "queue") ||
        (it_queued != entry.metadata.end() &&
         (it_queued->second == "true" || it_queued->second == "True"));
    std::string provider;
    if (is_queued) {
        provider = "queue";
    } else if (!entry.provider.empty()) {
        provider = entry.provider;
    } else {
        provider = "context";
    }

    pt.uri = entry.uri;
    pt.provider = provider;

    // Per-track base helper (`0x10d8af8..0x10d8d24`) + session/provider helper (`0x10d8d28..0x10d8f78`):
    const std::string requested_uri = pick_meta("requested_uri", entry.uri);
    if (!requested_uri.empty()) {
        pt.metadata["requested_uri"] = requested_uri;
    }
    const std::string ctx_uri = pick_meta("context_uri", snapshot.context_uri);
    if (!ctx_uri.empty()) {
        pt.metadata["context_uri"] = ctx_uri;
    }
    const std::string interaction_id = pick_meta("interaction_id", snapshot.interaction_id);
    if (!interaction_id.empty()) {
        pt.metadata["interaction_id"] = interaction_id;
    }
    const std::string page_instance_id = pick_meta("page_instance_id", snapshot.page_instance_id);
    if (!page_instance_id.empty()) {
        pt.metadata["page_instance_id"] = page_instance_id;
    }
    pt.metadata["provider"] = provider;
    if (is_queued) {
        // 0x10d8b80: cbz w8, 0x10d8b9c -> ONLY emitted when queued, NEVER "false".
        pt.metadata["is_queued"] = "true";
    }

    if (is_active_track) {
        // Active `track.metadata` extra 5 keys (`0x10d7d38..0x10d7ea4`):
        char speed_buf[32];
        std::snprintf(
            speed_buf,
            sizeof(speed_buf),
            "%.6f",
            static_cast<double>(active_playback_speed > 0.0f ? active_playback_speed : 1.0f));
        pt.metadata["playback_speed"] = speed_buf;

        if (active_duration_ms > 0) {
            pt.metadata["duration"] = std::to_string(active_duration_ms);
        } else {
            const std::string meta_dur = pick_meta("duration", {});
            if (!meta_dur.empty()) {
                pt.metadata["duration"] = meta_dur;
            }
        }
        pt.metadata["position"] = std::to_string(std::max<int64_t>(0, active_position_ms));

        const std::string media_type =
            pick_meta("media.type", "audio") == "video" ? "video" : "audio";
        pt.metadata["media.type"] = media_type;
        pt.metadata["track_player"] = media_type;
    }

    return pt;
}

[[nodiscard]] bool is_put_state_track_entry(const player::context_view::Entry& entry) noexcept {
    if (player::SpotifyPlaybackPolicy::is_spotify_song_entry(entry)) {
        return true;
    }
    if (player::ContextProcessor::is_delimiter(entry.uri)) {
        return !player::SpotifyPlaybackPolicy::is_vault_entry(entry) &&
               !player::SpotifyPlaybackPolicy::is_local_entry(entry);
    }
    return false;
}

[[nodiscard]] bool should_prevent_player_state_stripping(
    const player::ContextPlayerImpl::ConnectPlayerSnapshot& snapshot,
    const PlayerState& ps) noexcept {
    // 1:1 with liborbit ConnectManager::sendPutState stripping guards (0xdb232c..0xdb24dc):
    // Skip stripping when play_origin.feature_identifier == "com.spotify.service.dynamicplaylistsession"
    // (0x341adf), context_metadata has "lexicon_set_type" (0x449e08) or "context_patched" (0x449e20),
    // or next_tracks contains an "autoplay" track (0x1582d50 -> 0x341b0a).
    if (snapshot.play_origin.feature_identifier == "com.spotify.service.dynamicplaylistsession" ||
        snapshot.context_uri.find("dynamicplaylistsession") != std::string::npos) {
        return true;
    }
    if (snapshot.context_metadata.find("lexicon_set_type") != snapshot.context_metadata.end() ||
        snapshot.context_metadata.find("context_patched") != snapshot.context_metadata.end() ||
        snapshot.page_metadata.find("context_patched") != snapshot.page_metadata.end()) {
        return true;
    }
    for (const auto& track : ps.next_tracks) {
        if (track.provider == "autoplay") {
            return true;
        }
    }
    return false;
}

player::context_view::Entry from_provided_track(const ProvidedTrack& pt) {
    player::context_view::Entry entry;
    entry.type = player::ContextProcessor::is_delimiter(pt.uri)
                     ? player::context_view::EntryType::DELIMITER
                     : player::context_view::EntryType::TRACK;
    entry.uri = pt.uri;
    entry.uid = pt.uid;
    entry.provider = pt.provider;
    entry.metadata = pt.metadata;
    if (!pt.album_uri.empty()) {
        const auto it = entry.metadata.find("album_uri");
        if (it == entry.metadata.end() || it->second.empty()) {
            entry.metadata["album_uri"] = pt.album_uri;
        }
    }
    if (!pt.artist_uri.empty()) {
        const auto it = entry.metadata.find("artist_uri");
        if (it == entry.metadata.end() || it->second.empty()) {
            entry.metadata["artist_uri"] = pt.artist_uri;
        }
    }
    return entry;
}

uint64_t parse_uint64_strict(std::string_view text) noexcept {
    if (text.empty()) {
        return 0;
    }
    uint64_t val = 0;
    const auto res = std::from_chars(text.data(), text.data() + text.size(), val);
    if (res.ec != std::errc{} || res.ptr != text.data() + text.size()) {
        return 0;
    }
    return val;
}

std::string default_platform_for_device_type(DeviceType device_type) {
    switch (device_type) {
        case DeviceType::SMARTPHONE:
        case DeviceType::TABLET:
        case DeviceType::CHROMEBOOK:
        case DeviceType::AUTOMOBILE:
        case DeviceType::SMARTWATCH:
            return "Android";
        case DeviceType::COMPUTER:
            return "Desktop";
        default:
            return "Android";
    }
}

bool is_http_or_https_url(std::string_view url) {
    return url.rfind("https://", 0) == 0 || url.rfind("http://", 0) == 0;
}

bool is_ws_or_wss_url(std::string_view url) {
    return url.rfind("wss://", 0) == 0 || url.rfind("ws://", 0) == 0;
}

std::string ensure_command_json_has_endpoint(
    std::string_view endpoint,
    std::string_view payload_json) {
    if (payload_json.empty()) {
        return "{\"endpoint\":\"" + json::json_escape(endpoint) + "\"}";
    }
    const auto parsed = json::parse_json(payload_json);
    if (parsed.has_value() && parsed->is_object()) {
        if (parsed->find("endpoint") != nullptr) {
            return std::string(payload_json);
        }
        json::JsonValue enriched = *parsed;
        json::JsonValue ep_val;
        ep_val.type = json::JsonValue::Type::kString;
        ep_val.string_value = std::string(endpoint);
        enriched.object_value["endpoint"] = std::move(ep_val);
        return json::serialize_json(enriched);
    }
    return std::string(payload_json);
}

}  // namespace

ConnectSubsystem::ConnectSubsystem(
    player::ContextPlayerImpl& player,
    network::AuthSessionStore& auth_store,
    network::NativeHttpClient& http_client,
    std::string spclient_base_url,
    std::string dealer_base_url)
    : player_(player),
      client_(http_client, std::move(spclient_base_url)),
      devices_(client_),
      transfer_manager_(client_, devices_),
      group_enricher_(client_, devices_),
      state_restore_(),
      local_device_reporter_(client_, devices_, http_client),
      dealer_(auth_store, std::move(dealer_base_url)) {}

ConnectSubsystem::ConnectSubsystem(
    player::ContextPlayerImpl& player,
    network::AuthSessionStore& auth_store,
    ConnectStateClientImpl::TransportFn transport_fn,
    std::string spclient_base_url,
    std::string dealer_base_url,
    LocalDeviceReporter::ZeroconfGetFn zeroconf_get_fn)
    : player_(player),
      client_(std::move(transport_fn), std::move(spclient_base_url)),
      devices_(client_),
      transfer_manager_(client_, devices_),
      group_enricher_(client_, devices_),
      state_restore_(),
      local_device_reporter_(client_, devices_, std::move(zeroconf_get_fn)),
      dealer_(auth_store, std::move(dealer_base_url)) {}

ConnectSubsystem::~ConnectSubsystem() {
    stop();
}

int32_t ConnectSubsystem::start(const uint8_t* device_info_bytes, int32_t len) {
    if (device_info_bytes == nullptr || len <= 0) {
        CONNECT_LOGE("ConnectSubsystem::start rejected: empty or null DeviceInfo payload (len=%d)", len);
        return kStartInvalidArgs;
    }
    DeviceInfo decoded;
    if (!decode_device_info(device_info_bytes, static_cast<size_t>(len), decoded)) {
        CONNECT_LOGE("ConnectSubsystem::start rejected: DeviceInfo protobuf decode failed (len=%d)", len);
        return kStartDecodeError;
    }
    return start(decoded);
}

int32_t ConnectSubsystem::start(const std::vector<uint8_t>& device_info_bytes) {
    if (device_info_bytes.empty()) {
        CONNECT_LOGE("ConnectSubsystem::start rejected: empty DeviceInfo byte vector");
        return kStartInvalidArgs;
    }
    return start(device_info_bytes.data(), static_cast<int32_t>(device_info_bytes.size()));
}

int32_t ConnectSubsystem::start(const DeviceInfo& initial_device) {
    if (initial_device.device_id.empty() ||
        initial_device.name.empty() ||
        initial_device.client_id.empty()) {
        CONNECT_LOGE(
            "ConnectSubsystem::start rejected: missing mandatory identity fields "
            "(device_id_empty=%d name_empty=%d client_id_empty=%d)",
            initial_device.device_id.empty() ? 1 : 0,
            initial_device.name.empty() ? 1 : 0,
            initial_device.client_id.empty() ? 1 : 0);
        return kStartMissingIdentity;
    }

    join_pending_logout_stop_thread();
    std::lock_guard<std::mutex> lifecycle_lock(lifecycle_mutex_);
    if (needs_teardown_) {
        CONNECT_LOGI("ConnectSubsystem::start: already running for device_id=%s",
                     devices_.local_device_id().c_str());
        return kStartOk;
    }
    const auto initial_snap = player_.snapshot_for_connect();
    const bool initial_vault =
        player_.playback_origin() == player::PlaybackOrigin::kLocal &&
        player::SpotifyPlaybackPolicy::is_vault_snapshot(initial_snap);
    {
        std::lock_guard<std::mutex> lock(state_mutex_);
        if (running_) {
            return kStartOk;
        }
        running_ = true;
        local_active_ = false;
        vault_isolated_ = initial_vault;
        pending_vault_server_delete_ = initial_vault;
        last_cluster_active_device_id_.clear();
        clock_skew_ms_ = 0;
        last_needs_state_updates_ = false;
        last_need_full_player_state_ = true;
        was_playing_ = false;
        started_playing_at_ms_ = 0;
    }
    client_.set_outbound_updates_blocked(initial_vault);
    needs_teardown_ = true;

    DeviceInfo normalized_device = initial_device;
    // liborbit @ 0xd92cb8..0xd92cc4: spirc_version = "3.2.6" (`0x37c281`).
    if (normalized_device.spirc_version.empty() ||
        normalized_device.spirc_version == "3.2.0") {
        normalized_device.spirc_version = "3.2.6";
    }
    // Omit synthetic "musify-android" product_id (`#36` §1).
    if (normalized_device.product_id == "musify-android") {
        normalized_device.product_id.clear();
    }
    // Ensure valid volume is populated when unset so tag 2 is not dropped as default 0.
    if (!normalized_device.has_volume && normalized_device.volume == 0) {
        normalized_device.volume = kMaxVolumeSteps;
    }
    normalized_device.has_volume = (normalized_device.volume > 0);
    devices_.set_local_device_info(normalized_device);
    client_.set_local_device_id(normalized_device.device_id);

    client_.set_cluster_callback([this](const Cluster& cluster) {
        devices_.apply_cluster_snapshot(cluster, ClusterUpdateReason::DEVICE_STATE_CHANGED);
    });
    client_.set_volume_applied_callback([this]() {
        notify_volume_listeners();
    });
    transfer_manager_.set_completion_callback([this](const TransferOutcome& outcome) {
        if (!outcome.ok) {
            CONNECT_LOGW(
                "ConnectSubsystem: transfer failed target=%s reason=%s",
                outcome.target_device_id.c_str(),
                outcome.error_description.c_str());
        }
        emit_diagnostic(
            "transfer",
            outcome.ok ? "transfer_succeeded" : "transfer_failed",
            outcome.target_device_id);
        notify_state_listeners();
    });
    group_enricher_.set_enriched_callback([this]() {
        notify_state_listeners();
    });
    group_enricher_.set_volume_enriched_callback([this]() {
        notify_volume_listeners();
    });
    local_device_reporter_.set_devices_changed_callback([this]() {
        notify_state_listeners();
    });
    state_restore_.set_restore_callback([this](const CachedTransferBlob& blob) {
        handle_restore_transfer_blob(blob);
    });

    const uint64_t listener_id = devices_.add_cluster_listener(
        [this](const Cluster& cluster, ClusterUpdateReason /*reason*/) {
            transfer_manager_.on_cluster_update(cluster);
            handle_cluster_changed(cluster);
        });
    {
        std::lock_guard<std::mutex> lock(state_mutex_);
        transfer_cluster_listener_id_ = listener_id;
    }

    setup_dealer_callbacks();

    {
        std::lock_guard<std::mutex> lock(queue_mutex_);
        worker_stop_requested_ = false;
        put_state_queue_.clear();
    }
    put_state_worker_ = std::thread(&ConnectSubsystem::put_state_worker_loop, this);

    player_.set_remote_playback_delegate(this);
    player_.add_player_state_listener(this);
    client_.start();
    transfer_manager_.start();
    group_enricher_.start();
    state_restore_.start();
    local_device_reporter_.start();
    dealer_.start();

    CONNECT_LOGI(
        "ConnectSubsystem started device_id=%s name=%s spclient=%s dealer=%s",
        normalized_device.device_id.c_str(),
        normalized_device.name.c_str(),
        sanitize_url_for_log(client_.spclient_base_url()).c_str(),
        sanitize_url_for_log(dealer_.dealer_base_url()).c_str());
    emit_diagnostic("connect", "started", normalized_device.device_id);
    notify_state_listeners();
    return kStartOk;
}

void ConnectSubsystem::join_pending_logout_stop_thread() {
    std::thread thread_to_join;
    {
        std::lock_guard<std::mutex> lock(logout_thread_mutex_);
        if (logout_stop_thread_.joinable() &&
            logout_stop_thread_.get_id() != std::this_thread::get_id()) {
            thread_to_join = std::move(logout_stop_thread_);
        }
    }
    if (thread_to_join.joinable()) {
        thread_to_join.join();
    }
}

void ConnectSubsystem::schedule_stop_from_logout() {
    std::lock_guard<std::mutex> lock(logout_thread_mutex_);
    {
        std::lock_guard<std::mutex> state_lock(state_mutex_);
        running_ = false;
    }
    if (logout_stop_thread_.joinable()) {
        return;
    }
    logout_stop_thread_ = std::thread([this]() { stop(); });
}

void ConnectSubsystem::stop() {
    if (dealer_.is_on_worker_thread()) {
        schedule_stop_from_logout();
        return;
    }

    {
        std::lock_guard<std::mutex> lifecycle_lock(lifecycle_mutex_);
        if (needs_teardown_) {
            const bool was_local_active = is_local_active();
            const bool was_vault_isolated = is_vault_mode_active();
            const std::string local_id = devices_.local_device_id();
            const bool has_conn_id = !client_.connection_id().empty();

            {
                std::lock_guard<std::mutex> lock(state_mutex_);
                running_ = false;
                local_active_ = false;
                vault_isolated_ = false;
                pending_vault_server_delete_ = false;
                last_cluster_active_device_id_.clear();
                clock_skew_ms_ = 0;
                last_needs_state_updates_ = false;
                last_need_full_player_state_ = true;
                was_playing_ = false;
                started_playing_at_ms_ = 0;
                group_device_volumes_.clear();
            }

            player_.set_remote_playback_delegate(nullptr);
            player_.remove_player_state_listener(this);
            // Queue mirrored-state cleanup asynchronously onto ContextPlayer's FIFO actor
            // so teardown never blocks the caller if a local audio transition is settling.
            player_.clear_remote_mirrored_state_async();

            if (!was_vault_isolated && was_local_active && !local_id.empty() && has_conn_id) {
                SetDeviceInactiveRequest inactive_req;
                inactive_req.device_id = local_id;
                inactive_req.notify_others = true;
                inactive_req.client_side_timestamp = current_epoch_ms();
                const SimpleHttpResult res = client_.send_set_device_inactive(
                    local_id, inactive_req, kStopInactiveTimeoutMs);
                if (!res.ok) {
                    CONNECT_LOGW(
                        "ConnectSubsystem::stop: send_set_device_inactive failed http=%d err=%s",
                        res.http_status,
                        res.error_message.c_str());
                } else {
                    CONNECT_LOGI(
                        "ConnectSubsystem::stop: marked device_id=%s inactive (http=%d)",
                        local_id.c_str(),
                        res.http_status);
                }
            }

            uint64_t listener_id = 0;
            {
                std::lock_guard<std::mutex> lock(state_mutex_);
                listener_id = transfer_cluster_listener_id_;
                transfer_cluster_listener_id_ = 0;
            }
            if (listener_id != 0) {
                devices_.remove_cluster_listener(listener_id);
            }

            // Cancel queued PutState/backoff work before joining worker threads.
            client_.set_outbound_updates_blocked(true);
            dealer_.stop();
            local_device_reporter_.stop();
            state_restore_.stop();
            group_enricher_.stop();
            transfer_manager_.stop();

            {
                std::lock_guard<std::mutex> lock(queue_mutex_);
                worker_stop_requested_ = true;
            }
            queue_cv_.notify_all();
            if (put_state_worker_.joinable()) {
                put_state_worker_.join();
            }
            {
                std::lock_guard<std::mutex> lock(queue_mutex_);
                put_state_queue_.clear();
                worker_stop_requested_ = false;
            }

            client_.set_outbound_updates_blocked(false);
            client_.set_connection_id({});
            client_.shutdown();
            group_enricher_.reset();
            state_restore_.reset();
            local_device_reporter_.reset();
            devices_.reset();
            needs_teardown_ = false;

            CONNECT_LOGI("ConnectSubsystem stopped cleanly");
            emit_diagnostic("connect", "stopped", local_id);
        }
    }

    join_pending_logout_stop_thread();
    notify_state_listeners();
}

bool ConnectSubsystem::is_running() const {
    std::lock_guard<std::mutex> lock(state_mutex_);
    return running_;
}

int32_t ConnectSubsystem::set_endpoints(
    std::string_view spclient_base_url,
    std::string_view dealer_ws_url) {
    if (spclient_base_url.empty() && dealer_ws_url.empty()) {
        CONNECT_LOGW("ConnectSubsystem::set_endpoints rejected: both URLs are empty");
        return -1;
    }
    if (!spclient_base_url.empty() && !is_http_or_https_url(spclient_base_url)) {
        CONNECT_LOGW(
            "ConnectSubsystem::set_endpoints rejected invalid spclient URL: %s",
            sanitize_url_for_log(spclient_base_url).c_str());
        return -1;
    }
    if (!dealer_ws_url.empty() && !is_ws_or_wss_url(dealer_ws_url)) {
        CONNECT_LOGW(
            "ConnectSubsystem::set_endpoints rejected invalid dealer WS URL: %s",
            sanitize_url_for_log(dealer_ws_url).c_str());
        return -1;
    }

    if (!spclient_base_url.empty()) {
        client_.set_spclient_base_url(std::string(spclient_base_url));
        player_.set_spclient_base_url(std::string(spclient_base_url));
    }
    if (!dealer_ws_url.empty()) {
        dealer_.set_dealer_base_url(std::string(dealer_ws_url));
    }

    CONNECT_LOGI(
        "ConnectSubsystem::set_endpoints applied spclient=%s dealer=%s",
        sanitize_url_for_log(client_.spclient_base_url()).c_str(),
        sanitize_url_for_log(dealer_.dealer_base_url()).c_str());
    emit_diagnostic("connect", "endpoints_updated", sanitize_url_for_log(dealer_.dealer_base_url()));
    return 0;
}

int32_t ConnectSubsystem::reconnect(int32_t reason_code) {
    if (!is_running()) {
        CONNECT_LOGW("ConnectSubsystem::reconnect(%d) ignored: subsystem not running", reason_code);
        return -1;
    }
    CONNECT_LOGI("ConnectSubsystem::reconnect(reason=%d)", reason_code);
    dealer_.force_reconnect(reason_code);
    emit_diagnostic("connect", "reconnect_requested", std::to_string(reason_code));
    return 0;
}

void ConnectSubsystem::set_network_available(bool is_available) {
    CONNECT_LOGI("ConnectSubsystem::set_network_available(%d)", is_available ? 1 : 0);
    dealer_.set_network_available(is_available);
    emit_diagnostic("connect", "network_available", is_available ? "true" : "false");
}

int32_t ConnectSubsystem::update_nsd_services(std::string_view services_json_utf8) {
    const int32_t rc = local_device_reporter_.update_nsd_services(services_json_utf8);
    emit_diagnostic("discovery", "nsd_update", rc == 0 ? "ok" : "invalid_json");
    return rc;
}

int32_t ConnectSubsystem::set_local_volume(
    uint32_t volume_0_to_65535,
    int32_t volume_steps,
    int32_t reason_code) {
    if (reason_code != static_cast<int32_t>(LocalVolumeReason::kUser) &&
        reason_code != static_cast<int32_t>(LocalVolumeReason::kSystem)) {
        CONNECT_LOGW("ConnectSubsystem::set_local_volume rejected invalid reason=%d", reason_code);
        return -1;
    }
    return set_local_volume(
        volume_0_to_65535,
        volume_steps,
        static_cast<LocalVolumeReason>(reason_code));
}

int32_t ConnectSubsystem::set_local_volume(
    uint32_t volume_0_to_65535,
    int32_t volume_steps,
    LocalVolumeReason reason) {
    if (volume_0_to_65535 > kMaxVolumeSteps) {
        CONNECT_LOGW(
            "ConnectSubsystem::set_local_volume rejected out-of-range volume=%u",
            volume_0_to_65535);
        return -1;
    }

    DeviceInfo local = devices_.local_device_info();
    const bool changed =
        !local.has_volume ||
        local.volume != volume_0_to_65535 ||
        (volume_steps > 0 && local.capabilities.volume_steps != volume_steps);

    local.volume = volume_0_to_65535;
    local.has_volume = true;
    if (volume_steps > 0) {
        local.capabilities.volume_steps = volume_steps;
    }
    devices_.set_local_device_info(local);

    {
        std::lock_guard<std::mutex> lock(state_mutex_);
        local_volume_reason_ = (reason == LocalVolumeReason::kSystem) ? "system" : "user";
    }

    if (changed && is_running()) {
        const auto local_snap = player_.snapshot_for_connect();
        if (!player::SpotifyPlaybackPolicy::is_private_or_local_snapshot(local_snap)) {
            QueuedPutStateTask task;
            task.kind = WorkerTaskKind::kPutState;
            task.reason = PutStateReason::VOLUME_CHANGED;
            task.only_write_player_state = false;
            enqueue_put_state(std::move(task));
        }
    }

    notify_volume_listeners();
    notify_state_listeners();
    return 0;
}

void ConnectSubsystem::set_diagnostic_callback(DiagnosticCallback callback) {
    std::lock_guard<std::mutex> lock(cb_mutex_);
    diagnostic_callback_ = std::move(callback);
}

void ConnectSubsystem::emit_diagnostic(
    std::string_view source,
    std::string_view event,
    std::string_view detail) {
    DiagnosticCallback cb;
    {
        std::lock_guard<std::mutex> lock(cb_mutex_);
        cb = diagnostic_callback_;
    }
    if (!cb) {
        return;
    }
    std::string payload;
    payload.reserve(source.size() + event.size() + detail.size() + 96);
    payload.append("{\"source\":\"");
    payload.append(json::json_escape(source));
    payload.append("\",\"event\":\"");
    payload.append(json::json_escape(event));
    payload.append("\",\"detail\":\"");
    payload.append(json::json_escape(detail));
    payload.append("\",\"timestamp_ms\":");
    payload.append(std::to_string(current_epoch_ms()));
    payload.push_back('}');
    cb(payload);
}

bool ConnectSubsystem::is_vault_mode_active() const {
    {
        std::lock_guard<std::mutex> lock(state_mutex_);
        if (vault_isolated_) {
            return true;
        }
    }
    if (player_.playback_origin() == player::PlaybackOrigin::kLocal) {
        const auto snap = player_.snapshot_for_connect();
        if (player::SpotifyPlaybackPolicy::is_vault_snapshot(snap)) {
            return true;
        }
    }
    return false;
}

void ConnectSubsystem::purge_all_pending_outbound_tasks() {
    std::lock_guard<std::mutex> lock(queue_mutex_);
    put_state_queue_.erase(
        std::remove_if(
            put_state_queue_.begin(),
            put_state_queue_.end(),
            [](const QueuedPutStateTask& item) {
                return item.kind != WorkerTaskKind::kDeleteDevice;
            }),
        put_state_queue_.end());
}

void ConnectSubsystem::enter_vault_isolation(bool enqueue_server_delete) {
    client_.set_outbound_updates_blocked(true);
    purge_all_pending_outbound_tasks();
    state_restore_.cancel_pending_recovery();

    bool should_enqueue_delete = false;
    bool newly_isolated = false;
    {
        std::lock_guard<std::mutex> lock(state_mutex_);
        local_active_ = false;
        was_playing_ = false;
        started_playing_at_ms_ = 0;
        last_need_full_player_state_ = true;
        newly_isolated = !vault_isolated_;
        vault_isolated_ = true;
        if (enqueue_server_delete && newly_isolated) {
            pending_vault_server_delete_ = true;
        }
        should_enqueue_delete =
            running_ && enqueue_server_delete && newly_isolated;
    }

    if (should_enqueue_delete) {
        QueuedPutStateTask del_task;
        del_task.kind = WorkerTaskKind::kDeleteDevice;
        enqueue_put_state(std::move(del_task));
        CONNECT_LOGI(
            "ConnectSubsystem: entered Vault isolation; queued DELETE connect-state/v1/devices/%s",
            devices_.local_device_id().c_str());
        emit_diagnostic("vault", "vault_isolation_entered", devices_.local_device_id());
    }
    if (newly_isolated) {
        notify_state_listeners();
    }
}

bool ConnectSubsystem::is_remote_active() const {
    if (!is_running() || is_vault_mode_active()) {
        return false;
    }
    const std::string local_id = devices_.local_device_id();
    const std::string active_id = devices_.active_device_id();
    return !active_id.empty() && active_id != local_id;
}

std::string ConnectSubsystem::active_remote_device_id() const {
    if (!is_running() || is_vault_mode_active()) {
        return {};
    }
    const std::string local_id = devices_.local_device_id();
    const std::string active_id = devices_.active_device_id();
    if (active_id.empty() || active_id == local_id) {
        return {};
    }
    return active_id;
}

bool ConnectSubsystem::forward_player_command(
    const std::string& endpoint,
    const std::string& payload_json,
    const std::string& intent_id) {
    const std::string target_id = active_remote_device_id();
    if (target_id.empty()) {
        CONNECT_LOGW(
            "ConnectSubsystem::forward_player_command(%s): no active remote device",
            endpoint.c_str());
        return false;
    }
    const std::string command_json = ensure_command_json_has_endpoint(endpoint, payload_json);
    const AckHttpResult res = send_player_command(target_id, command_json, intent_id);
    if (!res.ok) {
        CONNECT_LOGW(
            "ConnectSubsystem::forward_player_command(%s -> %s) failed http=%d err=%s",
            endpoint.c_str(),
            target_id.c_str(),
            res.http_status,
            res.error_message.c_str());
        emit_diagnostic("player_forward", "command_failed", endpoint);
        return false;
    }
    CONNECT_LOGI(
        "ConnectSubsystem::forward_player_command(%s -> %s) ok ack=%s",
        endpoint.c_str(),
        target_id.c_str(),
        res.ack_id.c_str());
    return true;
}

void ConnectSubsystem::setup_dealer_callbacks() {
    DealerCallbacks cbs;

    cbs.on_connection_state_changed = [this](DealerConnectionState state) {
        if (state == DealerConnectionState::kConnected) {
            devices_.on_backend_connected();
            state_restore_.on_dealer_reconnected();
            emit_diagnostic("dealer", "connected", {});
        } else if (state == DealerConnectionState::kDisconnected ||
                   state == DealerConnectionState::kReconnecting) {
            const bool local_was_active = is_local_active();
            client_.set_connection_id({});
            devices_.on_backend_disconnected();
            state_restore_.on_dealer_disconnected(local_was_active);
            emit_diagnostic(
                "dealer",
                state == DealerConnectionState::kReconnecting ? "reconnecting" : "disconnected",
                {});
        }
        notify_state_listeners();
    };

    cbs.on_connection_id = [this](const std::string& conn_id) {
        client_.set_connection_id(conn_id);
        if (is_vault_mode_active()) {
            client_.set_outbound_updates_blocked(true);
            bool should_delete = false;
            {
                std::lock_guard<std::mutex> lock(state_mutex_);
                should_delete = pending_vault_server_delete_;
            }
            if (should_delete && !conn_id.empty()) {
                QueuedPutStateTask del_task;
                del_task.kind = WorkerTaskKind::kDeleteDevice;
                enqueue_put_state(std::move(del_task));
            }
            emit_diagnostic("dealer", "connection_id_received_vault_isolated", {});
            notify_state_listeners();
            return;
        }
        local_device_reporter_.trigger_report_if_needed();
        QueuedPutStateTask task;
        task.kind = WorkerTaskKind::kPutState;
        task.reason = PutStateReason::NEW_CONNECTION;
        task.only_write_player_state = false;
        task.wake_devices = false;
        task.snapshot = player_.snapshot_for_connect();
        enqueue_put_state(std::move(task));
        emit_diagnostic("dealer", "connection_id_received", {});
        notify_state_listeners();
    };

    cbs.on_cluster_update = [this](const ClusterUpdate& update) {
        if (!update.ack_id.empty()) {
            const bool matched = client_.on_cluster_ack(update.ack_id);
            CONNECT_LOGD(
                "ConnectSubsystem: cluster update ack_id=%s matched=%d",
                update.ack_id.c_str(),
                matched ? 1 : 0);
        }
        devices_.apply_cluster_update(update);
    };

    cbs.on_player_command = [this](const DealerPlayerCommand& cmd) -> bool {
        if (cmd.has_target_alias_id && cmd.target_alias_id != 0) {
            DeviceInfo local = devices_.local_device_info();
            if (local.device_aliases.find(cmd.target_alias_id) != local.device_aliases.end() &&
                local.selected_alias_id != cmd.target_alias_id) {
                local.selected_alias_id = cmd.target_alias_id;
                devices_.set_local_device_info(local);
            }
        }
        return player_.apply_connect_remote_command(
            cmd.endpoint,
            cmd.command_json,
            cmd.sent_by_device_id,
            cmd.message_id,
            cmd.target_alias_id);
    };

    cbs.on_set_volume = [this](const SetVolumeCommand& cmd) {
        handle_remote_volume_command(cmd);
    };

    cbs.on_logout = [this](const LogoutCommand& cmd) {
        handle_remote_logout_command(cmd);
    };

    cbs.on_set_backend_metadata = [this](const SetBackendMetadataCommand& cmd) {
        handle_remote_backend_metadata_command(cmd);
    };

    cbs.on_proxy_transfer = [this](const ProxyTransferCommand& cmd) {
        if (is_vault_mode_active()) {
            return;
        }
        if (!cmd.target_device_id.empty()) {
            QueuedPutStateTask task;
            task.kind = WorkerTaskKind::kProxyTransfer;
            task.proxy_transfer_target_device_id = cmd.target_device_id;
            enqueue_put_state(std::move(task));
        }
    };

    cbs.on_proxy_wake = [this](const ProxyWakeCommand& /*cmd*/) {
        // WoL magic packet has already been validated and dispatched by DealerWebSocketClient.
        emit_diagnostic("dealer", "proxy_wake_dispatched", {});
    };

    cbs.on_add_device_to_group = [this](const AddDeviceToGroupCommand& cmd) {
        if (is_vault_mode_active()) {
            return;
        }
        if (!cmd.group_device_identifier.empty()) {
            group_enricher_.request_refresh_async();
            devices_.apply_cluster_snapshot(
                devices_.current_cluster(),
                ClusterUpdateReason::DEVICE_STATE_CHANGED);
        }
    };

    cbs.on_remove_device_from_group = [this](const RemoveDeviceFromGroupCommand& cmd) {
        if (!cmd.group_device_identifier.empty()) {
            {
                std::lock_guard<std::mutex> lock(state_mutex_);
                group_device_volumes_.erase(cmd.group_device_identifier);
            }
            client_.volume_throttler().clear_target(cmd.group_device_identifier);
            group_enricher_.on_device_removed_from_group(cmd.group_device_identifier);
        }
    };

    cbs.on_delete_group = [this](const DeleteGroupCommand& cmd) {
        {
            std::lock_guard<std::mutex> lock(state_mutex_);
            group_device_volumes_.clear();
        }
        client_.volume_throttler().clear_all();
        group_enricher_.on_group_deleted(cmd.group_instance);
    };

    cbs.on_resync_group_data = [this](const ResyncGroupDataCommand& /*cmd*/) {
        if (is_vault_mode_active()) {
            return;
        }
        group_enricher_.request_refresh_async();
        QueuedPutStateTask task;
        task.kind = WorkerTaskKind::kPutState;
        task.reason = PutStateReason::PICKER_OPENED;
        task.only_write_player_state = false;
        task.wake_devices = false;
        enqueue_put_state(std::move(task));
    };

    cbs.on_group_data_event = [this](const GroupDataEvent& event) {
        group_enricher_.on_group_data_event(event);
    };

    cbs.on_group_device_volume_event = [this](const GroupDeviceVolumeEvent& event) {
        group_enricher_.on_group_device_volume_event(event);
    };

    cbs.on_diagnostic_event = [this](std::string_view event_type, std::string_view detail) {
        emit_diagnostic("dealer", event_type, detail);
    };

    dealer_.set_callbacks(std::move(cbs));
}

PlayerState ConnectSubsystem::build_connect_player_state(
    const player::ContextPlayerImpl::ConnectPlayerSnapshot& snapshot,
    bool strip_player_state,
    int64_t clock_skew_ms) {
    PlayerState ps;
    // 1:1 with liborbit ConnectManager::sendPutState (0xdb2124 -> adjustTimestamps(dir=0) @ 0xdb28c0..0xdb2968):
    // Subtract Connect clock skew (skew = local_now - cluster.server_timestamp_ms) to convert
    // local player_state.timestamp into server clock domain (0xdc1334..0xdc1354).
    ps.timestamp =
        snapshot.timestamp_ms > 0
            ? std::max<int64_t>(1, snapshot.timestamp_ms - clock_skew_ms)
            : 0;
    ps.context_uri = snapshot.context_uri;
    ps.context_url = snapshot.context_url;
    ps.playback_id = snapshot.playback_id;
    ps.session_id = snapshot.session_id;
    ps.session_command_id = snapshot.session_command_id;
    ps.queue_revision = std::to_string(snapshot.queue_revision);
    ps.signals = snapshot.signals;
    ps.context_metadata = snapshot.context_metadata;
    // 1:1 with liborbit `player.arch = "3"` `toPlayerState` (`0x10d78e4..0x10d7914`):
    // Always advertise `player.arch = "3"` (`0x36e9b6` / `0x45ea23`) and `mixer_enabled` (`0x383edd`).
    ps.context_metadata["player.arch"] = "3";
    ps.context_metadata.try_emplace("mixer_enabled", "false");
    ps.page_metadata = snapshot.page_metadata;

    // 1:1 with liborbit `0x10d8134..0x10d8160` (`cbz w11, 0x10d8160`):
    // `index` is omitted in `player.arch = "3"` unless explicitly set.
    ps.index = std::nullopt;

    const bool playing =
        snapshot.playback_phase == player::ContextPlayerImpl::SessionPlaybackPhase::Playing ||
        snapshot.playback_phase == player::ContextPlayerImpl::SessionPlaybackPhase::BufferingPlay;
    const bool paused =
        snapshot.playback_phase == player::ContextPlayerImpl::SessionPlaybackPhase::Paused ||
        snapshot.playback_phase == player::ContextPlayerImpl::SessionPlaybackPhase::BufferingPaused;
    const bool buffering =
        snapshot.playback_phase == player::ContextPlayerImpl::SessionPlaybackPhase::BufferingPlay ||
        snapshot.playback_phase == player::ContextPlayerImpl::SessionPlaybackPhase::BufferingPaused;

    ps.is_playing = playing || paused;
    ps.has_is_playing = ps.is_playing;
    ps.is_paused = paused;
    ps.has_is_paused = ps.is_paused;
    ps.is_buffering = buffering;
    ps.has_is_buffering = ps.is_buffering;
    ps.playback_speed =
        snapshot.playback_phase == player::ContextPlayerImpl::SessionPlaybackPhase::Playing
            ? snapshot.playback_speed
            : 0.0;
    ps.has_playback_speed = ps.playback_speed != 0.0;
    ps.position_as_of_timestamp = snapshot.position_ms;
    ps.has_position_as_of_timestamp = ps.position_as_of_timestamp != 0;
    ps.duration = snapshot.duration_ms;
    ps.has_duration = ps.duration != 0;

    ps.options.shuffling_context = snapshot.shuffling;
    ps.options.has_shuffling_context = ps.options.shuffling_context;
    ps.options.repeating_context =
        snapshot.repeat_mode == player::ContextPlayerImpl::SessionRepeatMode::Context ||
        snapshot.repeat_mode == player::ContextPlayerImpl::SessionRepeatMode::Track;
    ps.options.has_repeating_context = ps.options.repeating_context;
    ps.options.repeating_track =
        snapshot.repeat_mode == player::ContextPlayerImpl::SessionRepeatMode::Track;
    ps.options.has_repeating_track = ps.options.repeating_track;
    // 1:1 with liborbit `player.arch = "3"` `toPlayerState` (`0x10d8260..0x10d82ac`, `0x10d8790..0x10d8820`):
    // Always populate `options.playback_speed` (1.0f default) and default `modes`
    // (`context_enhancement = "NONE"`, `jam = "off"`).
    ps.options.playback_speed =
        snapshot.playback_speed > 0.0 ? static_cast<float>(snapshot.playback_speed) : 1.0f;
    ps.options.has_playback_speed = true;
    ps.options.modes = snapshot.modes;
    ps.options.modes.try_emplace("context_enhancement", "NONE");
    ps.options.modes.try_emplace("jam", "off");

    if (snapshot.current_track.has_value() &&
        player::SpotifyPlaybackPolicy::is_spotify_song_entry(*snapshot.current_track)) {
        ps.track = build_base_provided_track(
            *snapshot.current_track,
            snapshot,
            /*is_active_track=*/true,
            ps.duration,
            ps.position_as_of_timestamp,
            ps.options.playback_speed);
    }

    // 1:1 with liborbit `player.arch = "3"` `ListPlayerConfig` (`0x127f4b0`: 20 prev,
    // `0x127f4c8`: 80 next -> `0x108a0c8` -> `ListState` `0x10abac4`) & base `toPlayerState`
    // (`0x10d8af8..0x10d8f78`):
    // Emit up to 20 prev_tracks (oldest-to-newest) and 80 next_tracks (chronological,
    // preserving spotify:delimiter) with base session/context metadata ONLY (ZERO Chain 2
    // display keys), and strip ONLY track counts to 2/2 with `page_metadata["is_stripped"]="true"`
    // when `need_full_player_state == false` and `(prev > 2 || next > 2)` (`0xdb232c..0xdb24dc`).
    ps.prev_tracks.reserve(std::min(snapshot.prev_tracks.size(), kPutStateMaxPrevTracks));
    for (const auto& entry : snapshot.prev_tracks) {
        if (is_put_state_track_entry(entry)) {
            ps.prev_tracks.push_back(build_base_provided_track(
                entry,
                snapshot,
                /*is_active_track=*/false,
                0,
                0,
                ps.options.playback_speed));
        }
    }
    if (ps.prev_tracks.size() > kPutStateMaxPrevTracks) {
        ps.prev_tracks.erase(
            ps.prev_tracks.begin(),
            ps.prev_tracks.end() - static_cast<std::ptrdiff_t>(kPutStateMaxPrevTracks));
    }

    ps.next_tracks.reserve(std::min(snapshot.next_tracks.size(), kPutStateMaxNextTracks));
    for (const auto& entry : snapshot.next_tracks) {
        if (is_put_state_track_entry(entry)) {
            ps.next_tracks.push_back(build_base_provided_track(
                entry,
                snapshot,
                /*is_active_track=*/false,
                0,
                0,
                ps.options.playback_speed));
            if (ps.next_tracks.size() >= kPutStateMaxNextTracks) {
                break;
            }
        }
    }

    if (strip_player_state &&
        (ps.prev_tracks.size() > kPutStateStrippedTrackCount ||
         ps.next_tracks.size() > kPutStateStrippedTrackCount) &&
        !should_prevent_player_state_stripping(snapshot, ps)) {
        if (ps.prev_tracks.size() > kPutStateStrippedTrackCount) {
            ps.prev_tracks.erase(
                ps.prev_tracks.begin(),
                ps.prev_tracks.end() - static_cast<std::ptrdiff_t>(kPutStateStrippedTrackCount));
        }
        if (ps.next_tracks.size() > kPutStateStrippedTrackCount) {
            ps.next_tracks.resize(kPutStateStrippedTrackCount);
        }
        ps.page_metadata["is_stripped"] = "true";
    }

    // 1:1 with liborbit Restrictions builder (`0xf85e5c`):
    // `context_restrictions` (tag 4) stays empty `{}` during normal playlist/collection playback;
    // playback-state restrictions (`disallow_resuming_reasons`, `disallow_setting_playback_speed_reasons`,
    // `disallow_sleep_timer_clear_reasons`) belong ONLY on `restrictions` (tag 17).
    ps.context_restrictions = Restrictions{};
    if (!snapshot.restrictions_bytes.empty()) {
        Restrictions parsed_restrictions;
        // snapshot.restrictions_bytes is encoded by RestrictionsEngine using Esperanto
        // EsRestrictions$Restrictions.java tags (22=add_to_queue, 23=playback_speed,
        // 25=setting_modes, 26=signals, 27=play_as_next_in_queue, 28=sleep_timer_clear).
        if (decode_es_restrictions(
                snapshot.restrictions_bytes.data(),
                snapshot.restrictions_bytes.size(),
                parsed_restrictions)) {
            ps.restrictions = std::move(parsed_restrictions);
        }
    }

    // 1:1 with liborbit `0x10d7f00..0x10d8078` (`playback_quality` tag 32) & `0xdc1770` (`suppressions` tag 18):
    ps.suppressions = Suppressions{};
    if (snapshot.playback_quality.present) {
        ps.playback_quality = PlaybackQuality{
            .bitrate_level = static_cast<BitrateLevel>(snapshot.playback_quality.bitrate_level),
            .strategy = static_cast<BitrateStrategy>(snapshot.playback_quality.strategy),
            .target_bitrate_level = static_cast<BitrateLevel>(snapshot.playback_quality.target_bitrate_level),
            .target_bitrate_available = snapshot.playback_quality.target_bitrate_available,
            .hifi_status = static_cast<HiFiStatus>(snapshot.playback_quality.hifi_status),
            .highest_available_quality =
                static_cast<BitrateLevel>(snapshot.playback_quality.highest_available_quality),
            .file_origin = static_cast<FileOrigin>(snapshot.playback_quality.file_origin),
        };
    } else {
        ps.playback_quality = PlaybackQuality{
            .bitrate_level = BitrateLevel::BITRATE_LEVEL_HIGH,
            .strategy = BitrateStrategy::BITRATE_STRATEGY_BEST_MATCHING,
            .target_bitrate_level = BitrateLevel::BITRATE_LEVEL_HIGH,
            .target_bitrate_available = true,
            .hifi_status = HiFiStatus::HIFI_STATUS_NONE,
            .highest_available_quality = BitrateLevel::BITRATE_LEVEL_HIGH,
            .file_origin = FileOrigin::FILE_ORIGIN_INTERNAL,
        };
    }

    if (snapshot.sleep_timer.mode ==
            player::ContextPlayerImpl::SleepTimerMode::kDuration &&
        snapshot.sleep_timer.expires_at_ms > 0) {
        // liborbit @ 0xdb2928: adjust outgoing sleep_timer.timestamp by -clock_skew_ms.
        SleepTimer st;
        st.kind = SleepTimer::Kind::Timestamp;
        st.timestamp = std::max<int64_t>(
            1, snapshot.sleep_timer.expires_at_ms - clock_skew_ms);
        ps.sleep_timer = st;
    } else if (snapshot.sleep_timer.mode ==
               player::ContextPlayerImpl::SleepTimerMode::kEndOfTrack) {
        SleepTimer st;
        st.kind = SleepTimer::Kind::EndOfTrack;
        ps.sleep_timer = st;
    }

    PlayOrigin po;
    po.feature_identifier = snapshot.play_origin.feature_identifier;
    po.feature_version = snapshot.play_origin.feature_version;
    po.view_uri = snapshot.play_origin.view_uri;
    po.external_referrer = snapshot.play_origin.external_referrer;
    po.referrer_identifier = snapshot.play_origin.referrer_identifier;
    po.device_identifier = snapshot.play_origin.device_identifier;
    po.feature_classes = snapshot.play_origin.feature_classes;
    po.restriction_identifier = snapshot.play_origin.restriction_identifier;
    if (!po.empty()) {
        ps.play_origin = std::move(po);
    }

    return ps;
}

MirroredRemotePlaybackState ConnectSubsystem::build_mirrored_remote_state(
    const Cluster& cluster,
    std::optional<int64_t> fallback_clock_skew_ms) {
    const PlayerState& ps = cluster.player_state;
    const int64_t local_now_ms = static_cast<int64_t>(current_epoch_ms());
    // 1:1 with liborbit ConnectManager::onClusterUpdate (0xdb3260..0xdb329c) ->
    // adjustTimestamps(dir=1) (0xdb28c0..0xdb2968):
    // clock_skew_ms = local_now_ms - cluster.server_timestamp_ms;
    // incoming player_state.timestamp += clock_skew_ms (rebasing remote timestamp into
    // local wall clock WITHOUT altering position_as_of_timestamp).
    const int64_t clock_skew_ms =
        (cluster.server_timestamp_ms > 0 && local_now_ms > 0)
            ? (local_now_ms - cluster.server_timestamp_ms)
            : fallback_clock_skew_ms.value_or(0);
    const int64_t raw_ts_ms =
        ps.timestamp > 0 ? ps.timestamp : cluster.changed_timestamp_ms;

    MirroredRemotePlaybackState mirrored;
    mirrored.active_device_id = cluster.active_device_id;
    mirrored.timestamp_ms =
        raw_ts_ms > 0 ? std::max<int64_t>(1, raw_ts_ms + clock_skew_ms) : local_now_ms;
    mirrored.context_uri = ps.context_uri;
    mirrored.context_url = ps.context_url;
    mirrored.playback_id = ps.playback_id;
    mirrored.session_id = ps.session_id;
    mirrored.session_command_id = ps.session_command_id;
    mirrored.queue_revision = parse_uint64_strict(ps.queue_revision);
    mirrored.raw_queue_revision = ps.queue_revision;
    // parseClusterProto @ 0xdc7958..0xdc7d00: read tag 10 position_as_of_timestamp directly.
    mirrored.position_as_of_timestamp_ms =
        ps.has_position_as_of_timestamp ? ps.position_as_of_timestamp : ps.position;
    mirrored.duration_ms = ps.duration;
    mirrored.playback_speed =
        ps.has_playback_speed
            ? ps.playback_speed
            : ((ps.is_playing && !ps.is_paused && !ps.is_buffering) ? 1.0 : 0.0);
    if (ps.index.has_value()) {
        mirrored.page_index = static_cast<int32_t>(ps.index->page);
        mirrored.track_index = static_cast<int32_t>(ps.index->track);
    }
    mirrored.is_playing = ps.is_playing;
    mirrored.is_paused = ps.is_paused;
    mirrored.is_buffering = ps.is_buffering;
    mirrored.is_system_initiated = ps.is_system_initiated;
    mirrored.shuffling = ps.options.shuffling_context;
    mirrored.repeating_context = ps.options.repeating_context;
    mirrored.repeating_track = ps.options.repeating_track;
    mirrored.modes = ps.options.modes;

    if (!ps.track.uri.empty() || !ps.track.uid.empty()) {
        mirrored.current_track = from_provided_track(ps.track);
    }
    mirrored.prev_tracks.reserve(ps.prev_tracks.size());
    for (const auto& t : ps.prev_tracks) {
        mirrored.prev_tracks.push_back(from_provided_track(t));
    }
    mirrored.next_tracks.reserve(ps.next_tracks.size());
    for (const auto& t : ps.next_tracks) {
        mirrored.next_tracks.push_back(from_provided_track(t));
    }

    // Re-encode connectstate::Restrictions into Esperanto EsRestrictions wire tags
    // (EsRestrictions$Restrictions.java:23-55) so tag 25 (disallow_setting_playback_speed_reasons
    // in connectstate) does NOT collide with EsRestrictions tag 25 (map<string, ModeRestrictions>).
    if (ps.context_restrictions.has_value()) {
        mirrored.context_restrictions_bytes = encode_es_restrictions(*ps.context_restrictions);
    }
    if (ps.restrictions.has_value()) {
        mirrored.restrictions_bytes = encode_es_restrictions(*ps.restrictions);
    }
    if (ps.suppressions.has_value()) {
        mirrored.suppressions = ps.suppressions->providers;
    }
    mirrored.context_metadata = ps.context_metadata;
    mirrored.page_metadata = ps.page_metadata;
    if (ps.play_origin.has_value()) {
        mirrored.play_origin.feature_identifier = ps.play_origin->feature_identifier;
        mirrored.play_origin.feature_version = ps.play_origin->feature_version;
        mirrored.play_origin.view_uri = ps.play_origin->view_uri;
        mirrored.play_origin.external_referrer = ps.play_origin->external_referrer;
        mirrored.play_origin.referrer_identifier = ps.play_origin->referrer_identifier;
        mirrored.play_origin.device_identifier = ps.play_origin->device_identifier;
        mirrored.play_origin.feature_classes = ps.play_origin->feature_classes;
        mirrored.play_origin.restriction_identifier = ps.play_origin->restriction_identifier;
    }
    mirrored.signals = ps.signals;
    return mirrored;
}

PutStateRequest ConnectSubsystem::assemble_put_state_request(const QueuedPutStateTask& task) {
    const auto snapshot = task.snapshot.has_value()
                              ? *task.snapshot
                              : player_.snapshot_for_connect();
    const bool is_local_origin =
        player_.playback_origin() == player::PlaybackOrigin::kLocal;
    const bool is_spotify_song_active =
        is_local_origin &&
        player::SpotifyPlaybackPolicy::is_connect_eligible_snapshot(snapshot);
    const uint64_t now_ms = current_epoch_ms();
    const bool playing_or_paused =
        is_spotify_song_active &&
        (snapshot.playback_phase == player::ContextPlayerImpl::SessionPlaybackPhase::Playing ||
         snapshot.playback_phase == player::ContextPlayerImpl::SessionPlaybackPhase::BufferingPlay ||
         snapshot.playback_phase == player::ContextPlayerImpl::SessionPlaybackPhase::Paused ||
         snapshot.playback_phase == player::ContextPlayerImpl::SessionPlaybackPhase::BufferingPaused);

    uint64_t started_at = 0;
    uint64_t playing_duration_ms = 0;
    bool local_active = false;
    bool need_full_player_state = true;
    int64_t skew_ms = 0;
    {
        std::lock_guard<std::mutex> lock(state_mutex_);
        local_active = local_active_;
        need_full_player_state = last_need_full_player_state_;
        skew_ms = clock_skew_ms_;
    }
    const bool is_active =
        (task.reason != PutStateReason::BECAME_INACTIVE) &&
        is_spotify_song_active &&
        (local_active || devices_.is_local_device_active());
    {
        std::lock_guard<std::mutex> lock(state_mutex_);
        if (is_active && playing_or_paused && !was_playing_) {
            started_playing_at_ms_ = now_ms;
            was_playing_ = true;
        } else if (!is_active || !playing_or_paused) {
            was_playing_ = false;
            started_playing_at_ms_ = 0;
        }
        started_at = started_playing_at_ms_;
        if (was_playing_ && now_ms >= started_playing_at_ms_) {
            playing_duration_ms = now_ms - started_playing_at_ms_;
        }
    }

    PutStateRequest req;
    req.member_type = MemberType::CONNECT_STATE;
    req.put_state_reason = task.reason;
    // liborbit @ 0xdc1b00..0xdc1b64: PutStateRequest.has_bits = 0xfde (bit 5 message_id tag 6
    // is NEVER set; keep 0 so proto3 encoder omits tag 6 on the wire).
    req.message_id = 0;
    req.is_active = is_active;
    req.has_is_active = is_active;
    req.last_command_sent_by_device_id =
        is_spotify_song_active ? snapshot.last_command_sent_by_device_id : std::string{};
    req.last_command_message_id =
        is_spotify_song_active ? snapshot.last_command_message_id : 0U;
    req.started_playing_at = started_at;
    req.has_been_playing_for_ms = playing_duration_ms;
    req.client_side_timestamp = now_ms;
    req.only_write_player_state = task.only_write_player_state;

    req.device.device_info = devices_.local_device_info();
    // liborbit @ 0xd92cb8..0xd92cc4: spirc_version = "3.2.6" (`0x37c281`); omit synthetic product_id.
    if (req.device.device_info.spirc_version.empty() ||
        req.device.device_info.spirc_version == "3.2.0") {
        req.device.device_info.spirc_version = "3.2.6";
    }
    if (req.device.device_info.product_id == "musify-android") {
        req.device.device_info.product_id.clear();
    }
    // liborbit @ 0xdb81d4..0xdb81fc & 0xdc0ae0..0xdc0bdc: populate metadata_map
    // `"debug_level"` (`0x3e1058`) and `"device_address_mask"` (`0x3e1070`).
    req.device.device_info.metadata_map.try_emplace("debug_level", "1");
    if (!req.device.device_info.public_ip.empty() &&
        req.device.device_info.metadata_map.find("device_address_mask") ==
            req.device.device_info.metadata_map.end()) {
        req.device.device_info.metadata_map["device_address_mask"] =
            format_device_address_mask(req.device.device_info.public_ip);
    }
    req.device.platform = default_platform_for_device_type(req.device.device_info.device_type);

    if (task.reason == PutStateReason::VOLUME_CHANGED) {
        // liborbit ConnectManager::sendPutState @ 0xdb2154..0xdb217c: on VOLUME_CHANGED (5),
        // overwrite PlayerState with empty PlayerState() (0x13b18cc).
        req.device.player_state = PlayerState{};
        req.device.has_player_state = false;
        req.only_write_player_state = false;
    } else if (is_spotify_song_active) {
        const bool strip_player_state =
            devices_.has_received_cluster_update_after_backend_connection() &&
            !need_full_player_state;
        req.device.player_state =
            build_connect_player_state(snapshot, strip_player_state, skew_ms);
        req.device.has_player_state = true;
    } else {
        req.device.has_player_state = false;
        req.only_write_player_state = false;
    }
    return req;
}

PutStateResult ConnectSubsystem::execute_put_state_task(const QueuedPutStateTask& task) {
    const auto active_snapshot = task.snapshot.has_value()
                                     ? *task.snapshot
                                     : player_.snapshot_for_connect();
    const bool is_vault =
        player::SpotifyPlaybackPolicy::is_vault_snapshot(active_snapshot) ||
        is_vault_mode_active();
    if (is_vault) {
        CONNECT_LOGI(
            "ConnectSubsystem::execute_put_state_task suppressed reason=%u for Vault isolation",
            static_cast<unsigned>(task.reason));
        return PutStateResult{
            .ok = true,
            .deferred = false,
            .http_status = 0,
            .grpc_status = {},
            .retry_after_ms = 0,
            .error_code = BackoffErrorCode::kNone,
            .error_message = {},
            .cluster = std::nullopt,
        };
    }

    const bool is_spotify_song =
        player::SpotifyPlaybackPolicy::is_connect_eligible_snapshot(active_snapshot);
    const bool is_private_or_local =
        player::SpotifyPlaybackPolicy::is_private_or_local_snapshot(active_snapshot);

    if (is_private_or_local &&
        task.reason != PutStateReason::PICKER_OPENED &&
        task.reason != PutStateReason::BECAME_INACTIVE) {
        CONNECT_LOGI(
            "ConnectSubsystem::execute_put_state_task suppressed reason=%u for local playback",
            static_cast<unsigned>(task.reason));
        return PutStateResult{
            .ok = true,
            .deferred = false,
            .http_status = 0,
            .grpc_status = {},
            .retry_after_ms = 0,
            .error_code = BackoffErrorCode::kNone,
            .error_message = {},
            .cluster = std::nullopt,
        };
    }

    if (task.reason == PutStateReason::PLAYER_STATE_CHANGED &&
        (!is_spotify_song ||
         player_.playback_origin() != player::PlaybackOrigin::kLocal)) {
        CONNECT_LOGI(
            "ConnectSubsystem::execute_put_state_task suppressed PLAYER_STATE_CHANGED "
            "(eligible=%d local_origin=%d)",
            is_spotify_song ? 1 : 0,
            player_.playback_origin() == player::PlaybackOrigin::kLocal ? 1 : 0);
        return PutStateResult{
            .ok = true,
            .deferred = false,
            .http_status = 0,
            .grpc_status = {},
            .retry_after_ms = 0,
            .error_code = BackoffErrorCode::kNone,
            .error_message = {},
            .cluster = std::nullopt,
        };
    }

    const std::string dev_id = devices_.local_device_id();
    if (dev_id.empty()) {
        CONNECT_LOGW("ConnectSubsystem::execute_put_state_task: local device ID is empty");
        return PutStateResult{
            .ok = false,
            .deferred = false,
            .http_status = 0,
            .grpc_status = {},
            .retry_after_ms = 0,
            .error_code = BackoffErrorCode::kPutStateFailed,
            .error_message = "Local Connect device ID is empty",
            .cluster = std::nullopt,
        };
    }
    const PutStateRequest req = assemble_put_state_request(task);
    const PutStateResult res = client_.put_state(dev_id, req, task.wake_devices);
    if (!res.ok && !res.deferred) {
        CONNECT_LOGW(
            "ConnectSubsystem::execute_put_state_task failed reason=%u http=%d err_code=%d msg=%s",
            static_cast<unsigned>(task.reason),
            res.http_status,
            static_cast<int>(res.error_code),
            res.error_message.c_str());
    }
    return res;
}

void ConnectSubsystem::enqueue_put_state(QueuedPutStateTask task) {
    {
        std::lock_guard<std::mutex> lock(queue_mutex_);
        if (worker_stop_requested_) {
            return;
        }
        // Coalesce consecutive PLAYER_STATE_CHANGED tasks so rapid player events upload latest state.
        if (task.kind == WorkerTaskKind::kPutState &&
            task.reason == PutStateReason::PLAYER_STATE_CHANGED &&
            !put_state_queue_.empty() &&
            put_state_queue_.back().kind == WorkerTaskKind::kPutState &&
            put_state_queue_.back().reason == PutStateReason::PLAYER_STATE_CHANGED) {
            put_state_queue_.back() = std::move(task);
        } else {
            put_state_queue_.push_back(std::move(task));
        }
    }
    queue_cv_.notify_one();
}

void ConnectSubsystem::purge_pending_local_player_state_tasks() {
    std::lock_guard<std::mutex> lock(queue_mutex_);
    put_state_queue_.erase(
        std::remove_if(
            put_state_queue_.begin(),
            put_state_queue_.end(),
            [](const QueuedPutStateTask& item) {
                return item.kind == WorkerTaskKind::kPutState &&
                       item.reason == PutStateReason::PLAYER_STATE_CHANGED;
            }),
        put_state_queue_.end());
}

void ConnectSubsystem::put_state_worker_loop() {
    while (true) {
        QueuedPutStateTask task;
        {
            std::unique_lock<std::mutex> lock(queue_mutex_);
            queue_cv_.wait(lock, [this]() {
                return worker_stop_requested_ || !put_state_queue_.empty();
            });
            if (worker_stop_requested_) {
                break;
            }
            task = std::move(put_state_queue_.front());
            put_state_queue_.pop_front();
        }

        switch (task.kind) {
            case WorkerTaskKind::kPutState: {
                const PutStateResult res = execute_put_state_task(task);
                if (!res.ok && !res.deferred) {
                    emit_diagnostic("put_state", "put_state_failed", res.error_message);
                }
                break;
            }
            case WorkerTaskKind::kSetDeviceInactive: {
                if (is_vault_mode_active()) {
                    break;
                }
                const std::string local_id = devices_.local_device_id();
                if (!local_id.empty()) {
                    SetDeviceInactiveRequest inactive_req;
                    inactive_req.device_id = local_id;
                    inactive_req.notify_others = false;
                    inactive_req.client_side_timestamp = current_epoch_ms();
                    const SimpleHttpResult res =
                        client_.send_set_device_inactive(local_id, inactive_req);
                    if (!res.ok) {
                        CONNECT_LOGW(
                            "ConnectSubsystem worker: send_set_device_inactive failed http=%d err=%s",
                            res.http_status,
                            res.error_message.c_str());
                    }
                }
                break;
            }
            case WorkerTaskKind::kProxyTransfer: {
                if (is_vault_mode_active()) {
                    break;
                }
                if (!task.proxy_transfer_target_device_id.empty()) {
                    const TransferOutcome outcome =
                        transfer_manager_.transfer_to_connect_state_device(
                            task.proxy_transfer_target_device_id);
                    if (!outcome.ok) {
                        CONNECT_LOGW(
                            "ConnectSubsystem worker: proxy_transfer failed target=%s err=%s",
                            task.proxy_transfer_target_device_id.c_str(),
                            outcome.error_description.c_str());
                    }
                }
                break;
            }
            case WorkerTaskKind::kDeleteDevice: {
                const std::string local_id = devices_.local_device_id();
                if (!local_id.empty() && !client_.connection_id().empty()) {
                    const SimpleHttpResult res = client_.delete_device(local_id);
                    if (res.ok || res.http_status == 404) {
                        {
                            std::lock_guard<std::mutex> lock(state_mutex_);
                            pending_vault_server_delete_ = false;
                        }
                        CONNECT_LOGI(
                            "ConnectSubsystem worker: deleted device_id=%s from connect-state for Vault isolation (http=%d)",
                            local_id.c_str(),
                            res.http_status);
                        emit_diagnostic("vault", "device_deleted_from_connect", local_id);
                    } else {
                        CONNECT_LOGW(
                            "ConnectSubsystem worker: delete_device for Vault isolation failed http=%d err=%s",
                            res.http_status,
                            res.error_message.c_str());
                    }
                }
                break;
            }
        }
    }
}

void ConnectSubsystem::on_player_state_changed(
    const player::ContextPlayerImpl::ConnectPlayerSnapshot& snapshot,
    bool track_changed) {
    // Never upload mirrored remote state back to Spotify as if it were local state.
    if (player_.playback_origin() != player::PlaybackOrigin::kLocal) {
        return;
    }

    // Active Vault context (even with normal queued tracks) or Vault track:
    // immediately block outbound PutState/Connect updates and deregister this device
    // from connect-state/v1/devices/{local_id}.
    if (player::SpotifyPlaybackPolicy::is_vault_snapshot(snapshot)) {
        enter_vault_isolation(true);
        return;
    }

    // Non-Vault non-Spotify-eligible playback (e.g. local device audio files):
    // lift Vault blockade if context explicitly switched away from Vault, while still
    // suppressing PutState for non-eligible local tracks.
    if (!player::SpotifyPlaybackPolicy::is_connect_eligible_snapshot(snapshot)) {
        bool exited_vault = false;
        {
            std::lock_guard<std::mutex> lock(state_mutex_);
            local_active_ = false;
            was_playing_ = false;
            started_playing_at_ms_ = 0;
            if (vault_isolated_ && !snapshot.context_uri.empty()) {
                vault_isolated_ = false;
                pending_vault_server_delete_ = false;
                last_need_full_player_state_ = true;
                exited_vault = true;
            }
        }
        if (exited_vault) {
            client_.set_outbound_updates_blocked(false);
            notify_state_listeners();
        }
        return;
    }

    bool force_full_state = false;
    bool exited_vault = false;
    const uint64_t now_ms = current_epoch_ms();
    {
        std::lock_guard<std::mutex> lock(state_mutex_);
        if (!running_) {
            return;
        }
        if (vault_isolated_) {
            vault_isolated_ = false;
            pending_vault_server_delete_ = false;
            last_need_full_player_state_ = true;
            exited_vault = true;
        }
        if (is_active_playing_phase(snapshot.playback_phase)) {
            if (!local_active_ || !was_playing_ || started_playing_at_ms_ == 0) {
                // liborbit [x19+0x1288] -> 0xdf0074: record started_playing_at when local
                // playback starts (never bumped by metadata decoration or pause ticks).
                started_playing_at_ms_ = now_ms;
                was_playing_ = true;
            }
            local_active_ = true;
        } else if (snapshot.playback_phase ==
                       player::ContextPlayerImpl::SessionPlaybackPhase::Idle &&
                   snapshot.context_uri.empty() &&
                   snapshot.context_url.empty() &&
                   !snapshot.current_track.has_value()) {
            local_active_ = false;
            was_playing_ = false;
            started_playing_at_ms_ = 0;
        }
        force_full_state = last_need_full_player_state_;
    }

    if (exited_vault) {
        client_.set_outbound_updates_blocked(false);
        notify_state_listeners();
    }

    if (is_active_playing_phase(snapshot.playback_phase)) {
        state_restore_.cancel_pending_recovery();
    }

    QueuedPutStateTask task;
    task.kind = WorkerTaskKind::kPutState;
    task.reason = PutStateReason::PLAYER_STATE_CHANGED;
    task.only_write_player_state =
        !force_full_state &&
        !track_changed &&
        devices_.has_received_cluster_update_after_backend_connection();
    task.wake_devices = false;
    task.snapshot = snapshot;
    enqueue_put_state(std::move(task));
}

void ConnectSubsystem::handle_cluster_changed(const Cluster& cluster) {
    if (is_vault_mode_active()) {
        const int64_t local_now_ms = static_cast<int64_t>(current_epoch_ms());
        {
            std::lock_guard<std::mutex> lock(state_mutex_);
            if (cluster.server_timestamp_ms > 0 && local_now_ms > 0) {
                clock_skew_ms_ = local_now_ms - cluster.server_timestamp_ms;
            }
            last_need_full_player_state_ = true;
            last_cluster_active_device_id_ = cluster.active_device_id;
        }
        local_device_reporter_.set_needs_local_devices(false);
        return;
    }

    const std::string local_id = devices_.local_device_id();

    state_restore_.on_cluster_update(cluster);
    group_enricher_.on_cluster_updated(cluster);
    local_device_reporter_.set_needs_local_devices(cluster.needs_local_devices);

    bool should_clear_active_volume_slot = false;
    bool became_inactive_remote = false;
    bool needs_state_updates_edge = false;
    bool need_full_state = cluster.need_full_player_state;
    bool local_was_active = false;
    uint64_t local_started_playing_at_ms = 0;
    int64_t skew_ms = 0;
    const int64_t local_now_ms = static_cast<int64_t>(current_epoch_ms());
    const bool local_activating = !local_id.empty() && is_being_activated(local_id);

    {
        std::lock_guard<std::mutex> lock(state_mutex_);
        if (!running_) {
            return;
        }
        // liborbit ConnectManager::onClusterUpdate @ 0xdb3260..0xdb329c ->
        // adjustTimestamps @ 0xdb28c0..0xdb2968: update Connect server clock skew.
        if (cluster.server_timestamp_ms > 0 && local_now_ms > 0) {
            clock_skew_ms_ = local_now_ms - cluster.server_timestamp_ms;
        }
        skew_ms = clock_skew_ms_;
        local_was_active = local_active_;
        local_started_playing_at_ms = started_playing_at_ms_;
        needs_state_updates_edge = cluster.needs_state_updates && !last_needs_state_updates_;
        last_needs_state_updates_ = cluster.needs_state_updates;
        last_need_full_player_state_ = cluster.need_full_player_state;

        if (cluster.active_device_id != last_cluster_active_device_id_) {
            last_cluster_active_device_id_ = cluster.active_device_id;
            should_clear_active_volume_slot = true;
        }
    }

    if (should_clear_active_volume_slot) {
        client_.volume_throttler().clear_target("");
    }

    if (!cluster.active_device_id.empty() && cluster.active_device_id != local_id) {
        const int64_t adjusted_cluster_changed_ms =
            cluster.changed_timestamp_ms > 0
                ? std::max<int64_t>(1, cluster.changed_timestamp_ms + skew_ms)
                : 0;
        // 1:1 with liborbit ConnectStateImpl::onClusterChanged (0xdb6984..0xdb69f4,
        // 0xdb6fb0..0xdb6fe4 -> 0xdf0074, "Ignoring other active device" @ 0x3475ec):
        // Compare ONLY local started_playing_at (when locally active) against
        // cluster.changed_timestamp_ms rebased into local clock — never general state,
        // metadata decoration, or pause timestamps.
        const bool stale_cluster_vs_local =
            local_was_active &&
            local_started_playing_at_ms > 0 &&
            adjusted_cluster_changed_ms > 0 &&
            static_cast<int64_t>(local_started_playing_at_ms) > adjusted_cluster_changed_ms;

        if (local_activating || stale_cluster_vs_local) {
            CONNECT_LOGI(
                "ConnectSubsystem::handle_cluster_changed: ignoring other active device (%s) "
                "because local timestamp (%llu) is newer than cluster timestamp (%lld) "
                "(local_activating=%d cluster_ts=%lld)",
                cluster.active_device_id.c_str(),
                static_cast<unsigned long long>(local_started_playing_at_ms),
                static_cast<long long>(adjusted_cluster_changed_ms),
                local_activating ? 1 : 0,
                static_cast<long long>(cluster.changed_timestamp_ms));
        } else {
            {
                std::lock_guard<std::mutex> lock(state_mutex_);
                became_inactive_remote = local_active_;
                local_active_ = false;
                was_playing_ = false;
                started_playing_at_ms_ = 0;
            }
            // Drop any queued pre-takeover local PLAYER_STATE_CHANGED PutState tasks
            // before sending BECAME_INACTIVE so a stale upload cannot race the takeover.
            purge_pending_local_player_state_tasks();
            state_restore_.cancel_pending_recovery();

            // 1:1 with liborbit ConnectStateImpl::onClusterChanged (0xdb6a38..0xdb6b74 ->
            // ConnectProxyPlayer::becomeInactive @ 0xdaaa2c -> local_context_player->pause
            // @ 0xdb6afc..0xdb6b5c -> ConnectProxyPlayer::updateRemotePlayerState @ 0xdaaab4):
            // Become inactive (origin=kRemoteMirrored) BEFORE pausing local audio so no
            // spurious local is_paused=true state is ever emitted to Esperanto/UI, then
            // immediately push the authoritative remote PlayerState.
            const auto local_snap = player_.snapshot_for_connect();
            if (became_inactive_remote || is_active_playing_phase(local_snap.playback_phase)) {
                CONNECT_LOGI(
                    "ConnectSubsystem: remote takeover by %s; becoming inactive and pausing local playback",
                    cluster.active_device_id.c_str());
                player_.pause_for_remote_takeover();
                QueuedPutStateTask inactive_task;
                inactive_task.kind = WorkerTaskKind::kSetDeviceInactive;
                enqueue_put_state(std::move(inactive_task));
                emit_diagnostic("cluster", "remote_takeover", cluster.active_device_id);
            }

            const MirroredRemotePlaybackState mirrored =
                build_mirrored_remote_state(cluster, skew_ms);
            player_.apply_remote_mirrored_state(mirrored);
        }
    } else if (!local_id.empty() && cluster.active_device_id == local_id) {
        {
            std::lock_guard<std::mutex> lock(state_mutex_);
            local_active_ = true;
        }
        player_.clear_remote_mirrored_state();
    } else {
        const auto snap = player_.snapshot_for_connect();
        if (!is_active_playing_phase(snap.playback_phase)) {
            std::lock_guard<std::mutex> lock(state_mutex_);
            local_active_ = false;
        }
        player_.clear_remote_mirrored_state();
    }

    if (needs_state_updates_edge && is_local_active()) {
        const auto current_snap = player_.snapshot_for_connect();
        if (player::SpotifyPlaybackPolicy::is_connect_eligible_snapshot(current_snap)) {
            CONNECT_LOGI(
                "ConnectSubsystem: Cluster.needs_state_updates transitioned false -> true; forcing PutState");
            QueuedPutStateTask task;
            task.kind = WorkerTaskKind::kPutState;
            task.reason = PutStateReason::PLAYER_STATE_CHANGED;
            task.only_write_player_state = !need_full_state;
            task.wake_devices = false;
            task.snapshot = current_snap;
            enqueue_put_state(std::move(task));
        }
    }

    notify_state_listeners();
    notify_volume_listeners();
}

void ConnectSubsystem::handle_restore_transfer_blob(const CachedTransferBlob& blob) {
    if (!is_running() || blob.transfer_data.empty()) {
        return;
    }
    const std::string local_id = devices_.local_device_id();
    const std::string b64 = base64_encode(
        blob.transfer_data.data(),
        blob.transfer_data.size());
    const std::string cmd_json =
        "{\"endpoint\":\"transfer\",\"data\":\"" + b64 +
        "\",\"options\":{\"restore_paused\":\"restore\"}}";
    const bool ok = player_.apply_connect_remote_command(
        "transfer", cmd_json, local_id, 0, 0);
    if (!ok) {
        CONNECT_LOGW(
            "ConnectSubsystem::handle_restore_transfer_blob: LoadLastTransferBlob apply failed");
        emit_diagnostic("state_restore", "restore_failed", {});
    } else {
        CONNECT_LOGI(
            "ConnectSubsystem::handle_restore_transfer_blob: restored cached TransferState (%zu bytes)",
            blob.transfer_data.size());
        emit_diagnostic("state_restore", "restore_applied", {});
    }
}

void ConnectSubsystem::handle_remote_volume_command(const SetVolumeCommand& cmd) {
    if (cmd.volume < 0) {
        CONNECT_LOGW("ConnectSubsystem::handle_remote_volume_command: ignoring negative volume=%d", cmd.volume);
        return;
    }
    const uint32_t vol = static_cast<uint32_t>(
        std::min<int32_t>(cmd.volume, static_cast<int32_t>(kMaxVolumeSteps)));

    if (!cmd.group_device_identifier.empty()) {
        if (!client_.volume_throttler().should_apply_remote_volume(vol, cmd.group_device_identifier)) {
            return;
        }
        {
            std::lock_guard<std::mutex> lock(state_mutex_);
            group_device_volumes_[cmd.group_device_identifier] = vol;
        }
        notify_volume_listeners();
        return;
    }

    if (!client_.volume_throttler().should_apply_remote_volume(vol, "")) {
        return;
    }

    DeviceInfo local = devices_.local_device_info();
    local.volume = vol;
    local.has_volume = true;
    devices_.set_local_device_info(local);
    {
        std::lock_guard<std::mutex> lock(state_mutex_);
        local_volume_reason_ = "remote";
    }

    std::function<void(uint32_t)> vol_cb;
    {
        std::lock_guard<std::mutex> lock(cb_mutex_);
        vol_cb = local_volume_callback_;
    }
    if (vol_cb) {
        vol_cb(vol);
    }
    notify_local_volume_listeners(vol, LocalVolumeReason::kSystem);
    notify_volume_listeners();

    const auto local_snap = player_.snapshot_for_connect();
    if (!player::SpotifyPlaybackPolicy::is_private_or_local_snapshot(local_snap)) {
        QueuedPutStateTask task;
        task.kind = WorkerTaskKind::kPutState;
        task.reason = PutStateReason::VOLUME_CHANGED;
        task.only_write_player_state = false;
        enqueue_put_state(std::move(task));
    }
}

void ConnectSubsystem::handle_remote_logout_command(const LogoutCommand& /*cmd*/) {
    CONNECT_LOGI("ConnectSubsystem: received remote Logout command");
    emit_diagnostic("dealer", "remote_logout", {});
    {
        std::lock_guard<std::mutex> lock(state_mutex_);
        running_ = false;
    }
    std::function<void()> cb;
    {
        std::lock_guard<std::mutex> lock(cb_mutex_);
        cb = logout_callback_;
    }
    if (cb) {
        cb();
    }
    if (dealer_.is_on_worker_thread()) {
        schedule_stop_from_logout();
    } else {
        stop();
    }
}

void ConnectSubsystem::handle_remote_backend_metadata_command(
    const SetBackendMetadataCommand& cmd) {
    DeviceInfo local = devices_.local_device_info();
    for (const auto& [k, v] : cmd.metadata) {
        local.metadata_map[k] = v;
    }
    devices_.set_local_device_info(local);

    if (is_vault_mode_active()) {
        return;
    }

    QueuedPutStateTask task;
    task.kind = WorkerTaskKind::kPutState;
    task.reason = PutStateReason::BACKEND_METADATA_APPLIED;
    task.only_write_player_state = false;
    enqueue_put_state(std::move(task));
}

uint64_t ConnectSubsystem::add_cluster_listener(ConnectDevicesImpl::ClusterListener listener) {
    return devices_.add_cluster_listener(std::move(listener));
}

void ConnectSubsystem::remove_cluster_listener(uint64_t listener_id) {
    devices_.remove_cluster_listener(listener_id);
}

uint64_t ConnectSubsystem::add_dodo_listener(ConnectDevicesImpl::DodoListener listener) {
    return devices_.add_dodo_listener(std::move(listener));
}

void ConnectSubsystem::remove_dodo_listener(uint64_t listener_id) {
    devices_.remove_dodo_listener(listener_id);
}

void ConnectSubsystem::set_local_volume_callback(std::function<void(uint32_t)> callback) {
    std::lock_guard<std::mutex> lock(cb_mutex_);
    local_volume_callback_ = std::move(callback);
}

void ConnectSubsystem::set_logout_callback(std::function<void()> callback) {
    std::lock_guard<std::mutex> lock(cb_mutex_);
    logout_callback_ = std::move(callback);
}

uint64_t ConnectSubsystem::add_state_listener(StateListener listener) {
    std::lock_guard<std::mutex> lock(cb_mutex_);
    const uint64_t id = next_listener_id_++;
    state_listeners_.emplace_back(id, std::move(listener));
    return id;
}

void ConnectSubsystem::remove_state_listener(uint64_t listener_id) {
    std::lock_guard<std::mutex> lock(cb_mutex_);
    for (auto it = state_listeners_.begin(); it != state_listeners_.end(); ++it) {
        if (it->first == listener_id) {
            state_listeners_.erase(it);
            return;
        }
    }
}

uint64_t ConnectSubsystem::add_volume_listener(VolumeListener listener) {
    std::lock_guard<std::mutex> lock(cb_mutex_);
    const uint64_t id = next_listener_id_++;
    volume_listeners_.emplace_back(id, std::move(listener));
    return id;
}

void ConnectSubsystem::remove_volume_listener(uint64_t listener_id) {
    std::lock_guard<std::mutex> lock(cb_mutex_);
    for (auto it = volume_listeners_.begin(); it != volume_listeners_.end(); ++it) {
        if (it->first == listener_id) {
            volume_listeners_.erase(it);
            return;
        }
    }
}

uint64_t ConnectSubsystem::add_local_volume_listener(LocalVolumeListener listener) {
    std::lock_guard<std::mutex> lock(cb_mutex_);
    const uint64_t id = next_listener_id_++;
    local_volume_listeners_.emplace_back(id, std::move(listener));
    return id;
}

void ConnectSubsystem::remove_local_volume_listener(uint64_t listener_id) {
    std::lock_guard<std::mutex> lock(cb_mutex_);
    for (auto it = local_volume_listeners_.begin(); it != local_volume_listeners_.end(); ++it) {
        if (it->first == listener_id) {
            local_volume_listeners_.erase(it);
            return;
        }
    }
}

void ConnectSubsystem::notify_state_listeners() {
    std::vector<StateListener> copy;
    {
        std::lock_guard<std::mutex> lock(cb_mutex_);
        copy.reserve(state_listeners_.size());
        for (const auto& [id, cb] : state_listeners_) {
            if (cb) copy.push_back(cb);
        }
    }
    for (const auto& cb : copy) {
        cb();
    }
}

void ConnectSubsystem::notify_volume_listeners() {
    std::vector<VolumeListener> copy;
    {
        std::lock_guard<std::mutex> lock(cb_mutex_);
        if (volume_listeners_.empty()) return;
        copy.reserve(volume_listeners_.size());
        for (const auto& [id, cb] : volume_listeners_) {
            if (cb) copy.push_back(cb);
        }
    }
    const ConnectVolumeSnapshot snap = current_volume_snapshot();
    for (const auto& cb : copy) {
        cb(snap);
    }
}

void ConnectSubsystem::notify_local_volume_listeners(uint32_t volume, LocalVolumeReason reason) {
    std::vector<LocalVolumeListener> copy;
    {
        std::lock_guard<std::mutex> lock(cb_mutex_);
        copy.reserve(local_volume_listeners_.size());
        for (const auto& [id, cb] : local_volume_listeners_) {
            if (cb) copy.push_back(cb);
        }
    }
    for (const auto& cb : copy) {
        cb(volume, reason);
    }
}

TransferOutcome ConnectSubsystem::transfer(
    const std::string& target_device_id,
    const TransferOptionsParams& options,
    const std::vector<std::string>& interaction_ids,
    bool dodo) {
    if (is_vault_mode_active()) {
        return TransferOutcome{
            .ok = false,
            .intention_id = {},
            .target_device_id = target_device_id,
            .finish_reason = FinishReason::kFailed,
            .ack_id = {},
            .error_description = "Connect transfer is disabled during Vault playback",
            .reasons = {"vault_context_active"},
        };
    }
    TransferOutcome outcome;
    if (dodo) {
        TransferRequest req;
        req.target_device_id = target_device_id;
        req.device_type = ConnectDeviceType::kLoggedIn;
        req.options = options;
        req.interaction_ids = interaction_ids;
        req.dodo_id = "true";
        outcome = transfer_manager_.transfer_to_device(req);
    } else {
        outcome = transfer_manager_.transfer_to_connect_state_device(
            target_device_id, {}, options, interaction_ids);
    }
    notify_state_listeners();
    return outcome;
}

TransferOutcome ConnectSubsystem::pull(const TransferOptionsParams& options) {
    const std::string local_id = devices_.local_device_id();
    if (is_vault_mode_active()) {
        return TransferOutcome{
            .ok = false,
            .intention_id = {},
            .target_device_id = local_id,
            .finish_reason = FinishReason::kFailed,
            .ack_id = {},
            .error_description = "Connect pull is disabled during Vault playback",
            .reasons = {"vault_context_active"},
        };
    }
    TransferOutcome outcome = transfer_manager_.transfer_to_connect_state_device(
        local_id, {}, options, {});
    notify_state_listeners();
    return outcome;
}

AckHttpResult ConnectSubsystem::send_player_command(
    const std::string& target_device_id,
    const std::string& command_json,
    const std::string& intent_id) {
    const std::string local_id = devices_.local_device_id();
    const std::string dst = target_device_id.empty() ? local_id : target_device_id;
    return client_.send_player_command(
        local_id, dst, command_json, "connect", intent_id, false);
}

AckHttpResult ConnectSubsystem::rename(
    const std::string& target_device_id,
    const std::string& new_name) {
    const std::string local_id = devices_.local_device_id();
    const std::string dst = target_device_id.empty() ? local_id : target_device_id;
    RenameCommand cmd;
    cmd.rename_to = new_name;
    AckHttpResult res = client_.rename(local_id, dst, cmd);
    if (res.ok && (dst == local_id || dst.empty())) {
        DeviceInfo local = devices_.local_device_info();
        local.name = new_name;
        devices_.set_local_device_info(local);
        notify_state_listeners();
    }
    return res;
}

SimpleHttpResult ConnectSubsystem::logout(const std::string& target_device_id) {
    const std::string local_id = devices_.local_device_id();
    const std::string dst = target_device_id.empty() ? local_id : target_device_id;
    LogoutCommand cmd;
    SimpleHttpResult res = client_.logout(local_id, dst, cmd);
    notify_state_listeners();
    return res;
}

PutStateResult ConnectSubsystem::notify_audio_route_changed(
    const std::vector<AudioOutputDeviceInfo>& outputs) {
    DeviceInfo local = devices_.local_device_info();
    if (!outputs.empty() && is_audio_output_device_info_populated(outputs.front())) {
        local.audio_output_device_info = outputs.front();
    } else {
        local.audio_output_device_info.reset();
    }
    devices_.set_local_device_info(local);

    const auto local_snap = player_.snapshot_for_connect();
    if (player::SpotifyPlaybackPolicy::is_private_or_local_snapshot(local_snap)) {
        notify_state_listeners();
        return PutStateResult{
            .ok = true,
            .deferred = false,
            .http_status = 0,
            .grpc_status = {},
            .retry_after_ms = 0,
            .error_code = BackoffErrorCode::kNone,
            .error_message = {},
            .cluster = std::nullopt,
        };
    }

    QueuedPutStateTask task;
    task.kind = WorkerTaskKind::kPutState;
    task.reason = PutStateReason::AUDIO_DRIVER_INFO_CHANGED;
    task.only_write_player_state = false;
    PutStateResult res = execute_put_state_task(task);
    notify_state_listeners();
    return res;
}

void ConnectSubsystem::set_preferred_incarnation(
    const std::string& device_id,
    std::optional<uint32_t> preferred_login_type) {
    {
        std::lock_guard<std::mutex> lock(state_mutex_);
        preferred_incarnation_login_type_ = preferred_login_type;
    }
    devices_.set_preferred_incarnation(device_id);
    notify_state_listeners();
}

std::optional<uint32_t> ConnectSubsystem::preferred_login_type() const {
    std::lock_guard<std::mutex> lock(state_mutex_);
    return preferred_incarnation_login_type_;
}

AckHttpResult ConnectSubsystem::add_device_to_group(
    const std::string& target_device_id,
    const std::string& group_device_id) {
    AddDeviceToGroupCommand cmd;
    cmd.group_device_identifier = group_device_id;
    AckHttpResult res = client_.add_device_to_group(
        devices_.local_device_id(), target_device_id, cmd);
    if (res.ok) {
        group_enricher_.request_refresh_async();
    }
    return res;
}

AckHttpResult ConnectSubsystem::remove_device_from_group(
    const std::string& target_device_id,
    const std::string& group_device_id) {
    RemoveDeviceFromGroupCommand cmd;
    cmd.group_device_identifier = group_device_id;
    AckHttpResult res = client_.remove_device_from_group(
        devices_.local_device_id(), target_device_id, cmd);
    if (res.ok && !group_device_id.empty()) {
        {
            std::lock_guard<std::mutex> lock(state_mutex_);
            group_device_volumes_.erase(group_device_id);
        }
        client_.volume_throttler().clear_target(group_device_id);
        group_enricher_.on_device_removed_from_group(group_device_id);
    }
    return res;
}

AckHttpResult ConnectSubsystem::delete_group(const std::string& group_device_id) {
    DeleteGroupCommand cmd;
    cmd.group_instance = group_device_id;
    AckHttpResult res = client_.delete_group(
        devices_.local_device_id(), group_device_id, cmd);
    if (res.ok && !group_device_id.empty()) {
        {
            std::lock_guard<std::mutex> lock(state_mutex_);
            group_device_volumes_.erase(group_device_id);
        }
        client_.volume_throttler().clear_target(group_device_id);
        group_enricher_.on_group_deleted(group_device_id);
    }
    return res;
}

bool ConnectSubsystem::is_local_active() const {
    if (is_vault_mode_active()) {
        return false;
    }
    if (devices_.is_local_device_active()) {
        return true;
    }
    std::lock_guard<std::mutex> lock(state_mutex_);
    return local_active_;
}

bool ConnectSubsystem::is_being_activated(std::string_view device_id) const {
    const auto active_intent = transfer_manager_.active_intention();
    return active_intent.has_value() && !active_intent->is_finished() &&
           active_intent->target_device_id() == device_id;
}

bool ConnectSubsystem::has_received_cluster_update_after_backend_connection() const {
    return devices_.has_received_cluster_update_after_backend_connection();
}

bool ConnectSubsystem::perform_discovery() {
    if (is_vault_mode_active()) {
        return false;
    }
    local_device_reporter_.trigger_report_if_needed();
    return devices_.perform_discovery();
}

PutStateResult ConnectSubsystem::refresh_cluster() {
    if (is_vault_mode_active()) {
        return PutStateResult{
            .ok = true,
            .deferred = false,
            .http_status = 0,
            .grpc_status = {},
            .retry_after_ms = 0,
            .error_code = BackoffErrorCode::kNone,
            .error_message = {},
            .cluster = std::nullopt,
        };
    }
    QueuedPutStateTask task;
    task.kind = WorkerTaskKind::kPutState;
    task.reason = PutStateReason::PICKER_OPENED;
    task.only_write_player_state = false;
    task.wake_devices = true;
    return execute_put_state_task(task);
}

SimpleHttpResult ConnectSubsystem::wake_sleeping_cluster_devices() {
    if (is_vault_mode_active()) {
        return SimpleHttpResult{
            .ok = true,
            .http_status = 0,
            .error_code = BackoffErrorCode::kNone,
            .error_message = {},
        };
    }
    return client_.wake_up_sleeping_cluster();
}

AckHttpResult ConnectSubsystem::volume_set(
    uint32_t volume,
    const std::string& group_device_id) {
    const uint32_t bounded = volume > kMaxVolumeSteps ? kMaxVolumeSteps : volume;
    const std::string local_id = devices_.local_device_id();
    const std::string active_id = devices_.active_device_id();
    const std::string target_id =
        !group_device_id.empty()
            ? (!active_id.empty() ? active_id : group_device_id)
            : (!active_id.empty() ? active_id : local_id);

    if (!group_device_id.empty()) {
        std::lock_guard<std::mutex> lock(state_mutex_);
        group_device_volumes_[group_device_id] = bounded;
    }

    if (group_device_id.empty() && (target_id == local_id || active_id.empty())) {
        DeviceInfo local = devices_.local_device_info();
        local.volume = bounded;
        local.has_volume = true;
        devices_.set_local_device_info(local);
        {
            std::lock_guard<std::mutex> lock(state_mutex_);
            local_volume_reason_ = "user";
        }
        std::function<void(uint32_t)> vol_cb;
        {
            std::lock_guard<std::mutex> lock(cb_mutex_);
            vol_cb = local_volume_callback_;
        }
        if (vol_cb) {
            vol_cb(bounded);
        }
        notify_local_volume_listeners(bounded, LocalVolumeReason::kUser);
        notify_volume_listeners();
        const auto local_snap = player_.snapshot_for_connect();
        if (player::SpotifyPlaybackPolicy::is_private_or_local_snapshot(local_snap)) {
            return AckHttpResult{
                .ok = true,
                .throttled = false,
                .http_status = 0,
                .error_code = BackoffErrorCode::kNone,
                .ack_id = {},
                .error_message = {},
            };
        }
        QueuedPutStateTask task;
        task.kind = WorkerTaskKind::kPutState;
        task.reason = PutStateReason::VOLUME_CHANGED;
        task.only_write_player_state = false;
        const auto put_res = execute_put_state_task(task);
        return AckHttpResult{
            .ok = put_res.ok || put_res.deferred,
            .throttled = put_res.deferred,
            .http_status = put_res.http_status,
            .error_code = put_res.error_code,
            .ack_id = {},
            .error_message = put_res.error_message,
        };
    }

    std::string group_instance;
    if (!group_device_id.empty() && !active_id.empty()) {
        if (const auto gd = devices_.group_data_for_device(active_id); gd.has_value()) {
            group_instance = gd->group_instance;
        }
    }

    AckHttpResult res = client_.set_volume(
        local_id, target_id, bounded, group_device_id, group_instance);
    if (res.ok || res.throttled) {
        notify_volume_listeners();
    }
    return res;
}

AckHttpResult ConnectSubsystem::volume_up(
    uint32_t step,
    const std::string& group_device_id) {
    const ConnectVolumeSnapshot snap = current_volume_snapshot();
    uint32_t base = snap.volume;
    if (!group_device_id.empty()) {
        const auto it = snap.group_device_volumes.find(group_device_id);
        if (it != snap.group_device_volumes.end()) {
            base = it->second;
        }
    }
    const uint32_t next = (kMaxVolumeSteps - base < step) ? kMaxVolumeSteps : (base + step);
    return volume_set(next, group_device_id);
}

AckHttpResult ConnectSubsystem::volume_down(
    uint32_t step,
    const std::string& group_device_id) {
    const ConnectVolumeSnapshot snap = current_volume_snapshot();
    uint32_t base = snap.volume;
    if (!group_device_id.empty()) {
        const auto it = snap.group_device_volumes.find(group_device_id);
        if (it != snap.group_device_volumes.end()) {
            base = it->second;
        }
    }
    const uint32_t next = base > step ? (base - step) : 0U;
    return volume_set(next, group_device_id);
}

ConnectVolumeSnapshot ConnectSubsystem::current_volume_snapshot() const {
    ConnectVolumeSnapshot snap;
    snap.active_device_connect_state_identifier = devices_.active_device_id();
    snap.local_volume = devices_.local_device_info().volume;

    // Start with enriched Connect-Group v1 member volumes, then overlay optimistic local overrides.
    snap.group_device_volumes = devices_.group_device_volume_values_snapshot();
    {
        std::lock_guard<std::mutex> lock(state_mutex_);
        for (const auto& [member_id, vol] : group_device_volumes_) {
            snap.group_device_volumes[member_id] = vol;
        }
        snap.local_reason = local_volume_reason_;
    }

    // Apply any active per-member wanted volume overrides from VolumeThrottler.
    for (auto& [member_id, vol] : snap.group_device_volumes) {
        if (const auto wanted_member = client_.volume_throttler().active_wanted_volume(member_id)) {
            vol = *wanted_member;
        }
    }

    if (const auto wanted = client_.volume_throttler().active_wanted_volume("")) {
        snap.volume = *wanted;
    } else if (!snap.active_device_connect_state_identifier.empty()) {
        snap.volume = devices_.device_volume(snap.active_device_connect_state_identifier);
    } else {
        snap.volume = snap.local_volume;
    }
    return snap;
}

std::vector<SingleDodo> ConnectSubsystem::list_dodos() const {
    return devices_.dodos_snapshot();
}

ClusterHttpResult ConnectSubsystem::switch_to_dodo(const std::string& cs_id) {
    SetDoDoRequest req;
    req.dodo1 = devices_.local_device_id();
    req.dodo2 = cs_id;
    return client_.set_dodo(req);
}

ClusterHttpResult ConnectSubsystem::create_new_dodo(const std::string& name) {
    SetDoDoRequest req;
    req.dodo1 = devices_.local_device_id();
    req.dodo2 = !name.empty() ? name : devices_.local_device_id();
    return client_.set_dodo(req);
}

ClusterHttpResult ConnectSubsystem::end_dodo() {
    SetDoDoRequest req;
    req.dodo1 = devices_.local_device_id();
    req.dodo2 = {};
    return client_.set_dodo(req);
}

}  // namespace spotify::connectstate
