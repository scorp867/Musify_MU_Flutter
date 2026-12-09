#include "AudioEngine.h"
#include "ContextProcessor.h"
#include "ProtobufWireHelper.h"
#include "cache/DiskCache.h"
#include "connect/ConnectEsperantoProtos.h"
#include "connect/ConnectRpcExecutor.h"
#include "connect/ConnectServiceImpl.h"
#include "connect/ConnectStateProtos.h"
#include "connect/ConnectSubsystem.h"
#include "connect/ConnectVolumeServiceImpl.h"
#include "connect/DodoServiceImpl.h"
#include "content_delivery/HeadFileManager.h"
#include "content_delivery/StorageResolveClient.h"
#include "drm/PlayPlayLicenseClient.h"
#include "metadata/TrackInfoProvider.h"
#include "network/AuthSessionStore.h"
#include "network/NativeHttpClient.h"
#include "network/NativeLog.h"
#include "network/NativeTrafficController.h"
#include "offline/OfflineDownloadManager.h"
#include "player/ContextPlayerImpl.h"
#include "rendering/AudioTrackPlayer.h"
#include "rendering/CoreAudioTrackPlayer.h"
#include "rendering/CosmosTrackPlayer.h"
#include "rendering/RoutingTrackPlayer.h"
#include "rendering/UnplayableTrackPlayer.h"
#include "streamer/FileStreamerImpl.h"
#include "streamer/IAudioQualityPolicy.h"
#include "streamer/UserAudioQualityPolicy.h"

#include "dart_api_dl.h"

#include <atomic>
#include <cstdlib>
#include <cstring>
#include <memory>
#include <mutex>
#include <string>
#include <string_view>
#include <utility>
#include <vector>

#define MUSIFY_EXPORT extern "C" __attribute__((visibility("default"))) __attribute__((used))

namespace {

std::atomic<int64_t> g_auth_refresh_port{0};
std::atomic<int64_t> g_offline_port{0};

char* alloc_c_string(const std::string& str) {
    auto* buf = static_cast<char*>(std::malloc(str.size() + 1));
    if (!buf) {
        return nullptr;
    }
    if (!str.empty()) {
        std::memcpy(buf, str.data(), str.size());
    }
    buf[str.size()] = '\0';
    return buf;
}

/// Process-wide singleton holding native liborbit Layer 4 playback services so Kodiak
/// metadata seeding, Tier 2 DiskCache, offline download queue, and auth session updates
/// work deterministically across all playback and JNI subsystems.
struct NativePlaybackServices {
    spotify::network::AuthSessionStore& auth_store;
    spotify::network::NativeHttpClient& http_client;
    spotify::cache::DiskCache& disk_cache;
    std::shared_ptr<spotify::streamer::UserAudioQualityPolicy> quality_policy;
    spotify::metadata::TrackInfoProvider track_info_provider;
    spotify::content_delivery::HeadFileManager head_file_manager;
    spotify::content_delivery::StorageResolveClient storage_resolve_client;
    spotify::drm::PlayPlayLicenseClient& playplay_license_client;
    spotify::streamer::FileStreamerImpl file_streamer;
    spotify::offline::OfflineDownloadManager offline_download_manager;

    NativePlaybackServices()
        : auth_store(spotify::network::AuthSessionStore::instance()),
          http_client(spotify::network::NativeHttpClient::defaultInstance()),
          disk_cache(spotify::cache::DiskCache::defaultInstance()),
          quality_policy(std::make_shared<spotify::streamer::UserAudioQualityPolicy>()),
          track_info_provider(auth_store, http_client, &disk_cache),
          head_file_manager(disk_cache, auth_store, http_client),
          storage_resolve_client(http_client),
          playplay_license_client(spotify::drm::PlayPlayLicenseClient::defaultInstance()),
          file_streamer(
              head_file_manager,
              storage_resolve_client,
              playplay_license_client,
              auth_store,
              quality_policy),
          offline_download_manager(
              disk_cache,
              track_info_provider,
              head_file_manager,
              storage_resolve_client,
              playplay_license_client,
              auth_store,
              http_client,
              quality_policy,
              file_streamer) {}

    [[nodiscard]] spotify::player::PlaybackQualityData buildPlaybackQualityData() const {
        const auto tel = file_streamer.activeQualityTelemetry();
        const auto creds = auth_store.snapshot();
        spotify::player::PlaybackQualityData out;
        out.present = true;
        out.target_bitrate_available = tel.target_available;
        out.hifi_status = 0U;  // HIFI_STATUS_NONE
        out.target_bitrate_level =
            spotify::streamer::UserAudioQualityPolicy::qualityTierToBitrateLevelWire(
                tel.requested_tier == spotify::streamer::StreamQualityTier::Auto
                    ? tel.effective_target_tier
                    : tel.requested_tier);
        if (tel.active_format_code >= 0) {
            out.bitrate_level =
                spotify::streamer::UserAudioQualityPolicy::formatCodeToBitrateLevelWire(
                    tel.active_format_code);
        } else {
            out.bitrate_level = out.target_bitrate_level;
        }
        if (tel.is_local_file) {
            out.strategy = 5U;     // BITRATE_STRATEGY_LOCAL_FILE
            out.file_origin = 3U;  // FILE_ORIGIN_LOCAL
        } else if (tel.from_disk_cache) {
            out.strategy = 4U;     // BITRATE_STRATEGY_CACHED_FILE
            out.file_origin = 1U;  // FILE_ORIGIN_INTERNAL
        } else {
            out.strategy = 1U;     // BITRATE_STRATEGY_BEST_MATCHING
            out.file_origin = 1U;  // FILE_ORIGIN_INTERNAL
        }
        out.highest_available_quality =
            spotify::streamer::UserAudioQualityPolicy::isPremiumCatalogue(creds.catalogue)
                ? 4U   // BITRATE_LEVEL_VERY_HIGH
                : 3U;  // BITRATE_LEVEL_HIGH
        return out;
    }

    static NativePlaybackServices& instance() {
        static NativePlaybackServices s_services;
        return s_services;
    }
};

std::shared_ptr<spotify::player::rendering::TrackPlayer> buildRoutingTrackPlayer(
    AudioEngine* engine,
    const std::shared_ptr<spotify::player::rendering::CosmosTrackPlayer>& cosmos_player) {
    auto& services = NativePlaybackServices::instance();
    auto core_player = std::make_shared<spotify::player::rendering::CoreAudioTrackPlayer>(
        engine,
        services.file_streamer,
        services.track_info_provider);
    auto audio_player = std::make_shared<spotify::player::rendering::AudioTrackPlayer>(
        std::move(core_player),
        services.track_info_provider);
    auto unplayable_player = std::make_shared<spotify::player::rendering::UnplayableTrackPlayer>();

    // 1:1 with liborbit-jni-spotify.so PlayerRenderingSetupImpl (`0x0f4a718` AudioTrackPlayer,
    // `0x0f4a728` CosmosTrackPlayer — mutually exclusive via `track_player` metadata).
    std::vector<std::shared_ptr<spotify::player::rendering::TrackPlayer>> child_players;
    child_players.push_back(std::move(audio_player));
    if (cosmos_player) {
        child_players.push_back(cosmos_player);
    }
    return std::make_shared<spotify::player::rendering::RoutingTrackPlayer>(
        std::move(child_players),
        std::move(unplayable_player));
}

int32_t map_error_name_to_proto_code(std::string_view name) noexcept {
    if (name == "PLAYBACK_STUCK") return 1;
    if (name == "PLAYBACK_ERROR" || name == "LOAD_FAILED") return 2;
    if (name == "SKIP_TO_PREV_RESTRICTED") return 9;
    if (name == "SKIP_TO_NEXT_RESTRICTED") return 10;
    if (name == "ONE_TRACK_UNPLAYABLE") return 19;
    if (name == "VIDEO_PLAYBACK_ERROR") return 24;
    if (name == "VIDEO_GEOGRAPHICALLY_RESTRICTED") return 25;
    if (name == "VIDEO_UNSUPPORTED_PLATFORM_VERSION") return 26;
    if (name == "VIDEO_UNSUPPORTED_CLIENT_VERSION") return 27;
    if (name == "VIDEO_UNSUPPORTED_KEY_SYSTEM") return 28;
    if (name == "VIDEO_MANIFEST_DELETED") return 29;
    if (name == "VIDEO_COUNTRY_RESTRICTED") return 30;
    if (name == "VIDEO_UNAVAILABLE") return 31;
    if (name == "VIDEO_CATALOGUE_RESTRICTED") return 32;
    if (name == "TIMEOUT") return 34;
    if (name == "SIGNAL_NOT_AVAILABLE") return 42;
    return 36;  // UNKNOWN
}

} // namespace

// ===========================================================================
// Engine lifecycle
// ===========================================================================

MUSIFY_EXPORT void* musify_engine_create() {
    auto* engine = new AudioEngine();
    return static_cast<void*>(engine);
}

MUSIFY_EXPORT void musify_engine_destroy(void* handle) {
    if (!handle) return;
    auto* engine = static_cast<AudioEngine*>(handle);
    delete engine;
}

// ===========================================================================
// Source loading & Direct Engine Controls
// ===========================================================================

MUSIFY_EXPORT int32_t musify_engine_load_local(void* handle, const char* path) {
    if (!handle) return static_cast<int32_t>(EngineStatus::ErrorInvalidArg);
    auto* engine = static_cast<AudioEngine*>(handle);
    return static_cast<int32_t>(engine->loadLocal(path));
}

MUSIFY_EXPORT int32_t musify_engine_play(void* handle) {
    if (!handle) return static_cast<int32_t>(EngineStatus::ErrorInvalidArg);
    auto* engine = static_cast<AudioEngine*>(handle);
    return static_cast<int32_t>(engine->play());
}

MUSIFY_EXPORT int32_t musify_engine_pause(void* handle) {
    if (!handle) return static_cast<int32_t>(EngineStatus::ErrorInvalidArg);
    auto* engine = static_cast<AudioEngine*>(handle);
    return static_cast<int32_t>(engine->pause());
}

MUSIFY_EXPORT int32_t musify_engine_seek_ms(void* handle, int64_t positionMs) {
    if (!handle) return static_cast<int32_t>(EngineStatus::ErrorInvalidArg);
    auto* engine = static_cast<AudioEngine*>(handle);
    return static_cast<int32_t>(engine->seekMs(positionMs));
}

MUSIFY_EXPORT void musify_engine_stop(void* handle) {
    if (!handle) return;
    auto* engine = static_cast<AudioEngine*>(handle);
    engine->stop();
}

MUSIFY_EXPORT int32_t musify_engine_set_playback_speed(void* handle, double speed) {
    if (!handle) return static_cast<int32_t>(EngineStatus::ErrorInvalidArg);
    auto* engine = static_cast<AudioEngine*>(handle);
    return static_cast<int32_t>(engine->setPlaybackSpeed(speed));
}

MUSIFY_EXPORT double musify_engine_get_playback_speed(void* handle) {
    if (!handle) return 1.0;
    auto* engine = static_cast<AudioEngine*>(handle);
    return engine->getPlaybackSpeed();
}

MUSIFY_EXPORT void musify_engine_set_crossfade_duration_ms(void* handle, int32_t duration_ms) {
    if (!handle) return;
    auto* engine = static_cast<AudioEngine*>(handle);
    engine->setCrossfadeDurationMs(duration_ms);
}

MUSIFY_EXPORT int32_t musify_engine_get_crossfade_duration_ms(void* handle) {
    if (!handle) return 0;
    auto* engine = static_cast<AudioEngine*>(handle);
    return engine->getCrossfadeDurationMs();
}

MUSIFY_EXPORT void musify_engine_set_duck_gain(void* handle, float gain) {
    if (!handle) return;
    auto* engine = static_cast<AudioEngine*>(handle);
    engine->setDuckGain(gain);
}

MUSIFY_EXPORT void musify_engine_notify_becoming_noisy(void* handle) {
    if (!handle) return;
    auto* engine = static_cast<AudioEngine*>(handle);
    engine->notifyAudioBecomingNoisy();
}

// ===========================================================================
// Telemetry (isLeaf-safe: no GC interaction, no allocation)
// ===========================================================================

MUSIFY_EXPORT int64_t musify_engine_get_position_ms(void* handle) {
    if (!handle) return 0;
    auto* engine = static_cast<AudioEngine*>(handle);
    return engine->getPositionMs();
}

MUSIFY_EXPORT int64_t musify_engine_get_duration_ms(void* handle) {
    if (!handle) return 0;
    auto* engine = static_cast<AudioEngine*>(handle);
    return engine->getDurationMs();
}

MUSIFY_EXPORT int32_t musify_engine_get_state(void* handle) {
    if (!handle) return static_cast<int32_t>(EngineState::Uninitialized);
    auto* engine = static_cast<AudioEngine*>(handle);
    return engine->getState();
}

MUSIFY_EXPORT int32_t musify_engine_get_underrun_count(void* handle) {
    if (!handle) return 0;
    auto* engine = static_cast<AudioEngine*>(handle);
    return engine->getUnderrunCount();
}

// ===========================================================================
// Memory helpers
// ===========================================================================

MUSIFY_EXPORT void musify_free_string(char* str) {
    if (str) {
        std::free(str);
    }
}

MUSIFY_EXPORT void musify_free_bytes(uint8_t* bytes) {
    if (bytes) {
        std::free(bytes);
    }
}

// ===========================================================================
// Native Auth Session, Client Header Profile & Kodiak Binary Extension Seeding
// ===========================================================================

MUSIFY_EXPORT void musify_set_auth_session(
        const char* access_token,
        const char* client_token,
        const char* sp_dc,
        const char* country,
        const char* catalogue,
        const char* accept_language,
        const char* cache_dir) {
    auto& services = NativePlaybackServices::instance();
    services.auth_store.updateSession(
        access_token,
        client_token,
        sp_dc,
        country,
        catalogue,
        accept_language,
        cache_dir);
    if (cache_dir && cache_dir[0] != '\0') {
        services.disk_cache.setBaseCacheDir(cache_dir);
        services.offline_download_manager.notifyStorageChanged();
    }
    if (access_token && access_token[0] != '\0') {
        services.http_client.warmUpConnections();
    }
}

MUSIFY_EXPORT void musify_set_audio_quality_settings(
        int32_t wifi_tier,
        int32_t cellular_tier,
        int32_t allow_auto_adjust,
        int32_t background_complete_active) {
    auto& services = NativePlaybackServices::instance();
    if (!services.quality_policy) {
        return;
    }
    spotify::streamer::AudioQualitySettings settings = services.quality_policy->settingsSnapshot();
    if (const auto parsed_wifi = spotify::streamer::parseStreamQualityTier(wifi_tier)) {
        settings.wifi_quality = *parsed_wifi;
    }
    if (const auto parsed_cell = spotify::streamer::parseStreamQualityTier(cellular_tier)) {
        settings.cellular_quality = *parsed_cell;
    }
    settings.allow_auto_adjust = (allow_auto_adjust != 0);
    settings.background_complete_active_track = (background_complete_active != 0);
    services.quality_policy->updateSettings(settings);
}

MUSIFY_EXPORT void musify_set_network_transport(
        int32_t transport_kind,
        int32_t offline_mode_active) {
    auto& services = NativePlaybackServices::instance();
    if (services.quality_policy) {
        const auto kind =
            spotify::streamer::parseNetworkTransportKind(transport_kind)
                .value_or(spotify::streamer::NetworkTransportKind::Unknown);
        services.quality_policy->updateTransport(kind, offline_mode_active != 0);
    }
    spotify::network::NativeTrafficController::instance().refreshRouteState();
    services.offline_download_manager.onEnvironmentChanged();
}

MUSIFY_EXPORT void musify_prefetch_track_head(const char* track_uri) {
    if (!track_uri || track_uri[0] == '\0') {
        return;
    }
    auto& services = NativePlaybackServices::instance();
    if (services.quality_policy && services.quality_policy->offlineModeSnapshot()) {
        return;
    }
    const auto cached = services.track_info_provider.getCached(std::string(track_uri));
    if (cached.has_value() && cached->hasPlayableSource()) {
        services.file_streamer.prefetchTrackHead(*cached);
    }
}

MUSIFY_EXPORT int64_t musify_get_native_audio_cache_bytes() {
    return static_cast<int64_t>(
        NativePlaybackServices::instance().disk_cache.computeTotalCacheBytes());
}

MUSIFY_EXPORT void musify_clear_unlocked_audio_cache() {
    auto& services = NativePlaybackServices::instance();
    services.head_file_manager.resetSessionState();
    services.storage_resolve_client.clearCache();
    services.disk_cache.clearUnlockedCache();
    services.offline_download_manager.notifyStorageChanged();
}

MUSIFY_EXPORT void musify_clear_native_audio_cache() {
    musify_clear_unlocked_audio_cache();
}

MUSIFY_EXPORT void musify_set_auth_refresh_port(int64_t dart_port) {
    g_auth_refresh_port.store(dart_port, std::memory_order_release);
    auto& auth_store = NativePlaybackServices::instance().auth_store;
    auth_store.setAuthRefreshPort(dart_port);
    if (dart_port == 0) {
        auth_store.set_refresh_request_callback(nullptr);
        return;
    }
    auth_store.set_refresh_request_callback([](int64_t reason_code) {
        const int64_t port = g_auth_refresh_port.load(std::memory_order_acquire);
        if (port == 0 || Dart_PostCObject_DL == nullptr) {
            return;
        }
        Dart_CObject msg;
        msg.type = Dart_CObject_kInt64;
        msg.value.as_int64 = reason_code;
        if (!Dart_PostCObject_DL(port, &msg)) {
            NET_LOGD(
                "Dart_PostCObject_DL(auth_refresh) returned false for port=%lld reason=%lld",
                static_cast<long long>(port),
                static_cast<long long>(reason_code));
        }
    });
}

MUSIFY_EXPORT void musify_set_client_profile(
        const char* client_id,
        const char* app_platform,
        const char* app_version,
        const char* user_agent,
        int32_t send_origin_headers) {
    NativePlaybackServices::instance().auth_store.set_client_profile(
        client_id,
        app_platform,
        app_version,
        user_agent,
        send_origin_headers != 0);
}

MUSIFY_EXPORT void musify_set_runtime_timezone(const char* timezone) {
    NativePlaybackServices::instance().auth_store.set_timezone(timezone);
}

MUSIFY_EXPORT void musify_metadata_seed_extension(
        int32_t extension_kind,
        const char* entity_uri,
        const uint8_t* payload,
        int32_t payload_len) {
    if (!entity_uri || !payload || payload_len <= 0) return;
    NativePlaybackServices::instance().track_info_provider.seedExtensionPayload(
        extension_kind,
        std::string(entity_uri),
        payload,
        static_cast<size_t>(payload_len));
}

MUSIFY_EXPORT void musify_reset_user_caches() {
    auto& services = NativePlaybackServices::instance();
    services.offline_download_manager.onSessionReset();
    services.head_file_manager.resetSessionState();
    services.track_info_provider.clearCache();
    services.storage_resolve_client.clearCache();
    services.playplay_license_client.clearUserState();
    services.disk_cache.clearUnlockedCache();
}

// ===========================================================================
// Spotify ContextProcessor & Queue Delimiter Pagination (1:1 with liborbit.so)
// ===========================================================================

MUSIFY_EXPORT void* musify_context_processor_create() {
    auto* cp = new spotify::player::ContextProcessor();
    return static_cast<void*>(cp);
}

MUSIFY_EXPORT void musify_context_processor_destroy(void* handle) {
    if (!handle) return;
    auto* cp = static_cast<spotify::player::ContextProcessor*>(handle);
    delete cp;
}

MUSIFY_EXPORT int32_t musify_context_processor_is_delimiter(const char* uri) {
    if (!uri) return 0;
    return spotify::player::ContextProcessor::is_delimiter(uri) ? 1 : 0;
}

MUSIFY_EXPORT int32_t musify_context_processor_set_context_proto(
        void* handle,
        const char* context_uri,
        const uint8_t* page_proto_bytes,
        int32_t page_proto_len,
        int32_t initial_index) {
    if (!handle) return -1;
    auto* cp = static_cast<spotify::player::ContextProcessor*>(handle);
    std::string page_url;
    std::string next_page_url;
    std::vector<spotify::player::context_view::Entry> tracks;
    if (page_proto_bytes && page_proto_len > 0) {
        spotify::player::decode_context_page(
            page_proto_bytes,
            static_cast<size_t>(page_proto_len),
            page_url,
            next_page_url,
            tracks);
    }
    cp->set_context(
        context_uri ? context_uri : "",
        page_url,
        tracks,
        next_page_url,
        initial_index);
    return 0;
}

MUSIFY_EXPORT int32_t musify_context_processor_parse_loaded_page_proto(
        void* handle,
        int32_t iteration,
        const uint8_t* page_proto_bytes,
        int32_t page_proto_len) {
    if (!handle) return -1;
    auto* cp = static_cast<spotify::player::ContextProcessor*>(handle);
    std::string page_url;
    std::string next_page_url;
    std::vector<spotify::player::context_view::Entry> tracks;
    if (page_proto_bytes && page_proto_len > 0) {
        spotify::player::decode_context_page(
            page_proto_bytes,
            static_cast<size_t>(page_proto_len),
            page_url,
            next_page_url,
            tracks);
    }
    cp->parseLoadedContextPage(
        iteration,
        page_url,
        tracks,
        next_page_url);
    return 0;
}

MUSIFY_EXPORT uint8_t* musify_context_processor_get_queue_proto(
        void* handle,
        int32_t max_next_count,
        int32_t* out_len) {
    if (!handle || !out_len) {
        if (out_len) *out_len = 0;
        return nullptr;
    }
    auto* cp = static_cast<spotify::player::ContextProcessor*>(handle);
    auto current = cp->get_current_track();
    auto next = cp->get_next_tracks(max_next_count);
    auto prev = cp->get_prev_tracks();

    const spotify::player::context_view::Entry* cur_ptr = current.has_value() ? &current.value() : nullptr;
    const int32_t iteration = cp->get_current_iteration();
    const uint64_t queue_rev = iteration > 0 ? static_cast<uint64_t>(iteration) : 0ULL;
    auto proto_bytes = spotify::player::encode_queue(cur_ptr, next, prev, queue_rev);

    *out_len = static_cast<int32_t>(proto_bytes.size());
    if (proto_bytes.empty()) return nullptr;

    auto* buffer = static_cast<uint8_t*>(std::malloc(proto_bytes.size()));
    if (!buffer) {
        *out_len = 0;
        return nullptr;
    }
    std::memcpy(buffer, proto_bytes.data(), proto_bytes.size());
    return buffer;
}

MUSIFY_EXPORT int32_t musify_context_processor_skip_next(void* handle) {
    if (!handle) return 0;
    auto* cp = static_cast<spotify::player::ContextProcessor*>(handle);
    return cp->skip_next() ? 1 : 0;
}

MUSIFY_EXPORT int32_t musify_context_processor_skip_prev(void* handle) {
    if (!handle) return 0;
    auto* cp = static_cast<spotify::player::ContextProcessor*>(handle);
    return cp->skip_prev() ? 1 : 0;
}

MUSIFY_EXPORT int32_t musify_context_processor_skip_to_index(void* handle, int32_t index) {
    if (!handle) return 0;
    auto* cp = static_cast<spotify::player::ContextProcessor*>(handle);
    return cp->skip_to_index(index) ? 1 : 0;
}

MUSIFY_EXPORT int32_t musify_context_processor_skip_to_uri(void* handle, const char* uri) {
    if (!handle || !uri) return 0;
    auto* cp = static_cast<spotify::player::ContextProcessor*>(handle);
    return cp->skip_to_uri(uri) ? 1 : 0;
}

MUSIFY_EXPORT int32_t musify_context_processor_skip_to_uid(void* handle, const char* uid) {
    if (!handle || !uid) return 0;
    auto* cp = static_cast<spotify::player::ContextProcessor*>(handle);
    return cp->skip_to_uid(uid) ? 1 : 0;
}

MUSIFY_EXPORT void musify_context_processor_set_shuffling(void* handle, int32_t shuffle) {
    if (!handle) return;
    auto* cp = static_cast<spotify::player::ContextProcessor*>(handle);
    cp->set_shuffling(shuffle != 0);
}

MUSIFY_EXPORT int32_t musify_context_processor_is_shuffling(void* handle) {
    if (!handle) return 0;
    auto* cp = static_cast<spotify::player::ContextProcessor*>(handle);
    return cp->is_shuffling() ? 1 : 0;
}

MUSIFY_EXPORT int32_t musify_context_processor_needs_next_page(void* handle) {
    if (!handle) return 0;
    auto* cp = static_cast<spotify::player::ContextProcessor*>(handle);
    return cp->needs_next_page() ? 1 : 0;
}

MUSIFY_EXPORT char* musify_context_processor_get_next_page_url(void* handle) {
    if (!handle) return nullptr;
    auto* cp = static_cast<spotify::player::ContextProcessor*>(handle);
    std::string url = cp->get_next_page_url();
    return strdup(url.c_str());
}

MUSIFY_EXPORT int32_t musify_context_processor_get_current_iteration(void* handle) {
    if (!handle) return 0;
    auto* cp = static_cast<spotify::player::ContextProcessor*>(handle);
    return cp->get_current_iteration();
}

MUSIFY_EXPORT int32_t musify_context_processor_get_current_index(void* handle) {
    if (!handle) return 0;
    auto* cp = static_cast<spotify::player::ContextProcessor*>(handle);
    return cp->get_current_index();
}

// ===========================================================================
// Dart DL API Initialization
// ===========================================================================

MUSIFY_EXPORT intptr_t musify_init_dart_api_dl(void* data) {
    return Dart_InitializeApiDL(data);
}

// ===========================================================================
// ContextPlayerImpl + PlayerRenderingSetup (1:1 with liborbit-jni-spotify.so)
// ===========================================================================

MUSIFY_EXPORT void* musify_cpi_create(void* engine_handle) {
    auto* engine = static_cast<AudioEngine*>(engine_handle);
    auto cosmos_player = std::make_shared<spotify::player::rendering::CosmosTrackPlayer>();
    auto routing_player = buildRoutingTrackPlayer(engine, cosmos_player);
    auto* cpi = new spotify::player::ContextPlayerImpl(
        std::move(routing_player),
        &NativePlaybackServices::instance().track_info_provider);
    cpi->set_playback_quality_provider([]() {
        return NativePlaybackServices::instance().buildPlaybackQualityData();
    });
    cpi->set_cosmos_track_player(std::move(cosmos_player));
    return static_cast<void*>(cpi);
}

MUSIFY_EXPORT void musify_cpi_destroy(void* handle) {
    if (!handle) return;
    auto* cpi = static_cast<spotify::player::ContextPlayerImpl*>(handle);
    if (auto cosmos = cpi->get_cosmos_track_player(); cosmos != nullptr) {
        cosmos->setCommandSink(nullptr);
    }
    cpi->shutdown();
    delete cpi;
}

MUSIFY_EXPORT void musify_cpi_set_audio_engine(void* handle, void* engine_handle) {
    if (!handle) return;
    auto* cpi = static_cast<spotify::player::ContextPlayerImpl*>(handle);
    auto* engine = static_cast<AudioEngine*>(engine_handle);
    auto cosmos_player = cpi->get_cosmos_track_player();
    if (!cosmos_player) {
        cosmos_player = std::make_shared<spotify::player::rendering::CosmosTrackPlayer>();
        cpi->set_cosmos_track_player(cosmos_player);
    }
    cpi->set_track_player(buildRoutingTrackPlayer(engine, cosmos_player));
}

MUSIFY_EXPORT int32_t musify_cpi_handle_command(
        void* handle,
        const char* method,
        const uint8_t* payload,
        int32_t payload_len) {
    if (!handle || !method) return 0;
    auto* cpi = static_cast<spotify::player::ContextPlayerImpl*>(handle);
    const size_t len = (payload && payload_len > 0) ? static_cast<size_t>(payload_len) : 0;
    return cpi->handle_command(std::string(method), payload, len) ? 1 : 0;
}

MUSIFY_EXPORT void musify_cpi_advance_to_next_track(void* handle) {
    if (!handle) return;
    auto* cpi = static_cast<spotify::player::ContextPlayerImpl*>(handle);
    cpi->advance_to_next_track();
}

MUSIFY_EXPORT uint8_t* musify_cpi_get_state(void* handle, int32_t* out_len) {
    if (!handle || !out_len) {
        if (out_len) *out_len = 0;
        return nullptr;
    }
    auto* cpi = static_cast<spotify::player::ContextPlayerImpl*>(handle);
    auto state_vec = cpi->get_state();
    *out_len = static_cast<int32_t>(state_vec.size());
    if (state_vec.empty()) {
        return nullptr;
    }
    auto* buffer = static_cast<uint8_t*>(std::malloc(state_vec.size()));
    if (!buffer) {
        *out_len = 0;
        return nullptr;
    }
    std::memcpy(buffer, state_vec.data(), state_vec.size());
    return buffer;
}

MUSIFY_EXPORT uint8_t* musify_cpi_get_queue(void* handle, int32_t* out_len) {
    if (!handle || !out_len) {
        if (out_len) *out_len = 0;
        return nullptr;
    }
    auto* cpi = static_cast<spotify::player::ContextPlayerImpl*>(handle);
    auto queue_vec = cpi->get_queue();
    *out_len = static_cast<int32_t>(queue_vec.size());
    if (queue_vec.empty()) {
        return nullptr;
    }
    auto* buffer = static_cast<uint8_t*>(std::malloc(queue_vec.size()));
    if (!buffer) {
        *out_len = 0;
        return nullptr;
    }
    std::memcpy(buffer, queue_vec.data(), queue_vec.size());
    return buffer;
}

// ---------------------------------------------------------------------------
// Callback registration using Dart NativePorts
// ---------------------------------------------------------------------------

MUSIFY_EXPORT void musify_cpi_set_state_changed_port(void* handle, int64_t dart_port) {
    if (!handle) return;
    auto* cpi = static_cast<spotify::player::ContextPlayerImpl*>(handle);
    if (dart_port == 0) {
        cpi->set_state_changed_callback(nullptr);
        return;
    }
    cpi->set_state_changed_callback([dart_port](const uint8_t* data, size_t len) {
        if (!data || len == 0 || Dart_PostCObject_DL == nullptr) return;
        Dart_CObject cobj;
        cobj.type = Dart_CObject_kTypedData;
        cobj.value.as_typed_data.type = Dart_TypedData_kUint8;
        cobj.value.as_typed_data.length = static_cast<intptr_t>(len);
        cobj.value.as_typed_data.values = data;
        if (!Dart_PostCObject_DL(dart_port, &cobj)) {
            PLAYER_REMOTE_LOGD(
                "Dart_PostCObject_DL(state_changed) returned false for port=%lld",
                static_cast<long long>(dart_port));
        }
    });
}

MUSIFY_EXPORT void musify_cpi_set_queue_changed_port(void* handle, int64_t dart_port) {
    if (!handle) return;
    auto* cpi = static_cast<spotify::player::ContextPlayerImpl*>(handle);
    if (dart_port == 0) {
        cpi->set_queue_changed_callback(nullptr);
        return;
    }
    cpi->set_queue_changed_callback([dart_port](const uint8_t* data, size_t len) {
        if (!data || len == 0 || Dart_PostCObject_DL == nullptr) return;
        Dart_CObject cobj;
        cobj.type = Dart_CObject_kTypedData;
        cobj.value.as_typed_data.type = Dart_TypedData_kUint8;
        cobj.value.as_typed_data.length = static_cast<intptr_t>(len);
        cobj.value.as_typed_data.values = data;
        if (!Dart_PostCObject_DL(dart_port, &cobj)) {
            PLAYER_REMOTE_LOGD(
                "Dart_PostCObject_DL(queue_changed) returned false for port=%lld",
                static_cast<long long>(dart_port));
        }
    });
}

MUSIFY_EXPORT void musify_cpi_set_error_port(void* handle, int64_t dart_port) {
    if (!handle) return;
    auto* cpi = static_cast<spotify::player::ContextPlayerImpl*>(handle);
    if (dart_port == 0) {
        cpi->set_error_callback(nullptr);
        return;
    }
    cpi->set_error_callback([dart_port](const std::string& error_code, const std::string& message) {
        if (Dart_PostCObject_DL == nullptr) return;
        const int32_t proto_code = map_error_name_to_proto_code(error_code);
        std::unordered_map<std::string, std::string> data;
        if (!message.empty()) {
            data["reasons"] = message;
            const std::string_view msg_sv(message);
            const std::string_view marker = "(track_uri=";
            const size_t start = msg_sv.find(marker);
            if (start != std::string_view::npos) {
                const size_t uri_start = start + marker.size();
                const size_t uri_end = msg_sv.find(')', uri_start);
                if (uri_end != std::string_view::npos && uri_end > uri_start) {
                    data["track_uri"] = std::string(msg_sv.substr(uri_start, uri_end - uri_start));
                }
            }
        }
        const auto err_bytes = spotify::player::StateEmitter::encode_context_player_error(
            proto_code,
            message.empty() ? error_code : message,
            data);
        if (err_bytes.empty()) return;

        Dart_CObject cobj;
        cobj.type = Dart_CObject_kTypedData;
        cobj.value.as_typed_data.type = Dart_TypedData_kUint8;
        cobj.value.as_typed_data.length = static_cast<intptr_t>(err_bytes.size());
        cobj.value.as_typed_data.values = err_bytes.data();
        if (!Dart_PostCObject_DL(dart_port, &cobj)) {
            PLAYER_REMOTE_LOGD(
                "Dart_PostCObject_DL(player_error) returned false for port=%lld",
                static_cast<long long>(dart_port));
        }
    });
}

// ===========================================================================
// CosmosTrackPlayer (`sp://videoplayer/v1`) & Video Policy/Config FFI Bridge
// ===========================================================================

MUSIFY_EXPORT void musify_videoplayer_set_command_port(void* cpi_handle, int64_t dart_port) {
    if (!cpi_handle) return;
    auto* cpi = static_cast<spotify::player::ContextPlayerImpl*>(cpi_handle);
    auto cosmos = cpi->get_cosmos_track_player();
    if (!cosmos) return;
    if (dart_port == 0) {
        cosmos->setCommandSink(nullptr);
        return;
    }
    cosmos->setCommandSink([dart_port](const std::string& json_utf8) {
        if (json_utf8.empty() || Dart_PostCObject_DL == nullptr) return;
        Dart_CObject cobj;
        cobj.type = Dart_CObject_kString;
        cobj.value.as_string = json_utf8.c_str();
        if (!Dart_PostCObject_DL(dart_port, &cobj)) {
            PLAYER_REMOTE_LOGD(
                "Dart_PostCObject_DL(videoplayer_command) returned false for port=%lld len=%zu",
                static_cast<long long>(dart_port),
                json_utf8.size());
        }
    });
}

MUSIFY_EXPORT int32_t musify_videoplayer_subscribe(void* cpi_handle) {
    if (!cpi_handle) return -3;
    auto* cpi = static_cast<spotify::player::ContextPlayerImpl*>(cpi_handle);
    auto cosmos = cpi->get_cosmos_track_player();
    if (!cosmos) return -3;
    cosmos->subscribe();
    return 0;
}

MUSIFY_EXPORT int32_t musify_videoplayer_post_state(
    void* cpi_handle,
    const char* json_utf8,
    int32_t len) {
    if (!cpi_handle) return -3;
    auto* cpi = static_cast<spotify::player::ContextPlayerImpl*>(cpi_handle);
    auto cosmos = cpi->get_cosmos_track_player();
    if (!cosmos) return -3;
    if (!json_utf8 || len <= 0) return -1;
    return cosmos->postState(std::string_view(json_utf8, static_cast<size_t>(len)));
}

MUSIFY_EXPORT int32_t musify_videoplayer_post_advance(
    void* cpi_handle,
    const char* json_utf8,
    int32_t len) {
    if (!cpi_handle) return -3;
    auto* cpi = static_cast<spotify::player::ContextPlayerImpl*>(cpi_handle);
    auto cosmos = cpi->get_cosmos_track_player();
    if (!cosmos) return -3;
    if (!json_utf8 || len <= 0) return -1;
    return cosmos->postAdvance(std::string_view(json_utf8, static_cast<size_t>(len)));
}

MUSIFY_EXPORT int32_t musify_videoplayer_post_error(
    void* cpi_handle,
    const char* json_utf8,
    int32_t len) {
    if (!cpi_handle) return -3;
    auto* cpi = static_cast<spotify::player::ContextPlayerImpl*>(cpi_handle);
    auto cosmos = cpi->get_cosmos_track_player();
    if (!cosmos) return -3;
    if (!json_utf8 || len <= 0) return -1;
    return cosmos->postError(std::string_view(json_utf8, static_cast<size_t>(len)));
}

MUSIFY_EXPORT int32_t musify_videoplayer_post_event(
    void* cpi_handle,
    const char* json_utf8,
    int32_t len) {
    if (!cpi_handle) return -3;
    auto* cpi = static_cast<spotify::player::ContextPlayerImpl*>(cpi_handle);
    auto cosmos = cpi->get_cosmos_track_player();
    if (!cosmos) return -3;
    const std::string_view sv =
        (json_utf8 && len > 0) ? std::string_view(json_utf8, static_cast<size_t>(len))
                               : std::string_view{};
    return cosmos->postEvent(sv);
}

MUSIFY_EXPORT void musify_cpi_set_video_policy(
    void* cpi_handle,
    int32_t mixed_video_enabled,
    int32_t video_network_available) {
    if (!cpi_handle) return;
    auto* cpi = static_cast<spotify::player::ContextPlayerImpl*>(cpi_handle);
    cpi->set_video_policy(mixed_video_enabled != 0, video_network_available != 0);
}

MUSIFY_EXPORT void musify_cpi_set_video_config(
    void* cpi_handle,
    float playback_speed,
    const char* subtitle_lang,
    int32_t closed_captions) {
    if (!cpi_handle) return;
    auto* cpi = static_cast<spotify::player::ContextPlayerImpl*>(cpi_handle);
    cpi->set_video_config(
        playback_speed,
        subtitle_lang != nullptr ? std::string(subtitle_lang) : std::string{},
        closed_captions != 0);
}

// ===========================================================================
// ConnectSubsystem + Esperanto Services FFI Bridge (Items 126-130 + #47 §2)
// ===========================================================================

namespace {

struct NativeConnectBundle {
    spotify::connectstate::ConnectSubsystem subsystem;
    spotify::connectstate::esperanto::ConnectServiceImpl connect_service;
    spotify::connectstate::esperanto::ConnectVolumeServiceImpl volume_service;
    spotify::connectstate::esperanto::DodoServiceImpl dodo_service;
    spotify::connectstate::esperanto::ConnectRpcExecutor rpc_executor;

    std::mutex state_request_mutex;
    spotify::connectstate::esperanto::StateRequest state_request;

    std::mutex stop_worker_mutex;
    std::thread stop_worker_thread;
    bool stop_in_progress{false};
    std::vector<std::pair<int64_t, int64_t>> stop_waiters;

    std::atomic<bool> destroyed{false};
    std::atomic<int64_t> state_port{0};
    std::atomic<int64_t> volume_port{0};
    std::atomic<int64_t> local_volume_port{0};
    std::atomic<int64_t> dodo_port{0};
    std::atomic<int64_t> install_spotify_port{0};
    std::atomic<int64_t> diagnostic_port{0};

    uint64_t state_listener_id{0};
    uint64_t volume_listener_id{0};
    uint64_t local_volume_listener_id{0};
    uint64_t dodo_listener_id{0};

    explicit NativeConnectBundle(spotify::player::ContextPlayerImpl& player)
        : subsystem(
              player,
              NativePlaybackServices::instance().auth_store,
              NativePlaybackServices::instance().http_client),
          connect_service(subsystem),
          volume_service(subsystem),
          dodo_service(subsystem),
          rpc_executor(connect_service, volume_service, dodo_service) {}
};

void post_bytes_to_dart_port(int64_t port, const std::vector<uint8_t>& bytes) {
    if (port == 0 || Dart_PostCObject_DL == nullptr) {
        return;
    }
    static constexpr uint8_t kEmptyByte = 0;
    Dart_CObject cobj;
    cobj.type = Dart_CObject_kTypedData;
    cobj.value.as_typed_data.type = Dart_TypedData_kUint8;
    cobj.value.as_typed_data.length = static_cast<intptr_t>(bytes.size());
    cobj.value.as_typed_data.values = bytes.empty() ? &kEmptyByte : bytes.data();
    if (!Dart_PostCObject_DL(port, &cobj)) {
        CONNECT_LOGD(
            "Dart_PostCObject_DL(bytes) returned false for port=%lld len=%zu",
            static_cast<long long>(port),
            bytes.size());
    }
}

void post_string_to_dart_port(int64_t port, const std::string& str) {
    if (port == 0 || Dart_PostCObject_DL == nullptr) {
        return;
    }
    Dart_CObject cobj;
    cobj.type = Dart_CObject_kString;
    cobj.value.as_string = str.c_str();
    if (!Dart_PostCObject_DL(port, &cobj)) {
        CONNECT_LOGD(
            "Dart_PostCObject_DL(string) returned false for port=%lld len=%zu",
            static_cast<long long>(port),
            str.size());
    }
}

void post_int64_to_dart_port(int64_t port, int64_t value) {
    if (port == 0 || Dart_PostCObject_DL == nullptr) {
        return;
    }
    Dart_CObject cobj;
    cobj.type = Dart_CObject_kInt64;
    cobj.value.as_int64 = value;
    if (!Dart_PostCObject_DL(port, &cobj)) {
        CONNECT_LOGD(
            "Dart_PostCObject_DL(int64) returned false for port=%lld val=%lld",
            static_cast<long long>(port),
            static_cast<long long>(value));
    }
}

void post_rpc_result_to_dart_port(
    int64_t reply_port,
    int64_t request_id,
    spotify::connectstate::esperanto::EsperantoCallStatus status,
    const std::vector<uint8_t>& payload) {
    if (reply_port == 0 || Dart_PostCObject_DL == nullptr) {
        return;
    }
    static constexpr uint8_t kEmptyByte = 0;

    Dart_CObject elem_request_id;
    elem_request_id.type = Dart_CObject_kInt64;
    elem_request_id.value.as_int64 = request_id;

    Dart_CObject elem_status;
    elem_status.type = Dart_CObject_kInt32;
    elem_status.value.as_int32 = static_cast<int32_t>(status);

    Dart_CObject elem_payload;
    elem_payload.type = Dart_CObject_kTypedData;
    elem_payload.value.as_typed_data.type = Dart_TypedData_kUint8;
    elem_payload.value.as_typed_data.length = static_cast<intptr_t>(payload.size());
    elem_payload.value.as_typed_data.values =
        payload.empty() ? &kEmptyByte : payload.data();

    Dart_CObject* elements[3] = {
        &elem_request_id,
        &elem_status,
        &elem_payload,
    };

    Dart_CObject array_obj;
    array_obj.type = Dart_CObject_kArray;
    array_obj.value.as_array.length = 3;
    array_obj.value.as_array.values = elements;

    if (!Dart_PostCObject_DL(reply_port, &array_obj)) {
        CONNECT_LOGD(
            "Dart_PostCObject_DL(rpc_reply) returned false for port=%lld req_id=%lld",
            static_cast<long long>(reply_port),
            static_cast<long long>(request_id));
    }
}

void set_connect_port_atomic(
    NativeConnectBundle* bundle,
    std::atomic<int64_t>& target,
    int64_t dart_port) {
    if (!bundle) {
        return;
    }
    if (bundle->destroyed.load(std::memory_order_seq_cst)) {
        return;
    }
    target.store(dart_port, std::memory_order_seq_cst);
    if (bundle->destroyed.load(std::memory_order_seq_cst)) {
        target.store(0, std::memory_order_seq_cst);
    }
}

uint8_t* marshal_esperanto_result(
    const spotify::connectstate::esperanto::EsperantoCallResult& res,
    int32_t* out_len,
    int32_t* out_status) {
    if (out_status != nullptr) {
        *out_status = static_cast<int32_t>(res.status);
    }
    if (out_len == nullptr) {
        return nullptr;
    }
    if (res.payload.empty()) {
        *out_len = 0;
        return nullptr;
    }
    auto* buf = static_cast<uint8_t*>(std::malloc(res.payload.size()));
    if (buf == nullptr) {
        *out_len = 0;
        if (out_status != nullptr) {
            *out_status = static_cast<int32_t>(
                spotify::connectstate::esperanto::EsperantoCallStatus::kBackendFailure);
        }
        return nullptr;
    }
    std::memcpy(buf, res.payload.data(), res.payload.size());
    *out_len = static_cast<int32_t>(res.payload.size());
    return buf;
}

}  // namespace

MUSIFY_EXPORT void* musify_connect_create(void* cpi_handle) {
    if (!cpi_handle) {
        return nullptr;
    }
    auto* cpi = static_cast<spotify::player::ContextPlayerImpl*>(cpi_handle);
    auto* bundle = new (std::nothrow) NativeConnectBundle(*cpi);
    if (!bundle) {
        return nullptr;
    }

    bundle->rpc_executor.set_state_request_observer(
        [bundle](const spotify::connectstate::esperanto::StateRequest& req) {
            if (bundle->destroyed.load(std::memory_order_acquire)) {
                return;
            }
            std::lock_guard<std::mutex> lock(bundle->state_request_mutex);
            bundle->state_request = req;
        });
    bundle->rpc_executor.start();

    bundle->state_listener_id = bundle->subsystem.add_state_listener([bundle]() {
        if (bundle->destroyed.load(std::memory_order_acquire)) {
            return;
        }
        if (bundle->state_port.load(std::memory_order_acquire) == 0) {
            return;
        }
        spotify::connectstate::esperanto::StateRequest req;
        {
            std::lock_guard<std::mutex> lock(bundle->state_request_mutex);
            req = bundle->state_request;
        }
        const auto bytes = spotify::connectstate::esperanto::encode_state_response(
            bundle->connect_service.build_state_response(req));
        if (bundle->destroyed.load(std::memory_order_acquire)) {
            return;
        }
        const int64_t port = bundle->state_port.load(std::memory_order_acquire);
        if (port != 0) {
            post_bytes_to_dart_port(port, bytes);
        }
    });

    bundle->volume_listener_id = bundle->subsystem.add_volume_listener(
        [bundle](const spotify::connectstate::ConnectVolumeSnapshot& snap) {
            if (bundle->destroyed.load(std::memory_order_acquire)) {
                return;
            }
            if (bundle->volume_port.load(std::memory_order_acquire) == 0) {
                return;
            }
            const auto bytes = bundle->volume_service.encode_volume_snapshot(snap);
            if (bundle->destroyed.load(std::memory_order_acquire)) {
                return;
            }
            const int64_t port = bundle->volume_port.load(std::memory_order_acquire);
            if (port != 0) {
                post_bytes_to_dart_port(port, bytes);
            }
        });

    bundle->local_volume_listener_id = bundle->subsystem.add_local_volume_listener(
        [bundle](uint32_t vol, spotify::connectstate::LocalVolumeReason reason) {
            if (bundle->destroyed.load(std::memory_order_acquire)) {
                return;
            }
            if (bundle->local_volume_port.load(std::memory_order_acquire) == 0) {
                return;
            }
            const auto bytes = bundle->volume_service.encode_local_volume(vol, reason);
            if (bundle->destroyed.load(std::memory_order_acquire)) {
                return;
            }
            const int64_t port = bundle->local_volume_port.load(std::memory_order_acquire);
            if (port != 0) {
                post_bytes_to_dart_port(port, bytes);
            }
        });

    bundle->dodo_listener_id = bundle->subsystem.add_dodo_listener(
        [bundle](const std::vector<spotify::connectstate::SingleDodo>& dodos) {
            if (bundle->destroyed.load(std::memory_order_acquire)) {
                return;
            }
            if (bundle->dodo_port.load(std::memory_order_acquire) == 0) {
                return;
            }
            const auto bytes = bundle->dodo_service.encode_dodos(dodos);
            if (bundle->destroyed.load(std::memory_order_acquire)) {
                return;
            }
            const int64_t port = bundle->dodo_port.load(std::memory_order_acquire);
            if (port != 0) {
                post_bytes_to_dart_port(port, bytes);
            }
        });

    return static_cast<void*>(bundle);
}

MUSIFY_EXPORT void musify_connect_destroy(void* handle) {
    if (!handle) {
        return;
    }
    auto* bundle = static_cast<NativeConnectBundle*>(handle);
    bundle->destroyed.store(true, std::memory_order_seq_cst);
    bundle->state_port.store(0, std::memory_order_seq_cst);
    bundle->volume_port.store(0, std::memory_order_seq_cst);
    bundle->local_volume_port.store(0, std::memory_order_seq_cst);
    bundle->dodo_port.store(0, std::memory_order_seq_cst);
    bundle->install_spotify_port.store(0, std::memory_order_seq_cst);
    bundle->diagnostic_port.store(0, std::memory_order_seq_cst);

    bundle->subsystem.set_diagnostic_callback(nullptr);
    bundle->rpc_executor.set_state_request_observer(nullptr);

    if (bundle->state_listener_id != 0) {
        bundle->subsystem.remove_state_listener(bundle->state_listener_id);
        bundle->state_listener_id = 0;
    }
    if (bundle->volume_listener_id != 0) {
        bundle->subsystem.remove_volume_listener(bundle->volume_listener_id);
        bundle->volume_listener_id = 0;
    }
    if (bundle->local_volume_listener_id != 0) {
        bundle->subsystem.remove_local_volume_listener(bundle->local_volume_listener_id);
        bundle->local_volume_listener_id = 0;
    }
    if (bundle->dodo_listener_id != 0) {
        bundle->subsystem.remove_dodo_listener(bundle->dodo_listener_id);
        bundle->dodo_listener_id = 0;
    }

    std::thread stop_to_join;
    {
        std::lock_guard<std::mutex> lock(bundle->stop_worker_mutex);
        if (bundle->stop_worker_thread.joinable()) {
            stop_to_join = std::move(bundle->stop_worker_thread);
        }
    }
    if (stop_to_join.joinable()) {
        stop_to_join.join();
    }

    bundle->rpc_executor.stop();
    bundle->subsystem.stop();

    delete bundle;
}

MUSIFY_EXPORT int32_t musify_connect_start(
    void* handle,
    const uint8_t* device_info_bytes,
    int32_t len) {
    if (!handle || !device_info_bytes || len <= 0) {
        CONNECT_LOGE(
            "musify_connect_start rejected: invalid handle or empty DeviceInfo payload "
            "(handle=%p bytes=%p len=%d)",
            handle,
            static_cast<const void*>(device_info_bytes),
            len);
        return spotify::connectstate::ConnectSubsystem::kStartInvalidArgs;
    }
    auto* bundle = static_cast<NativeConnectBundle*>(handle);
    if (bundle->destroyed.load(std::memory_order_acquire)) {
        CONNECT_LOGE("musify_connect_start rejected: NativeConnectBundle is destroyed");
        return spotify::connectstate::ConnectSubsystem::kStartInvalidArgs;
    }
    bundle->rpc_executor.start();
    return bundle->subsystem.start(device_info_bytes, len);
}

MUSIFY_EXPORT void musify_connect_stop(void* handle) {
    if (!handle) {
        return;
    }
    auto* bundle = static_cast<NativeConnectBundle*>(handle);
    bundle->rpc_executor.stop();
    bundle->subsystem.stop();
}

MUSIFY_EXPORT int32_t musify_connect_stop_async(
    void* handle,
    int64_t request_id,
    int64_t reply_port) {
    if (!handle || reply_port == 0) {
        return -1;
    }
    if (Dart_PostCObject_DL == nullptr) {
        return -2;
    }
    auto* bundle = static_cast<NativeConnectBundle*>(handle);
    if (bundle->destroyed.load(std::memory_order_seq_cst)) {
        return -3;
    }

    std::thread finished_prev_stop;
    {
        std::lock_guard<std::mutex> lock(bundle->stop_worker_mutex);
        if (bundle->destroyed.load(std::memory_order_seq_cst)) {
            return -3;
        }
        bundle->stop_waiters.emplace_back(request_id, reply_port);
        if (bundle->stop_in_progress) {
            return 0;
        }
        if (bundle->stop_worker_thread.joinable()) {
            finished_prev_stop = std::move(bundle->stop_worker_thread);
        }
        bundle->stop_in_progress = true;
        bundle->stop_worker_thread = std::thread([bundle]() {
            bundle->rpc_executor.stop();
            bundle->subsystem.stop();

            std::vector<std::pair<int64_t, int64_t>> waiters;
            {
                std::lock_guard<std::mutex> lock(bundle->stop_worker_mutex);
                waiters.swap(bundle->stop_waiters);
                bundle->stop_in_progress = false;
            }
            if (!bundle->destroyed.load(std::memory_order_seq_cst)) {
                for (const auto& [req_id, port] : waiters) {
                    post_int64_to_dart_port(port, req_id);
                }
            }
        });
    }
    if (finished_prev_stop.joinable()) {
        finished_prev_stop.join();
    }
    return 0;
}

MUSIFY_EXPORT int32_t musify_connect_call_async(
    void* handle,
    int32_t service_id,
    const char* method,
    const uint8_t* payload,
    int32_t payload_len,
    int64_t request_id,
    int64_t reply_port) {
    if (!handle || !method || method[0] == '\0' || payload_len < 0 ||
        (payload_len > 0 && !payload) || reply_port == 0) {
        return spotify::connectstate::esperanto::ConnectRpcExecutor::kSubmitInvalidArgs;
    }
    auto* bundle = static_cast<NativeConnectBundle*>(handle);
    if (bundle->destroyed.load(std::memory_order_acquire)) {
        return spotify::connectstate::esperanto::ConnectRpcExecutor::kSubmitStopped;
    }
    return bundle->rpc_executor.submit(
        service_id,
        method,
        payload,
        payload_len,
        request_id,
        [reply_port](
            int64_t req_id,
            spotify::connectstate::esperanto::EsperantoCallStatus status,
            std::vector<uint8_t> res_payload) {
            post_rpc_result_to_dart_port(reply_port, req_id, status, res_payload);
        });
}

MUSIFY_EXPORT int32_t musify_connect_set_endpoints(
    void* handle,
    const char* spclient_base_url,
    const char* dealer_ws_url) {
    if (!handle) {
        return -1;
    }
    auto* bundle = static_cast<NativeConnectBundle*>(handle);
    if (bundle->destroyed.load(std::memory_order_acquire)) {
        return -1;
    }
    const std::string_view spclient_sv =
        spclient_base_url ? std::string_view(spclient_base_url) : std::string_view{};
    const std::string_view dealer_sv =
        dealer_ws_url ? std::string_view(dealer_ws_url) : std::string_view{};
    const int32_t rc = bundle->subsystem.set_endpoints(spclient_sv, dealer_sv);
    if (rc == 0 && !spclient_sv.empty()) {
        NativePlaybackServices::instance().track_info_provider.set_spclient_base_url(
            std::string(spclient_sv));
    }
    return rc;
}

MUSIFY_EXPORT int32_t musify_connect_reconnect(void* handle, int32_t reason_code) {
    if (!handle) {
        return -1;
    }
    auto* bundle = static_cast<NativeConnectBundle*>(handle);
    if (bundle->destroyed.load(std::memory_order_acquire)) {
        return -1;
    }
    return bundle->subsystem.reconnect(reason_code);
}

MUSIFY_EXPORT void musify_connect_set_network_available(void* handle, int32_t is_available) {
    if (!handle) {
        return;
    }
    auto* bundle = static_cast<NativeConnectBundle*>(handle);
    if (bundle->destroyed.load(std::memory_order_acquire)) {
        return;
    }
    bundle->subsystem.set_network_available(is_available != 0);
}

MUSIFY_EXPORT int32_t musify_connect_update_nsd_services(
    void* handle,
    const char* services_json_utf8) {
    if (!handle) {
        return -1;
    }
    auto* bundle = static_cast<NativeConnectBundle*>(handle);
    if (bundle->destroyed.load(std::memory_order_acquire)) {
        return -1;
    }
    return bundle->subsystem.update_nsd_services(
        services_json_utf8 ? std::string_view(services_json_utf8) : std::string_view{});
}

MUSIFY_EXPORT int32_t musify_connect_set_local_volume(
    void* handle,
    uint32_t volume_0_to_65535,
    int32_t volume_steps,
    int32_t reason_code) {
    if (!handle) {
        return -1;
    }
    auto* bundle = static_cast<NativeConnectBundle*>(handle);
    if (bundle->destroyed.load(std::memory_order_acquire)) {
        return -1;
    }
    return bundle->subsystem.set_local_volume(volume_0_to_65535, volume_steps, reason_code);
}

MUSIFY_EXPORT uint8_t* musify_connect_service_call(
    void* handle,
    const char* method,
    const uint8_t* payload,
    int32_t payload_len,
    int32_t* out_len,
    int32_t* out_status) {
    if (!handle || !method || payload_len < 0 || (payload_len > 0 && !payload)) {
        if (out_len) *out_len = 0;
        if (out_status) {
            *out_status = static_cast<int32_t>(
                spotify::connectstate::esperanto::EsperantoCallStatus::kInvalidArguments);
        }
        return nullptr;
    }
    auto* bundle = static_cast<NativeConnectBundle*>(handle);
    if (bundle->destroyed.load(std::memory_order_acquire)) {
        if (out_len) *out_len = 0;
        if (out_status) {
            *out_status = static_cast<int32_t>(
                spotify::connectstate::esperanto::EsperantoCallStatus::kBackendFailure);
        }
        return nullptr;
    }

    const std::string_view method_sv(method);
    const size_t len = static_cast<size_t>(payload_len);
    if (method_sv == "State") {
        spotify::connectstate::esperanto::StateRequest req;
        if (!spotify::connectstate::esperanto::decode_state_request(payload, len, req)) {
            spotify::connectstate::esperanto::EsperantoCallResult err{
                .status = spotify::connectstate::esperanto::EsperantoCallStatus::kDecodeError,
                .payload = {},
            };
            return marshal_esperanto_result(err, out_len, out_status);
        }
        {
            std::lock_guard<std::mutex> lock(bundle->state_request_mutex);
            bundle->state_request = req;
        }
    }

    const auto res = bundle->connect_service.dispatch(method_sv, payload, len);
    return marshal_esperanto_result(res, out_len, out_status);
}

MUSIFY_EXPORT uint8_t* musify_connect_volume_service_call(
    void* handle,
    const char* method,
    const uint8_t* payload,
    int32_t payload_len,
    int32_t* out_len,
    int32_t* out_status) {
    if (!handle || !method || payload_len < 0 || (payload_len > 0 && !payload)) {
        if (out_len) *out_len = 0;
        if (out_status) {
            *out_status = static_cast<int32_t>(
                spotify::connectstate::esperanto::EsperantoCallStatus::kInvalidArguments);
        }
        return nullptr;
    }
    auto* bundle = static_cast<NativeConnectBundle*>(handle);
    if (bundle->destroyed.load(std::memory_order_acquire)) {
        if (out_len) *out_len = 0;
        if (out_status) {
            *out_status = static_cast<int32_t>(
                spotify::connectstate::esperanto::EsperantoCallStatus::kBackendFailure);
        }
        return nullptr;
    }
    const auto res = bundle->volume_service.dispatch(
        method, payload, static_cast<size_t>(payload_len));
    return marshal_esperanto_result(res, out_len, out_status);
}

MUSIFY_EXPORT uint8_t* musify_dodo_service_call(
    void* handle,
    const char* method,
    const uint8_t* payload,
    int32_t payload_len,
    int32_t* out_len,
    int32_t* out_status) {
    if (!handle || !method || payload_len < 0 || (payload_len > 0 && !payload)) {
        if (out_len) *out_len = 0;
        if (out_status) {
            *out_status = static_cast<int32_t>(
                spotify::connectstate::esperanto::EsperantoCallStatus::kInvalidArguments);
        }
        return nullptr;
    }
    auto* bundle = static_cast<NativeConnectBundle*>(handle);
    if (bundle->destroyed.load(std::memory_order_acquire)) {
        if (out_len) *out_len = 0;
        if (out_status) {
            *out_status = static_cast<int32_t>(
                spotify::connectstate::esperanto::EsperantoCallStatus::kBackendFailure);
        }
        return nullptr;
    }
    const auto res = bundle->dodo_service.dispatch(
        method, payload, static_cast<size_t>(payload_len));
    return marshal_esperanto_result(res, out_len, out_status);
}

MUSIFY_EXPORT void musify_connect_set_state_port(void* handle, int64_t dart_port) {
    if (!handle) {
        return;
    }
    auto* bundle = static_cast<NativeConnectBundle*>(handle);
    set_connect_port_atomic(bundle, bundle->state_port, dart_port);
}

MUSIFY_EXPORT void musify_connect_set_volume_port(void* handle, int64_t dart_port) {
    if (!handle) {
        return;
    }
    auto* bundle = static_cast<NativeConnectBundle*>(handle);
    set_connect_port_atomic(bundle, bundle->volume_port, dart_port);
}

MUSIFY_EXPORT void musify_connect_set_local_volume_port(void* handle, int64_t dart_port) {
    if (!handle) {
        return;
    }
    auto* bundle = static_cast<NativeConnectBundle*>(handle);
    set_connect_port_atomic(bundle, bundle->local_volume_port, dart_port);
}

MUSIFY_EXPORT void musify_connect_set_dodo_port(void* handle, int64_t dart_port) {
    if (!handle) {
        return;
    }
    auto* bundle = static_cast<NativeConnectBundle*>(handle);
    set_connect_port_atomic(bundle, bundle->dodo_port, dart_port);
}

MUSIFY_EXPORT void musify_connect_set_install_spotify_port(void* handle, int64_t dart_port) {
    if (!handle) {
        return;
    }
    auto* bundle = static_cast<NativeConnectBundle*>(handle);
    set_connect_port_atomic(bundle, bundle->install_spotify_port, dart_port);
}

MUSIFY_EXPORT void musify_cpi_notify_becoming_noisy(void* handle) {
    if (!handle) return;
    auto* cpi = static_cast<spotify::player::ContextPlayerImpl*>(handle);
    cpi->notify_becoming_noisy();
}

MUSIFY_EXPORT int32_t musify_cpi_handle_command_async(
        void* handle,
        const char* method,
        const uint8_t* payload,
        int32_t payload_len,
        int64_t request_id,
        int64_t reply_port) {
    if (!handle || !method || method[0] == '\0' || payload_len < 0 ||
        (payload_len > 0 && !payload) || reply_port == 0) {
        return -1;
    }
    if (Dart_PostCObject_DL == nullptr) {
        return -2;
    }
    auto* cpi = static_cast<spotify::player::ContextPlayerImpl*>(handle);
    std::vector<uint8_t> payload_vec;
    if (payload && payload_len > 0) {
        payload_vec.assign(payload, payload + static_cast<size_t>(payload_len));
    }
    cpi->submit_command_async(
        std::string(method),
        std::move(payload_vec),
        [reply_port, request_id](spotify::player::EsperantoCommandResult res) {
            if (res.ok) {
                post_rpc_result_to_dart_port(
                    reply_port,
                    request_id,
                    spotify::connectstate::esperanto::EsperantoCallStatus::kOk,
                    res.payload);
            } else {
                std::vector<uint8_t> err_bytes(
                    res.error_message.begin(), res.error_message.end());
                post_rpc_result_to_dart_port(
                    reply_port,
                    request_id,
                    spotify::connectstate::esperanto::EsperantoCallStatus::kBackendFailure,
                    err_bytes);
            }
        });
    return 0;
}

MUSIFY_EXPORT void musify_connect_set_diagnostic_port(void* handle, int64_t dart_port) {
    if (!handle) {
        return;
    }
    auto* bundle = static_cast<NativeConnectBundle*>(handle);
    set_connect_port_atomic(bundle, bundle->diagnostic_port, dart_port);
    if (dart_port == 0 || bundle->destroyed.load(std::memory_order_acquire)) {
        bundle->subsystem.set_diagnostic_callback(nullptr);
        return;
    }
    bundle->subsystem.set_diagnostic_callback([bundle](const std::string& json_payload) {
        if (bundle->destroyed.load(std::memory_order_acquire) || json_payload.empty()) {
            return;
        }
        const int64_t port = bundle->diagnostic_port.load(std::memory_order_acquire);
        if (port != 0) {
            post_string_to_dart_port(port, json_payload);
        }
    });
}

// ===========================================================================
// Native Offline Availability & Download Manager FFI Bridge
// ===========================================================================

MUSIFY_EXPORT int32_t musify_offline_register_port(int64_t dart_port) {
    auto& mgr = NativePlaybackServices::instance().offline_download_manager;
    if (dart_port == 0) {
        g_offline_port.store(0, std::memory_order_release);
        mgr.setEventCallback(nullptr);
        return 0;
    }
    if (Dart_PostCObject_DL == nullptr) {
        return -2;
    }
    g_offline_port.store(dart_port, std::memory_order_release);
    mgr.setEventCallback([](const std::string& json_payload) {
        const int64_t port = g_offline_port.load(std::memory_order_acquire);
        if (port != 0) {
            post_string_to_dart_port(port, json_payload);
        }
    });
    return 0;
}

MUSIFY_EXPORT void musify_offline_set_user(const char* user_id) {
    NativePlaybackServices::instance().offline_download_manager.setUser(
        user_id ? std::string(user_id) : std::string{});
}

MUSIFY_EXPORT void musify_offline_purge_user(const char* user_id) {
    if (!user_id || user_id[0] == '\0') {
        return;
    }
    NativePlaybackServices::instance().offline_download_manager.purgeUser(std::string(user_id));
}

MUSIFY_EXPORT void musify_offline_set_policy(int32_t download_tier, int32_t allow_cellular) {
    const auto tier = spotify::streamer::parseStreamQualityTier(download_tier)
                          .value_or(spotify::streamer::StreamQualityTier::High);
    NativePlaybackServices::instance().offline_download_manager.setPolicy(
        tier, allow_cellular != 0);
}

MUSIFY_EXPORT int32_t musify_offline_add_context(
    const char* context_uri,
    const char* const* track_uris,
    int32_t count) {
    if (!context_uri || context_uri[0] == '\0' || count < 0 || (count > 0 && !track_uris)) {
        return -1;
    }
    std::vector<std::string> uris;
    uris.reserve(static_cast<size_t>(count));
    for (int32_t i = 0; i < count; ++i) {
        if (track_uris[i] && track_uris[i][0] != '\0') {
            uris.emplace_back(track_uris[i]);
        }
    }
    return NativePlaybackServices::instance().offline_download_manager.addContext(
        std::string(context_uri), uris);
}

MUSIFY_EXPORT int32_t musify_offline_remove_context(const char* context_uri) {
    if (!context_uri || context_uri[0] == '\0') {
        return -1;
    }
    return NativePlaybackServices::instance().offline_download_manager.removeContext(
        std::string(context_uri));
}

MUSIFY_EXPORT void musify_offline_remove_all() {
    NativePlaybackServices::instance().offline_download_manager.removeAll();
}

MUSIFY_EXPORT int32_t musify_offline_get_track_playability(const char* track_uri) {
    if (!track_uri || track_uri[0] == '\0') {
        return 0;
    }
    return NativePlaybackServices::instance().offline_download_manager.getTrackPlayability(
        std::string(track_uri));
}

MUSIFY_EXPORT char* musify_offline_get_snapshot_json() {
    const std::string json =
        NativePlaybackServices::instance().offline_download_manager.getSnapshotJson();
    return alloc_c_string(json);
}

MUSIFY_EXPORT void musify_offline_get_storage_stats(
    uint64_t* out_volatile_bytes,
    uint64_t* out_locked_bytes,
    uint64_t* out_free_bytes) {
    const auto stats =
        NativePlaybackServices::instance().offline_download_manager.getStorageStats();
    if (out_volatile_bytes) *out_volatile_bytes = stats.volatile_bytes;
    if (out_locked_bytes) *out_locked_bytes = stats.locked_bytes;
    if (out_free_bytes) *out_free_bytes = stats.free_bytes;
}

MUSIFY_EXPORT char* musify_offline_bulk_redownload_preflight(int32_t target_tier) {
    const std::string json =
        NativePlaybackServices::instance().offline_download_manager.getBulkRedownloadPreflightJson(
            target_tier);
    return alloc_c_string(json);
}

MUSIFY_EXPORT int32_t musify_offline_bulk_redownload_start(int32_t target_tier) {
    return NativePlaybackServices::instance().offline_download_manager.startBulkRedownload(
        target_tier);
}

MUSIFY_EXPORT void musify_offline_bulk_redownload_cancel() {
    NativePlaybackServices::instance().offline_download_manager.cancelBulkRedownload();
}
