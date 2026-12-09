// ============================================================================
// 1:1 Replicated Spotify ContextPlayerImpl & Connect Bidirectional Hooks
// Sources (`liborbit-jni-spotify.so` arm64):
// - ContextPlayerImpl command/state dispatcher & Connect state sync
// - ELF FileDescriptorProto `player.proto` (`0x635f80`)
// - `transfer_state.proto` (`0x60c1c4`), `playback.proto` (`0x60a6c0`),
//   `session.proto` (`0x60ba78`), `queue.proto` (`0x60a8d4`),
//   `context.proto` (`0x6094fc`), `context_page.proto` (`0x609700`),
//   `context_track.proto` (`0x609c74`), `context_player_options.proto` (`0x609924`),
//   `play_origin.proto` (`0x60a4d8`), `sleep_timer.proto` (`0x60be60`)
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

#include "ContextPlayerImpl.h"

#include "SpotifyPlaybackPolicy.h"
#include "../network/NativeLog.h"

#ifdef __ANDROID__
#include <android/log.h>
#define LOG_TAG "ContextPlayer"
#define LOGI(...) __android_log_print(ANDROID_LOG_INFO, LOG_TAG, __VA_ARGS__)
#define LOGE(...) __android_log_print(ANDROID_LOG_ERROR, LOG_TAG, __VA_ARGS__)
#define LOGW(...) __android_log_print(ANDROID_LOG_WARN, LOG_TAG, __VA_ARGS__)
#else
#define LOGI(...) do {} while (false)
#define LOGE(...) do {} while (false)
#define LOGW(...) do {} while (false)
#endif

#include <algorithm>
#include <array>
#include <cctype>
#include <charconv>
#include <chrono>
#include <climits>
#include <cmath>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <functional>
#include <iterator>
#include <random>
#include <utility>

namespace spotify::player {

namespace {

inline int64_t get_current_timestamp_ms() noexcept {
    const auto now = std::chrono::system_clock::now();
    return std::chrono::duration_cast<std::chrono::milliseconds>(now.time_since_epoch()).count();
}

inline uint64_t next_entropy_u64() noexcept {
    static std::atomic<uint64_t> counter{1};
    thread_local std::mt19937_64 rng([]() {
        std::random_device rd;
        const uint64_t t = static_cast<uint64_t>(
            std::chrono::steady_clock::now().time_since_epoch().count());
        return (static_cast<uint64_t>(rd()) << 32) ^ static_cast<uint64_t>(rd()) ^ t;
    }());
    return rng() ^ (counter.fetch_add(1, std::memory_order_relaxed) * 0x9e3779b97f4a7c15ULL);
}

/// 32-char lowercase hex `playback_id` (128-bit, matching `dealer_payload_officialspotify`).
std::string generate_playback_id_32hex() {
    const uint64_t hi = next_entropy_u64();
    const uint64_t lo = next_entropy_u64();
    char buf[33];
    std::snprintf(
        buf,
        sizeof(buf),
        "%016llx%016llx",
        static_cast<unsigned long long>(hi),
        static_cast<unsigned long long>(lo));
    return std::string(buf, 32);
}

/// 22-char base62 `session_id` (128-bit, matching `dealer_payload_officialspotify` e.g. `4FJQ78issEpmAghtBAAbee`).
std::string generate_session_id_base62() {
    static constexpr const char kBase62[] =
        "0123456789abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ";
    std::array<uint8_t, 16> num{};
    const uint64_t hi = next_entropy_u64();
    const uint64_t lo = next_entropy_u64();
    for (int i = 0; i < 8; ++i) {
        num[static_cast<size_t>(i)] = static_cast<uint8_t>((hi >> (56 - i * 8)) & 0xFFU);
        num[static_cast<size_t>(8 + i)] = static_cast<uint8_t>((lo >> (56 - i * 8)) & 0xFFU);
    }
    std::string encoded;
    encoded.reserve(22);
    for (int step = 0; step < 22; ++step) {
        uint32_t remainder = 0;
        for (size_t i = 0; i < 16; ++i) {
            const uint32_t cur = (remainder << 8) | static_cast<uint32_t>(num[i]);
            num[i] = static_cast<uint8_t>(cur / 62U);
            remainder = cur % 62U;
        }
        encoded.push_back(kBase62[remainder]);
    }
    std::reverse(encoded.begin(), encoded.end());
    return encoded;
}

/// 20-char lowercase hex track UID fallback (80-bit, matching `dealer_payload_officialspotify` e.g. `ca0d0fbd22d57ba4b058`).
std::string generate_hex_track_uid_20() {
    const uint64_t hi = next_entropy_u64();
    const uint32_t lo = static_cast<uint32_t>(next_entropy_u64() & 0xFFFFU);
    char buf[21];
    std::snprintf(
        buf,
        sizeof(buf),
        "%016llx%04x",
        static_cast<unsigned long long>(hi),
        static_cast<unsigned int>(lo));
    return std::string(buf, 20);
}

/// RFC-4122 UUIDv4 for session `interaction_id` / `page_instance_id` when not supplied by caller `logging_params`.
std::string generate_uuid_v4() {
    uint64_t hi = next_entropy_u64();
    uint64_t lo = next_entropy_u64();
    hi = (hi & 0xFFFFFFFFFFFF0FFFULL) | 0x0000000000004000ULL;
    lo = (lo & 0x3FFFFFFFFFFFFFFFULL) | 0x8000000000000000ULL;
    char buf[37];
    std::snprintf(
        buf,
        sizeof(buf),
        "%08x-%04x-%04x-%04x-%012llx",
        static_cast<unsigned int>((hi >> 32) & 0xFFFFFFFFU),
        static_cast<unsigned int>((hi >> 16) & 0xFFFFU),
        static_cast<unsigned int>(hi & 0xFFFFU),
        static_cast<unsigned int>((lo >> 48) & 0xFFFFU),
        static_cast<unsigned long long>(lo & 0x0000FFFFFFFFFFFFULL));
    return std::string(buf, 36);
}

/// 64-bit `boost::hash_combine` matching `liborbit-jni-spotify.so` `0x10d8168..0x10d825c` (`0x9e3779b9`).
inline void boost_hash_combine_u64(uint64_t& seed, uint64_t value) noexcept {
    seed ^= value + 0x9e3779b9ULL + (seed << 6) + (seed >> 2);
}

struct DecodedCommandOptions {
    bool override_restrictions{false};
    bool only_for_local_device{false};
    bool system_initiated{false};
    std::string only_for_playback_id;
    bool present{false};
};

struct DecodedLoggingParams {
    std::optional<int64_t> command_initiated_time;
    std::optional<int64_t> command_received_time;
    std::vector<std::string> page_instance_ids;
    std::vector<std::string> interaction_ids;
    std::string device_identifier;
    std::string command_id;
    bool present{false};
};

struct DecodedPlayOptions {
    std::optional<int32_t> reason;
    std::optional<int32_t> operation;
    std::optional<int32_t> trigger;
    std::optional<double> playback_speed;
    bool present{false};
};

struct SkipToOptions {
    std::string page_url;
    std::string track_uri;
    std::string track_uid;
    std::optional<int64_t> page_index;
    int64_t track_index{-1};
};

struct OptionOverrides {
    std::optional<bool> shuffling_context;
    std::optional<bool> repeating_context;
    std::optional<bool> repeating_track;
    std::optional<double> playback_speed;
    std::unordered_map<std::string, std::string> modes;
};

struct DecodedContextPage {
    std::string page_url;
    std::string next_page_url;
    std::unordered_map<std::string, std::string> metadata;
    std::vector<context_view::Entry> tracks;
};

struct DecodedPreparePlay {
    std::string context_uri;
    std::string context_url;
    std::unordered_map<std::string, std::string> context_metadata;
    std::vector<DecodedContextPage> pages;
    std::vector<context_view::Entry> tracks;
    std::vector<size_t> page_track_offsets;
    std::string page_url;
    std::string next_page_url;
    SkipToOptions skip_to;
    OptionOverrides overrides;
    std::optional<int64_t> seek_to_ms;
    std::optional<bool> initially_paused;
    std::optional<bool> always_play_something;
    std::optional<bool> system_initiated;
    std::string session_id;
    std::string license;
    std::vector<std::string> suppressions;
    PlayOriginData play_origin;
    DecodedPlayOptions play_options;
    DecodedCommandOptions command_options;
    DecodedLoggingParams logging_params;
};

struct DecodedPauseResumeRequest {
    DecodedCommandOptions options;
    DecodedLoggingParams logging_params;
    std::string origin_feature_identifier;
};

struct DecodedSeekToRequest {
    DecodedCommandOptions options;
    DecodedLoggingParams logging_params;
    int64_t position_ms{0};
    bool has_position{false};
    std::optional<int32_t> relative;
};

struct DecodedSkipNextRequest {
    DecodedCommandOptions options;
    DecodedLoggingParams logging_params;
    context_view::Entry target_track;
};

struct DecodedSkipPrevRequest {
    DecodedCommandOptions options;
    DecodedLoggingParams logging_params;
    bool allow_seeking{true};
    bool has_allow_seeking{false};
    context_view::Entry target_track;
};

struct DecodedSetOptionsRequest {
    OptionOverrides overrides;
    DecodedCommandOptions options;
    DecodedLoggingParams logging_params;
};

struct DecodedBoolCommandRequest {
    bool value{false};
    bool has_value{false};
    DecodedCommandOptions options;
    DecodedLoggingParams logging_params;
};

struct DecodedAddToQueueRequest {
    context_view::Entry track;
    bool has_track{false};
    DecodedCommandOptions options;
    DecodedLoggingParams logging_params;
};

struct DecodedSetQueueRequest {
    std::vector<context_view::Entry> next_tracks;
    std::vector<context_view::Entry> prev_tracks;
    bool has_prev_tracks{false};
    uint64_t queue_revision{0};
    bool has_queue_revision{false};
    DecodedCommandOptions options;
    DecodedLoggingParams logging_params;
};

struct DecodedPlayAsNextRequest {
    std::vector<context_view::Entry> tracks;
    DecodedCommandOptions options;
    DecodedLoggingParams logging_params;
};

struct DecodedSignalRequest {
    std::string signal_id;
    std::string parameters;
    DecodedCommandOptions options;
    DecodedLoggingParams logging_params;
};

struct DecodedSleepTimerRequest {
    enum class Action : uint8_t {
        kUnset = 0,
        kClear = 1,
        kDurationSeconds = 2,
        kEndOfTrack = 3,
    };
    Action action{Action::kUnset};
    int64_t duration_seconds{0};
    DecodedCommandOptions options;
    DecodedLoggingParams logging_params;
};

struct DecodedPlayPreparedRequest {
    std::string session_id;
    DecodedPlayOptions play_options;
    DecodedCommandOptions options;
    DecodedLoggingParams logging_params;
};

// ============================================================================
// Self-contained `spotify.player.proto.transfer.TransferState` structures
// Exact field numbers verified from `liborbit-jni-spotify.so` FileDescriptorProtos:
// - `transfer_state.proto` @ 0x60c1c4
// - `playback.proto` @ 0x60a6c0
// - `session.proto` @ 0x60ba78
// - `queue.proto` @ 0x60a8d4
// - `context.proto` @ 0x6094fc
// - `context_page.proto` @ 0x609700
// - `context_track.proto` @ 0x609c74
// - `context_player_options.proto` @ 0x609924
// - `play_origin.proto` @ 0x60a4d8
// - `sleep_timer.proto` @ 0x60be60
// ============================================================================

struct TransferPlaybackProto {
    int64_t timestamp_ms{0};
    int32_t position_as_of_timestamp_ms{0};
    double playback_speed{1.0};
    bool has_playback_speed{false};
    bool is_paused{false};
    std::optional<context_view::Entry> current_track;
};

struct TransferContextProto {
    std::string uri;
    std::string url;
    std::unordered_map<std::string, std::string> metadata;
    std::vector<DecodedContextPage> pages;
    std::vector<context_view::Entry> all_tracks;
    std::vector<size_t> page_track_offsets;
    std::string first_page_url;
    std::string first_next_page_url;
};

struct TransferSessionProto {
    PlayOriginData play_origin;
    TransferContextProto context;
    TransferContextProto main_context;
    std::string current_uid;
    OptionOverrides option_overrides;
    std::string shuffle_seed;
    std::string original_session_id;
};

struct TransferQueueProto {
    std::vector<context_view::Entry> tracks;
    bool is_playing_queue{false};
};

struct TransferSleepTimerProto {
    enum class Kind : uint8_t {
        kUnset = 0,
        kNone = 1,
        kTimestamp = 2,
        kEndOfTrack = 3,
    };
    Kind kind{Kind::kUnset};
    int64_t timestamp_ms{0};
};

struct TransferStateProto {
    OptionOverrides options;
    TransferPlaybackProto playback;
    TransferSessionProto current_session;
    TransferQueueProto queue;
    TransferSleepTimerProto sleep_timer;
};

inline bool is_valid_rfc3629_utf8(const uint8_t* bytes, size_t len) noexcept {
    if (bytes == nullptr) {
        return len == 0;
    }
    size_t i = 0;
    while (i < len) {
        const uint8_t b0 = bytes[i];
        if (b0 <= 0x7F) {
            ++i;
            continue;
        }
        if (b0 >= 0xC2 && b0 <= 0xDF) {
            if (i + 1 >= len) return false;
            const uint8_t b1 = bytes[i + 1];
            if (b1 < 0x80 || b1 > 0xBF) return false;
            i += 2;
            continue;
        }
        if (b0 == 0xE0) {
            if (i + 2 >= len) return false;
            const uint8_t b1 = bytes[i + 1];
            const uint8_t b2 = bytes[i + 2];
            if (b1 < 0xA0 || b1 > 0xBF || b2 < 0x80 || b2 > 0xBF) return false;
            i += 3;
            continue;
        }
        if ((b0 >= 0xE1 && b0 <= 0xEC) || (b0 >= 0xEE && b0 <= 0xEF)) {
            if (i + 2 >= len) return false;
            const uint8_t b1 = bytes[i + 1];
            const uint8_t b2 = bytes[i + 2];
            if (b1 < 0x80 || b1 > 0xBF || b2 < 0x80 || b2 > 0xBF) return false;
            i += 3;
            continue;
        }
        if (b0 == 0xED) {
            if (i + 2 >= len) return false;
            const uint8_t b1 = bytes[i + 1];
            const uint8_t b2 = bytes[i + 2];
            if (b1 < 0x80 || b1 > 0x9F || b2 < 0x80 || b2 > 0xBF) return false;
            i += 3;
            continue;
        }
        if (b0 == 0xF0) {
            if (i + 3 >= len) return false;
            const uint8_t b1 = bytes[i + 1];
            const uint8_t b2 = bytes[i + 2];
            const uint8_t b3 = bytes[i + 3];
            if (b1 < 0x90 || b1 > 0xBF || b2 < 0x80 || b2 > 0xBF || b3 < 0x80 || b3 > 0xBF) return false;
            i += 4;
            continue;
        }
        if (b0 >= 0xF1 && b0 <= 0xF3) {
            if (i + 3 >= len) return false;
            const uint8_t b1 = bytes[i + 1];
            const uint8_t b2 = bytes[i + 2];
            const uint8_t b3 = bytes[i + 3];
            if (b1 < 0x80 || b1 > 0xBF || b2 < 0x80 || b2 > 0xBF || b3 < 0x80 || b3 > 0xBF) return false;
            i += 4;
            continue;
        }
        if (b0 == 0xF4) {
            if (i + 3 >= len) return false;
            const uint8_t b1 = bytes[i + 1];
            const uint8_t b2 = bytes[i + 2];
            const uint8_t b3 = bytes[i + 3];
            if (b1 < 0x80 || b1 > 0x8F || b2 < 0x80 || b2 > 0xBF || b3 < 0x80 || b3 > 0xBF) return false;
            i += 4;
            continue;
        }
        return false;
    }
    return true;
}

inline bool is_valid_utf8_string(const std::string& s) noexcept {
    for (unsigned char c : s) {
        if (c == 0x00) {
            return false;
        }
    }
    return is_valid_rfc3629_utf8(reinterpret_cast<const uint8_t*>(s.data()), s.size());
}

inline bool is_valid_utf8_uri(const std::string& uri) noexcept {
    if (uri.empty()) {
        return false;
    }
    const auto* bytes = reinterpret_cast<const uint8_t*>(uri.data());
    if (!is_valid_rfc3629_utf8(bytes, uri.size())) {
        return false;
    }
    size_t i = 0;
    while (i < uri.size()) {
        const uint8_t b0 = bytes[i];
        if (b0 < 0x20 || b0 == 0x7F) {
            return false;
        }
        if (b0 <= 0x7F) {
            ++i;
        } else if (b0 <= 0xDF) {
            if (b0 == 0xC2 && i + 1 < uri.size() &&
                bytes[i + 1] >= 0x80 && bytes[i + 1] <= 0x9F) {
                return false;
            }
            i += 2;
        } else if (b0 <= 0xEF) {
            i += 3;
        } else {
            i += 4;
        }
    }
    return true;
}

std::optional<std::vector<uint8_t>> decode_base64(std::string_view input) {
    static constexpr auto kDecodeTable = []() {
        std::array<int8_t, 256> tbl{};
        tbl.fill(-1);
        for (int c = 'A'; c <= 'Z'; ++c) tbl[static_cast<size_t>(c)] = static_cast<int8_t>(c - 'A');
        for (int c = 'a'; c <= 'z'; ++c) tbl[static_cast<size_t>(c)] = static_cast<int8_t>(26 + c - 'a');
        for (int c = '0'; c <= '9'; ++c) tbl[static_cast<size_t>(c)] = static_cast<int8_t>(52 + c - '0');
        tbl[static_cast<size_t>('+')] = 62;
        tbl[static_cast<size_t>('-')] = 62;  // URL-safe base64
        tbl[static_cast<size_t>('/')] = 63;
        tbl[static_cast<size_t>('_')] = 63;  // URL-safe base64
        return tbl;
    }();

    std::vector<uint8_t> out;
    out.reserve((input.size() * 3) / 4 + 3);
    uint32_t acc = 0;
    int bits = 0;
    bool seen_padding = false;

    for (const char ch : input) {
        const unsigned char c = static_cast<unsigned char>(ch);
        if (c == ' ' || c == '\t' || c == '\r' || c == '\n') {
            continue;
        }
        if (c == '=') {
            seen_padding = true;
            continue;
        }
        if (seen_padding) {
            return std::nullopt;
        }
        const int8_t val = kDecodeTable[c];
        if (val < 0) {
            return std::nullopt;
        }
        acc = (acc << 6) | static_cast<uint32_t>(val);
        bits += 6;
        if (bits >= 8) {
            bits -= 8;
            out.push_back(static_cast<uint8_t>((acc >> bits) & 0xFFU));
        }
    }
    if (bits >= 6) {
        return std::nullopt;
    }
    return out;
}

std::string gid_to_spotify_track_uri(const std::vector<uint8_t>& gid) {
    if (gid.size() != 16) {
        return {};
    }
    static constexpr const char kBase62[] =
        "0123456789abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ";
    std::array<uint8_t, 16> num{};
    std::copy(gid.begin(), gid.end(), num.begin());

    std::string encoded;
    encoded.reserve(22);
    for (int step = 0; step < 22; ++step) {
        uint32_t remainder = 0;
        for (size_t i = 0; i < 16; ++i) {
            const uint32_t cur = (remainder << 8) | static_cast<uint32_t>(num[i]);
            num[i] = static_cast<uint8_t>(cur / 62U);
            remainder = cur % 62U;
        }
        encoded.push_back(kBase62[remainder]);
    }
    std::reverse(encoded.begin(), encoded.end());
    return "spotify:track:" + encoded;
}

std::vector<uint8_t> playback_id_to_proto_bytes(std::string_view playback_id) {
    if (playback_id.empty()) {
        return {};
    }
    auto hex_nibble = [](char ch) noexcept -> int {
        if (ch >= '0' && ch <= '9') return ch - '0';
        if (ch >= 'a' && ch <= 'f') return 10 + (ch - 'a');
        if (ch >= 'A' && ch <= 'F') return 10 + (ch - 'A');
        return -1;
    };
    if ((playback_id.size() % 2) == 0) {
        bool all_hex = true;
        std::vector<uint8_t> decoded;
        decoded.reserve(playback_id.size() / 2);
        for (size_t i = 0; i < playback_id.size(); i += 2) {
            const int hi = hex_nibble(playback_id[i]);
            const int lo = hex_nibble(playback_id[i + 1]);
            if (hi < 0 || lo < 0) {
                all_hex = false;
                break;
            }
            decoded.push_back(static_cast<uint8_t>((hi << 4) | lo));
        }
        if (all_hex) {
            return decoded;
        }
    }
    return std::vector<uint8_t>(playback_id.begin(), playback_id.end());
}

inline int32_t resolve_initial_track_index(
        const std::vector<context_view::Entry>& tracks,
        const std::string& skip_to_uid,
        const std::string& skip_to_uri,
        std::optional<int64_t> skip_to_page_index,
        int64_t skip_to_track_index,
        const std::vector<size_t>& page_track_offsets) noexcept {
    if (tracks.empty()) {
        return 0;
    }
    if (!skip_to_uid.empty()) {
        for (size_t i = 0; i < tracks.size(); ++i) {
            if (tracks[i].uid == skip_to_uid) {
                return static_cast<int32_t>(i);
            }
        }
    }
    if (!skip_to_uri.empty()) {
        for (size_t i = 0; i < tracks.size(); ++i) {
            if (tracks[i].uri == skip_to_uri) {
                return static_cast<int32_t>(i);
            }
        }
    }
    if (skip_to_track_index >= 0) {
        size_t base_offset = 0;
        size_t page_end = tracks.size();
        if (skip_to_page_index.has_value()) {
            if (*skip_to_page_index < 0 ||
                static_cast<size_t>(*skip_to_page_index) >= page_track_offsets.size()) {
                return 0;
            }
            const size_t page_idx = static_cast<size_t>(*skip_to_page_index);
            base_offset = page_track_offsets[page_idx];
            if (page_idx + 1 < page_track_offsets.size()) {
                page_end = page_track_offsets[page_idx + 1];
            }
        }
        if (page_end >= base_offset) {
            const uint64_t page_span = static_cast<uint64_t>(page_end - base_offset);
            const uint64_t track_idx_u64 = static_cast<uint64_t>(skip_to_track_index);
            if (track_idx_u64 < page_span) {
                const uint64_t raw_idx = static_cast<uint64_t>(base_offset) + track_idx_u64;
                if (raw_idx <= static_cast<uint64_t>(INT32_MAX)) {
                    return static_cast<int32_t>(raw_idx);
                }
            }
        }
    }
    return 0;
}

inline bool decode_bool_value(const uint8_t*& ptr, const uint8_t* end, uint32_t wire_type, bool& out) {
    if (wire_type == 0) {
        uint64_t val = 0;
        if (!decode_varint(ptr, end, val)) return false;
        out = (val != 0);
        return true;
    }
    if (wire_type == 2) {
        uint64_t len = 0;
        if (!decode_varint(ptr, end, len) || !has_bytes(ptr, end, len)) return false;
        const size_t n = static_cast<size_t>(len);
        const uint8_t* sub_ptr = ptr;
        const uint8_t* sub_end = ptr + n;
        ptr += n;
        out = false;
        while (sub_ptr < sub_end) {
            uint64_t tag = 0;
            if (!decode_varint(sub_ptr, sub_end, tag)) return false;
            const uint32_t f = static_cast<uint32_t>(tag >> 3);
            const uint32_t w = static_cast<uint32_t>(tag & 0x07);
            if (f == 1) {
                if (w != 0) return false;
                uint64_t v = 0;
                if (!decode_varint(sub_ptr, sub_end, v)) return false;
                out = (v != 0);
            } else {
                if (!skip_field(sub_ptr, sub_end, w)) return false;
            }
        }
        return true;
    }
    return false;
}

inline bool decode_int64_value(const uint8_t*& ptr, const uint8_t* end, uint32_t wire_type, int64_t& out) {
    if (wire_type == 0) {
        uint64_t val = 0;
        if (!decode_varint(ptr, end, val)) return false;
        out = static_cast<int64_t>(val);
        return true;
    }
    if (wire_type == 2) {
        uint64_t len = 0;
        if (!decode_varint(ptr, end, len) || !has_bytes(ptr, end, len)) return false;
        const size_t n = static_cast<size_t>(len);
        const uint8_t* sub_ptr = ptr;
        const uint8_t* sub_end = ptr + n;
        ptr += n;
        out = 0;
        while (sub_ptr < sub_end) {
            uint64_t tag = 0;
            if (!decode_varint(sub_ptr, sub_end, tag)) return false;
            const uint32_t f = static_cast<uint32_t>(tag >> 3);
            const uint32_t w = static_cast<uint32_t>(tag & 0x07);
            if (f == 1) {
                if (w != 0) return false;
                uint64_t v = 0;
                if (!decode_varint(sub_ptr, sub_end, v)) return false;
                out = static_cast<int64_t>(v);
            } else {
                if (!skip_field(sub_ptr, sub_end, w)) return false;
            }
        }
        return true;
    }
    return false;
}

inline bool decode_uint64_value(const uint8_t*& ptr, const uint8_t* end, uint32_t wire_type, uint64_t& out) {
    if (wire_type == 0) {
        uint64_t val = 0;
        if (!decode_varint(ptr, end, val)) return false;
        out = val;
        return true;
    }
    if (wire_type == 2) {
        uint64_t len = 0;
        if (!decode_varint(ptr, end, len) || !has_bytes(ptr, end, len)) return false;
        const size_t n = static_cast<size_t>(len);
        const uint8_t* sub_ptr = ptr;
        const uint8_t* sub_end = ptr + n;
        ptr += n;
        out = 0;
        while (sub_ptr < sub_end) {
            uint64_t tag = 0;
            if (!decode_varint(sub_ptr, sub_end, tag)) return false;
            const uint32_t f = static_cast<uint32_t>(tag >> 3);
            const uint32_t w = static_cast<uint32_t>(tag & 0x07);
            if (f == 1) {
                if (w != 0) return false;
                uint64_t v = 0;
                if (!decode_varint(sub_ptr, sub_end, v)) return false;
                out = v;
            } else {
                if (!skip_field(sub_ptr, sub_end, w)) return false;
            }
        }
        return true;
    }
    return false;
}

inline bool decode_fixed64_double(const uint8_t*& ptr, const uint8_t* end, double& out) noexcept {
    if (!has_bytes(ptr, end, 8)) return false;
    uint64_t raw = 0;
    for (int i = 0; i < 8; ++i) {
        raw |= (static_cast<uint64_t>(ptr[i]) << (i * 8));
    }
    ptr += 8;
    std::memcpy(&out, &raw, sizeof(double));
    return std::isfinite(out);
}

inline bool decode_fixed32_float(const uint8_t*& ptr, const uint8_t* end, float& out) noexcept {
    if (!has_bytes(ptr, end, 4)) return false;
    uint32_t raw = 0;
    for (int i = 0; i < 4; ++i) {
        raw |= (static_cast<uint32_t>(ptr[i]) << (i * 8));
    }
    ptr += 4;
    std::memcpy(&out, &raw, sizeof(float));
    return std::isfinite(out);
}

inline bool decode_double_value(const uint8_t*& ptr, const uint8_t* end, uint32_t wire_type, double& out) {
    if (wire_type == 1) {
        return decode_fixed64_double(ptr, end, out);
    }
    if (wire_type == 5) {
        float fval = 0.0f;
        if (!decode_fixed32_float(ptr, end, fval)) return false;
        out = static_cast<double>(fval);
        return true;
    }
    if (wire_type == 2) {
        uint64_t len = 0;
        if (!decode_varint(ptr, end, len) || !has_bytes(ptr, end, len)) return false;
        const size_t n = static_cast<size_t>(len);
        const uint8_t* sub_ptr = ptr;
        const uint8_t* sub_end = ptr + n;
        ptr += n;
        out = 0.0;
        while (sub_ptr < sub_end) {
            uint64_t tag = 0;
            if (!decode_varint(sub_ptr, sub_end, tag)) return false;
            const uint32_t f = static_cast<uint32_t>(tag >> 3);
            const uint32_t w = static_cast<uint32_t>(tag & 0x07);
            if (f == 1 && w == 1) {
                if (!decode_fixed64_double(sub_ptr, sub_end, out)) return false;
            } else if (f == 1 && w == 5) {
                float fv = 0.0f;
                if (!decode_fixed32_float(sub_ptr, sub_end, fv)) return false;
                out = static_cast<double>(fv);
            } else {
                if (!skip_field(sub_ptr, sub_end, w)) return false;
            }
        }
        return true;
    }
    return false;
}

inline bool decode_map_entries(
        const uint8_t* ptr,
        size_t len,
        std::unordered_map<std::string, std::string>& out_map) {
    if (ptr == nullptr) return len == 0;
    const uint8_t* p = ptr;
    const uint8_t* end = ptr + len;
    std::string key;
    std::string val;
    while (p < end) {
        uint64_t tag = 0;
        if (!decode_varint(p, end, tag)) return false;
        const uint32_t f = static_cast<uint32_t>(tag >> 3);
        const uint32_t w = static_cast<uint32_t>(tag & 0x07);
        if (f == 1 || f == 2) {
            if (w != 2) return false;
            uint64_t entry_len = 0;
            if (!decode_varint(p, end, entry_len) || !has_bytes(p, end, entry_len)) return false;
            const size_t n = static_cast<size_t>(entry_len);
            if (f == 1) {
                key.assign(reinterpret_cast<const char*>(p), n);
            } else {
                val.assign(reinterpret_cast<const char*>(p), n);
            }
            p += n;
        } else {
            if (!skip_field(p, end, w)) return false;
        }
    }
    if (!is_valid_utf8_string(key) || !is_valid_utf8_string(val)) {
        return false;
    }
    if (!key.empty()) {
        out_map[key] = val;
    }
    return true;
}

// Field numbers verified 1:1 against es_command_options.pb.dart:
// 1: override_restrictions (bool), 2: only_for_local_device (bool),
// 3: system_initiated (bool), 4: only_for_playback_id (bytes)
inline bool decode_command_options(
        const uint8_t* ptr,
        size_t len,
        DecodedCommandOptions& out) {
    if (ptr == nullptr) return len == 0;
    out.present = true;
    const uint8_t* p = ptr;
    const uint8_t* end = ptr + len;
    while (p < end) {
        uint64_t tag = 0;
        if (!decode_varint(p, end, tag)) return false;
        const uint32_t f = static_cast<uint32_t>(tag >> 3);
        const uint32_t w = static_cast<uint32_t>(tag & 0x07);
        if (f == 1) {
            if (w != 0) return false;
            if (!decode_bool_value(p, end, w, out.override_restrictions)) return false;
        } else if (f == 2) {
            if (w != 0) return false;
            if (!decode_bool_value(p, end, w, out.only_for_local_device)) return false;
        } else if (f == 3) {
            if (w != 0) return false;
            if (!decode_bool_value(p, end, w, out.system_initiated)) return false;
        } else if (f == 4) {
            if (w != 2) return false;
            uint64_t l = 0;
            if (!decode_varint(p, end, l) || !has_bytes(p, end, l)) return false;
            const size_t n = static_cast<size_t>(l);
            out.only_for_playback_id.assign(reinterpret_cast<const char*>(p), n);
            p += n;
        } else {
            if (!skip_field(p, end, w)) return false;
        }
    }
    return true;
}

// Field numbers verified 1:1 against es_logging_params.pb.dart:
// 1: command_initiated_time (OptionalInt64), 2: command_received_time (OptionalInt64),
// 3: page_instance_ids (repeated string), 4: interaction_ids (repeated string),
// 5: device_identifier (string), 6: command_id (string)
inline bool decode_logging_params(
        const uint8_t* ptr,
        size_t len,
        DecodedLoggingParams& out) {
    if (ptr == nullptr) return len == 0;
    out.present = true;
    const uint8_t* p = ptr;
    const uint8_t* end = ptr + len;
    while (p < end) {
        uint64_t tag = 0;
        if (!decode_varint(p, end, tag)) return false;
        const uint32_t f = static_cast<uint32_t>(tag >> 3);
        const uint32_t w = static_cast<uint32_t>(tag & 0x07);
        if (f == 1) {
            if (w != 2 && w != 0) return false;
            int64_t v = 0;
            if (!decode_int64_value(p, end, w, v)) return false;
            out.command_initiated_time = v;
        } else if (f == 2) {
            if (w != 2 && w != 0) return false;
            int64_t v = 0;
            if (!decode_int64_value(p, end, w, v)) return false;
            out.command_received_time = v;
        } else if (f >= 3 && f <= 6) {
            if (w != 2) return false;
            uint64_t l = 0;
            if (!decode_varint(p, end, l) || !has_bytes(p, end, l)) return false;
            const size_t n = static_cast<size_t>(l);
            std::string s(reinterpret_cast<const char*>(p), n);
            p += n;
            if (!is_valid_utf8_string(s)) return false;
            if (f == 3) out.page_instance_ids.push_back(std::move(s));
            else if (f == 4) out.interaction_ids.push_back(std::move(s));
            else if (f == 5) out.device_identifier = std::move(s);
            else if (f == 6) out.command_id = std::move(s);
        } else {
            if (!skip_field(p, end, w)) return false;
        }
    }
    return true;
}

// Field numbers verified 1:1 against es_play_options.pb.dart:
// 1: reason (enum), 2: operation (enum), 3: trigger (enum), 4: playback_speed (double)
inline bool decode_play_options(
        const uint8_t* ptr,
        size_t len,
        DecodedPlayOptions& out) {
    if (ptr == nullptr) return len == 0;
    out.present = true;
    const uint8_t* p = ptr;
    const uint8_t* end = ptr + len;
    while (p < end) {
        uint64_t tag = 0;
        if (!decode_varint(p, end, tag)) return false;
        const uint32_t f = static_cast<uint32_t>(tag >> 3);
        const uint32_t w = static_cast<uint32_t>(tag & 0x07);
        if (f >= 1 && f <= 3) {
            if (w != 0) return false;
            uint64_t v = 0;
            if (!decode_varint(p, end, v)) return false;
            if (f == 1) out.reason = static_cast<int32_t>(v);
            else if (f == 2) out.operation = static_cast<int32_t>(v);
            else if (f == 3) out.trigger = static_cast<int32_t>(v);
        } else if (f == 4) {
            if (w != 1 && w != 5) return false;
            double spd = 0.0;
            if (!decode_double_value(p, end, w, spd)) return false;
            out.playback_speed = spd;
        } else {
            if (!skip_field(p, end, w)) return false;
        }
    }
    return true;
}

inline std::string extract_intent_id(const DecodedLoggingParams& lp) {
    if (!lp.command_id.empty()) {
        return lp.command_id;
    }
    if (!lp.interaction_ids.empty()) {
        return lp.interaction_ids.front();
    }
    return {};
}

// Field numbers verified 1:1 against Spotify EsSkipToTrack$SkipToTrack.java:
// 1: page_url, 2: page_index, 3: track_uid, 4: track_uri, 5: track_index
inline bool decode_skip_to(const uint8_t* ptr, size_t len, SkipToOptions& skip_to) {
    if (ptr == nullptr) return len == 0;
    const uint8_t* p = ptr;
    const uint8_t* end = ptr + len;
    while (p < end) {
        uint64_t tag = 0;
        if (!decode_varint(p, end, tag)) return false;
        const uint32_t f = static_cast<uint32_t>(tag >> 3);
        const uint32_t w = static_cast<uint32_t>(tag & 0x07);
        if (f == 1) {
            if (w != 2) return false;
            uint64_t l = 0;
            if (!decode_varint(p, end, l) || !has_bytes(p, end, l)) return false;
            const size_t n = static_cast<size_t>(l);
            skip_to.page_url.assign(reinterpret_cast<const char*>(p), n);
            if (!is_valid_utf8_string(skip_to.page_url)) return false;
            p += n;
        } else if (f == 2) {
            int64_t pi = 0;
            if (!decode_int64_value(p, end, w, pi)) return false;
            skip_to.page_index = pi;
        } else if (f == 3) {
            if (w != 2) return false;
            uint64_t l = 0;
            if (!decode_varint(p, end, l) || !has_bytes(p, end, l)) return false;
            const size_t n = static_cast<size_t>(l);
            skip_to.track_uid.assign(reinterpret_cast<const char*>(p), n);
            if (!is_valid_utf8_string(skip_to.track_uid)) return false;
            p += n;
        } else if (f == 4) {
            if (w != 2) return false;
            uint64_t l = 0;
            if (!decode_varint(p, end, l) || !has_bytes(p, end, l)) return false;
            const size_t n = static_cast<size_t>(l);
            skip_to.track_uri.assign(reinterpret_cast<const char*>(p), n);
            if (!skip_to.track_uri.empty() && !is_valid_utf8_uri(skip_to.track_uri)) return false;
            p += n;
        } else if (f == 5) {
            if (!decode_int64_value(p, end, w, skip_to.track_index)) return false;
        } else {
            if (!skip_field(p, end, w)) return false;
        }
    }
    return true;
}

// Field numbers verified 1:1 against EsContextPlayerOptions$ContextPlayerOptionOverrides.java
// and spotify.player.proto.ContextPlayerOptions (@ 0x609924):
// 1: shuffling_context, 2: repeating_context, 3: repeating_track, 4: playback_speed, 5: modes
inline bool decode_option_overrides(const uint8_t* ptr, size_t len, OptionOverrides& overrides) {
    if (ptr == nullptr) return len == 0;
    const uint8_t* p = ptr;
    const uint8_t* end = ptr + len;
    while (p < end) {
        uint64_t tag = 0;
        if (!decode_varint(p, end, tag)) return false;
        const uint32_t f = static_cast<uint32_t>(tag >> 3);
        const uint32_t w = static_cast<uint32_t>(tag & 0x07);
        if (f == 1) {
            bool v = false;
            if (!decode_bool_value(p, end, w, v)) return false;
            overrides.shuffling_context = v;
        } else if (f == 2) {
            bool v = false;
            if (!decode_bool_value(p, end, w, v)) return false;
            overrides.repeating_context = v;
        } else if (f == 3) {
            bool v = false;
            if (!decode_bool_value(p, end, w, v)) return false;
            overrides.repeating_track = v;
        } else if (f == 4) {
            double spd = 0.0;
            if (!decode_double_value(p, end, w, spd)) return false;
            if (spd > 0.0) {
                overrides.playback_speed = spd;
            }
        } else if (f == 5) {
            if (w != 2) return false;
            uint64_t ml = 0;
            if (!decode_varint(p, end, ml) || !has_bytes(p, end, ml)) return false;
            const size_t mn = static_cast<size_t>(ml);
            if (!decode_map_entries(p, mn, overrides.modes)) return false;
            p += mn;
        } else {
            if (!skip_field(p, end, w)) return false;
        }
    }
    return true;
}

// Field numbers verified 1:1 against EsPlayOrigin$PlayOrigin.java & play_origin.proto (@ 0x60a4d8):
// 1: feature_identifier, 2: feature_version, 3: view_uri, 4: external_referrer,
// 5: referrer_identifier, 6: device_identifier, 7: feature_classes, 8: restriction_identifier
inline bool decode_play_origin(const uint8_t* ptr, size_t len, PlayOriginData& out) {
    if (ptr == nullptr) return len == 0;
    const uint8_t* p = ptr;
    const uint8_t* end = ptr + len;
    while (p < end) {
        uint64_t tag = 0;
        if (!decode_varint(p, end, tag)) return false;
        const uint32_t f = static_cast<uint32_t>(tag >> 3);
        const uint32_t w = static_cast<uint32_t>(tag & 0x07);
        if (f >= 1 && f <= 8) {
            if (w != 2) return false;
            uint64_t l = 0;
            if (!decode_varint(p, end, l) || !has_bytes(p, end, l)) return false;
            const size_t n = static_cast<size_t>(l);
            std::string str(reinterpret_cast<const char*>(p), n);
            if (!is_valid_utf8_string(str)) return false;
            if (f == 1) out.feature_identifier = std::move(str);
            else if (f == 2) out.feature_version = std::move(str);
            else if (f == 3) out.view_uri = std::move(str);
            else if (f == 4) out.external_referrer = std::move(str);
            else if (f == 5) out.referrer_identifier = std::move(str);
            else if (f == 6) out.device_identifier = std::move(str);
            else if (f == 7) out.feature_classes.push_back(std::move(str));
            else if (f == 8) out.restriction_identifier = std::move(str);
            p += n;
        } else {
            if (!skip_field(p, end, w)) return false;
        }
    }
    return true;
}

// Field numbers verified 1:1 against EsPreparePlayOptions$PreparePlayOptions.java:
// 1: playback_id, 2: always_play_something, 3: skip_to, 4: seek_to,
// 5: initially_paused, 6: system_initiated, 7: player_options_override,
// 8: suppressions, 9: prefetch_level, 10: audio_stream, 11: session_id,
// 12: license, 13: configuration_override, 14: seek_to_creator_timestamp
inline bool decode_prepare_play_options(const uint8_t* ptr, size_t len, DecodedPreparePlay& out) {
    if (ptr == nullptr) return len == 0;
    const uint8_t* p = ptr;
    const uint8_t* end = ptr + len;
    while (p < end) {
        uint64_t tag = 0;
        if (!decode_varint(p, end, tag)) return false;
        const uint32_t f = static_cast<uint32_t>(tag >> 3);
        const uint32_t w = static_cast<uint32_t>(tag & 0x07);
        if (f == 1 || f == 3 || f == 4 || f == 7 || f == 8 ||
            f == 11 || f == 12 || f == 13 || f == 14) {
            if (w != 2) return false;
            uint64_t l = 0;
            if (!decode_varint(p, end, l) || !has_bytes(p, end, l)) return false;
            const size_t n = static_cast<size_t>(l);
            if (f == 3) {
                if (!decode_skip_to(p, n, out.skip_to)) return false;
            } else if (f == 4) {
                const uint8_t* sp = p;
                const uint8_t* se = p + n;
                int64_t seek_val = 0;
                while (sp < se) {
                    uint64_t stag = 0;
                    if (!decode_varint(sp, se, stag)) return false;
                    const uint32_t sf = static_cast<uint32_t>(stag >> 3);
                    const uint32_t sw = static_cast<uint32_t>(stag & 0x07);
                    if (sf == 1 && sw == 0) {
                        uint64_t v = 0;
                        if (!decode_varint(sp, se, v)) return false;
                        seek_val = static_cast<int64_t>(v);
                    } else {
                        if (!skip_field(sp, se, sw)) return false;
                    }
                }
                out.seek_to_ms = seek_val;
            } else if (f == 7) {
                if (!decode_option_overrides(p, n, out.overrides)) return false;
            } else if (f == 8) {
                std::string sup(reinterpret_cast<const char*>(p), n);
                if (!is_valid_utf8_string(sup)) return false;
                out.suppressions.push_back(std::move(sup));
            } else if (f == 11) {
                out.session_id.assign(reinterpret_cast<const char*>(p), n);
                if (!is_valid_utf8_string(out.session_id)) return false;
            } else if (f == 12) {
                out.license.assign(reinterpret_cast<const char*>(p), n);
                if (!is_valid_utf8_string(out.license)) return false;
            }
            p += n;
        } else if (f == 2 || f == 5 || f == 6 || f == 9 || f == 10) {
            if (w != 0) return false;
            uint64_t v = 0;
            if (!decode_varint(p, end, v)) return false;
            if (f == 2) out.always_play_something = (v != 0);
            else if (f == 5) out.initially_paused = (v != 0);
            else if (f == 6) out.system_initiated = (v != 0);
        } else {
            if (!skip_field(p, end, w)) return false;
        }
    }
    return true;
}

// Field numbers verified 1:1 against Spotify EsContext$Context.java:
// 1: pages (repeated ContextPage), 2: metadata (map), 3: uri (string),
// 4: url (string), 5: is_loading (bool), 6: restrictions (Restrictions)
inline bool decode_context_submessage(const uint8_t* ptr, size_t len, DecodedPreparePlay& out) {
    if (ptr == nullptr) return len == 0;
    const uint8_t* p = ptr;
    const uint8_t* end = ptr + len;
    while (p < end) {
        uint64_t tag = 0;
        if (!decode_varint(p, end, tag)) return false;
        const uint32_t f = static_cast<uint32_t>(tag >> 3);
        const uint32_t w = static_cast<uint32_t>(tag & 0x07);
        if (f == 1 || f == 2 || f == 3 || f == 4 || f == 6) {
            if (w != 2) return false;
            uint64_t sub_len = 0;
            if (!decode_varint(p, end, sub_len) || !has_bytes(p, end, sub_len)) return false;
            const size_t n = static_cast<size_t>(sub_len);
            if (f == 1) {
                std::string page_url, next_page_url;
                std::vector<context_view::Entry> page_tracks;
                if (!decode_context_page(p, n, page_url, next_page_url, page_tracks)) {
                    return false;
                }
                if (!page_url.empty() && !is_valid_utf8_string(page_url)) {
                    return false;
                }
                if (!next_page_url.empty() && !is_valid_utf8_string(next_page_url)) {
                    return false;
                }
                std::vector<context_view::Entry> valid_tracks;
                valid_tracks.reserve(page_tracks.size());
                for (auto& entry : page_tracks) {
                    if (!entry.uri.empty()) {
                        if (!is_valid_utf8_uri(entry.uri)) {
                            return false;
                        }
                        valid_tracks.push_back(std::move(entry));
                    }
                }
                if (out.page_url.empty()) {
                    out.page_url = page_url;
                    out.next_page_url = next_page_url;
                }
                DecodedContextPage dpage;
                dpage.page_url = std::move(page_url);
                dpage.next_page_url = std::move(next_page_url);
                dpage.tracks = valid_tracks;
                out.pages.push_back(std::move(dpage));

                out.page_track_offsets.push_back(out.tracks.size());
                out.tracks.insert(
                    out.tracks.end(),
                    std::make_move_iterator(valid_tracks.begin()),
                    std::make_move_iterator(valid_tracks.end()));
            } else if (f == 2) {
                if (!decode_map_entries(p, n, out.context_metadata)) return false;
            } else if (f == 3) {
                out.context_uri.assign(reinterpret_cast<const char*>(p), n);
                if (!out.context_uri.empty() && !is_valid_utf8_uri(out.context_uri)) {
                    return false;
                }
            } else if (f == 4) {
                out.context_url.assign(reinterpret_cast<const char*>(p), n);
                if (!out.context_url.empty() && !is_valid_utf8_uri(out.context_url)) {
                    return false;
                }
            }
            p += n;
        } else if (f == 5) {
            if (w != 0) return false;
            uint64_t dummy = 0;
            if (!decode_varint(p, end, dummy)) return false;
        } else {
            if (!skip_field(p, end, w)) return false;
        }
    }
    return true;
}

inline bool decode_prepare_play_request_body(
        const uint8_t* data,
        size_t size,
        DecodedPreparePlay& out,
        bool& has_extra_fields) {
    has_extra_fields = false;
    if (!data || size == 0) return false;
    const uint8_t* ptr = data;
    const uint8_t* end = data + size;
    while (ptr < end) {
        uint64_t tag = 0;
        if (!decode_varint(ptr, end, tag)) return false;
        const uint32_t f = static_cast<uint32_t>(tag >> 3);
        const uint32_t w = static_cast<uint32_t>(tag & 0x07);
        if (f >= 1 && f <= 3) {
            if (w != 2) return false;
            uint64_t len = 0;
            if (!decode_varint(ptr, end, len) || !has_bytes(ptr, end, len)) return false;
            const size_t n = static_cast<size_t>(len);
            if (f == 1) {
                if (!decode_context_submessage(ptr, n, out)) return false;
            } else if (f == 2) {
                if (!decode_prepare_play_options(ptr, n, out)) return false;
            } else if (f == 3) {
                if (!decode_play_origin(ptr, n, out.play_origin)) return false;
            }
            ptr += n;
        } else {
            has_extra_fields = true;
            if (!skip_field(ptr, end, w)) return false;
        }
    }
    return !out.tracks.empty() ||
           is_valid_utf8_uri(out.context_uri) ||
           is_valid_utf8_uri(out.context_url);
}

// Unwraps PlayRequest (1=PreparePlayRequest, 2=PlayOptions, 3=CommandOptions, 4=LoggingParams)
// or decodes PreparePlayRequest directly.
inline bool parse_prepare_play_request(const uint8_t* data, size_t size, DecodedPreparePlay& out) {
    if (!data || size == 0) return false;

    const uint8_t* ptr = data;
    const uint8_t* end = data + size;
    const uint8_t* f1_ptr = nullptr;
    size_t f1_len = 0;
    DecodedPlayOptions outer_play_opts;
    DecodedCommandOptions outer_cmd_opts;
    DecodedLoggingParams outer_log_params;
    bool outer_valid_play_request = true;
    bool has_play_request_logging_params = false;

    while (ptr < end) {
        uint64_t tag = 0;
        if (!decode_varint(ptr, end, tag)) {
            outer_valid_play_request = false;
            break;
        }
        const uint32_t f = static_cast<uint32_t>(tag >> 3);
        const uint32_t w = static_cast<uint32_t>(tag & 0x07);
        if (f >= 1 && f <= 4) {
            if (w != 2) {
                outer_valid_play_request = false;
                break;
            }
            uint64_t len = 0;
            if (!decode_varint(ptr, end, len) || !has_bytes(ptr, end, len)) {
                outer_valid_play_request = false;
                break;
            }
            const size_t n = static_cast<size_t>(len);
            if (f == 1) {
                f1_ptr = ptr;
                f1_len = n;
            } else if (f == 2) {
                if (!decode_play_options(ptr, n, outer_play_opts)) {
                    outer_valid_play_request = false;
                    break;
                }
            } else if (f == 3) {
                if (!decode_command_options(ptr, n, outer_cmd_opts)) {
                    outer_valid_play_request = false;
                    break;
                }
            } else if (f == 4) {
                if (decode_logging_params(ptr, n, outer_log_params)) {
                    has_play_request_logging_params = true;
                } else {
                    outer_valid_play_request = false;
                    break;
                }
            }
            ptr += n;
        } else {
            outer_valid_play_request = false;
            break;
        }
    }

    DecodedPreparePlay candidate;
    bool cand_has_extra = false;
    const bool ok_candidate =
        outer_valid_play_request &&
        f1_ptr != nullptr &&
        f1_len > 0 &&
        decode_prepare_play_request_body(f1_ptr, f1_len, candidate, cand_has_extra);
    if (ok_candidate) {
        candidate.play_options = std::move(outer_play_opts);
        candidate.command_options = std::move(outer_cmd_opts);
        candidate.logging_params = std::move(outer_log_params);
    }

    DecodedPreparePlay direct;
    bool dir_has_extra = false;
    const bool ok_direct = decode_prepare_play_request_body(data, size, direct, dir_has_extra);

    if (ok_candidate && (has_play_request_logging_params || candidate.command_options.present)) {
        out = std::move(candidate);
        return true;
    }
    if (ok_candidate && !ok_direct) {
        out = std::move(candidate);
        return true;
    }
    if (ok_direct && !ok_candidate) {
        out = std::move(direct);
        return true;
    }
    if (ok_candidate && ok_direct) {
        if (!candidate.tracks.empty() != !direct.tracks.empty()) {
            out = !candidate.tracks.empty() ? std::move(candidate) : std::move(direct);
            return true;
        }
        if (cand_has_extra != dir_has_extra) {
            out = !cand_has_extra ? std::move(candidate) : std::move(direct);
            return true;
        }
        const bool cand_has_uri = is_valid_utf8_uri(candidate.context_uri);
        const bool dir_has_uri = is_valid_utf8_uri(direct.context_uri);
        if (cand_has_uri != dir_has_uri) {
            out = cand_has_uri ? std::move(candidate) : std::move(direct);
            return true;
        }
        out = std::move(direct);
        return true;
    }
    return false;
}

inline bool decode_track_or_provided_track(const uint8_t* data, size_t size, context_view::Entry& out_entry) {
    if (!data || size == 0) return false;

    // 1. Try decoding as wrapped request/ProvidedTrack (field 1 = ContextTrack, field 4 = provider)
    const uint8_t* ptr = data;
    const uint8_t* end = data + size;
    bool found_track = false;
    context_view::Entry inner;
    std::string provider;
    while (ptr < end) {
        uint64_t tag = 0;
        if (!decode_varint(ptr, end, tag)) break;
        const uint32_t f = static_cast<uint32_t>(tag >> 3);
        const uint32_t w = static_cast<uint32_t>(tag & 0x07);
        if (f == 1 && w == 2) {
            uint64_t len = 0;
            if (!decode_varint(ptr, end, len) || !has_bytes(ptr, end, len)) break;
            const size_t n = static_cast<size_t>(len);
            if (decode_context_track(ptr, n, inner) && is_valid_utf8_uri(inner.uri)) {
                found_track = true;
            }
            ptr += n;
        } else if (f == 4 && w == 2) {
            uint64_t len = 0;
            if (!decode_varint(ptr, end, len) || !has_bytes(ptr, end, len)) break;
            const size_t n = static_cast<size_t>(len);
            provider.assign(reinterpret_cast<const char*>(ptr), n);
            ptr += n;
        } else {
            if (!skip_field(ptr, end, w)) break;
        }
    }
    if (found_track) {
        if (!provider.empty()) {
            inner.provider = provider;
            inner.metadata["provider"] = provider;
        } else if (const auto it = inner.metadata.find("provider");
                   it != inner.metadata.end() && !it->second.empty()) {
            inner.provider = it->second;
        }
        out_entry = std::move(inner);
        return true;
    }

    // 2. Try decoding directly as bare ContextTrack
    context_view::Entry direct;
    if (decode_context_track(data, size, direct) && is_valid_utf8_uri(direct.uri)) {
        if (const auto it = direct.metadata.find("provider");
            it != direct.metadata.end() && !it->second.empty()) {
            direct.provider = it->second;
        }
        out_entry = std::move(direct);
        return true;
    }

    return false;
}

inline bool decode_pause_or_resume_request(
        const uint8_t* data,
        size_t size,
        DecodedPauseResumeRequest& out) {
    if (!data || size == 0) return true;
    const uint8_t* ptr = data;
    const uint8_t* end = data + size;
    while (ptr < end) {
        uint64_t tag = 0;
        if (!decode_varint(ptr, end, tag)) return false;
        const uint32_t f = static_cast<uint32_t>(tag >> 3);
        const uint32_t w = static_cast<uint32_t>(tag & 0x07);
        if ((f == 1 || f == 2 || f == 3) && w == 2) {
            uint64_t len = 0;
            if (!decode_varint(ptr, end, len) || !has_bytes(ptr, end, len)) return false;
            const size_t n = static_cast<size_t>(len);
            if (f == 1) {
                if (!decode_command_options(ptr, n, out.options)) return false;
            } else if (f == 2) {
                if (!decode_logging_params(ptr, n, out.logging_params)) return false;
            } else if (f == 3) {
                const uint8_t* op = ptr;
                const uint8_t* oe = ptr + n;
                while (op < oe) {
                    uint64_t otag = 0;
                    if (!decode_varint(op, oe, otag)) return false;
                    const uint32_t of = static_cast<uint32_t>(otag >> 3);
                    const uint32_t ow = static_cast<uint32_t>(otag & 0x07);
                    if (of == 1 && ow == 2) {
                        uint64_t sl = 0;
                        if (!decode_varint(op, oe, sl) || !has_bytes(op, oe, sl)) return false;
                        out.origin_feature_identifier.assign(
                            reinterpret_cast<const char*>(op), static_cast<size_t>(sl));
                        op += static_cast<size_t>(sl);
                    } else {
                        if (!skip_field(op, oe, ow)) return false;
                    }
                }
            }
            ptr += n;
        } else {
            if (!skip_field(ptr, end, w)) return false;
        }
    }
    return true;
}

// Field numbers verified 1:1 against es_seek_to.pb.dart:
// 1: options (CommandOptions), 2: logging_params (LoggingParams),
// 3: position (int64), 4: relative (enum), 5: creator_timestamp (OptionalInt64)
inline bool decode_seek_to_request_full(
        const uint8_t* data,
        size_t size,
        DecodedSeekToRequest& out) {
    if (!data || size == 0) return false;
    const uint8_t* ptr = data;
    const uint8_t* end = data + size;

    uint64_t tag_or_val = 0;
    if (!decode_varint(ptr, end, tag_or_val)) return false;
    if (ptr == end) {
        out.position_ms = static_cast<int64_t>(tag_or_val);
        out.has_position = true;
        return true;
    }

    ptr = data;
    while (ptr < end) {
        uint64_t tag = 0;
        if (!decode_varint(ptr, end, tag)) break;
        const uint32_t f = static_cast<uint32_t>(tag >> 3);
        const uint32_t w = static_cast<uint32_t>(tag & 0x07);
        if (f == 1 && w == 2) {
            uint64_t l = 0;
            if (!decode_varint(ptr, end, l) || !has_bytes(ptr, end, l)) break;
            decode_command_options(ptr, static_cast<size_t>(l), out.options);
            ptr += static_cast<size_t>(l);
        } else if (f == 1 && w == 0) {
            if (decode_int64_value(ptr, end, w, out.position_ms)) {
                out.has_position = true;
            }
        } else if (f == 2 && w == 2) {
            uint64_t l = 0;
            if (!decode_varint(ptr, end, l) || !has_bytes(ptr, end, l)) break;
            decode_logging_params(ptr, static_cast<size_t>(l), out.logging_params);
            ptr += static_cast<size_t>(l);
        } else if (f == 3) {
            if (decode_int64_value(ptr, end, w, out.position_ms)) {
                out.has_position = true;
            }
        } else if (f == 4 && w == 0) {
            uint64_t rv = 0;
            if (!decode_varint(ptr, end, rv)) break;
            out.relative = static_cast<int32_t>(rv);
        } else {
            if (!skip_field(ptr, end, w)) break;
        }
    }
    return out.has_position || out.options.present || out.logging_params.present;
}

inline bool decode_skip_next_request_full(
        const uint8_t* data,
        size_t size,
        DecodedSkipNextRequest& out) {
    if (!data || size == 0) return true;
    const uint8_t* p = data;
    const uint8_t* end = data + size;
    while (p < end) {
        uint64_t tag = 0;
        if (!decode_varint(p, end, tag)) break;
        const uint32_t f = static_cast<uint32_t>(tag >> 3);
        const uint32_t w = static_cast<uint32_t>(tag & 0x07);
        if (f == 1 && w == 2) {
            uint64_t l = 0;
            if (!decode_varint(p, end, l) || !has_bytes(p, end, l)) break;
            decode_command_options(p, static_cast<size_t>(l), out.options);
            p += static_cast<size_t>(l);
        } else if (f == 2 && w == 2) {
            uint64_t l = 0;
            if (!decode_varint(p, end, l) || !has_bytes(p, end, l)) break;
            decode_logging_params(p, static_cast<size_t>(l), out.logging_params);
            p += static_cast<size_t>(l);
        } else if (f == 3 && w == 2) {
            uint64_t l = 0;
            if (!decode_varint(p, end, l) || !has_bytes(p, end, l)) break;
            decode_context_track(p, static_cast<size_t>(l), out.target_track);
            p += static_cast<size_t>(l);
        } else {
            if (!skip_field(p, end, w)) break;
        }
    }
    return true;
}

inline bool decode_skip_prev_request_full(
        const uint8_t* data,
        size_t size,
        DecodedSkipPrevRequest& out) {
    if (!data || size == 0) return true;
    const uint8_t* p = data;
    const uint8_t* end = data + size;
    while (p < end) {
        uint64_t tag = 0;
        if (!decode_varint(p, end, tag)) break;
        const uint32_t f = static_cast<uint32_t>(tag >> 3);
        const uint32_t w = static_cast<uint32_t>(tag & 0x07);
        if (f == 1 && w == 2) {
            uint64_t l = 0;
            if (!decode_varint(p, end, l) || !has_bytes(p, end, l)) break;
            decode_command_options(p, static_cast<size_t>(l), out.options);
            p += static_cast<size_t>(l);
        } else if (f == 2) {
            if (decode_bool_value(p, end, w, out.allow_seeking)) {
                out.has_allow_seeking = true;
            }
        } else if (f == 3 && w == 2) {
            uint64_t l = 0;
            if (!decode_varint(p, end, l) || !has_bytes(p, end, l)) break;
            decode_logging_params(p, static_cast<size_t>(l), out.logging_params);
            p += static_cast<size_t>(l);
        } else if (f == 4 && w == 2) {
            uint64_t l = 0;
            if (!decode_varint(p, end, l) || !has_bytes(p, end, l)) break;
            decode_context_track(p, static_cast<size_t>(l), out.target_track);
            p += static_cast<size_t>(l);
        } else {
            if (!skip_field(p, end, w)) break;
        }
    }
    return true;
}

// Field numbers verified 1:1 against es_set_options.pb.dart:
// 1: repeating_track (OptionalBoolean), 2: repeating_context (OptionalBoolean),
// 3: shuffling_context (OptionalBoolean), 4: options (CommandOptions),
// 5: logging_params (LoggingParams), 6: playback_speed (double), 7: modes (map)
inline bool decode_set_options_request_full(
        const uint8_t* data,
        size_t size,
        DecodedSetOptionsRequest& out) {
    if (!data || size == 0) return false;
    const uint8_t* ptr = data;
    const uint8_t* end = data + size;
    while (ptr < end) {
        uint64_t tag = 0;
        if (!decode_varint(ptr, end, tag)) break;
        const uint32_t f = static_cast<uint32_t>(tag >> 3);
        const uint32_t w = static_cast<uint32_t>(tag & 0x07);
        if (f == 1) {
            bool v = false;
            if (decode_bool_value(ptr, end, w, v)) out.overrides.repeating_track = v;
        } else if (f == 2) {
            bool v = false;
            if (decode_bool_value(ptr, end, w, v)) out.overrides.repeating_context = v;
        } else if (f == 3) {
            bool v = false;
            if (decode_bool_value(ptr, end, w, v)) out.overrides.shuffling_context = v;
        } else if (f == 4 && w == 2) {
            uint64_t l = 0;
            if (!decode_varint(ptr, end, l) || !has_bytes(ptr, end, l)) break;
            decode_command_options(ptr, static_cast<size_t>(l), out.options);
            ptr += static_cast<size_t>(l);
        } else if (f == 5 && w == 2) {
            uint64_t l = 0;
            if (!decode_varint(ptr, end, l) || !has_bytes(ptr, end, l)) break;
            decode_logging_params(ptr, static_cast<size_t>(l), out.logging_params);
            ptr += static_cast<size_t>(l);
        } else if (f == 6) {
            double spd = 0.0;
            if (decode_double_value(ptr, end, w, spd) && spd > 0.0) {
                out.overrides.playback_speed = spd;
            }
        } else if (f == 7 && w == 2) {
            uint64_t l = 0;
            if (!decode_varint(ptr, end, l) || !has_bytes(ptr, end, l)) break;
            decode_map_entries(ptr, static_cast<size_t>(l), out.overrides.modes);
            ptr += static_cast<size_t>(l);
        } else {
            if (!skip_field(ptr, end, w)) break;
        }
    }
    return true;
}

// Field numbers verified 1:1 against es_set_shuffling_context.pb.dart,
// es_set_repeating_context.pb.dart, es_set_repeating_track.pb.dart:
// 1: bool value, 2: CommandOptions, 3: LoggingParams
inline bool decode_bool_command_request(
        const uint8_t* data,
        size_t size,
        DecodedBoolCommandRequest& out) {
    if (!data || size == 0) return false;
    const uint8_t* ptr = data;
    const uint8_t* end = data + size;

    uint64_t tag_or_val = 0;
    if (!decode_varint(ptr, end, tag_or_val)) return false;
    if (ptr == end) {
        out.value = (tag_or_val != 0);
        out.has_value = true;
        return true;
    }

    ptr = data;
    while (ptr < end) {
        uint64_t tag = 0;
        if (!decode_varint(ptr, end, tag)) break;
        const uint32_t f = static_cast<uint32_t>(tag >> 3);
        const uint32_t w = static_cast<uint32_t>(tag & 0x07);
        if (f == 1) {
            if (decode_bool_value(ptr, end, w, out.value)) {
                out.has_value = true;
            }
        } else if (f == 2 && w == 2) {
            uint64_t l = 0;
            if (!decode_varint(ptr, end, l) || !has_bytes(ptr, end, l)) break;
            decode_command_options(ptr, static_cast<size_t>(l), out.options);
            ptr += static_cast<size_t>(l);
        } else if (f == 3 && w == 2) {
            uint64_t l = 0;
            if (!decode_varint(ptr, end, l) || !has_bytes(ptr, end, l)) break;
            decode_logging_params(ptr, static_cast<size_t>(l), out.logging_params);
            ptr += static_cast<size_t>(l);
        } else {
            if (!skip_field(ptr, end, w)) break;
        }
    }
    // Proto3 omits `false` bool values when serialized alongside options/logging_params.
    if (!out.has_value && (out.options.present || out.logging_params.present)) {
        out.value = false;
        out.has_value = true;
    }
    return out.has_value;
}

// Field numbers verified 1:1 against es_add_to_queue_request.pb.dart:
// 1: track (ContextTrack), 2: options (CommandOptions), 3: logging_params (LoggingParams)
inline bool decode_add_to_queue_request_full(
        const uint8_t* data,
        size_t size,
        DecodedAddToQueueRequest& out) {
    if (!data || size == 0) return false;

    const uint8_t* ptr = data;
    const uint8_t* end = data + size;
    while (ptr < end) {
        uint64_t tag = 0;
        if (!decode_varint(ptr, end, tag)) break;
        const uint32_t f = static_cast<uint32_t>(tag >> 3);
        const uint32_t w = static_cast<uint32_t>(tag & 0x07);
        if (f == 1 && w == 2) {
            uint64_t l = 0;
            if (!decode_varint(ptr, end, l) || !has_bytes(ptr, end, l)) break;
            const size_t n = static_cast<size_t>(l);
            context_view::Entry candidate;
            if (decode_context_track(ptr, n, candidate) && is_valid_utf8_uri(candidate.uri)) {
                out.track = std::move(candidate);
                out.has_track = true;
            }
            ptr += n;
        } else if (f == 2 && w == 2) {
            uint64_t l = 0;
            if (!decode_varint(ptr, end, l) || !has_bytes(ptr, end, l)) break;
            decode_command_options(ptr, static_cast<size_t>(l), out.options);
            ptr += static_cast<size_t>(l);
        } else if (f == 3 && w == 2) {
            uint64_t l = 0;
            if (!decode_varint(ptr, end, l) || !has_bytes(ptr, end, l)) break;
            decode_logging_params(ptr, static_cast<size_t>(l), out.logging_params);
            ptr += static_cast<size_t>(l);
        } else {
            if (!skip_field(ptr, end, w)) break;
        }
    }
    if (!out.has_track) {
        context_view::Entry direct;
        if (decode_track_or_provided_track(data, size, direct)) {
            out.track = std::move(direct);
            out.has_track = true;
            out.options = DecodedCommandOptions{};
            out.logging_params = DecodedLoggingParams{};
        }
    }
    return out.has_track;
}

// Field numbers verified 1:1 against es_set_queue_request.pb.dart:
// 1: next_tracks (repeated ProvidedTrack), 2: prev_tracks (repeated ProvidedTrack),
// 3: queue_revision (uint64), 4: options (CommandOptions), 5: logging_params (LoggingParams)
inline bool decode_set_queue_request_full(
        const uint8_t* data,
        size_t size,
        DecodedSetQueueRequest& out) {
    if (data == nullptr) return size == 0;
    const uint8_t* ptr = data;
    const uint8_t* end = data + size;
    while (ptr < end) {
        uint64_t tag = 0;
        if (!decode_varint(ptr, end, tag)) break;
        const uint32_t f = static_cast<uint32_t>(tag >> 3);
        const uint32_t w = static_cast<uint32_t>(tag & 0x07);
        if (f == 1 && w == 2) {
            uint64_t len = 0;
            if (!decode_varint(ptr, end, len) || !has_bytes(ptr, end, len)) break;
            const size_t n = static_cast<size_t>(len);
            context_view::Entry entry;
            if (decode_track_or_provided_track(ptr, n, entry)) {
                out.next_tracks.push_back(std::move(entry));
            }
            ptr += n;
        } else if (f == 2 && w == 2) {
            uint64_t len = 0;
            if (!decode_varint(ptr, end, len) || !has_bytes(ptr, end, len)) break;
            const size_t n = static_cast<size_t>(len);
            context_view::Entry entry;
            if (decode_track_or_provided_track(ptr, n, entry)) {
                out.prev_tracks.push_back(std::move(entry));
                out.has_prev_tracks = true;
            }
            ptr += n;
        } else if (f == 3) {
            if (decode_uint64_value(ptr, end, w, out.queue_revision)) {
                out.has_queue_revision = true;
            }
        } else if (f == 4 && w == 2) {
            uint64_t l = 0;
            if (!decode_varint(ptr, end, l) || !has_bytes(ptr, end, l)) break;
            decode_command_options(ptr, static_cast<size_t>(l), out.options);
            ptr += static_cast<size_t>(l);
        } else if (f == 5 && w == 2) {
            uint64_t l = 0;
            if (!decode_varint(ptr, end, l) || !has_bytes(ptr, end, l)) break;
            decode_logging_params(ptr, static_cast<size_t>(l), out.logging_params);
            ptr += static_cast<size_t>(l);
        } else {
            if (!skip_field(ptr, end, w)) break;
        }
    }
    return true;
}

// Field numbers verified 1:1 against es_play_as_next_in_queue_request.pb.dart:
// 1: tracks (repeated ContextTrack), 2: options (CommandOptions), 3: logging_params (LoggingParams)
inline bool decode_play_as_next_request_full(
        const uint8_t* data,
        size_t size,
        DecodedPlayAsNextRequest& out) {
    if (!data || size == 0) return false;
    const uint8_t* ptr = data;
    const uint8_t* end = data + size;
    while (ptr < end) {
        uint64_t tag = 0;
        if (!decode_varint(ptr, end, tag)) break;
        const uint32_t f = static_cast<uint32_t>(tag >> 3);
        const uint32_t w = static_cast<uint32_t>(tag & 0x07);
        if (f == 1 && w == 2) {
            uint64_t l = 0;
            if (!decode_varint(ptr, end, l) || !has_bytes(ptr, end, l)) break;
            const size_t n = static_cast<size_t>(l);
            context_view::Entry entry;
            if (decode_track_or_provided_track(ptr, n, entry)) {
                out.tracks.push_back(std::move(entry));
            }
            ptr += n;
        } else if (f == 2 && w == 2) {
            uint64_t l = 0;
            if (!decode_varint(ptr, end, l) || !has_bytes(ptr, end, l)) break;
            decode_command_options(ptr, static_cast<size_t>(l), out.options);
            ptr += static_cast<size_t>(l);
        } else if (f == 3 && w == 2) {
            uint64_t l = 0;
            if (!decode_varint(ptr, end, l) || !has_bytes(ptr, end, l)) break;
            decode_logging_params(ptr, static_cast<size_t>(l), out.logging_params);
            ptr += static_cast<size_t>(l);
        } else {
            if (!skip_field(ptr, end, w)) break;
        }
    }
    if (out.tracks.empty()) {
        context_view::Entry direct;
        if (decode_track_or_provided_track(data, size, direct)) {
            out.tracks.push_back(std::move(direct));
            out.options = DecodedCommandOptions{};
            out.logging_params = DecodedLoggingParams{};
        }
    }
    return !out.tracks.empty();
}

// Field numbers verified 1:1 against es_signal_request.pb.dart:
// 1: signal_id (string), 2: parameters (string), 3: options (CommandOptions), 4: logging_params (LoggingParams)
inline bool decode_signal_request_full(
        const uint8_t* data,
        size_t size,
        DecodedSignalRequest& out) {
    if (!data || size == 0) return false;
    const uint8_t* ptr = data;
    const uint8_t* end = data + size;
    bool valid_proto = true;
    while (ptr < end) {
        uint64_t tag = 0;
        if (!decode_varint(ptr, end, tag)) {
            valid_proto = false;
            break;
        }
        const uint32_t f = static_cast<uint32_t>(tag >> 3);
        const uint32_t w = static_cast<uint32_t>(tag & 0x07);
        if ((f == 1 || f == 2) && w == 2) {
            uint64_t l = 0;
            if (!decode_varint(ptr, end, l) || !has_bytes(ptr, end, l)) {
                valid_proto = false;
                break;
            }
            const size_t n = static_cast<size_t>(l);
            std::string str(reinterpret_cast<const char*>(ptr), n);
            ptr += n;
            if (!is_valid_utf8_string(str)) {
                valid_proto = false;
                break;
            }
            if (f == 1) out.signal_id = std::move(str);
            else out.parameters = std::move(str);
        } else if (f == 3 && w == 2) {
            uint64_t l = 0;
            if (!decode_varint(ptr, end, l) || !has_bytes(ptr, end, l)) {
                valid_proto = false;
                break;
            }
            if (!decode_command_options(ptr, static_cast<size_t>(l), out.options)) {
                valid_proto = false;
                break;
            }
            ptr += static_cast<size_t>(l);
        } else if (f == 4 && w == 2) {
            uint64_t l = 0;
            if (!decode_varint(ptr, end, l) || !has_bytes(ptr, end, l)) {
                valid_proto = false;
                break;
            }
            if (!decode_logging_params(ptr, static_cast<size_t>(l), out.logging_params)) {
                valid_proto = false;
                break;
            }
            ptr += static_cast<size_t>(l);
        } else {
            if (!skip_field(ptr, end, w)) {
                valid_proto = false;
                break;
            }
        }
    }
    if (valid_proto && !out.signal_id.empty()) {
        return true;
    }
    // Compatibility fallback for legacy raw UTF-8 signal payloads.
    std::string raw(reinterpret_cast<const char*>(data), size);
    if (!raw.empty() && is_valid_utf8_string(raw)) {
        out = DecodedSignalRequest{};
        out.signal_id = std::move(raw);
        return true;
    }
    return false;
}

// Field numbers verified 1:1 against es_set_sleep_timer_request.pb.dart:
// 1: options (CommandOptions), 2: logging_params (LoggingParams),
// 3: clear (SetSleepTimerRequest_Clear),
// 4: duration (SetSleepTimerRequest_Duration { 1: int64 seconds }),
// 5: end_of_track (SetSleepTimerRequest_EndOfTrack)
inline bool decode_set_sleep_timer_request_full(
        const uint8_t* data,
        size_t size,
        DecodedSleepTimerRequest& out) {
    if (!data || size == 0) return false;

    // Legacy single-varint compatibility (seconds > 0 -> duration, 0 -> clear).
    {
        const uint8_t* p = data;
        const uint8_t* end = data + size;
        uint64_t single_val = 0;
        if (decode_varint(p, end, single_val) && p == end) {
            if (single_val == 0) {
                out.action = DecodedSleepTimerRequest::Action::kClear;
            } else {
                out.action = DecodedSleepTimerRequest::Action::kDurationSeconds;
                out.duration_seconds = static_cast<int64_t>(single_val);
            }
            return true;
        }
    }

    const uint8_t* ptr = data;
    const uint8_t* end = data + size;
    while (ptr < end) {
        uint64_t tag = 0;
        if (!decode_varint(ptr, end, tag)) return false;
        const uint32_t f = static_cast<uint32_t>(tag >> 3);
        const uint32_t w = static_cast<uint32_t>(tag & 0x07);
        if (f == 1 && w == 2) {
            uint64_t l = 0;
            if (!decode_varint(ptr, end, l) || !has_bytes(ptr, end, l)) return false;
            if (!decode_command_options(ptr, static_cast<size_t>(l), out.options)) return false;
            ptr += static_cast<size_t>(l);
        } else if (f == 1 && w == 0) {
            // Legacy tag-1 int64 seconds compatibility.
            uint64_t sec = 0;
            if (!decode_varint(ptr, end, sec)) return false;
            if (sec == 0) {
                out.action = DecodedSleepTimerRequest::Action::kClear;
            } else {
                out.action = DecodedSleepTimerRequest::Action::kDurationSeconds;
                out.duration_seconds = static_cast<int64_t>(sec);
            }
        } else if (f == 2 && w == 2) {
            uint64_t l = 0;
            if (!decode_varint(ptr, end, l) || !has_bytes(ptr, end, l)) return false;
            if (!decode_logging_params(ptr, static_cast<size_t>(l), out.logging_params)) return false;
            ptr += static_cast<size_t>(l);
        } else if (f == 3 && w == 2) {
            uint64_t l = 0;
            if (!decode_varint(ptr, end, l) || !has_bytes(ptr, end, l)) return false;
            out.action = DecodedSleepTimerRequest::Action::kClear;
            out.duration_seconds = 0;
            ptr += static_cast<size_t>(l);
        } else if (f == 4 && w == 2) {
            uint64_t l = 0;
            if (!decode_varint(ptr, end, l) || !has_bytes(ptr, end, l)) return false;
            const uint8_t* dp = ptr;
            const uint8_t* de = ptr + static_cast<size_t>(l);
            int64_t seconds = 0;
            while (dp < de) {
                uint64_t dtag = 0;
                if (!decode_varint(dp, de, dtag)) return false;
                const uint32_t df = static_cast<uint32_t>(dtag >> 3);
                const uint32_t dw = static_cast<uint32_t>(dtag & 0x07);
                if (df == 1) {
                    if (!decode_int64_value(dp, de, dw, seconds)) return false;
                } else {
                    if (!skip_field(dp, de, dw)) return false;
                }
            }
            out.action = DecodedSleepTimerRequest::Action::kDurationSeconds;
            out.duration_seconds = seconds;
            ptr += static_cast<size_t>(l);
        } else if (f == 5 && w == 2) {
            uint64_t l = 0;
            if (!decode_varint(ptr, end, l) || !has_bytes(ptr, end, l)) return false;
            out.action = DecodedSleepTimerRequest::Action::kEndOfTrack;
            out.duration_seconds = 0;
            ptr += static_cast<size_t>(l);
        } else {
            if (!skip_field(ptr, end, w)) return false;
        }
    }
    return out.action != DecodedSleepTimerRequest::Action::kUnset;
}

// Field numbers verified 1:1 against es_play.pb.dart (PlayPreparedRequest):
// 1: session_id (string), 2: play_options (PlayOptions), 3: options (CommandOptions), 4: logging_params
inline bool decode_play_prepared_request_full(
        const uint8_t* data,
        size_t size,
        DecodedPlayPreparedRequest& out) {
    if (!data || size == 0) return true;
    const uint8_t* ptr = data;
    const uint8_t* end = data + size;
    while (ptr < end) {
        uint64_t tag = 0;
        if (!decode_varint(ptr, end, tag)) return false;
        const uint32_t f = static_cast<uint32_t>(tag >> 3);
        const uint32_t w = static_cast<uint32_t>(tag & 0x07);
        if (f >= 1 && f <= 4 && w == 2) {
            uint64_t l = 0;
            if (!decode_varint(ptr, end, l) || !has_bytes(ptr, end, l)) return false;
            const size_t n = static_cast<size_t>(l);
            if (f == 1) {
                out.session_id.assign(reinterpret_cast<const char*>(ptr), n);
            } else if (f == 2) {
                if (!decode_play_options(ptr, n, out.play_options)) return false;
            } else if (f == 3) {
                if (!decode_command_options(ptr, n, out.options)) return false;
            } else if (f == 4) {
                if (!decode_logging_params(ptr, n, out.logging_params)) return false;
            }
            ptr += n;
        } else {
            if (!skip_field(ptr, end, w)) return false;
        }
    }
    return true;
}

inline bool decode_delete_session_request(
    const uint8_t* data, size_t size, std::string& out_session_id) {
    if (data == nullptr) {
        return size == 0;
    }
    const uint8_t* ptr = data;
    const uint8_t* end = data + size;
    while (ptr < end) {
        uint64_t tag = 0;
        if (!decode_varint(ptr, end, tag)) {
            return false;
        }
        const uint64_t field_number_64 = tag >> 3;
        if (field_number_64 == 0 || field_number_64 > 0x1FFFFFFFULL) {
            return false;
        }
        const uint32_t field_number = static_cast<uint32_t>(field_number_64);
        const uint32_t wire_type = static_cast<uint32_t>(tag & 0x07);

        if (field_number == 1) {
            if (wire_type != 2) {
                return false;
            }
            uint64_t str_len = 0;
            if (!decode_varint(ptr, end, str_len) || !has_bytes(ptr, end, str_len)) {
                return false;
            }
            const size_t safe_len = static_cast<size_t>(str_len);
            out_session_id.assign(reinterpret_cast<const char*>(ptr), safe_len);
            ptr += safe_len;
        } else {
            if (!skip_field(ptr, end, wire_type)) {
                return false;
            }
        }
    }
    return true;
}

inline bool decode_single_string(const uint8_t* data, size_t size, std::string& out_str) {
    if (!data || size == 0) return false;
    const uint8_t* ptr = data;
    const uint8_t* end = data + size;
    while (ptr < end) {
        uint64_t tag = 0;
        if (!decode_varint(ptr, end, tag)) break;
        const uint32_t f = static_cast<uint32_t>(tag >> 3);
        const uint32_t w = static_cast<uint32_t>(tag & 0x07);
        if (f == 1 && w == 2) {
            uint64_t len = 0;
            if (!decode_varint(ptr, end, len) || !has_bytes(ptr, end, len)) break;
            out_str.assign(reinterpret_cast<const char*>(ptr), static_cast<size_t>(len));
            return true;
        }
        if (!skip_field(ptr, end, w)) break;
    }
    return false;
}

// ============================================================================
// Self-contained `spotify.player.proto.transfer.TransferState` Protobuf Decoders
// ============================================================================

inline bool decode_transfer_context_track(
        const uint8_t* data,
        size_t size,
        context_view::Entry& out_entry) {
    if (!data) return size == 0;
    const uint8_t* p = data;
    const uint8_t* end = data + size;
    std::vector<uint8_t> gid;
    while (p < end) {
        uint64_t tag = 0;
        if (!decode_varint(p, end, tag)) return false;
        const uint32_t f = static_cast<uint32_t>(tag >> 3);
        const uint32_t w = static_cast<uint32_t>(tag & 0x07);
        if (w == 2 && (f == 1 || f == 2 || f == 3 || f == 4)) {
            uint64_t l = 0;
            if (!decode_varint(p, end, l) || !has_bytes(p, end, l)) return false;
            const size_t n = static_cast<size_t>(l);
            if (f == 1) {
                out_entry.uri.assign(reinterpret_cast<const char*>(p), n);
            } else if (f == 2) {
                out_entry.uid.assign(reinterpret_cast<const char*>(p), n);
            } else if (f == 3) {
                gid.assign(p, p + n);
            } else if (f == 4) {
                if (!decode_map_entries(p, n, out_entry.metadata)) return false;
            }
            p += n;
        } else {
            if (!skip_field(p, end, w)) return false;
        }
    }
    if (out_entry.uri.empty() && gid.size() == 16) {
        out_entry.uri = gid_to_spotify_track_uri(gid);
    }
    if (out_entry.uri == "spotify:delimiter" || out_entry.uri == "spotify:meta:delimiter") {
        out_entry.type = context_view::EntryType::DELIMITER;
    } else {
        out_entry.type = context_view::EntryType::TRACK;
    }
    if (const auto it_p = out_entry.metadata.find("provider");
        it_p != out_entry.metadata.end() && !it_p->second.empty()) {
        out_entry.provider = it_p->second;
    } else if (const auto it_q = out_entry.metadata.find("is_queued");
               it_q != out_entry.metadata.end() &&
               (it_q->second == "true" || it_q->second == "True")) {
        out_entry.provider = "queue";
    } else {
        out_entry.provider = "context";
    }
    return true;
}

inline bool decode_transfer_context_page(
        const uint8_t* data,
        size_t size,
        DecodedContextPage& out_page) {
    if (!data) return size == 0;
    const uint8_t* p = data;
    const uint8_t* end = data + size;
    while (p < end) {
        uint64_t tag = 0;
        if (!decode_varint(p, end, tag)) return false;
        const uint32_t f = static_cast<uint32_t>(tag >> 3);
        const uint32_t w = static_cast<uint32_t>(tag & 0x07);
        if (w == 2 && (f == 1 || f == 2 || f == 3 || f == 4)) {
            uint64_t l = 0;
            if (!decode_varint(p, end, l) || !has_bytes(p, end, l)) return false;
            const size_t n = static_cast<size_t>(l);
            if (f == 1) {
                out_page.page_url.assign(reinterpret_cast<const char*>(p), n);
            } else if (f == 2) {
                out_page.next_page_url.assign(reinterpret_cast<const char*>(p), n);
            } else if (f == 3) {
                if (!decode_map_entries(p, n, out_page.metadata)) return false;
            } else if (f == 4) {
                context_view::Entry entry;
                if (!decode_transfer_context_track(p, n, entry)) return false;
                if (!entry.uri.empty() && !entry.is_delimiter()) {
                    if (entry.uid.empty()) {
                        entry.uid = generate_hex_track_uid_20();
                    }
                    out_page.tracks.push_back(std::move(entry));
                }
            }
            p += n;
        } else {
            if (!skip_field(p, end, w)) return false;
        }
    }
    return true;
}

inline bool decode_transfer_context(
        const uint8_t* data,
        size_t size,
        TransferContextProto& out_ctx) {
    if (!data) return size == 0;
    const uint8_t* p = data;
    const uint8_t* end = data + size;
    while (p < end) {
        uint64_t tag = 0;
        if (!decode_varint(p, end, tag)) return false;
        const uint32_t f = static_cast<uint32_t>(tag >> 3);
        const uint32_t w = static_cast<uint32_t>(tag & 0x07);
        if (w == 2 && (f == 1 || f == 2 || f == 3 || f == 5)) {
            uint64_t l = 0;
            if (!decode_varint(p, end, l) || !has_bytes(p, end, l)) return false;
            const size_t n = static_cast<size_t>(l);
            if (f == 1) {
                out_ctx.uri.assign(reinterpret_cast<const char*>(p), n);
            } else if (f == 2) {
                out_ctx.url.assign(reinterpret_cast<const char*>(p), n);
            } else if (f == 3) {
                if (!decode_map_entries(p, n, out_ctx.metadata)) return false;
            } else if (f == 5) {
                DecodedContextPage page;
                if (!decode_transfer_context_page(p, n, page)) return false;
                out_ctx.page_track_offsets.push_back(out_ctx.all_tracks.size());
                if (out_ctx.first_page_url.empty() && !page.page_url.empty()) {
                    out_ctx.first_page_url = page.page_url;
                }
                if (out_ctx.first_next_page_url.empty() && !page.next_page_url.empty()) {
                    out_ctx.first_next_page_url = page.next_page_url;
                }
                out_ctx.all_tracks.insert(
                    out_ctx.all_tracks.end(),
                    page.tracks.begin(),
                    page.tracks.end());
                out_ctx.pages.push_back(std::move(page));
            }
            p += n;
        } else {
            if (!skip_field(p, end, w)) return false;
        }
    }
    return true;
}

inline bool decode_transfer_playback(
        const uint8_t* data,
        size_t size,
        TransferPlaybackProto& out_pb) {
    if (!data) return size == 0;
    const uint8_t* p = data;
    const uint8_t* end = data + size;
    while (p < end) {
        uint64_t tag = 0;
        if (!decode_varint(p, end, tag)) return false;
        const uint32_t f = static_cast<uint32_t>(tag >> 3);
        const uint32_t w = static_cast<uint32_t>(tag & 0x07);
        if (f == 1 && w == 0) {
            uint64_t v = 0;
            if (!decode_varint(p, end, v)) return false;
            out_pb.timestamp_ms = static_cast<int64_t>(v);
        } else if (f == 2 && w == 0) {
            uint64_t v = 0;
            if (!decode_varint(p, end, v)) return false;
            out_pb.position_as_of_timestamp_ms = static_cast<int32_t>(v);
        } else if (f == 3 && (w == 1 || w == 5)) {
            double spd = 0.0;
            if (!decode_double_value(p, end, w, spd)) return false;
            out_pb.playback_speed = spd;
            out_pb.has_playback_speed = true;
        } else if (f == 4 && w == 0) {
            uint64_t v = 0;
            if (!decode_varint(p, end, v)) return false;
            out_pb.is_paused = (v != 0);
        } else if (f == 5 && w == 2) {
            uint64_t l = 0;
            if (!decode_varint(p, end, l) || !has_bytes(p, end, l)) return false;
            context_view::Entry track;
            if (!decode_transfer_context_track(p, static_cast<size_t>(l), track)) return false;
            if (!track.uri.empty()) {
                out_pb.current_track = std::move(track);
            }
            p += static_cast<size_t>(l);
        } else {
            if (!skip_field(p, end, w)) return false;
        }
    }
    return true;
}

inline bool decode_transfer_session(
        const uint8_t* data,
        size_t size,
        TransferSessionProto& out_sess) {
    if (!data) return size == 0;
    const uint8_t* p = data;
    const uint8_t* end = data + size;
    while (p < end) {
        uint64_t tag = 0;
        if (!decode_varint(p, end, tag)) return false;
        const uint32_t f = static_cast<uint32_t>(tag >> 3);
        const uint32_t w = static_cast<uint32_t>(tag & 0x07);
        if (w == 2 && (f == 1 || f == 2 || f == 3 || f == 4 || f == 7 || f == 8 || f == 9)) {
            uint64_t l = 0;
            if (!decode_varint(p, end, l) || !has_bytes(p, end, l)) return false;
            const size_t n = static_cast<size_t>(l);
            if (f == 1) {
                if (!decode_play_origin(p, n, out_sess.play_origin)) return false;
            } else if (f == 2) {
                if (!decode_transfer_context(p, n, out_sess.context)) return false;
            } else if (f == 3) {
                out_sess.current_uid.assign(reinterpret_cast<const char*>(p), n);
            } else if (f == 4) {
                if (!decode_option_overrides(p, n, out_sess.option_overrides)) return false;
            } else if (f == 7) {
                out_sess.shuffle_seed.assign(reinterpret_cast<const char*>(p), n);
            } else if (f == 8) {
                if (!decode_transfer_context(p, n, out_sess.main_context)) return false;
            } else if (f == 9) {
                out_sess.original_session_id.assign(reinterpret_cast<const char*>(p), n);
            }
            p += n;
        } else {
            if (!skip_field(p, end, w)) return false;
        }
    }
    return true;
}

inline bool decode_transfer_queue(
        const uint8_t* data,
        size_t size,
        TransferQueueProto& out_q) {
    if (!data) return size == 0;
    const uint8_t* p = data;
    const uint8_t* end = data + size;
    while (p < end) {
        uint64_t tag = 0;
        if (!decode_varint(p, end, tag)) return false;
        const uint32_t f = static_cast<uint32_t>(tag >> 3);
        const uint32_t w = static_cast<uint32_t>(tag & 0x07);
        if (f == 1 && w == 2) {
            uint64_t l = 0;
            if (!decode_varint(p, end, l) || !has_bytes(p, end, l)) return false;
            context_view::Entry entry;
            if (!decode_transfer_context_track(p, static_cast<size_t>(l), entry)) return false;
            if (!entry.uri.empty() && !entry.is_delimiter()) {
                if (entry.uid.empty()) {
                    entry.uid = generate_hex_track_uid_20();
                }
                entry.provider = "queue";
                entry.metadata["is_queued"] = "true";
                entry.metadata["provider"] = "queue";
                out_q.tracks.push_back(std::move(entry));
            }
            p += static_cast<size_t>(l);
        } else if (f == 2 && w == 0) {
            uint64_t v = 0;
            if (!decode_varint(p, end, v)) return false;
            out_q.is_playing_queue = (v != 0);
        } else {
            if (!skip_field(p, end, w)) return false;
        }
    }
    return true;
}

inline bool decode_transfer_sleep_timer(
        const uint8_t* data,
        size_t size,
        TransferSleepTimerProto& out_st) {
    if (!data) return size == 0;
    const uint8_t* p = data;
    const uint8_t* end = data + size;
    while (p < end) {
        uint64_t tag = 0;
        if (!decode_varint(p, end, tag)) return false;
        const uint32_t f = static_cast<uint32_t>(tag >> 3);
        const uint32_t w = static_cast<uint32_t>(tag & 0x07);
        if (f == 1 && w == 2) {
            uint64_t l = 0;
            if (!decode_varint(p, end, l) || !has_bytes(p, end, l)) return false;
            out_st.kind = TransferSleepTimerProto::Kind::kNone;
            p += static_cast<size_t>(l);
        } else if (f == 2 && w == 2) {
            uint64_t l = 0;
            if (!decode_varint(p, end, l) || !has_bytes(p, end, l)) return false;
            const uint8_t* tp = p;
            const uint8_t* te = p + static_cast<size_t>(l);
            int64_t ts = 0;
            while (tp < te) {
                uint64_t ttag = 0;
                if (!decode_varint(tp, te, ttag)) return false;
                const uint32_t tf = static_cast<uint32_t>(ttag >> 3);
                const uint32_t tw = static_cast<uint32_t>(ttag & 0x07);
                if (tf == 1 && tw == 0) {
                    uint64_t tv = 0;
                    if (!decode_varint(tp, te, tv)) return false;
                    ts = static_cast<int64_t>(tv);
                } else {
                    if (!skip_field(tp, te, tw)) return false;
                }
            }
            out_st.kind = TransferSleepTimerProto::Kind::kTimestamp;
            out_st.timestamp_ms = ts;
            p += static_cast<size_t>(l);
        } else if (f == 3 && w == 2) {
            uint64_t l = 0;
            if (!decode_varint(p, end, l) || !has_bytes(p, end, l)) return false;
            out_st.kind = TransferSleepTimerProto::Kind::kEndOfTrack;
            p += static_cast<size_t>(l);
        } else {
            if (!skip_field(p, end, w)) return false;
        }
    }
    return true;
}

inline bool decode_transfer_state_proto(
        const uint8_t* data,
        size_t size,
        TransferStateProto& out_ts) {
    if (!data || size == 0) return false;
    const uint8_t* p = data;
    const uint8_t* end = data + size;
    while (p < end) {
        uint64_t tag = 0;
        if (!decode_varint(p, end, tag)) return false;
        const uint32_t f = static_cast<uint32_t>(tag >> 3);
        const uint32_t w = static_cast<uint32_t>(tag & 0x07);
        if (w == 2 && (f == 1 || f == 2 || f == 3 || f == 4 || f == 7)) {
            uint64_t l = 0;
            if (!decode_varint(p, end, l) || !has_bytes(p, end, l)) return false;
            const size_t n = static_cast<size_t>(l);
            if (f == 1) {
                if (!decode_option_overrides(p, n, out_ts.options)) return false;
            } else if (f == 2) {
                if (!decode_transfer_playback(p, n, out_ts.playback)) return false;
            } else if (f == 3) {
                if (!decode_transfer_session(p, n, out_ts.current_session)) return false;
            } else if (f == 4) {
                if (!decode_transfer_queue(p, n, out_ts.queue)) return false;
            } else if (f == 7) {
                if (!decode_transfer_sleep_timer(p, n, out_ts.sleep_timer)) return false;
            }
            p += n;
        } else {
            if (!skip_field(p, end, w)) return false;
        }
    }
    return true;
}

// ============================================================================
// Outbound Connect Command JSON Serialization Helpers
// ============================================================================

void append_json_double(std::string& out, double value) {
    if (!std::isfinite(value)) {
        out.append("1.0");
        return;
    }
    char buf[48];
    std::snprintf(buf, sizeof(buf), "%.6g", value);
    out.append(buf);
}

void append_json_string_map(
        std::string& out,
        const std::unordered_map<std::string, std::string>& map) {
    out.push_back('{');
    bool first = true;
    for (const auto& [k, v] : map) {
        if (!first) out.push_back(',');
        first = false;
        json::append_json_quoted(out, k);
        out.push_back(':');
        json::append_json_quoted(out, v);
    }
    out.push_back('}');
}

void append_json_string_array(
        std::string& out,
        const std::vector<std::string>& arr) {
    out.push_back('[');
    for (size_t i = 0; i < arr.size(); ++i) {
        if (i > 0) out.push_back(',');
        json::append_json_quoted(out, arr[i]);
    }
    out.push_back(']');
}

void append_json_track(std::string& out, const context_view::Entry& track) {
    out.push_back('{');
    bool first = true;
    auto sep = [&]() {
        if (!first) out.push_back(',');
        first = false;
    };
    if (!track.uri.empty()) {
        sep();
        out.append("\"uri\":");
        json::append_json_quoted(out, track.uri);
    }
    if (!track.uid.empty()) {
        sep();
        out.append("\"uid\":");
        json::append_json_quoted(out, track.uid);
    }
    if (!track.provider.empty()) {
        sep();
        out.append("\"provider\":");
        json::append_json_quoted(out, track.provider);
    }
    if (!track.metadata.empty()) {
        sep();
        out.append("\"metadata\":");
        append_json_string_map(out, track.metadata);
    }
    out.push_back('}');
}

void append_json_play_origin(std::string& out, const PlayOriginData& po) {
    out.push_back('{');
    bool first = true;
    auto field = [&](std::string_view key, const std::string& val) {
        if (val.empty()) return;
        if (!first) out.push_back(',');
        first = false;
        json::append_json_quoted(out, key);
        out.push_back(':');
        json::append_json_quoted(out, val);
    };
    field("feature_identifier", po.feature_identifier);
    field("feature_version", po.feature_version);
    field("view_uri", po.view_uri);
    field("external_referrer", po.external_referrer);
    field("referrer_identifier", po.referrer_identifier);
    field("device_identifier", po.device_identifier);
    if (!po.feature_classes.empty()) {
        if (!first) out.push_back(',');
        first = false;
        out.append("\"feature_classes\":");
        append_json_string_array(out, po.feature_classes);
    }
    field("restriction_identifier", po.restriction_identifier);
    out.push_back('}');
}

bool has_play_origin_data(const PlayOriginData& po) noexcept {
    return !po.feature_identifier.empty() ||
           !po.feature_version.empty() ||
           !po.view_uri.empty() ||
           !po.external_referrer.empty() ||
           !po.referrer_identifier.empty() ||
           !po.device_identifier.empty() ||
           !po.feature_classes.empty() ||
           !po.restriction_identifier.empty();
}

void append_json_logging_params_field(std::string& out, const DecodedLoggingParams& lp) {
    if (!lp.present) {
        return;
    }
    std::string inner;
    bool first = true;
    auto sep = [&]() {
        if (!first) inner.push_back(',');
        first = false;
    };
    if (lp.command_initiated_time.has_value()) {
        sep();
        inner.append("\"command_initiated_time\":");
        inner.append(std::to_string(*lp.command_initiated_time));
    }
    if (lp.command_received_time.has_value()) {
        sep();
        inner.append("\"command_received_time\":");
        inner.append(std::to_string(*lp.command_received_time));
    }
    if (!lp.page_instance_ids.empty()) {
        sep();
        inner.append("\"page_instance_ids\":");
        append_json_string_array(inner, lp.page_instance_ids);
    }
    if (!lp.interaction_ids.empty()) {
        sep();
        inner.append("\"interaction_ids\":");
        append_json_string_array(inner, lp.interaction_ids);
    }
    if (!lp.device_identifier.empty()) {
        sep();
        inner.append("\"device_identifier\":");
        json::append_json_quoted(inner, lp.device_identifier);
    }
    if (!lp.command_id.empty()) {
        sep();
        inner.append("\"command_id\":");
        json::append_json_quoted(inner, lp.command_id);
    }
    if (!inner.empty()) {
        out.append(",\"logging_params\":{");
        out.append(inner);
        out.push_back('}');
    }
}

void append_json_context_object(std::string& out, const DecodedPreparePlay& parsed) {
    out.push_back('{');
    bool first = true;
    auto sep = [&]() {
        if (!first) out.push_back(',');
        first = false;
    };
    if (!parsed.context_uri.empty()) {
        sep();
        out.append("\"uri\":");
        json::append_json_quoted(out, parsed.context_uri);
    }
    const std::string effective_context_url =
        !parsed.context_url.empty()
            ? parsed.context_url
            : (!parsed.context_uri.empty() ? ("context://" + parsed.context_uri) : std::string{});
    if (!effective_context_url.empty()) {
        sep();
        out.append("\"url\":");
        json::append_json_quoted(out, effective_context_url);
    }
    if (!parsed.context_metadata.empty()) {
        sep();
        out.append("\"metadata\":");
        append_json_string_map(out, parsed.context_metadata);
    }
    if (!parsed.pages.empty()) {
        sep();
        out.append("\"pages\":[");
        for (size_t pi = 0; pi < parsed.pages.size(); ++pi) {
            if (pi > 0) out.push_back(',');
            const auto& page = parsed.pages[pi];
            out.push_back('{');
            bool pfirst = true;
            auto psep = [&]() {
                if (!pfirst) out.push_back(',');
                pfirst = false;
            };
            if (!page.page_url.empty()) {
                psep();
                out.append("\"page_url\":");
                json::append_json_quoted(out, page.page_url);
            }
            if (!page.next_page_url.empty()) {
                psep();
                out.append("\"next_page_url\":");
                json::append_json_quoted(out, page.next_page_url);
            }
            if (!page.metadata.empty()) {
                psep();
                out.append("\"metadata\":");
                append_json_string_map(out, page.metadata);
            }
            psep();
            out.append("\"tracks\":[");
            for (size_t ti = 0; ti < page.tracks.size(); ++ti) {
                if (ti > 0) out.push_back(',');
                append_json_track(out, page.tracks[ti]);
            }
            out.push_back(']');
            out.push_back('}');
        }
        out.push_back(']');
    } else if (!parsed.tracks.empty()) {
        sep();
        out.append("\"pages\":[{\"tracks\":[");
        for (size_t ti = 0; ti < parsed.tracks.size(); ++ti) {
            if (ti > 0) out.push_back(',');
            append_json_track(out, parsed.tracks[ti]);
        }
        out.append("]}]");
    }
    out.push_back('}');
}

std::string build_play_command_json(
        std::string_view endpoint,
        const DecodedPreparePlay& parsed,
        bool force_initially_paused) {
    std::string out;
    out.reserve(512);
    out.append("{\"endpoint\":");
    json::append_json_quoted(out, endpoint);

    if (!parsed.context_uri.empty() || !parsed.context_url.empty() ||
        !parsed.tracks.empty() || !parsed.context_metadata.empty()) {
        out.append(",\"context\":");
        append_json_context_object(out, parsed);
    }

    // Build `options` object
    std::string opts_inner;
    bool ofirst = true;
    auto osep = [&]() {
        if (!ofirst) opts_inner.push_back(',');
        ofirst = false;
    };

    const bool has_skip_to =
        !parsed.skip_to.page_url.empty() ||
        parsed.skip_to.page_index.has_value() ||
        !parsed.skip_to.track_uid.empty() ||
        !parsed.skip_to.track_uri.empty() ||
        parsed.skip_to.track_index >= 0;
    if (has_skip_to) {
        osep();
        opts_inner.append("\"skip_to\":{");
        bool sfirst = true;
        auto ssep = [&]() {
            if (!sfirst) opts_inner.push_back(',');
            sfirst = false;
        };
        if (!parsed.skip_to.page_url.empty()) {
            ssep();
            opts_inner.append("\"page_url\":");
            json::append_json_quoted(opts_inner, parsed.skip_to.page_url);
        }
        if (parsed.skip_to.page_index.has_value()) {
            ssep();
            opts_inner.append("\"page_index\":");
            opts_inner.append(std::to_string(*parsed.skip_to.page_index));
        }
        if (!parsed.skip_to.track_uid.empty()) {
            ssep();
            opts_inner.append("\"track_uid\":");
            json::append_json_quoted(opts_inner, parsed.skip_to.track_uid);
        }
        if (!parsed.skip_to.track_uri.empty()) {
            ssep();
            opts_inner.append("\"track_uri\":");
            json::append_json_quoted(opts_inner, parsed.skip_to.track_uri);
        }
        if (parsed.skip_to.track_index >= 0) {
            ssep();
            opts_inner.append("\"track_index\":");
            opts_inner.append(std::to_string(parsed.skip_to.track_index));
        }
        opts_inner.push_back('}');
    }

    if (parsed.seek_to_ms.has_value()) {
        osep();
        opts_inner.append("\"seek_to\":");
        opts_inner.append(std::to_string(std::max<int64_t>(0, *parsed.seek_to_ms)));
    }
    if (force_initially_paused || parsed.initially_paused.has_value()) {
        osep();
        const bool paused = force_initially_paused ? true : *parsed.initially_paused;
        opts_inner.append("\"initially_paused\":");
        opts_inner.append(paused ? "true" : "false");
    }
    if (parsed.always_play_something.has_value()) {
        osep();
        opts_inner.append("\"always_play_something\":");
        opts_inner.append(*parsed.always_play_something ? "true" : "false");
    }
    if (parsed.system_initiated.has_value()) {
        osep();
        opts_inner.append("\"system_initiated\":");
        opts_inner.append(*parsed.system_initiated ? "true" : "false");
    }
    if (!parsed.session_id.empty()) {
        osep();
        opts_inner.append("\"session_id\":");
        json::append_json_quoted(opts_inner, parsed.session_id);
    }
    if (!parsed.license.empty()) {
        osep();
        opts_inner.append("\"license\":");
        json::append_json_quoted(opts_inner, parsed.license);
    }
    if (!parsed.suppressions.empty()) {
        osep();
        opts_inner.append("\"suppressions\":{\"providers\":");
        append_json_string_array(opts_inner, parsed.suppressions);
        opts_inner.push_back('}');
    }
    if (parsed.overrides.shuffling_context.has_value() ||
        parsed.overrides.repeating_context.has_value() ||
        parsed.overrides.repeating_track.has_value() ||
        parsed.overrides.playback_speed.has_value() ||
        !parsed.overrides.modes.empty()) {
        osep();
        opts_inner.append("\"player_options_override\":{");
        bool pofirst = true;
        auto posep = [&]() {
            if (!pofirst) opts_inner.push_back(',');
            pofirst = false;
        };
        if (parsed.overrides.shuffling_context.has_value()) {
            posep();
            opts_inner.append("\"shuffling_context\":");
            opts_inner.append(*parsed.overrides.shuffling_context ? "true" : "false");
        }
        if (parsed.overrides.repeating_context.has_value()) {
            posep();
            opts_inner.append("\"repeating_context\":");
            opts_inner.append(*parsed.overrides.repeating_context ? "true" : "false");
        }
        if (parsed.overrides.repeating_track.has_value()) {
            posep();
            opts_inner.append("\"repeating_track\":");
            opts_inner.append(*parsed.overrides.repeating_track ? "true" : "false");
        }
        if (parsed.overrides.playback_speed.has_value()) {
            posep();
            opts_inner.append("\"playback_speed\":");
            append_json_double(opts_inner, *parsed.overrides.playback_speed);
        }
        if (!parsed.overrides.modes.empty()) {
            posep();
            opts_inner.append("\"modes\":");
            append_json_string_map(opts_inner, parsed.overrides.modes);
        }
        opts_inner.push_back('}');
    }

    if (!opts_inner.empty()) {
        out.append(",\"options\":{");
        out.append(opts_inner);
        out.push_back('}');
    }

    if (has_play_origin_data(parsed.play_origin)) {
        out.append(",\"play_origin\":");
        append_json_play_origin(out, parsed.play_origin);
    }

    if (parsed.play_options.present) {
        std::string po_inner;
        bool first = true;
        auto sep = [&]() {
            if (!first) po_inner.push_back(',');
            first = false;
        };
        if (parsed.play_options.operation.has_value()) {
            sep();
            po_inner.append("\"operation\":");
            const int32_t op = *parsed.play_options.operation;
            if (op == 1) po_inner.append("\"enqueue\"");
            else if (op == 2) po_inner.append("\"push\"");
            else po_inner.append("\"replace\"");
        } else {
            sep();
            po_inner.append("\"operation\":\"replace\"");
        }
        if (parsed.play_options.trigger.has_value()) {
            sep();
            po_inner.append("\"trigger\":");
            const int32_t tr = *parsed.play_options.trigger;
            if (tr == 1) po_inner.append("\"advanced_past_track\"");
            else if (tr == 2) po_inner.append("\"advanced_past_context\"");
            else po_inner.append("\"immediately\"");
        } else {
            sep();
            po_inner.append("\"trigger\":\"immediately\"");
        }
        if (parsed.play_options.playback_speed.has_value() &&
            *parsed.play_options.playback_speed > 0.0) {
            sep();
            po_inner.append("\"playback_speed\":");
            append_json_double(po_inner, *parsed.play_options.playback_speed);
        }
        if (!po_inner.empty()) {
            out.append(",\"play_options\":{");
            out.append(po_inner);
            out.push_back('}');
        }
    } else {
        out.append(",\"play_options\":{\"operation\":\"replace\",\"trigger\":\"immediately\"}");
    }

    append_json_logging_params_field(out, parsed.logging_params);
    out.push_back('}');
    return out;
}

// ============================================================================
// Inbound Connect Command JSON Parsing Helpers
// ============================================================================

bool parse_connect_json_track(
        const json::JsonValue& node,
        context_view::Entry& out_entry,
        std::string_view default_provider = "context") {
    if (!node.is_object()) {
        return false;
    }
    const auto uri_opt = node.get_string("uri");
    const auto uid_opt = node.get_string("uid");
    if ((!uri_opt.has_value() || uri_opt->empty()) &&
        (!uid_opt.has_value() || uid_opt->empty())) {
        return false;
    }
    context_view::Entry entry;
    entry.uri = uri_opt.value_or(std::string{});
    entry.uid = (uid_opt.has_value() && !uid_opt->empty()) ? *uid_opt : generate_hex_track_uid_20();
    if (entry.uri == "spotify:delimiter" || entry.uri == "spotify:meta:delimiter") {
        entry.type = context_view::EntryType::DELIMITER;
    } else {
        entry.type = context_view::EntryType::TRACK;
    }
    if (const auto* md = node.find("metadata"); md != nullptr && md->is_object()) {
        for (const auto& [k, v] : md->object_value) {
            if (k.empty()) continue;
            if (v.is_string()) entry.metadata[k] = v.string_value;
            else if (v.is_bool()) entry.metadata[k] = v.bool_value ? "true" : "false";
            else if (v.is_int()) entry.metadata[k] = std::to_string(v.int_value);
        }
    }
    const auto prov_opt = node.get_string("provider");
    if (prov_opt.has_value() && !prov_opt->empty()) {
        entry.provider = *prov_opt;
    } else if (const auto it = entry.metadata.find("provider");
               it != entry.metadata.end() && !it->second.empty()) {
        entry.provider = it->second;
    } else if (const auto itq = entry.metadata.find("is_queued");
               itq != entry.metadata.end() &&
               (itq->second == "true" || itq->second == "True")) {
        entry.provider = "queue";
    } else {
        entry.provider.assign(default_provider);
    }
    entry.metadata["provider"] = entry.provider;
    out_entry = std::move(entry);
    return true;
}

void parse_connect_json_play_origin(
        const json::JsonValue& po,
        PlayOriginData& out) {
    if (!po.is_object()) {
        return;
    }
    out.feature_identifier = po.get_string("feature_identifier").value_or(std::string{});
    out.feature_version = po.get_string("feature_version").value_or(std::string{});
    out.view_uri = po.get_string("view_uri").value_or(std::string{});
    out.external_referrer = po.get_string("external_referrer").value_or(std::string{});
    out.referrer_identifier = po.get_string("referrer_identifier").value_or(std::string{});
    out.device_identifier = po.get_string("device_identifier").value_or(std::string{});
    out.restriction_identifier = po.get_string("restriction_identifier").value_or(std::string{});
    out.feature_classes.clear();
    if (const auto* fcs = po.find("feature_classes"); fcs != nullptr && fcs->is_array()) {
        for (const auto& fc : fcs->array_value) {
            if (fc.is_string() && !fc.string_value.empty()) {
                out.feature_classes.push_back(fc.string_value);
            }
        }
    }
}

void parse_connect_json_context_node(
        const json::JsonValue& ctx_node,
        std::string& ctx_uri,
        std::string& ctx_url,
        std::unordered_map<std::string, std::string>& ctx_md,
        std::unordered_map<std::string, std::string>& page_md,
        std::vector<context_view::Entry>& tracks,
        std::vector<size_t>& page_track_offsets,
        std::string& page_url,
        std::string& next_page_url) {
    if (!ctx_node.is_object()) {
        return;
    }
    ctx_uri = ctx_node.get_string("uri").value_or(std::string{});
    ctx_url = ctx_node.get_string("url").value_or(std::string{});
    if (const auto* md = ctx_node.find("metadata"); md != nullptr && md->is_object()) {
        for (const auto& [k, v] : md->object_value) {
            if (k.empty()) continue;
            if (v.is_string()) ctx_md[k] = v.string_value;
            else if (v.is_bool()) ctx_md[k] = v.bool_value ? "true" : "false";
            else if (v.is_int()) ctx_md[k] = std::to_string(v.int_value);
        }
    }
    if (const auto* pages = ctx_node.find("pages"); pages != nullptr && pages->is_array()) {
        for (const auto& page : pages->array_value) {
            if (!page.is_object()) {
                continue;
            }
            page_track_offsets.push_back(tracks.size());
            if (page_url.empty()) {
                page_url = page.get_string("page_url").value_or(std::string{});
                next_page_url = page.get_string("next_page_url").value_or(std::string{});
            }
            if (const auto* pmd = page.find("metadata"); pmd != nullptr && pmd->is_object()) {
                for (const auto& [k, v] : pmd->object_value) {
                    if (k.empty()) continue;
                    if (v.is_string()) page_md[k] = v.string_value;
                }
            }
            if (const auto* trks = page.find("tracks"); trks != nullptr && trks->is_array()) {
                for (const auto& tnode : trks->array_value) {
                    context_view::Entry entry;
                    if (parse_connect_json_track(tnode, entry, "context") &&
                        !entry.uri.empty() &&
                        !entry.is_delimiter()) {
                        tracks.push_back(std::move(entry));
                    }
                }
            }
        }
    }
}

std::optional<uint64_t> parse_json_uint64_or_string(const json::JsonValue& obj, std::string_view key) {
    if (const auto iv = obj.get_int64(key); iv.has_value() && *iv >= 0) {
        return static_cast<uint64_t>(*iv);
    }
    if (const auto sv = obj.get_string(key); sv.has_value() && !sv->empty()) {
        uint64_t parsed = 0;
        const auto res = std::from_chars(sv->data(), sv->data() + sv->size(), parsed);
        if (res.ec == std::errc{} && res.ptr == sv->data() + sv->size()) {
            return parsed;
        }
    }
    return std::nullopt;
}

bool is_vault_masked_entry(const context_view::Entry& entry) noexcept {
    return SpotifyPlaybackPolicy::is_vault_masked_entry(entry);
}

bool has_non_empty_meta(const context_view::Entry& entry, const char* key) noexcept {
    const auto it = entry.metadata.find(key);
    return it != entry.metadata.end() && !it->second.empty();
}

bool is_decoratable_spotify_entry(const context_view::Entry& entry) noexcept {
    return SpotifyPlaybackPolicy::is_decoratable_spotify_entry(entry);
}

// Normalizes `spotify:delimiter` entries to match liborbit ListPlayer (`0xe61068..0xe61560`:
// uri="spotify:delimiter", provider="delimiter", metadata={"hidden":"true"} plus boundary
// action keys when present, no track display keys). Normal tracks pass through unchanged on
// Object B / Chain 2 (Esperanto UI), while Object A (Connect PutStateRequest) builds base
// metadata directly in `ConnectSubsystem::build_connect_player_state` (`0x10d77c0..0x10d8f80`).
context_view::Entry normalize_delimiter_entry(const context_view::Entry& entry) {
    if (!ContextProcessor::is_delimiter(entry.uri)) {
        return entry;
    }
    context_view::Entry out = entry;
    out.type = context_view::EntryType::DELIMITER;
    out.uri = "spotify:delimiter";
    out.provider =
        (!out.provider.empty() && out.provider != "context")
            ? out.provider
            : "delimiter";
    std::unordered_map<std::string, std::string> cleaned;
    cleaned["hidden"] = "true";
    for (const char* boundary_key : {
             "is_boundary",
             "actions.advancing_past_track",
             "actions.skipping_next_past_track",
         }) {
        const auto it = out.metadata.find(boundary_key);
        if (it != out.metadata.end() && !it->second.empty()) {
            cleaned[boundary_key] = it->second;
        }
    }
    out.metadata = std::move(cleaned);
    return out;
}

bool has_complete_display_metadata(const context_view::Entry& entry) noexcept {
    const bool has_title = has_non_empty_meta(entry, "title");
    const bool has_image =
        has_non_empty_meta(entry, "image_url") ||
        has_non_empty_meta(entry, "image_large_url") ||
        has_non_empty_meta(entry, "image_small_url") ||
        has_non_empty_meta(entry, "image_xlarge_url");
    if (entry.uri.rfind("spotify:episode:", 0) == 0) {
        const bool has_show_or_publisher =
            has_non_empty_meta(entry, "artist_name") ||
            has_non_empty_meta(entry, "album_title");
        return has_title && has_show_or_publisher && has_image;
    }
    const bool has_artist = has_non_empty_meta(entry, "artist_name");
    return has_title && has_artist && has_image;
}

uint32_t resolve_target_alias_id(const json::JsonValue* parsed, uint32_t explicit_alias_id) noexcept {
    if (explicit_alias_id != 0) {
        return explicit_alias_id;
    }
    if (parsed == nullptr || !parsed->is_object()) {
        return 0;
    }
    if (const auto top = parsed->get_int64("target_alias_id"); top.has_value() && *top > 0) {
        return static_cast<uint32_t>(*top);
    }
    if (const auto* opts = parsed->find("options"); opts != nullptr && opts->is_object()) {
        if (const auto nested = opts->get_int64("target_alias_id");
            nested.has_value() && *nested > 0) {
            return static_cast<uint32_t>(*nested);
        }
    }
    return 0;
}

bool meta_flag_is_true(const context_view::Entry& track, const char* key) noexcept {
    const auto it = track.metadata.find(key);
    if (it == track.metadata.end()) {
        return false;
    }
    return it->second == "true" || it->second == "True" || it->second == "1";
}

std::string meta_value_or_empty(const context_view::Entry& track, const char* key) {
    const auto it = track.metadata.find(key);
    return it != track.metadata.end() ? it->second : std::string{};
}

void append_unique_reason(std::vector<std::string>& out, std::string_view token) {
    if (token.empty()) {
        return;
    }
    for (const auto& existing : out) {
        if (existing == token) {
            return;
        }
    }
    out.emplace_back(token);
}

void parse_comma_separated_reasons(std::string_view raw, std::vector<std::string>& out) {
    size_t pos = 0;
    while (pos < raw.size()) {
        size_t comma = raw.find(',', pos);
        if (comma == std::string_view::npos) {
            comma = raw.size();
        }
        size_t s = pos;
        size_t e = comma;
        while (s < e && std::isspace(static_cast<unsigned char>(raw[s]))) {
            ++s;
        }
        while (e > s && std::isspace(static_cast<unsigned char>(raw[e - 1]))) {
            --e;
        }
        if (e > s) {
            append_unique_reason(out, raw.substr(s, e - s));
        }
        pos = (comma < raw.size()) ? (comma + 1) : raw.size();
    }
}

const char* map_track_player_error_code_to_name(int32_t code) noexcept {
    switch (code) {
        case static_cast<int32_t>(rendering::VideoContextPlayerErrorCode::PlaybackStuck):
            return "PLAYBACK_STUCK";
        case static_cast<int32_t>(rendering::VideoContextPlayerErrorCode::OneTrackUnplayable):
            return "ONE_TRACK_UNPLAYABLE";
        case static_cast<int32_t>(rendering::VideoContextPlayerErrorCode::VideoPlaybackError):
            return "VIDEO_PLAYBACK_ERROR";
        case static_cast<int32_t>(rendering::VideoContextPlayerErrorCode::VideoGeographicallyRestricted):
            return "VIDEO_GEOGRAPHICALLY_RESTRICTED";
        case static_cast<int32_t>(rendering::VideoContextPlayerErrorCode::VideoUnsupportedPlatformVersion):
            return "VIDEO_UNSUPPORTED_PLATFORM_VERSION";
        case static_cast<int32_t>(rendering::VideoContextPlayerErrorCode::VideoUnsupportedClientVersion):
            return "VIDEO_UNSUPPORTED_CLIENT_VERSION";
        case static_cast<int32_t>(rendering::VideoContextPlayerErrorCode::VideoUnsupportedKeySystem):
            return "VIDEO_UNSUPPORTED_KEY_SYSTEM";
        case static_cast<int32_t>(rendering::VideoContextPlayerErrorCode::VideoManifestDeleted):
            return "VIDEO_MANIFEST_DELETED";
        case static_cast<int32_t>(rendering::VideoContextPlayerErrorCode::VideoCountryRestricted):
            return "VIDEO_COUNTRY_RESTRICTED";
        case static_cast<int32_t>(rendering::VideoContextPlayerErrorCode::VideoUnavailable):
            return "VIDEO_UNAVAILABLE";
        case static_cast<int32_t>(rendering::VideoContextPlayerErrorCode::VideoCatalogueRestricted):
            return "VIDEO_CATALOGUE_RESTRICTED";
        case static_cast<int32_t>(rendering::VideoContextPlayerErrorCode::Timeout):
            return "TIMEOUT";
        default:
            return "LOAD_FAILED";
    }
}

std::vector<uint8_t> encode_response_with_reasons_bytes(
    EsperantoResponseError err,
    const std::string& reasons) {
    std::vector<uint8_t> out;
    // Field 1: error enum (varint, wire type 0). Always emitted so payload is never empty.
    encode_varint(out, (1U << 3) | 0U);
    encode_varint(out, static_cast<uint64_t>(err));
    if (!reasons.empty()) {
        encode_string_field(out, 2, reasons);
    }
    return out;
}

std::vector<uint8_t> encode_session_response_bytes(const std::string& session_id) {
    std::vector<uint8_t> out;
    // Field 1: session_id (string, wire type 2).
    encode_varint(out, (1U << 3) | 2U);
    encode_varint(out, session_id.size());
    out.insert(out.end(), session_id.begin(), session_id.end());
    return out;
}

std::vector<std::string> extract_repeated_strings_field(
    const std::vector<uint8_t>& bytes,
    uint32_t target_field_num) {
    std::vector<std::string> out;
    const uint8_t* ptr = bytes.data();
    const uint8_t* end = ptr + bytes.size();
    while (ptr < end) {
        uint64_t tag = 0;
        if (!decode_varint(ptr, end, tag)) break;
        const uint32_t f = static_cast<uint32_t>(tag >> 3);
        const uint32_t w = static_cast<uint32_t>(tag & 0x07);
        if (f == target_field_num && w == 2) {
            uint64_t len = 0;
            if (!decode_varint(ptr, end, len) || !has_bytes(ptr, end, len)) break;
            out.emplace_back(reinterpret_cast<const char*>(ptr), static_cast<size_t>(len));
            ptr += static_cast<size_t>(len);
        } else {
            if (!skip_field(ptr, end, w)) break;
        }
    }
    return out;
}

std::string join_reasons(const std::vector<std::string>& reasons) {
    std::string joined;
    for (size_t i = 0; i < reasons.size(); ++i) {
        if (i > 0) joined.push_back(',');
        joined += reasons[i];
    }
    return joined;
}

}  // anonymous namespace

ContextPlayerImpl::SessionPlaybackPhase ContextPlayerImpl::map_track_player_state_to_phase(
    const rendering::TrackPlayerState& state) noexcept {
    switch (state.phase) {
        case rendering::TrackPlayerPhase::Idle:
            return SessionPlaybackPhase::Idle;
        case rendering::TrackPlayerPhase::Buffering:
            return SessionPlaybackPhase::BufferingPlay;
        case rendering::TrackPlayerPhase::Playing:
            return SessionPlaybackPhase::Playing;
        case rendering::TrackPlayerPhase::Paused:
            return SessionPlaybackPhase::Paused;
        case rendering::TrackPlayerPhase::Stopped:
            return SessionPlaybackPhase::Idle;
        case rendering::TrackPlayerPhase::Faulted:
            return SessionPlaybackPhase::Halted;
    }
    return SessionPlaybackPhase::Idle;
}

void ContextPlayerImpl::apply_repeat_overrides_locked(
    std::optional<bool> repeating_context,
    std::optional<bool> repeating_track) noexcept {
    bool next_ctx = (repeat_mode_ == SessionRepeatMode::Context ||
                     repeat_mode_ == SessionRepeatMode::Track);
    bool next_trk = (repeat_mode_ == SessionRepeatMode::Track);

    if (repeating_context.has_value()) {
        next_ctx = *repeating_context;
    }
    if (repeating_track.has_value()) {
        next_trk = *repeating_track;
    }

    if (next_trk) {
        repeat_mode_ = SessionRepeatMode::Track;
    } else if (next_ctx) {
        repeat_mode_ = SessionRepeatMode::Context;
    } else {
        repeat_mode_ = SessionRepeatMode::Off;
    }
}

void ContextPlayerImpl::begin_track_transition_locked(
    const context_view::Entry& track,
    SessionPlaybackPhase initial_phase) {
    current_track_ = track;
    playback_phase_ = initial_phase;
    playback_id_ = generate_playback_id_32hex();
    position_ms_ = 0;
    duration_ms_ = 0;
    explicit_prev_tracks_.reset();
    music_video_node_ = MusicVideoNode{};
    video_switch_node_.switched_to_audio = false;
}

void ContextPlayerImpl::bump_queue_revision_locked() noexcept {
    // 1:1 with liborbit `player.arch = "3"` `toPlayerState` (`0x10d8168..0x10d825c`):
    // 64-bit `boost::hash_combine` (`0x9e3779b9`) across the queue track list + mutation counter.
    ++queue_mutation_counter_;
    const std::hash<std::string> str_hasher;
    uint64_t seed = 0xCBF29CE484222325ULL;
    boost_hash_combine_u64(seed, queue_mutation_counter_);
    if (!context_uri_.empty()) {
        boost_hash_combine_u64(seed, static_cast<uint64_t>(str_hasher(context_uri_)));
    }
    if (current_track_.has_value()) {
        boost_hash_combine_u64(seed, static_cast<uint64_t>(str_hasher(current_track_->uri)));
        boost_hash_combine_u64(seed, static_cast<uint64_t>(str_hasher(current_track_->uid)));
    }
    for (const auto& q : user_queue_) {
        boost_hash_combine_u64(seed, static_cast<uint64_t>(str_hasher(q.uri)));
        boost_hash_combine_u64(seed, static_cast<uint64_t>(str_hasher(q.uid)));
    }
    const auto next_slice = context_processor_.get_next_tracks(static_cast<int32_t>(kConnectMaxNextTracks));
    for (const auto& n : next_slice) {
        boost_hash_combine_u64(seed, static_cast<uint64_t>(str_hasher(n.uri)));
        boost_hash_combine_u64(seed, static_cast<uint64_t>(str_hasher(n.uid)));
    }
    if (seed == 0) {
        seed = 1;
    }
    queue_revision_ = seed;
}

void ContextPlayerImpl::transition_to_local_locked() noexcept {
    if (origin_ == PlaybackOrigin::kRemoteMirrored) {
        origin_ = PlaybackOrigin::kLocal;
        mirrored_state_ = MirroredRemotePlaybackState{};
    }
    paused_for_remote_takeover_ = false;
}

ContextPlayerImpl::ContextPlayerImpl(
    std::shared_ptr<rendering::TrackPlayer> track_player,
    metadata::TrackInfoProvider* track_info_provider)
    : track_player_(std::move(track_player)),
      track_info_provider_(track_info_provider) {
    LOGI("ContextPlayerImpl initialized (track_player=%p track_info_provider=%p)",
         track_player_.get(),
         static_cast<void*>(track_info_provider_));
    start_actor_thread();
    if (track_player_) {
        bind_track_player_callbacks(track_player_);
    }
    if (track_info_provider_ != nullptr) {
        auto alive = alive_flag_;
        metadata_listener_id_ = track_info_provider_->addBatchListener(
            [this, alive = std::move(alive)](
                const std::vector<std::pair<std::string, metadata::TrackInfo>>& updates) {
                if (!alive->load(std::memory_order_acquire)) {
                    return;
                }
                on_tracks_metadata_resolved(updates);
            });
    }
}

ContextPlayerImpl::~ContextPlayerImpl() {
    shutdown();
    LOGI("ContextPlayerImpl destroying session_id=%s", session_id_.c_str());
}

void ContextPlayerImpl::shutdown() {
    if (!alive_flag_->exchange(false, std::memory_order_acq_rel)) {
        return;
    }
    if (track_info_provider_ != nullptr && metadata_listener_id_ != 0) {
        track_info_provider_->removeBatchListener(metadata_listener_id_);
        metadata_listener_id_ = 0;
    }
    std::shared_ptr<rendering::TrackPlayer> tp;
    {
        std::lock_guard<std::mutex> lock(mutex_);
        tp = track_player_;
    }
    if (tp) {
        tp->setCallbacks(rendering::TrackPlayerCallbacks{});
        tp->stop(rendering::StopReason::SessionDeleted);
    }
    stop_sleep_timer_thread();
    stop_actor_thread();
    std::lock_guard<std::mutex> lock(mutex_);
    state_changed_callback_ = nullptr;
    queue_changed_callback_ = nullptr;
    error_callback_ = nullptr;
    playback_quality_provider_ = nullptr;
    player_state_listeners_.clear();
}

void ContextPlayerImpl::start_actor_thread() {
    actor_thread_ = std::thread(&ContextPlayerImpl::actor_worker_loop, this);
}

void ContextPlayerImpl::stop_actor_thread() {
    std::deque<ActorQueueItem> pending;
    std::thread to_join;
    {
        std::lock_guard<std::mutex> lock(actor_mutex_);
        actor_stop_ = true;
        pending.swap(actor_queue_);
        if (actor_thread_.joinable() &&
            actor_thread_.get_id() != std::this_thread::get_id()) {
            to_join = std::move(actor_thread_);
        }
    }
    actor_cv_.notify_all();
    for (auto& item : pending) {
        if (item.on_cancel) {
            item.on_cancel();
        }
    }
    if (to_join.joinable()) {
        to_join.join();
    }
    actor_thread_id_.store(std::thread::id{}, std::memory_order_release);
}

void ContextPlayerImpl::actor_worker_loop() {
    actor_thread_id_.store(std::this_thread::get_id(), std::memory_order_release);
    while (true) {
        ActorQueueItem item;
        {
            std::unique_lock<std::mutex> lock(actor_mutex_);
            actor_cv_.wait(lock, [this]() {
                return actor_stop_ || !actor_queue_.empty();
            });
            if (actor_queue_.empty()) {
                if (actor_stop_) {
                    return;
                }
                continue;
            }
            item = std::move(actor_queue_.front());
            actor_queue_.pop_front();
        }
        if (item.run) {
            item.run();
        }
    }
}

void ContextPlayerImpl::post_actor_task(
    std::function<void()> task,
    std::function<void()> on_cancel) {
    {
        std::lock_guard<std::mutex> lock(actor_mutex_);
        if (!actor_stop_) {
            actor_queue_.push_back(ActorQueueItem{std::move(task), std::move(on_cancel)});
            actor_cv_.notify_one();
            return;
        }
    }
    if (on_cancel) {
        on_cancel();
    }
}

void ContextPlayerImpl::run_on_actor_sync(std::function<void()> task) {
    if (!task) return;
    if (std::this_thread::get_id() == actor_thread_id_.load(std::memory_order_acquire)) {
        task();
        return;
    }

    struct SyncWaitState {
        std::mutex m;
        std::condition_variable cv;
        bool done{false};
    };
    auto waiter = std::make_shared<SyncWaitState>();
    {
        std::lock_guard<std::mutex> lock(actor_mutex_);
        if (actor_stop_) {
            return;
        }
        actor_queue_.push_back(ActorQueueItem{
            [task = std::move(task), waiter]() {
                task();
                {
                    std::lock_guard<std::mutex> lk(waiter->m);
                    waiter->done = true;
                }
                waiter->cv.notify_all();
            },
            [waiter]() {
                {
                    std::lock_guard<std::mutex> lk(waiter->m);
                    waiter->done = true;
                }
                waiter->cv.notify_all();
            }});
    }
    actor_cv_.notify_one();

    std::unique_lock<std::mutex> lk(waiter->m);
    waiter->cv.wait(lk, [&waiter]() { return waiter->done; });
}

ContextPlayerImpl::TrackPlayerSnapshot
ContextPlayerImpl::snapshot_track_player_unlocked() const {
    std::shared_ptr<rendering::TrackPlayer> tp;
    {
        std::lock_guard<std::mutex> lock(mutex_);
        tp = track_player_;
    }
    TrackPlayerSnapshot snap;
    if (tp) {
        snap.track = tp->getCurrentTrack();
        snap.has_track = snap.track.has_value();
        snap.state = tp->getState();
    }
    return snap;
}

void ContextPlayerImpl::invalidate_next_track_unlocked() const {
    std::shared_ptr<rendering::TrackPlayer> tp;
    {
        std::lock_guard<std::mutex> lock(mutex_);
        tp = track_player_;
    }
    if (tp) {
        tp->invalidateNext();
    }
}

EsperantoCommandResult ContextPlayerImpl::make_response_result(
    bool command_accepted,
    EsperantoResponseError err,
    const std::string& reasons) const {
    EsperantoCommandResult res;
    res.ok = true;
    res.command_accepted = command_accepted;
    res.payload = encode_response_with_reasons_bytes(err, reasons);
    if (err != EsperantoResponseError::Ok) {
        res.error_message = reasons;
    }
    return res;
}

EsperantoCommandResult ContextPlayerImpl::make_session_response_result(
    const std::string& session_id) const {
    EsperantoCommandResult res;
    res.ok = true;
    res.command_accepted = true;
    res.payload = encode_session_response_bytes(session_id);
    return res;
}

std::vector<std::string> ContextPlayerImpl::evaluate_disallow_reasons_locked(
    uint32_t restrictions_field_number) const {
    const auto next_tracks = context_processor_.get_next_tracks(1);
    const bool has_next = !next_tracks.empty();
    const auto prev_tracks = explicit_prev_tracks_.has_value()
                                 ? *explicit_prev_tracks_
                                 : context_processor_.get_prev_tracks();
    const bool has_prev = !prev_tracks.empty();
    const bool has_queue = !user_queue_.empty();
    const bool playing_flag = is_phase_playing(playback_phase_);
    const bool paused_flag = is_phase_paused(playback_phase_);
    const bool repeating_ctx_flag =
        repeat_mode_ == SessionRepeatMode::Context ||
        repeat_mode_ == SessionRepeatMode::Track;
    const bool repeating_trk_flag =
        repeat_mode_ == SessionRepeatMode::Track;
    const bool supports_playback_speed =
        current_track_.has_value() &&
        (current_track_->uri.rfind("spotify:episode:", 0) == 0 ||
         current_track_->uri.rfind("spotify:show:", 0) == 0);
    const bool has_active_sleep_timer = (sleep_timer_.mode != SleepTimerMode::kOff);

    std::vector<std::string> effective_signals;
    std::unordered_map<std::string, std::vector<std::string>> disallow_signals;
    evaluate_video_signals_and_restrictions_locked(effective_signals, disallow_signals);

    const auto restrictions_bytes = restrictions_engine_.evaluate(
        playing_flag,
        paused_flag,
        has_prev,
        has_next,
        shuffling_,
        repeating_ctx_flag,
        repeating_trk_flag,
        has_queue,
        supports_playback_speed,
        has_active_sleep_timer,
        disallow_signals);
    return extract_repeated_strings_field(restrictions_bytes, restrictions_field_number);
}

void ContextPlayerImpl::set_track_player(std::shared_ptr<rendering::TrackPlayer> track_player) {
    std::shared_ptr<rendering::TrackPlayer> previous;
    {
        std::lock_guard<std::mutex> lock(mutex_);
        previous = std::move(track_player_);
        track_player_ = track_player;
        ++command_seq_;
    }
    if (previous) {
        previous->setCallbacks(rendering::TrackPlayerCallbacks{});
        previous->stop(rendering::StopReason::SessionDeleted);
    }
    if (track_player) {
        bind_track_player_callbacks(track_player);
    }
}

std::shared_ptr<rendering::TrackPlayer> ContextPlayerImpl::get_track_player() const {
    std::lock_guard<std::mutex> lock(mutex_);
    return track_player_;
}

void ContextPlayerImpl::set_cosmos_track_player(
    std::shared_ptr<rendering::CosmosTrackPlayer> cosmos_player) {
    std::lock_guard<std::mutex> lock(mutex_);
    cosmos_track_player_ = std::move(cosmos_player);
}

std::shared_ptr<rendering::CosmosTrackPlayer> ContextPlayerImpl::get_cosmos_track_player() const {
    std::lock_guard<std::mutex> lock(mutex_);
    return cosmos_track_player_;
}

std::string ContextPlayerImpl::classify_track_player_locked(const context_view::Entry& track) const {
    // 1:1 with `liborbit-jni-spotify.so` Track Classifier (`0x0e62d9c` -> `0x0e62ed8`).
    if (track.uri.empty() ||
        track.uri == "spotify:meta:null" ||
        track.is_delimiter() ||
        track.is_placeholder()) {
        return {};
    }
    // Privacy invariant: vault and local tracks are always audio-only.
    if (SpotifyPlaybackPolicy::is_vault_entry(track) ||
        SpotifyPlaybackPolicy::is_local_entry(track)) {
        return "audio";
    }

    // 1. Explicit override check (`0x0e62eec..0x0e62f04`): `*track_player_override`.
    if (const auto ov_it = track.metadata.find("*track_player_override");
        ov_it != track.metadata.end() && !ov_it->second.empty()) {
        return ov_it->second;
    }

    // 2. Network / video-availability policy gate (`w22` via `[x20 + 456]`).
    const bool video_network_available = video_policy_.video_network_available;

    // 3. Read `media.type` defaulting to `"audio"` (`0x0e62f18..0x0e62f38`).
    const auto mt_it = track.metadata.find("media.type");
    const std::string_view media_type =
        (mt_it != track.metadata.end() && !mt_it->second.empty())
            ? std::string_view(mt_it->second)
            : std::string_view("audio");

    if (media_type == "video") {
        // `0x0e62f3c..0x0e62f60`: online -> "video"; offline -> is_video_offline_available.
        if (video_network_available) {
            return "video";
        }
        return meta_flag_is_true(track, "is_video_offline_available") ? "video" : "audio";
    }

    if (media_type == "mixed") {
        // `0x0e62f64..0x0e62fd8`: mixed_video_enabled (`[x20 + 472]`) gate.
        if (!video_policy_.mixed_video_enabled) {
            return "audio";
        }
        if (!video_network_available) {
            return meta_flag_is_true(track, "is_video_offline_available") ? "video" : "audio";
        }
        return !meta_flag_is_true(track, "is_audio_offline_available") ? "video" : "audio";
    }

    // Default / `"audio"` (`0x0e62fa0..0x0e62fc8`): check `media.live`.
    return meta_flag_is_true(track, "media.live") ? "video" : "audio";
}

void ContextPlayerImpl::classify_and_stamp_track_locked(context_view::Entry& track) const {
    const std::string chosen = classify_track_player_locked(track);
    if (!chosen.empty()) {
        track.metadata["track_player"] = chosen;
    }
}

std::string ContextPlayerImpl::classify_track_player(const context_view::Entry& track) const {
    std::lock_guard<std::mutex> lock(mutex_);
    return classify_track_player_locked(track);
}

ContextPlayerImpl::VideoPolicyState ContextPlayerImpl::get_video_policy() const {
    std::lock_guard<std::mutex> lock(mutex_);
    return video_policy_;
}

ContextPlayerImpl::VideoSwitchNode ContextPlayerImpl::get_video_switch_node() const {
    std::lock_guard<std::mutex> lock(mutex_);
    return video_switch_node_;
}

ContextPlayerImpl::MusicVideoNode ContextPlayerImpl::get_music_video_node() const {
    std::lock_guard<std::mutex> lock(mutex_);
    return music_video_node_;
}

ContextPlayerImpl::VideoPersistenceState ContextPlayerImpl::get_video_persistence_state() const {
    std::lock_guard<std::mutex> lock(mutex_);
    return video_persistence_state_;
}

std::optional<rendering::VideoStartContext> ContextPlayerImpl::build_video_start_context_locked(
    const context_view::Entry& track,
    std::string_view start_reason_override) const {
    const auto tp_it = track.metadata.find("track_player");
    if (tp_it == track.metadata.end() || tp_it->second != "video") {
        return std::nullopt;
    }
    rendering::VideoStartContext ctx;
    ctx.playback_id = playback_id_;
    ctx.context_uri = context_uri_;
    ctx.session_id = session_id_;
    ctx.play_origin = play_origin_;
    ctx.player_options.shuffling_context = shuffling_;
    ctx.player_options.repeating_context =
        (repeat_mode_ == SessionRepeatMode::Context || repeat_mode_ == SessionRepeatMode::Track);
    ctx.player_options.repeating_track = (repeat_mode_ == SessionRepeatMode::Track);
    ctx.client_offline = !video_policy_.video_network_available;
    ctx.system_initiated = false;
    ctx.start_reason_override.assign(start_reason_override);
    ctx.is_list_player = false;
    ctx.automatically_sync_to_live_head = true;

    constexpr size_t kMaxFutureTracks = 5;
    for (const auto& q : user_queue_) {
        if (ctx.future_tracks.size() >= kMaxFutureTracks) break;
        if (!q.is_delimiter() && !q.is_placeholder()) {
            ctx.future_tracks.push_back(q);
        }
    }
    if (ctx.future_tracks.size() < kMaxFutureTracks) {
        const auto next_slice = context_processor_.get_next_tracks(
            static_cast<int32_t>(kMaxFutureTracks - ctx.future_tracks.size()));
        for (const auto& n : next_slice) {
            if (ctx.future_tracks.size() >= kMaxFutureTracks) break;
            if (!n.is_delimiter() && !n.is_placeholder()) {
                ctx.future_tracks.push_back(n);
            }
        }
    }
    return ctx;
}

void ContextPlayerImpl::set_video_policy(bool mixed_video_enabled, bool video_network_available) {
    run_on_actor_sync([this, mixed_video_enabled, video_network_available]() {
        const TrackPlayerSnapshot snap = snapshot_track_player_unlocked();
        std::shared_ptr<rendering::TrackPlayer> tp;
        std::shared_ptr<rendering::CosmosTrackPlayer> cosmos;
        std::optional<rendering::VideoStartContext> video_start_ctx;
        context_view::Entry handover_track;
        int64_t handover_pos_ms = 0;
        bool handover_paused = false;
        bool should_handover = false;
        uint64_t cmd_seq = 0;
        StateChangedCallback sc_cb;
        QueueChangedCallback qc_cb;
        std::vector<uint8_t> sc_bytes;
        std::vector<uint8_t> qc_bytes;
        ConnectDispatchBundle connect_bundle;

        {
            std::lock_guard<std::mutex> lock(mutex_);
            const bool policy_changed =
                (video_policy_.mixed_video_enabled != mixed_video_enabled) ||
                (video_policy_.video_network_available != video_network_available);
            video_policy_.mixed_video_enabled = mixed_video_enabled;
            video_policy_.video_network_available = video_network_available;
            if (!policy_changed || origin_ != PlaybackOrigin::kLocal || !current_track_.has_value()) {
                return;
            }
            if (SpotifyPlaybackPolicy::is_vault_entry(*current_track_) ||
                SpotifyPlaybackPolicy::is_local_entry(*current_track_)) {
                return;
            }

            const std::string prev_player = meta_value_or_empty(*current_track_, "track_player");
            classify_and_stamp_track_locked(*current_track_);
            const std::string next_player = meta_value_or_empty(*current_track_, "track_player");

            if (prev_player != next_player &&
                playback_phase_ != SessionPlaybackPhase::Idle &&
                playback_phase_ != SessionPlaybackPhase::Halted) {
                tp = track_player_;
                cosmos = cosmos_track_player_;
                if (snap.has_track && snap.track->uri == current_track_->uri &&
                    snap.state.position_ms >= 0) {
                    position_ms_ = snap.state.position_ms;
                }
                handover_pos_ms = position_ms_ > 0 ? position_ms_ : 0;
                handover_paused = is_phase_paused(playback_phase_);
                playback_id_ = generate_playback_id_32hex();
                playback_phase_ = handover_paused ? SessionPlaybackPhase::Paused
                                                  : SessionPlaybackPhase::BufferingPlay;
                handover_track = *current_track_;
                video_start_ctx = build_video_start_context_locked(
                    handover_track,
                    next_player == "video" ? "switched_to_video" : "switched_to_audio");
                should_handover = true;
                cmd_seq = ++command_seq_;
            }

            emit_state_locked(!should_handover, &snap);
            emit_queue_locked();
            sc_cb = state_changed_callback_;
            qc_cb = queue_changed_callback_;
            sc_bytes = cached_state_bytes_;
            qc_bytes = cached_queue_bytes_;
            capture_connect_dispatch_locked(connect_bundle);
        }

        if (sc_cb && !sc_bytes.empty()) sc_cb(sc_bytes.data(), sc_bytes.size());
        if (qc_cb && !qc_bytes.empty()) qc_cb(qc_bytes.data(), qc_bytes.size());
        dispatch_connect_listeners(connect_bundle);
        if (should_handover && tp) {
            tp->setCommandSequence(cmd_seq);
            if (cosmos && video_start_ctx.has_value()) {
                cosmos->setNextStartContext(std::move(*video_start_ctx));
            }
            tp->start(handover_track, rendering::StartReason::PlayCommand, handover_pos_ms, handover_paused);
        }
    });
}

void ContextPlayerImpl::set_video_config(
    float playback_speed,
    const std::string& subtitle_lang,
    bool closed_captions) {
    run_on_actor_sync([this, playback_speed, subtitle_lang, closed_captions]() {
        const TrackPlayerSnapshot snap = snapshot_track_player_unlocked();
        std::shared_ptr<rendering::CosmosTrackPlayer> cosmos;
        std::shared_ptr<rendering::TrackPlayer> tp;
        rendering::VideoPlayerConfig cfg;
        cfg.playback_speed = playback_speed > 0.0f ? static_cast<double>(playback_speed) : 1.0;
        cfg.subtitle_language = subtitle_lang;
        cfg.closed_captions = closed_captions;
        StateChangedCallback sc_cb;
        std::vector<uint8_t> sc_bytes;
        ConnectDispatchBundle connect_bundle;
        bool speed_changed = false;
        {
            std::lock_guard<std::mutex> lock(mutex_);
            if (playback_speed > 0.0f) {
                const double next_speed = static_cast<double>(playback_speed);
                speed_changed = (next_speed != playback_speed_);
                playback_speed_ = next_speed;
            }
            cosmos = cosmos_track_player_;
            tp = track_player_;
            if (speed_changed && origin_ == PlaybackOrigin::kLocal) {
                emit_state_locked(true, &snap);
                sc_cb = state_changed_callback_;
                sc_bytes = cached_state_bytes_;
                capture_connect_dispatch_locked(connect_bundle);
            }
        }
        if (cosmos) {
            cosmos->setConfig(cfg);
        }
        if (tp && speed_changed) {
            tp->setPlaybackSpeed(cfg.playback_speed);
        }
        if (sc_cb && !sc_bytes.empty()) sc_cb(sc_bytes.data(), sc_bytes.size());
        if (speed_changed) dispatch_connect_listeners(connect_bundle);
    });
}

void ContextPlayerImpl::evaluate_video_signals_and_restrictions_locked(
    std::vector<std::string>& out_signals,
    std::unordered_map<std::string, std::vector<std::string>>& out_disallow_signals) const {
    out_signals.clear();
    out_disallow_signals.clear();

    // Preserve any non-video-switch signals recorded on this session.
    for (const auto& sig : signals_) {
        if (sig != "switch-to-video" && sig != "switch-to-audio") {
            out_signals.push_back(sig);
        }
    }

    if (!current_track_.has_value()) {
        return;
    }
    const auto& track = *current_track_;
    if (SpotifyPlaybackPolicy::is_vault_entry(track) ||
        SpotifyPlaybackPolicy::is_local_entry(track) ||
        track.is_delimiter() ||
        track.is_placeholder()) {
        return;
    }

    const std::string track_player = meta_value_or_empty(track, "track_player");
    const std::string media_type = meta_value_or_empty(track, "media.type");
    const std::string assoc_video_id = meta_value_or_empty(track, "associated_video_id");
    const std::string video_assoc = meta_value_or_empty(track, "video_association");
    const std::string audio_assoc = meta_value_or_empty(track, "audio_association");
    const std::string manifest_id = meta_value_or_empty(track, "media.manifest_id");
    const std::string bg_flag = meta_value_or_empty(track, "is_backgroundable");
    const auto mode_it = modes_.find("media");
    const bool mode_is_video = (mode_it != modes_.end() && mode_it->second == "video");

    const bool is_currently_video =
        (track_player == "video") || (mode_is_video && track_player != "audio");
    const bool has_video_capability =
        !assoc_video_id.empty() ||
        !video_assoc.empty() ||
        !manifest_id.empty() ||
        media_type == "mixed" ||
        media_type == "video";
    const bool is_spotify_track = track.uri.rfind("spotify:track:", 0) == 0;
    const bool is_spotify_episode = track.uri.rfind("spotify:episode:", 0) == 0;
    const bool has_audio_capability =
        media_type == "mixed" ||
        !audio_assoc.empty() ||
        !music_video_node_.original_track_uri.empty() ||
        is_spotify_track ||
        (is_spotify_episode && bg_flag != "false");

    // 1:1 with `liborbit-jni-spotify.so` `0x0eb9fc0..0x0eba1b0`:
    // Consult `music_video_node:restrictions` (`0x36b021`) for `age_assurance_required` / `unavailable` etc.
    std::vector<std::string> to_video_reasons;
    std::vector<std::string> to_audio_reasons;

    if (const std::string mv_restr = meta_value_or_empty(track, "music_video_node:restrictions");
        !mv_restr.empty()) {
        parse_comma_separated_reasons(mv_restr, to_video_reasons);
    }

    if (has_video_capability && !is_currently_video) {
        if (!video_policy_.video_network_available &&
            !meta_flag_is_true(track, "is_video_offline_available")) {
            append_unique_reason(to_video_reasons, "unavailable");
        }
        if (media_type == "mixed" && !video_policy_.mixed_video_enabled) {
            append_unique_reason(to_video_reasons, "disallowed_by_user_setting:other-video-disabled");
        }
    }

    if (is_currently_video && !has_audio_capability) {
        append_unique_reason(to_audio_reasons, "unavailable");
    }

    if (!to_video_reasons.empty()) {
        out_disallow_signals["switch-to-video"] = std::move(to_video_reasons);
    }
    if (!to_audio_reasons.empty()) {
        out_disallow_signals["switch-to-audio"] = std::move(to_audio_reasons);
    }

    const bool disallow_to_video =
        out_disallow_signals.find("switch-to-video") != out_disallow_signals.end() ||
        restrictions_engine_.is_signal_disallowed("switch-to-video");
    const bool disallow_to_audio =
        out_disallow_signals.find("switch-to-audio") != out_disallow_signals.end() ||
        restrictions_engine_.is_signal_disallowed("switch-to-audio");

    if (!is_currently_video && has_video_capability && !disallow_to_video) {
        out_signals.emplace_back("switch-to-video");
    } else if (is_currently_video && has_audio_capability && !disallow_to_audio) {
        out_signals.emplace_back("switch-to-audio");
    }
}

bool ContextPlayerImpl::handle_video_switch_signal(bool switch_to_video) {
    bool ok = false;
    run_on_actor_sync([this, switch_to_video, &ok]() {
        const std::string signal_id = switch_to_video ? "switch-to-video" : "switch-to-audio";
        const TrackPlayerSnapshot snap = snapshot_track_player_unlocked();

        std::shared_ptr<rendering::TrackPlayer> tp;
        std::shared_ptr<rendering::CosmosTrackPlayer> cosmos;
        std::optional<rendering::VideoStartContext> video_start_ctx;
        context_view::Entry track_to_play;
        std::string pending_assoc_video_uri;
        bool defer_start_until_manifest = false;
        int64_t handover_pos_ms = 0;
        bool handover_paused = false;
        uint64_t cmd_seq = 0;
        StateChangedCallback sc_cb;
        QueueChangedCallback qc_cb;
        ErrorCallback err_cb;
        std::string err_message;
        std::vector<uint8_t> sc_bytes;
        std::vector<uint8_t> qc_bytes;
        ConnectDispatchBundle connect_bundle;

        {
            std::lock_guard<std::mutex> lock(mutex_);
            transition_to_local_locked();

        if (!current_track_.has_value() ||
            SpotifyPlaybackPolicy::is_vault_entry(*current_track_) ||
            SpotifyPlaybackPolicy::is_local_entry(*current_track_)) {
            last_error_ = "SIGNAL_NOT_AVAILABLE";
            err_message = signal_id + ": unavailable";
            err_cb = error_callback_;
        } else {
            std::vector<std::string> avail_signals;
            std::unordered_map<std::string, std::vector<std::string>> disallow_map;
            evaluate_video_signals_and_restrictions_locked(avail_signals, disallow_map);

            std::vector<std::string> reasons =
                restrictions_engine_.get_disallow_signal_reasons(signal_id);
            if (const auto dit = disallow_map.find(signal_id); dit != disallow_map.end()) {
                for (const auto& r : dit->second) {
                    append_unique_reason(reasons, r);
                }
            }

            if (switch_to_video) {
                const bool has_video_source =
                    !meta_value_or_empty(*current_track_, "associated_video_id").empty() ||
                    !meta_value_or_empty(*current_track_, "video_association").empty() ||
                    !meta_value_or_empty(*current_track_, "media.manifest_id").empty() ||
                    meta_value_or_empty(*current_track_, "media.type") == "mixed" ||
                    meta_value_or_empty(*current_track_, "media.type") == "video";
                if (!has_video_source) {
                    append_unique_reason(reasons, "unavailable");
                }
            }

            if (!reasons.empty()) {
                last_error_ = "SIGNAL_NOT_AVAILABLE";
                err_message = signal_id + ": ";
                for (size_t i = 0; i < reasons.size(); ++i) {
                    if (i > 0) err_message += ",";
                    err_message += reasons[i];
                }
                err_cb = error_callback_;
            } else {
                tp = track_player_;
                cosmos = cosmos_track_player_;
                if (snap.has_track && current_track_.has_value() &&
                    snap.track->uri == current_track_->uri && snap.state.position_ms >= 0) {
                    position_ms_ = snap.state.position_ms;
                }
                handover_pos_ms = position_ms_ > 0 ? position_ms_ : 0;
                handover_paused = is_phase_paused(playback_phase_);

                if (switch_to_video) {
                    if (music_video_node_.original_track_uri.empty()) {
                        music_video_node_.original_track_uri = current_track_->uri;
                        music_video_node_.original_track_uid = current_track_->uid;
                        music_video_node_.original_manifest_id =
                            meta_value_or_empty(*current_track_, "media.manifest_id");
                        music_video_node_.original_media_type =
                            meta_value_or_empty(*current_track_, "media.type");
                    }
                    current_track_->metadata["music_video_original_track_uri"] =
                        music_video_node_.original_track_uri;
                    current_track_->metadata["music_video_original_track_uid"] =
                        music_video_node_.original_track_uid;

                    std::string assoc_video =
                        meta_value_or_empty(*current_track_, "associated_video_id");
                    const std::string assoc_video_uri =
                        meta_value_or_empty(*current_track_, "video_association");
                    if (assoc_video.empty() &&
                        !assoc_video_uri.empty() &&
                        track_info_provider_ != nullptr) {
                        if (const auto cached_vid = track_info_provider_->getCached(assoc_video_uri);
                            cached_vid.has_value() && !cached_vid->video_manifest_id.empty()) {
                            assoc_video = cached_vid->video_manifest_id;
                            current_track_->metadata["associated_video_id"] = assoc_video;
                        }
                    }
                    if (!assoc_video.empty()) {
                        current_track_->metadata["media.manifest_id"] = assoc_video;
                        music_video_node_.video_gid = assoc_video;
                        music_video_node_.associated_video = assoc_video_uri;
                    } else if (!assoc_video_uri.empty() &&
                               meta_value_or_empty(*current_track_, "media.manifest_id").empty()) {
                        pending_assoc_video_uri = assoc_video_uri;
                        defer_start_until_manifest = true;
                        music_video_node_.associated_video = assoc_video_uri;
                    }

                    modes_["media"] = "video";
                    current_track_->metadata["*track_player_override"] = "video";
                    current_track_->metadata["track_player"] = "video";
                    current_track_->metadata["video_rendering_enabled"] = "true";
                    video_switch_node_.switched_to_audio = false;
                    video_switch_node_.persisted_media_type = PersistedMediaType::kVideo;
                    video_persistence_state_.current_media_type = PersistedMediaType::kVideo;
                } else {
                    modes_["media"] = "audio";
                    current_track_->metadata["*track_player_override"] = "audio";
                    current_track_->metadata["track_player"] = "audio";

                    if (!music_video_node_.original_track_uri.empty()) {
                        if (music_video_node_.original_manifest_id.empty()) {
                            current_track_->metadata.erase("media.manifest_id");
                        } else {
                            current_track_->metadata["media.manifest_id"] =
                                music_video_node_.original_manifest_id;
                        }
                        if (!music_video_node_.original_media_type.empty()) {
                            current_track_->metadata["media.type"] =
                                music_video_node_.original_media_type;
                        }
                    }

                    video_switch_node_.switched_to_audio = true;
                    video_switch_node_.persisted_media_type = PersistedMediaType::kAudio;
                    video_persistence_state_.current_media_type = PersistedMediaType::kAudio;
                }

                playback_id_ = generate_playback_id_32hex();
                position_ms_ = handover_pos_ms;
                playback_phase_ = handover_paused ? SessionPlaybackPhase::Paused
                                                  : SessionPlaybackPhase::BufferingPlay;
                bump_queue_revision_locked();

                track_to_play = *current_track_;
                if (!defer_start_until_manifest) {
                    video_start_ctx = build_video_start_context_locked(
                        track_to_play,
                        switch_to_video ? "switched_to_video" : "switched_to_audio");
                    cmd_seq = ++command_seq_;
                }

                emit_state_locked(false, &snap);
                emit_queue_locked();
                sc_cb = state_changed_callback_;
                qc_cb = queue_changed_callback_;
                sc_bytes = cached_state_bytes_;
                qc_bytes = cached_queue_bytes_;
                capture_connect_dispatch_locked(connect_bundle);
            }
        }
    }

    if (err_cb) {
        err_cb("SIGNAL_NOT_AVAILABLE", err_message);
        ok = false;
        return;
    }
    if (!err_message.empty()) {
        ok = false;
        return;
    }

    if (sc_cb && !sc_bytes.empty()) sc_cb(sc_bytes.data(), sc_bytes.size());
    if (qc_cb && !qc_bytes.empty()) qc_cb(qc_bytes.data(), qc_bytes.size());
    dispatch_connect_listeners(connect_bundle);
    if (defer_start_until_manifest) {
        if (track_info_provider_ != nullptr && !pending_assoc_video_uri.empty()) {
            track_info_provider_->requestResolution(
                pending_assoc_video_uri,
                network::AcquisitionIntent::InteractivePlayback);
        }
        ok = true;
        return;
    }
    if (tp) {
        tp->setCommandSequence(cmd_seq);
        if (cosmos && video_start_ctx.has_value()) {
            cosmos->setNextStartContext(std::move(*video_start_ctx));
        }
        tp->start(track_to_play, rendering::StartReason::PlayCommand, handover_pos_ms, handover_paused);
    }
    ok = true;
    });
    return ok;
}

void ContextPlayerImpl::set_remote_playback_delegate(IRemotePlaybackDelegate* delegate) {
    std::lock_guard<std::mutex> lock(mutex_);
    remote_delegate_ = delegate;
    PLAYER_REMOTE_LOGI(
        "Remote playback delegate %s",
        delegate != nullptr ? "attached" : "detached");
}

void ContextPlayerImpl::apply_remote_mirrored_state(const MirroredRemotePlaybackState& state) {
    run_on_actor_sync([this, state]() {
        if (state.active_device_id.empty()) {
            clear_remote_mirrored_state();
            return;
        }

        StateChangedCallback sc_cb;
        QueueChangedCallback qc_cb;
        std::vector<uint8_t> sc_bytes;
        std::vector<uint8_t> qc_bytes;
        std::vector<PendingMetadataRequest> pending_metadata;
        bool log_transition = false;
        std::string track_uri;

        {
            std::lock_guard<std::mutex> lock(mutex_);
            const bool device_changed =
                (origin_ != PlaybackOrigin::kRemoteMirrored) ||
                (mirrored_state_.active_device_id != state.active_device_id);
            const std::string prev_track_uri =
                mirrored_state_.current_track.has_value() ? mirrored_state_.current_track->uri : std::string{};
            track_uri = state.current_track.has_value() ? state.current_track->uri : std::string{};
            log_transition = device_changed || (prev_track_uri != track_uri);

            origin_ = PlaybackOrigin::kRemoteMirrored;
            mirrored_state_ = state;
            decorate_mirrored_state_locked(pending_metadata);
            emit_state_locked(false);
            emit_queue_locked();
            sc_cb = state_changed_callback_;
            qc_cb = queue_changed_callback_;
            sc_bytes = cached_state_bytes_;
            qc_bytes = cached_queue_bytes_;
        }

        dispatch_metadata_requests(pending_metadata);

        if (log_transition) {
            PLAYER_REMOTE_LOGI(
                "Mirrored remote playback active_device=%s playing=%d paused=%d track=%s pos=%lldms",
                state.active_device_id.c_str(),
                state.is_playing ? 1 : 0,
                state.is_paused ? 1 : 0,
                track_uri.c_str(),
                static_cast<long long>(state.position_as_of_timestamp_ms));
        }

        if (sc_cb && !sc_bytes.empty()) sc_cb(sc_bytes.data(), sc_bytes.size());
        if (qc_cb && !qc_bytes.empty()) qc_cb(qc_bytes.data(), qc_bytes.size());
    });
}

void ContextPlayerImpl::clear_remote_mirrored_state_actor() {
    StateChangedCallback sc_cb;
    QueueChangedCallback qc_cb;
    std::vector<uint8_t> sc_bytes;
    std::vector<uint8_t> qc_bytes;
    bool was_mirrored = false;

    {
        std::lock_guard<std::mutex> lock(mutex_);
        if (origin_ != PlaybackOrigin::kRemoteMirrored) {
            return;
        }
        was_mirrored = true;
        origin_ = PlaybackOrigin::kLocal;
        mirrored_state_ = MirroredRemotePlaybackState{};
        emit_state_locked(false);
        emit_queue_locked();
        sc_cb = state_changed_callback_;
        qc_cb = queue_changed_callback_;
        sc_bytes = cached_state_bytes_;
        qc_bytes = cached_queue_bytes_;
    }

    if (was_mirrored) {
        PLAYER_REMOTE_LOGI("Cleared remote mirrored playback state -> origin=kLocal");
        if (sc_cb && !sc_bytes.empty()) sc_cb(sc_bytes.data(), sc_bytes.size());
        if (qc_cb && !qc_bytes.empty()) qc_cb(qc_bytes.data(), qc_bytes.size());
    }
}

void ContextPlayerImpl::clear_remote_mirrored_state() {
    run_on_actor_sync([this]() {
        clear_remote_mirrored_state_actor();
    });
}

void ContextPlayerImpl::clear_remote_mirrored_state_async() {
    if (std::this_thread::get_id() == actor_thread_id_.load(std::memory_order_acquire)) {
        clear_remote_mirrored_state_actor();
        return;
    }
    post_actor_task([this]() {
        clear_remote_mirrored_state_actor();
    });
}

void ContextPlayerImpl::pause_for_remote_takeover() {
    run_on_actor_sync([this]() {
        const TrackPlayerSnapshot snap = snapshot_track_player_unlocked();
        std::shared_ptr<rendering::TrackPlayer> tp;
        uint64_t cmd_seq = 0;
        {
            std::lock_guard<std::mutex> lock(mutex_);
            origin_ = PlaybackOrigin::kRemoteMirrored;
            paused_for_remote_takeover_ = true;
            tp = track_player_;
            cmd_seq = ++command_seq_;
            if (snap.has_track && current_track_.has_value() &&
                snap.track->uri == current_track_->uri && snap.state.position_ms >= 0) {
                position_ms_ = snap.state.position_ms;
            }
            if (is_phase_playing(playback_phase_) ||
                playback_phase_ == SessionPlaybackPhase::BufferingPaused) {
                playback_phase_ = SessionPlaybackPhase::Paused;
            }
        }

        if (tp) {
            tp->setCommandSequence(cmd_seq);
            tp->pause();
            const int64_t pos = tp->getPosition();
            if (pos >= 0) {
                std::lock_guard<std::mutex> lock(mutex_);
                position_ms_ = pos;
            }
        }

        PLAYER_REMOTE_LOGI(
            "Became inactive (origin=kRemoteMirrored) and paused local audio for remote takeover "
            "(local UI & PutState emissions suppressed)");
    });
}

void ContextPlayerImpl::set_spclient_base_url(const std::string& url) {
    context_resolve_client_.set_spclient_base_url(url);
    if (track_info_provider_ != nullptr) {
        track_info_provider_->set_spclient_base_url(url);
    }
}

std::string ContextPlayerImpl::spclient_base_url() const {
    return context_resolve_client_.spclient_base_url();
}

PlaybackOrigin ContextPlayerImpl::playback_origin() const {
    std::lock_guard<std::mutex> lock(mutex_);
    return origin_;
}

ContextPlayerImpl::SleepTimerState ContextPlayerImpl::sleep_timer_state() const {
    std::lock_guard<std::mutex> lock(mutex_);
    return sleep_timer_;
}

void ContextPlayerImpl::ensure_sleep_timer_thread_locked() {
    if (!sleep_timer_thread_.joinable() && !sleep_timer_stop_) {
        sleep_timer_thread_ = std::thread(&ContextPlayerImpl::sleep_timer_worker_loop, this);
    }
}

void ContextPlayerImpl::stop_sleep_timer_thread() {
    std::thread to_join;
    {
        std::lock_guard<std::mutex> lock(sleep_timer_mutex_);
        sleep_timer_stop_ = true;
        ++sleep_timer_epoch_;
    }
    sleep_timer_cv_.notify_all();
    {
        std::lock_guard<std::mutex> lock(sleep_timer_mutex_);
        if (sleep_timer_thread_.joinable() &&
            sleep_timer_thread_.get_id() != std::this_thread::get_id()) {
            to_join = std::move(sleep_timer_thread_);
        }
    }
    if (to_join.joinable()) {
        to_join.join();
    }
}

void ContextPlayerImpl::sleep_timer_worker_loop() {
    while (true) {
        int64_t target_ms = 0;
        uint64_t observed_epoch = 0;
        {
            std::unique_lock<std::mutex> slock(sleep_timer_mutex_);
            sleep_timer_cv_.wait(slock, [this]() {
                return sleep_timer_stop_ ||
                       (sleep_timer_mirror_.mode == SleepTimerMode::kDuration &&
                        sleep_timer_mirror_.expires_at_ms > 0);
            });
            if (sleep_timer_stop_) {
                break;
            }
            observed_epoch = sleep_timer_epoch_;
            target_ms = sleep_timer_mirror_.expires_at_ms;

            const auto deadline =
                std::chrono::system_clock::time_point(std::chrono::milliseconds(target_ms));
            sleep_timer_cv_.wait_until(slock, deadline, [this, observed_epoch]() {
                return sleep_timer_stop_ || sleep_timer_epoch_ != observed_epoch;
            });
            if (sleep_timer_stop_) {
                break;
            }
            if (sleep_timer_epoch_ != observed_epoch) {
                continue;
            }
            if (sleep_timer_mirror_.mode != SleepTimerMode::kDuration ||
                sleep_timer_mirror_.expires_at_ms != target_ms ||
                get_current_timestamp_ms() < target_ms) {
                continue;
            }
            sleep_timer_mirror_ = SleepTimerState{};
        }

        if (alive_flag_->load(std::memory_order_acquire)) {
            run_on_actor_sync([this, target_ms]() {
                handle_sleep_timer_expired_actor(target_ms);
            });
        }
    }
}

void ContextPlayerImpl::handle_sleep_timer_expired_actor(int64_t target_ms) {
    bool should_pause_local = false;
    {
        std::lock_guard<std::mutex> plock(mutex_);
        if (sleep_timer_.mode == SleepTimerMode::kDuration &&
            sleep_timer_.expires_at_ms == target_ms &&
            get_current_timestamp_ms() >= target_ms) {
            sleep_timer_ = SleepTimerState{};
            should_pause_local =
                (origin_ == PlaybackOrigin::kLocal) &&
                is_phase_playing(playback_phase_);
        }
    }
    if (should_pause_local) {
        PLAYER_REMOTE_LOGI("Sleep timer expired -> pausing local playback");
        std::string reason;
        (void)pause_actor(reason);
    } else {
        StateChangedCallback sc_cb;
        std::vector<uint8_t> sc_bytes;
        ConnectDispatchBundle connect_bundle;
        const TrackPlayerSnapshot snap = snapshot_track_player_unlocked();
        {
            std::lock_guard<std::mutex> plock(mutex_);
            emit_state_locked(true, &snap);
            sc_cb = state_changed_callback_;
            sc_bytes = cached_state_bytes_;
            capture_connect_dispatch_locked(connect_bundle);
        }
        if (sc_cb && !sc_bytes.empty()) sc_cb(sc_bytes.data(), sc_bytes.size());
        dispatch_connect_listeners(connect_bundle);
    }
}

void ContextPlayerImpl::apply_sleep_timer_state(const SleepTimerState& next_timer) {
    const TrackPlayerSnapshot snap = snapshot_track_player_unlocked();
    StateChangedCallback sc_cb;
    std::vector<uint8_t> sc_bytes;
    ConnectDispatchBundle connect_bundle;
    {
        std::lock_guard<std::mutex> plock(mutex_);
        transition_to_local_locked();
        sleep_timer_ = next_timer;
        emit_state_locked(true, &snap);
        sc_cb = state_changed_callback_;
        sc_bytes = cached_state_bytes_;
        capture_connect_dispatch_locked(connect_bundle);
    }
    {
        std::lock_guard<std::mutex> slock(sleep_timer_mutex_);
        sleep_timer_mirror_ = next_timer;
        ++sleep_timer_epoch_;
        if (next_timer.mode == SleepTimerMode::kDuration && next_timer.expires_at_ms > 0) {
            ensure_sleep_timer_thread_locked();
        }
    }
    sleep_timer_cv_.notify_all();
    invalidate_next_track_unlocked();

    if (sc_cb && !sc_bytes.empty()) sc_cb(sc_bytes.data(), sc_bytes.size());
    dispatch_connect_listeners(connect_bundle);
}

void ContextPlayerImpl::bind_track_player_callbacks(
    const std::shared_ptr<rendering::TrackPlayer>& tp) {
    rendering::TrackPlayerCallbacks cbs;
    std::shared_ptr<std::atomic<bool>> alive_guard = alive_flag_;

    cbs.peek_track = [this, alive_guard](bool /*playable_only*/) -> std::optional<context_view::Entry> {
        if (!alive_guard->load(std::memory_order_acquire)) {
            return std::nullopt;
        }
        std::lock_guard<std::mutex> lock(mutex_);
        if (origin_ == PlaybackOrigin::kRemoteMirrored ||
            repeat_mode_ == SessionRepeatMode::Track ||
            sleep_timer_.mode == SleepTimerMode::kEndOfTrack) {
            return std::nullopt;
        }
        if (!user_queue_.empty()) {
            return user_queue_.front();
        }
        const auto next = context_processor_.get_next_tracks(1);
        if (!next.empty()) {
            return next.front();
        }
        return std::nullopt;
    };

    cbs.advance_track = [this, alive_guard](rendering::AdvanceReason reason) {
        if (!alive_guard->load(std::memory_order_acquire)) return;
        post_actor_task([this, alive_guard, reason]() {
            if (!alive_guard->load(std::memory_order_acquire)) return;
            advance_to_next_track_actor(reason, 0);
        });
    };

    cbs.advance_track_sequenced =
        [this, alive_guard](rendering::AdvanceReason reason, uint64_t event_command_seq) {
            if (!alive_guard->load(std::memory_order_acquire)) return;
            post_actor_task([this, alive_guard, reason, event_command_seq]() {
                if (!alive_guard->load(std::memory_order_acquire)) return;
                advance_to_next_track_actor(reason, event_command_seq);
            });
        };

    cbs.on_state_changed = [this, alive_guard](const rendering::TrackPlayerState& state) {
        if (!alive_guard->load(std::memory_order_acquire)) return;
        post_actor_task([this, alive_guard, state]() {
            if (!alive_guard->load(std::memory_order_acquire)) return;
            on_track_player_state_changed_actor(state);
        });
    };

    cbs.on_track_metadata_resolved =
        [this, alive_guard](const std::string& uri, const metadata::TrackInfo& info) {
            if (!alive_guard->load(std::memory_order_acquire)) return;
            post_actor_task([this, alive_guard, uri, info]() {
                if (!alive_guard->load(std::memory_order_acquire)) return;
                if (!uri.empty()) {
                    on_tracks_metadata_resolved_actor({{uri, info}});
                }
            });
        };

    cbs.on_error = [this, alive_guard](int32_t code, const std::string& message) {
        if (!alive_guard->load(std::memory_order_acquire)) return;
        post_actor_task([this, alive_guard, code, message]() {
            if (!alive_guard->load(std::memory_order_acquire)) return;
            on_track_player_error_actor(code, message, 0);
        });
    };

    cbs.on_error_sequenced =
        [this, alive_guard](int32_t code, const std::string& message, uint64_t event_command_seq) {
            if (!alive_guard->load(std::memory_order_acquire)) return;
            post_actor_task([this, alive_guard, code, message, event_command_seq]() {
                if (!alive_guard->load(std::memory_order_acquire)) return;
                on_track_player_error_actor(code, message, event_command_seq);
            });
        };

    tp->setCallbacks(std::move(cbs));
}

void ContextPlayerImpl::on_track_player_state_changed(const rendering::TrackPlayerState& state) {
    run_on_actor_sync([this, state]() {
        on_track_player_state_changed_actor(state);
    });
}

void ContextPlayerImpl::on_track_player_state_changed_actor(
    const rendering::TrackPlayerState& state) {
    StateChangedCallback sc_cb;
    std::vector<uint8_t> sc_bytes;
    ConnectDispatchBundle connect_bundle;
    bool notify_connect = false;
    {
        std::lock_guard<std::mutex> lock(mutex_);
        if (origin_ == PlaybackOrigin::kRemoteMirrored) {
            return;
        }
        if (state.command_seq != 0 && state.command_seq < command_seq_) {
            return;
        }
        if (!state.track_uri.empty() &&
            (!current_track_.has_value() || current_track_->uri != state.track_uri)) {
            return;
        }

        SessionPlaybackPhase mapped = map_track_player_state_to_phase(state);
        if (playback_phase_ == SessionPlaybackPhase::Idle &&
            mapped != SessionPlaybackPhase::Idle) {
            return;
        }
        if (mapped == SessionPlaybackPhase::BufferingPlay &&
            is_phase_paused(playback_phase_)) {
            mapped = SessionPlaybackPhase::BufferingPaused;
        }

        const bool phase_or_track_changed =
            (mapped != playback_phase_) ||
            (state.reason == rendering::TrackPlayerEventReason::TrackTransition) ||
            (state.reason == rendering::TrackPlayerEventReason::SeekLanded) ||
            (state.reason == rendering::TrackPlayerEventReason::SpeedChanged);

        playback_phase_ = mapped;
        if (state.position_ms >= 0) {
            position_ms_ = state.position_ms;
        }
        if (state.duration_ms > 0) {
            duration_ms_ = state.duration_ms;
        }
        emit_state_locked(false);
        sc_cb = state_changed_callback_;
        sc_bytes = cached_state_bytes_;

        const int64_t now_ms = get_current_timestamp_ms();
        bool significant_drift = false;
        if (state.reason == rendering::TrackPlayerEventReason::DriftSync &&
            last_connect_emitted_timestamp_ms_ > 0 &&
            last_connect_emitted_position_ms_ >= 0) {
            const double expected_pos = static_cast<double>(last_connect_emitted_position_ms_) +
                                        (playback_speed_ * static_cast<double>(
                                            std::max<int64_t>(0, now_ms - last_connect_emitted_timestamp_ms_)));
            significant_drift = std::abs(expected_pos - static_cast<double>(position_ms_)) > 500.0;
        }

        if (!(paused_for_remote_takeover_ &&
              (mapped == SessionPlaybackPhase::Paused || mapped == SessionPlaybackPhase::Idle)) &&
            (phase_or_track_changed || significant_drift || last_connect_emitted_timestamp_ms_ == 0)) {
            capture_connect_dispatch_locked(connect_bundle);
            last_connect_emitted_position_ms_ = position_ms_;
            last_connect_emitted_timestamp_ms_ = now_ms;
            notify_connect = true;
        }
    }
    if (sc_cb && !sc_bytes.empty()) sc_cb(sc_bytes.data(), sc_bytes.size());
    if (notify_connect) {
        dispatch_connect_listeners(connect_bundle);
    }
}

bool ContextPlayerImpl::apply_track_info_locked(
    context_view::Entry& track,
    const metadata::TrackInfo& info) {
    if (SpotifyPlaybackPolicy::is_vault_masked_entry(track)) {
        return false;
    }
    bool changed = false;
    auto set_if_missing = [&track, &changed](const char* key, const std::string& val) {
        if (val.empty()) return;
        auto it = track.metadata.find(key);
        if (it == track.metadata.end() || it->second.empty()) {
            track.metadata[key] = val;
            changed = true;
        }
    };
    // 1:1 with liborbit `player.arch = "3"` Object B / Chain 2 ExtendedMetadataDecorator
    // (`0x108ad38` -> `0x1660730` -> `0x10da59c` -> `0x10dc214`):
    // Full display metadata is attached strictly for Esperanto UI output (local & mirrored
    // remote); Connect Object A (`0x108a878`) uses base `toPlayerState` (`0x10d77c0`) only.
    set_if_missing("title", info.title);
    set_if_missing("artist_name", info.artist_name);
    set_if_missing("artist_uri", info.artist_uri);
    set_if_missing("album_title", info.album_title);
    set_if_missing("album_uri", info.album_uri);
    set_if_missing("image_small_url", info.image_small_url);
    set_if_missing("image_url", info.image_url);
    set_if_missing("image_large_url", info.image_large_url);
    set_if_missing("image_xlarge_url", info.image_xlarge_url);
    if (info.is_explicit) {
        set_if_missing("is_explicit", "true");
    }
    if (info.duration_ms > 0) {
        set_if_missing("duration", std::to_string(info.duration_ms));
    }

    // Video & Canvas metadata propagation (`PlaybackTrait.video`, `TrackV4.original_video`,
    // `EpisodeV4.video`, `CanvasV1`, `VideoAssociations`, `AudioAssociations`).
    if (!info.media_type.empty()) {
        auto mt_it = track.metadata.find("media.type");
        const bool should_upgrade_media_type =
            (mt_it == track.metadata.end() || mt_it->second.empty()) ||
            (mt_it->second == "audio" &&
             (info.media_type == "mixed" || info.media_type == "video"));
        if (should_upgrade_media_type) {
            track.metadata["media.type"] = info.media_type;
            changed = true;
        }
    }
    set_if_missing("media.manifest_id", info.video_manifest_id);
    set_if_missing("associated_video_id", info.associated_video_id);
    set_if_missing("video_association", info.video_association_uri);
    set_if_missing("audio_association", info.audio_association_uri);
    if (!info.video_manifest_id.empty() ||
        info.media_type == "video" ||
        info.media_type == "mixed") {
        set_if_missing("video_rendering_enabled", "true");
    }
    if (info.has_allow_background_playback) {
        set_if_missing("is_backgroundable", info.allow_background_playback ? "true" : "false");
    } else if (info.media_type == "mixed") {
        set_if_missing("is_backgroundable", "true");
    }
    set_if_missing("canvas.url", info.canvas_url);
    set_if_missing("canvas.type", info.canvas_type);
    set_if_missing("canvas.fileId", info.canvas_file_id);
    set_if_missing("canvas.id", info.canvas_id);
    set_if_missing("canvas.artist.name", info.canvas_artist_name);
    set_if_missing("canvas.artist.uri", info.canvas_artist_uri);
    set_if_missing("canvas.artist.avatar", info.canvas_artist_avatar);
    if (!info.canvas_url.empty() || !info.canvas_type.empty()) {
        set_if_missing("canvas.explicit", info.canvas_explicit ? "true" : "false");
    }
    return changed;
}

bool ContextPlayerImpl::decorate_entry_locked(
    context_view::Entry& entry,
    network::AcquisitionIntent intent,
    std::unordered_set<std::string>& seen_uris,
    std::vector<PendingMetadataRequest>& out_misses) {
    if (track_info_provider_ == nullptr) {
        return false;
    }
    if (!is_decoratable_spotify_entry(entry) ||
        has_complete_display_metadata(entry)) {
        return false;
    }
    const auto cached = track_info_provider_->getCached(entry.uri);
    bool changed = false;
    if (cached.has_value()) {
        changed = apply_track_info_locked(entry, *cached);
    }
    if (!cached.has_value() || !cached->hasDisplayMetadata()) {
        if (seen_uris.insert(entry.uri).second) {
            out_misses.push_back(PendingMetadataRequest{entry.uri, intent});
        }
    }
    return changed;
}

void ContextPlayerImpl::decorate_mirrored_state_locked(
    std::vector<PendingMetadataRequest>& out_misses) {
    if (track_info_provider_ == nullptr) {
        return;
    }
    std::unordered_set<std::string> seen_uris;

    if (mirrored_state_.current_track.has_value()) {
        decorate_entry_locked(
            *mirrored_state_.current_track,
            network::AcquisitionIntent::InteractivePlayback,
            seen_uris,
            out_misses);
        if (mirrored_state_.duration_ms <= 0) {
            const auto dur_it = mirrored_state_.current_track->metadata.find("duration");
            if (dur_it != mirrored_state_.current_track->metadata.end() && !dur_it->second.empty()) {
                int64_t parsed_dur = 0;
                const auto res = std::from_chars(
                    dur_it->second.data(),
                    dur_it->second.data() + dur_it->second.size(),
                    parsed_dur);
                if (res.ec == std::errc{} &&
                    res.ptr == dur_it->second.data() + dur_it->second.size() &&
                    parsed_dur > 0) {
                    mirrored_state_.duration_ms = parsed_dur;
                }
            }
        }
    }

    for (auto& pt : mirrored_state_.prev_tracks) {
        decorate_entry_locked(
            pt,
            network::AcquisitionIntent::BackgroundPrefetch,
            seen_uris,
            out_misses);
    }

    for (auto& nt : mirrored_state_.next_tracks) {
        decorate_entry_locked(
            nt,
            network::AcquisitionIntent::BackgroundPrefetch,
            seen_uris,
            out_misses);
    }
}

void ContextPlayerImpl::decorate_local_queue_locked(
    std::vector<PendingMetadataRequest>& out_misses) {
    if (track_info_provider_ == nullptr) {
        return;
    }
    if (SpotifyPlaybackPolicy::is_vault_context(
            context_uri_, context_url_, context_metadata_, play_origin_) ||
        SpotifyPlaybackPolicy::is_local_context(
            context_uri_, context_url_, play_origin_)) {
        return;
    }
    std::unordered_set<std::string> seen_uris;
    std::unordered_map<std::string, metadata::TrackInfo> cached_ctx_hits;
    std::unordered_set<std::string> cached_ctx_uris;

    if (current_track_.has_value()) {
        if (decorate_entry_locked(
                *current_track_,
                network::AcquisitionIntent::InteractivePlayback,
                seen_uris,
                out_misses)) {
            if (const auto cached = track_info_provider_->getCached(current_track_->uri);
                cached.has_value()) {
                if (duration_ms_ <= 0 && cached->duration_ms > 0) {
                    duration_ms_ = cached->duration_ms;
                }
                cached_ctx_uris.insert(current_track_->uri);
                cached_ctx_hits.emplace(current_track_->uri, *cached);
            }
        }
    }

    for (auto& queued : user_queue_) {
        decorate_entry_locked(
            queued,
            network::AcquisitionIntent::BackgroundPrefetch,
            seen_uris,
            out_misses);
    }

    auto collect_ctx_entries = [&](const std::vector<context_view::Entry>& entries) {
        for (const auto& entry : entries) {
            if (!is_decoratable_spotify_entry(entry) ||
                has_complete_display_metadata(entry)) {
                continue;
            }
            const auto cached = track_info_provider_->getCached(entry.uri);
            if (cached.has_value()) {
                cached_ctx_uris.insert(entry.uri);
                cached_ctx_hits.emplace(entry.uri, *cached);
            }
            if (!cached.has_value() || !cached->hasDisplayMetadata()) {
                if (seen_uris.insert(entry.uri).second) {
                    out_misses.push_back(PendingMetadataRequest{
                        entry.uri, network::AcquisitionIntent::BackgroundPrefetch});
                }
            }
        }
    };

    collect_ctx_entries(context_processor_.get_all_next_tracks());

    if (explicit_prev_tracks_.has_value()) {
        for (auto& prev : *explicit_prev_tracks_) {
            decorate_entry_locked(
                prev,
                network::AcquisitionIntent::BackgroundPrefetch,
                seen_uris,
                out_misses);
        }
    } else {
        collect_ctx_entries(context_processor_.get_prev_tracks());
    }

    if (!cached_ctx_uris.empty()) {
        context_processor_.apply_metadata_for_uris(
            cached_ctx_uris, [&cached_ctx_hits](context_view::Entry& e) -> bool {
                if (SpotifyPlaybackPolicy::is_vault_entry(e) ||
                    SpotifyPlaybackPolicy::is_local_entry(e)) {
                    return false;
                }
                const auto it = cached_ctx_hits.find(e.uri);
                if (it == cached_ctx_hits.end()) {
                    return false;
                }
                return apply_track_info_locked(e, it->second);
            });
    }
}

void ContextPlayerImpl::dispatch_metadata_requests(
    const std::vector<PendingMetadataRequest>& requests) const {
    if (track_info_provider_ == nullptr || requests.empty()) {
        return;
    }
    std::vector<metadata::TrackInfoProvider::ResolutionRequest> batch;
    batch.reserve(requests.size());
    for (const auto& req : requests) {
        batch.push_back(metadata::TrackInfoProvider::ResolutionRequest{
            .uri = req.uri,
            .intent = req.intent,
        });
    }
    track_info_provider_->requestResolutionBatch(batch);
}

void ContextPlayerImpl::on_track_metadata_resolved(
    const std::string& uri,
    const metadata::TrackInfo& info) {
    if (uri.empty()) {
        return;
    }
    on_tracks_metadata_resolved({{uri, info}});
}

void ContextPlayerImpl::on_tracks_metadata_resolved(
    const std::vector<std::pair<std::string, metadata::TrackInfo>>& updates) {
    if (updates.empty() || !alive_flag_->load(std::memory_order_acquire)) {
        return;
    }
    std::shared_ptr<std::atomic<bool>> alive_guard = alive_flag_;
    post_actor_task([this, alive_guard, updates]() {
        if (!alive_guard->load(std::memory_order_acquire)) return;
        on_tracks_metadata_resolved_actor(updates);
    });
}

void ContextPlayerImpl::on_tracks_metadata_resolved_actor(
    const std::vector<std::pair<std::string, metadata::TrackInfo>>& updates) {
    if (updates.empty()) {
        return;
    }

    std::unordered_map<std::string, const metadata::TrackInfo*> by_uri;
    std::unordered_set<std::string> uris;
    by_uri.reserve(updates.size());
    uris.reserve(updates.size());
    for (const auto& [uri, info] : updates) {
        if (uri.empty()) {
            continue;
        }
        by_uri[uri] = &info;
        uris.insert(uri);
    }
    if (by_uri.empty()) {
        return;
    }

    const TrackPlayerSnapshot snap = snapshot_track_player_unlocked();
    StateChangedCallback sc_cb;
    QueueChangedCallback qc_cb;
    std::vector<uint8_t> sc_bytes;
    std::vector<uint8_t> qc_bytes;
    ConnectDispatchBundle connect_bundle;
    std::shared_ptr<rendering::TrackPlayer> tp;
    std::shared_ptr<rendering::CosmosTrackPlayer> cosmos;
    std::optional<rendering::VideoStartContext> video_start_ctx;
    context_view::Entry handover_track;
    int64_t handover_pos_ms = 0;
    bool handover_paused = false;
    bool should_handover = false;
    uint64_t cmd_seq = 0;
    {
        std::lock_guard<std::mutex> lock(mutex_);

        if (origin_ == PlaybackOrigin::kRemoteMirrored) {
            bool any_changed = false;
            if (mirrored_state_.current_track.has_value()) {
                const auto it = by_uri.find(mirrored_state_.current_track->uri);
                if (it != by_uri.end()) {
                    const metadata::TrackInfo& info = *it->second;
                    if (!is_vault_masked_entry(*mirrored_state_.current_track)) {
                        if (apply_track_info_locked(*mirrored_state_.current_track, info)) {
                            any_changed = true;
                        }
                    }
                    if (info.duration_ms > 0) {
                        if (mirrored_state_.duration_ms <= 0) {
                            mirrored_state_.duration_ms = info.duration_ms;
                            any_changed = true;
                        }
                        auto dur_it = mirrored_state_.current_track->metadata.find("duration");
                        if (dur_it == mirrored_state_.current_track->metadata.end() ||
                            dur_it->second.empty()) {
                            mirrored_state_.current_track->metadata["duration"] =
                                std::to_string(info.duration_ms);
                            any_changed = true;
                        }
                    }
                }
            }
            for (auto& pt : mirrored_state_.prev_tracks) {
                if (is_vault_masked_entry(pt)) {
                    continue;
                }
                const auto it = by_uri.find(pt.uri);
                if (it != by_uri.end() && apply_track_info_locked(pt, *it->second)) {
                    any_changed = true;
                }
            }
            for (auto& nt : mirrored_state_.next_tracks) {
                if (is_vault_masked_entry(nt)) {
                    continue;
                }
                const auto it = by_uri.find(nt.uri);
                if (it != by_uri.end() && apply_track_info_locked(nt, *it->second)) {
                    any_changed = true;
                }
            }
            if (!any_changed) {
                return;
            }
            emit_state_locked(false);
            emit_queue_locked();
            sc_cb = state_changed_callback_;
            qc_cb = queue_changed_callback_;
            sc_bytes = cached_state_bytes_;
            qc_bytes = cached_queue_bytes_;
            // Strictly DO NOT notify Connect PlayerStateListener / PutState while mirroring remote.
        } else {
            bool current_changed = false;
            bool queue_changed = false;

            if (current_track_.has_value() &&
                !SpotifyPlaybackPolicy::is_vault_entry(*current_track_) &&
                !SpotifyPlaybackPolicy::is_local_entry(*current_track_)) {
                const auto it = by_uri.find(current_track_->uri);
                if (it != by_uri.end()) {
                    const metadata::TrackInfo& info = *it->second;
                    const std::string prev_player =
                        meta_value_or_empty(*current_track_, "track_player");
                    if (apply_track_info_locked(*current_track_, info)) {
                        current_changed = true;
                        classify_and_stamp_track_locked(*current_track_);
                        const std::string next_player =
                            meta_value_or_empty(*current_track_, "track_player");
                        if (!prev_player.empty() &&
                            prev_player != next_player &&
                            playback_phase_ != SessionPlaybackPhase::Idle &&
                            playback_phase_ != SessionPlaybackPhase::Halted) {
                            tp = track_player_;
                            cosmos = cosmos_track_player_;
                            if (snap.has_track && current_track_.has_value() &&
                                snap.track->uri == current_track_->uri &&
                                snap.state.position_ms >= 0) {
                                position_ms_ = snap.state.position_ms;
                            }
                            handover_pos_ms = position_ms_ > 0 ? position_ms_ : 0;
                            handover_paused = is_phase_paused(playback_phase_);
                            playback_id_ = generate_playback_id_32hex();
                            handover_track = *current_track_;
                            video_start_ctx = build_video_start_context_locked(handover_track);
                            should_handover = true;
                            cmd_seq = ++command_seq_;
                        }
                    }
                    if (info.duration_ms > 0) {
                        if (duration_ms_ <= 0) {
                            duration_ms_ = info.duration_ms;
                            current_changed = true;
                        }
                        auto dur_it = current_track_->metadata.find("duration");
                        if (dur_it == current_track_->metadata.end() || dur_it->second.empty()) {
                            current_track_->metadata["duration"] = std::to_string(info.duration_ms);
                            current_changed = true;
                        }
                    }
                } else if (const std::string assoc_uri =
                               meta_value_or_empty(*current_track_, "video_association");
                           !assoc_uri.empty()) {
                    if (const auto ait = by_uri.find(assoc_uri);
                        ait != by_uri.end() && !ait->second->video_manifest_id.empty()) {
                        const std::string& resolved_vid_manifest = ait->second->video_manifest_id;
                        if (meta_value_or_empty(*current_track_, "associated_video_id").empty()) {
                            current_track_->metadata["associated_video_id"] = resolved_vid_manifest;
                            current_changed = true;
                        }
                        const bool waiting_for_video_manifest =
                            meta_value_or_empty(*current_track_, "track_player") == "video" &&
                            meta_value_or_empty(*current_track_, "media.manifest_id").empty() &&
                            playback_phase_ != SessionPlaybackPhase::Idle &&
                            playback_phase_ != SessionPlaybackPhase::Halted;
                        if (waiting_for_video_manifest) {
                            current_track_->metadata["media.manifest_id"] = resolved_vid_manifest;
                            music_video_node_.video_gid = resolved_vid_manifest;
                            tp = track_player_;
                            cosmos = cosmos_track_player_;
                            if (snap.has_track && current_track_.has_value() &&
                                snap.track->uri == current_track_->uri &&
                                snap.state.position_ms >= 0) {
                                position_ms_ = snap.state.position_ms;
                            }
                            handover_pos_ms = position_ms_ > 0 ? position_ms_ : 0;
                            handover_paused = is_phase_paused(playback_phase_);
                            playback_id_ = generate_playback_id_32hex();
                            handover_track = *current_track_;
                            video_start_ctx = build_video_start_context_locked(
                                handover_track,
                                "switched_to_video");
                            should_handover = true;
                            current_changed = true;
                            cmd_seq = ++command_seq_;
                        }
                    }
                }
            }

            for (auto& queued : user_queue_) {
                if (SpotifyPlaybackPolicy::is_vault_entry(queued) ||
                    SpotifyPlaybackPolicy::is_local_entry(queued)) {
                    continue;
                }
                const auto it = by_uri.find(queued.uri);
                if (it != by_uri.end() && apply_track_info_locked(queued, *it->second)) {
                    queue_changed = true;
                }
            }

            if (context_processor_.apply_metadata_for_uris(
                    uris, [&by_uri](context_view::Entry& entry) -> bool {
                        if (SpotifyPlaybackPolicy::is_vault_entry(entry) ||
                            SpotifyPlaybackPolicy::is_local_entry(entry)) {
                            return false;
                        }
                        const auto it = by_uri.find(entry.uri);
                        if (it == by_uri.end()) {
                            return false;
                        }
                        return apply_track_info_locked(entry, *it->second);
                    })) {
                queue_changed = true;
            }

            if (explicit_prev_tracks_.has_value()) {
                for (auto& prev : *explicit_prev_tracks_) {
                    if (SpotifyPlaybackPolicy::is_vault_entry(prev) ||
                        SpotifyPlaybackPolicy::is_local_entry(prev)) {
                        continue;
                    }
                    const auto it = by_uri.find(prev.uri);
                    if (it != by_uri.end() && apply_track_info_locked(prev, *it->second)) {
                        queue_changed = true;
                    }
                }
            }

            if (!current_changed && !queue_changed) {
                return;
            }

            emit_state_locked(!should_handover, &snap);
            emit_queue_locked();
            sc_cb = state_changed_callback_;
            qc_cb = queue_changed_callback_;
            sc_bytes = cached_state_bytes_;
            qc_bytes = cached_queue_bytes_;
            capture_connect_dispatch_locked(connect_bundle);
        }
    }
    if (sc_cb && !sc_bytes.empty()) sc_cb(sc_bytes.data(), sc_bytes.size());
    if (qc_cb && !qc_bytes.empty()) qc_cb(qc_bytes.data(), qc_bytes.size());
    dispatch_connect_listeners(connect_bundle);
    if (should_handover && tp) {
        tp->setCommandSequence(cmd_seq);
        if (cosmos && video_start_ctx.has_value()) {
            cosmos->setNextStartContext(std::move(*video_start_ctx));
        }
        tp->start(handover_track, rendering::StartReason::PlayCommand, handover_pos_ms, handover_paused);
    }
}

void ContextPlayerImpl::on_track_player_error(int32_t code, const std::string& message) {
    run_on_actor_sync([this, code, message]() {
        on_track_player_error_actor(code, message, 0);
    });
}

void ContextPlayerImpl::on_track_player_error_actor(
    int32_t code, const std::string& message, uint64_t event_command_seq) {
    const TrackPlayerSnapshot snap = snapshot_track_player_unlocked();
    ErrorCallback err_cb;
    StateChangedCallback sc_cb;
    std::vector<uint8_t> sc_bytes;
    ConnectDispatchBundle connect_bundle;
    const std::string err_code_name = map_track_player_error_code_to_name(code);
    {
        std::lock_guard<std::mutex> lock(mutex_);
        if (origin_ == PlaybackOrigin::kRemoteMirrored) {
            return;
        }
        if (event_command_seq != 0 && event_command_seq < command_seq_) {
            LOGI("ContextPlayerImpl.onError ignoring stale error seq=%llu < current=%llu",
                 static_cast<unsigned long long>(event_command_seq),
                 static_cast<unsigned long long>(command_seq_));
            return;
        }
        playback_phase_ = SessionPlaybackPhase::Halted;
        last_error_ = err_code_name;
        err_cb = error_callback_;
        emit_state_locked(true, &snap);
        sc_cb = state_changed_callback_;
        sc_bytes = cached_state_bytes_;
        capture_connect_dispatch_locked(connect_bundle);
    }
    if (sc_cb && !sc_bytes.empty()) sc_cb(sc_bytes.data(), sc_bytes.size());
    dispatch_connect_listeners(connect_bundle);
    if (err_cb) err_cb(err_code_name, message);
}

void ContextPlayerImpl::set_state_changed_callback(StateChangedCallback cb) {
    std::lock_guard<std::mutex> lock(mutex_);
    state_changed_callback_ = std::move(cb);
}

void ContextPlayerImpl::set_queue_changed_callback(QueueChangedCallback cb) {
    std::lock_guard<std::mutex> lock(mutex_);
    queue_changed_callback_ = std::move(cb);
}

void ContextPlayerImpl::set_error_callback(ErrorCallback cb) {
    std::lock_guard<std::mutex> lock(mutex_);
    error_callback_ = std::move(cb);
}

void ContextPlayerImpl::set_playback_quality_provider(PlaybackQualityProvider provider) {
    std::lock_guard<std::mutex> lock(mutex_);
    playback_quality_provider_ = std::move(provider);
}

ContextPlayerImpl::OutboundForwardOutcome ContextPlayerImpl::try_forward_remote_command(
        const std::string& method_name,
        const uint8_t* payload,
        size_t payload_len) {
    IRemotePlaybackDelegate* delegate = nullptr;
    bool local_vault_active = false;
    {
        std::lock_guard<std::mutex> lock(mutex_);
        delegate = remote_delegate_;
        local_vault_active =
            origin_ == PlaybackOrigin::kLocal &&
            (SpotifyPlaybackPolicy::is_vault_context(
                 context_uri_, context_url_, context_metadata_, play_origin_) ||
             (context_uri_.empty() && current_track_.has_value() &&
              SpotifyPlaybackPolicy::is_vault_entry(*current_track_)));
    }
    if (local_vault_active || delegate == nullptr || !delegate->is_remote_active()) {
        return OutboundForwardOutcome{.intercepted = false, .ok = false};
    }

    const auto is_vault_prepare_play = [](const DecodedPreparePlay& req) noexcept {
        if (SpotifyPlaybackPolicy::is_vault_context(
                req.context_uri, req.context_url, req.context_metadata, req.play_origin)) {
            return true;
        }
        for (const auto& entry : req.tracks) {
            if (SpotifyPlaybackPolicy::is_vault_entry(entry)) {
                return true;
            }
        }
        for (const auto& page : req.pages) {
            for (const auto& entry : page.tracks) {
                if (SpotifyPlaybackPolicy::is_vault_entry(entry)) {
                    return true;
                }
            }
        }
        return false;
    };

    std::string endpoint;
    std::string payload_json;
    std::string intent_id;
    bool only_for_local = false;

    if (method_name == "Play") {
        if (!payload || payload_len == 0) {
            endpoint = "resume";
            payload_json = "{\"endpoint\":\"resume\"}";
        } else {
            DecodedPreparePlay parsed;
            if (!parse_prepare_play_request(payload, payload_len, parsed)) {
                PLAYER_REMOTE_LOGE("Outbound Play: malformed PlayRequest protobuf len=%zu", payload_len);
                {
                    std::lock_guard<std::mutex> lock(mutex_);
                    last_error_ = "INVALID_PLAY_REQUEST";
                }
                return OutboundForwardOutcome{.intercepted = true, .ok = false};
            }
            only_for_local =
                parsed.command_options.only_for_local_device || is_vault_prepare_play(parsed);
            if (!only_for_local) {
                endpoint = "play";
                payload_json = build_play_command_json(endpoint, parsed, false);
                intent_id = extract_intent_id(parsed.logging_params);
            }
        }
    } else if (method_name == "PreparePlay") {
        DecodedPreparePlay parsed;
        if (!parse_prepare_play_request(payload, payload_len, parsed)) {
            PLAYER_REMOTE_LOGE("Outbound PreparePlay: malformed PreparePlayRequest len=%zu", payload_len);
            {
                std::lock_guard<std::mutex> lock(mutex_);
                last_error_ = "INVALID_PREPARE_PLAY_REQUEST";
            }
            return OutboundForwardOutcome{.intercepted = true, .ok = false};
        }
        only_for_local =
            parsed.command_options.only_for_local_device || is_vault_prepare_play(parsed);
        if (!only_for_local) {
            endpoint = "prepare_play";
            payload_json = build_play_command_json(endpoint, parsed, true);
            intent_id = extract_intent_id(parsed.logging_params);
        }
    } else if (method_name == "PlayPrepared") {
        DecodedPlayPreparedRequest req;
        if (payload != nullptr && payload_len > 0 &&
            !decode_play_prepared_request_full(payload, payload_len, req)) {
            PLAYER_REMOTE_LOGW("Outbound PlayPrepared: failed to decode payload len=%zu", payload_len);
        }
        only_for_local = req.options.only_for_local_device;
        if (!only_for_local) {
            endpoint = "resume";
            payload_json = "{\"endpoint\":\"resume\"";
            if (!req.session_id.empty()) {
                payload_json.append(",\"session_id\":");
                json::append_json_quoted(payload_json, req.session_id);
            }
            append_json_logging_params_field(payload_json, req.logging_params);
            payload_json.push_back('}');
            intent_id = extract_intent_id(req.logging_params);
        }
    } else if (method_name == "Pause") {
        DecodedPauseResumeRequest req;
        if (payload != nullptr && payload_len > 0 &&
            !decode_pause_or_resume_request(payload, payload_len, req)) {
            PLAYER_REMOTE_LOGW("Outbound Pause: failed to decode payload len=%zu", payload_len);
        }
        only_for_local = req.options.only_for_local_device;
        if (!only_for_local) {
            endpoint = "pause";
            payload_json = "{\"endpoint\":\"pause\"";
            if (!req.origin_feature_identifier.empty()) {
                payload_json.append(",\"pause_origin\":{\"feature_identifier\":");
                json::append_json_quoted(payload_json, req.origin_feature_identifier);
                payload_json.push_back('}');
            }
            append_json_logging_params_field(payload_json, req.logging_params);
            payload_json.push_back('}');
            intent_id = extract_intent_id(req.logging_params);
        }
    } else if (method_name == "Resume") {
        DecodedPauseResumeRequest req;
        if (payload != nullptr && payload_len > 0 &&
            !decode_pause_or_resume_request(payload, payload_len, req)) {
            PLAYER_REMOTE_LOGW("Outbound Resume: failed to decode payload len=%zu", payload_len);
        }
        only_for_local = req.options.only_for_local_device;
        if (!only_for_local) {
            endpoint = "resume";
            payload_json = "{\"endpoint\":\"resume\"";
            if (!req.origin_feature_identifier.empty()) {
                payload_json.append(",\"resume_origin\":{\"feature_identifier\":");
                json::append_json_quoted(payload_json, req.origin_feature_identifier);
                payload_json.push_back('}');
            }
            append_json_logging_params_field(payload_json, req.logging_params);
            payload_json.push_back('}');
            intent_id = extract_intent_id(req.logging_params);
        }
    } else if (method_name == "SeekTo") {
        DecodedSeekToRequest req;
        if (!decode_seek_to_request_full(payload, payload_len, req)) {
            return OutboundForwardOutcome{.intercepted = true, .ok = false};
        }
        only_for_local = req.options.only_for_local_device;
        if (!only_for_local) {
            endpoint = "seek_to";
            payload_json = "{\"endpoint\":\"seek_to\",\"value\":";
            payload_json.append(std::to_string(std::max<int64_t>(0, req.position_ms)));
            if (req.relative.has_value()) {
                payload_json.append(",\"relative\":");
                if (*req.relative == 1) payload_json.append("\"current\"");
                else if (*req.relative == 2) payload_json.append("\"end\"");
                else payload_json.append("\"beginning\"");
            }
            append_json_logging_params_field(payload_json, req.logging_params);
            payload_json.push_back('}');
            intent_id = extract_intent_id(req.logging_params);
        }
    } else if (method_name == "SkipNext") {
        DecodedSkipNextRequest req;
        if (payload != nullptr && payload_len > 0 &&
            !decode_skip_next_request_full(payload, payload_len, req)) {
            PLAYER_REMOTE_LOGW("Outbound SkipNext: failed to decode payload len=%zu", payload_len);
        }
        only_for_local = req.options.only_for_local_device;
        if (!only_for_local) {
            endpoint = "skip_next";
            payload_json = "{\"endpoint\":\"skip_next\"";
            if (!req.target_track.uri.empty() || !req.target_track.uid.empty()) {
                payload_json.append(",\"track\":");
                append_json_track(payload_json, req.target_track);
            }
            append_json_logging_params_field(payload_json, req.logging_params);
            payload_json.push_back('}');
            intent_id = extract_intent_id(req.logging_params);
        }
    } else if (method_name == "SkipPrev") {
        DecodedSkipPrevRequest req;
        if (payload != nullptr && payload_len > 0 &&
            !decode_skip_prev_request_full(payload, payload_len, req)) {
            PLAYER_REMOTE_LOGW("Outbound SkipPrev: failed to decode payload len=%zu", payload_len);
        }
        only_for_local = req.options.only_for_local_device;
        if (!only_for_local) {
            endpoint = "skip_prev";
            payload_json = "{\"endpoint\":\"skip_prev\"";
            if (req.has_allow_seeking) {
                payload_json.append(",\"options\":{\"allow_seeking\":");
                payload_json.append(req.allow_seeking ? "true" : "false");
                payload_json.push_back('}');
            }
            if (!req.target_track.uri.empty() || !req.target_track.uid.empty()) {
                payload_json.append(",\"track\":");
                append_json_track(payload_json, req.target_track);
            }
            append_json_logging_params_field(payload_json, req.logging_params);
            payload_json.push_back('}');
            intent_id = extract_intent_id(req.logging_params);
        }
    } else if (method_name == "SetOptions") {
        DecodedSetOptionsRequest req;
        if (!decode_set_options_request_full(payload, payload_len, req)) {
            return OutboundForwardOutcome{.intercepted = true, .ok = false};
        }
        only_for_local = req.options.only_for_local_device;
        if (!only_for_local) {
            endpoint = "set_options";
            payload_json = "{\"endpoint\":\"set_options\"";
            if (req.overrides.repeating_track.has_value()) {
                payload_json.append(",\"repeating_track\":");
                payload_json.append(*req.overrides.repeating_track ? "true" : "false");
            }
            if (req.overrides.repeating_context.has_value()) {
                payload_json.append(",\"repeating_context\":");
                payload_json.append(*req.overrides.repeating_context ? "true" : "false");
            }
            if (req.overrides.shuffling_context.has_value()) {
                payload_json.append(",\"shuffling_context\":");
                payload_json.append(*req.overrides.shuffling_context ? "true" : "false");
            }
            if (req.overrides.playback_speed.has_value()) {
                payload_json.append(",\"playback_speed\":");
                append_json_double(payload_json, *req.overrides.playback_speed);
            }
            if (!req.overrides.modes.empty()) {
                payload_json.append(",\"modes\":");
                append_json_string_map(payload_json, req.overrides.modes);
            }
            append_json_logging_params_field(payload_json, req.logging_params);
            payload_json.push_back('}');
            intent_id = extract_intent_id(req.logging_params);
        }
    } else if (method_name == "SetShufflingContext" ||
               method_name == "SetRepeatingContext" ||
               method_name == "SetRepeatingTrack") {
        DecodedBoolCommandRequest req;
        if (!decode_bool_command_request(payload, payload_len, req)) {
            return OutboundForwardOutcome{.intercepted = true, .ok = false};
        }
        only_for_local = req.options.only_for_local_device;
        if (!only_for_local) {
            if (method_name == "SetShufflingContext") endpoint = "set_shuffling_context";
            else if (method_name == "SetRepeatingContext") endpoint = "set_repeating_context";
            else endpoint = "set_repeating_track";
            payload_json = "{\"endpoint\":";
            json::append_json_quoted(payload_json, endpoint);
            payload_json.append(",\"value\":");
            payload_json.append(req.value ? "true" : "false");
            append_json_logging_params_field(payload_json, req.logging_params);
            payload_json.push_back('}');
            intent_id = extract_intent_id(req.logging_params);
        }
    } else if (method_name == "AddToQueue") {
        DecodedAddToQueueRequest req;
        if (!decode_add_to_queue_request_full(payload, payload_len, req)) {
            return OutboundForwardOutcome{.intercepted = true, .ok = false};
        }
        only_for_local =
            req.options.only_for_local_device || SpotifyPlaybackPolicy::is_vault_entry(req.track);
        if (!only_for_local) {
            endpoint = "add_to_queue";
            payload_json = "{\"endpoint\":\"add_to_queue\",\"track\":";
            append_json_track(payload_json, req.track);
            append_json_logging_params_field(payload_json, req.logging_params);
            payload_json.push_back('}');
            intent_id = extract_intent_id(req.logging_params);
        }
    } else if (method_name == "SetQueue") {
        DecodedSetQueueRequest req;
        if (!decode_set_queue_request_full(payload, payload_len, req)) {
            return OutboundForwardOutcome{.intercepted = true, .ok = false};
        }
        bool has_vault_track = false;
        for (const auto& entry : req.next_tracks) {
            if (SpotifyPlaybackPolicy::is_vault_entry(entry)) {
                has_vault_track = true;
                break;
            }
        }
        if (!has_vault_track) {
            for (const auto& entry : req.prev_tracks) {
                if (SpotifyPlaybackPolicy::is_vault_entry(entry)) {
                    has_vault_track = true;
                    break;
                }
            }
        }
        only_for_local = req.options.only_for_local_device || has_vault_track;
        if (!only_for_local) {
            endpoint = "set_queue";
            payload_json = "{\"endpoint\":\"set_queue\",\"next_tracks\":[";
            for (size_t i = 0; i < req.next_tracks.size(); ++i) {
                if (i > 0) payload_json.push_back(',');
                append_json_track(payload_json, req.next_tracks[i]);
            }
            payload_json.append("],\"prev_tracks\":[");
            for (size_t i = 0; i < req.prev_tracks.size(); ++i) {
                if (i > 0) payload_json.push_back(',');
                append_json_track(payload_json, req.prev_tracks[i]);
            }
            payload_json.push_back(']');
            std::string mirrored_raw_rev;
            uint64_t mirrored_num_rev = 0;
            {
                std::lock_guard<std::mutex> lock(mutex_);
                if (origin_ == PlaybackOrigin::kRemoteMirrored) {
                    mirrored_raw_rev = mirrored_state_.raw_queue_revision;
                    mirrored_num_rev = mirrored_state_.queue_revision;
                }
            }
            std::string rev_to_send;
            if (!mirrored_raw_rev.empty() &&
                (!req.has_queue_revision ||
                 req.queue_revision == 0 ||
                 req.queue_revision == mirrored_num_rev)) {
                rev_to_send = mirrored_raw_rev;
            } else if (req.has_queue_revision) {
                rev_to_send = std::to_string(req.queue_revision);
            }
            if (!rev_to_send.empty()) {
                payload_json.append(",\"queue_revision\":");
                json::append_json_quoted(payload_json, rev_to_send);
            }
            append_json_logging_params_field(payload_json, req.logging_params);
            payload_json.push_back('}');
            intent_id = extract_intent_id(req.logging_params);
        }
    } else if (method_name == "PlayAsNextInQueue") {
        DecodedPlayAsNextRequest req;
        if (!decode_play_as_next_request_full(payload, payload_len, req)) {
            return OutboundForwardOutcome{.intercepted = true, .ok = false};
        }
        bool has_vault_track = false;
        for (const auto& entry : req.tracks) {
            if (SpotifyPlaybackPolicy::is_vault_entry(entry)) {
                has_vault_track = true;
                break;
            }
        }
        only_for_local = req.options.only_for_local_device || has_vault_track;
        if (!only_for_local) {
            endpoint = "play_as_next_in_queue";
            payload_json = "{\"endpoint\":\"play_as_next_in_queue\",\"tracks\":[";
            for (size_t i = 0; i < req.tracks.size(); ++i) {
                if (i > 0) payload_json.push_back(',');
                append_json_track(payload_json, req.tracks[i]);
            }
            payload_json.push_back(']');
            append_json_logging_params_field(payload_json, req.logging_params);
            payload_json.push_back('}');
            intent_id = extract_intent_id(req.logging_params);
        }
    } else if (method_name == "UpdateContext") {
        DecodedPreparePlay parsed;
        if (!payload || payload_len == 0 ||
            !decode_context_submessage(payload, payload_len, parsed)) {
            return OutboundForwardOutcome{.intercepted = true, .ok = false};
        }
        if (is_vault_prepare_play(parsed)) {
            return OutboundForwardOutcome{.intercepted = false, .ok = false};
        }
        endpoint = "update_context";
        payload_json = "{\"endpoint\":\"update_context\",\"context\":";
        append_json_context_object(payload_json, parsed);
        payload_json.push_back('}');
    } else if (method_name == "Signal") {
        DecodedSignalRequest req;
        if (!decode_signal_request_full(payload, payload_len, req)) {
            return OutboundForwardOutcome{.intercepted = true, .ok = false};
        }
        only_for_local = req.options.only_for_local_device;
        if (!only_for_local) {
            endpoint = "signal";
            payload_json = "{\"endpoint\":\"signal\",\"signal_id\":";
            json::append_json_quoted(payload_json, req.signal_id);
            if (!req.parameters.empty()) {
                payload_json.append(",\"parameters\":");
                json::append_json_quoted(payload_json, req.parameters);
            }
            append_json_logging_params_field(payload_json, req.logging_params);
            payload_json.push_back('}');
            intent_id = extract_intent_id(req.logging_params);
        }
    } else if (method_name == "SetSleepTimer") {
        DecodedSleepTimerRequest req;
        if (!decode_set_sleep_timer_request_full(payload, payload_len, req)) {
            return OutboundForwardOutcome{.intercepted = true, .ok = false};
        }
        only_for_local = req.options.only_for_local_device;
        if (!only_for_local) {
            endpoint = "set_sleep_timer";
            payload_json = "{\"endpoint\":\"set_sleep_timer\"";
            switch (req.action) {
                case DecodedSleepTimerRequest::Action::kClear:
                    payload_json.append(",\"clear\":{}");
                    break;
                case DecodedSleepTimerRequest::Action::kDurationSeconds:
                    payload_json.append(",\"duration\":{\"seconds\":");
                    payload_json.append(std::to_string(std::max<int64_t>(0, req.duration_seconds)));
                    payload_json.push_back('}');
                    break;
                case DecodedSleepTimerRequest::Action::kEndOfTrack:
                    payload_json.append(",\"end_of_track\":{}");
                    break;
                case DecodedSleepTimerRequest::Action::kUnset:
                    break;
            }
            append_json_logging_params_field(payload_json, req.logging_params);
            payload_json.push_back('}');
            intent_id = extract_intent_id(req.logging_params);
        }
    } else {
        return OutboundForwardOutcome{.intercepted = false, .ok = false};
    }

    if (only_for_local) {
        // 1:1 with liborbit ConnectProxyPlayer::pause (0xda73a0) & &not_playing_locally
        // (0xdaa08c / 0x449ae0): only explicit local Play/PreparePlay activates local
        // playback. Local-only Pause/Stop/transport commands while remote is active must
        // NOT wipe origin_=kRemoteMirrored or emit local paused state over remote playback.
        if (method_name == "Play" || method_name == "PreparePlay") {
            PLAYER_REMOTE_LOGI(
                "Command %s marked only_for_local_device=true; activating local playback",
                method_name.c_str());
            return OutboundForwardOutcome{.intercepted = false, .ok = false};
        }
        if (method_name == "Pause" || method_name == "Stop") {
            std::shared_ptr<rendering::TrackPlayer> tp;
            uint64_t cmd_seq = 0;
            {
                std::lock_guard<std::mutex> lock(mutex_);
                tp = track_player_;
                cmd_seq = ++command_seq_;
            }
            if (tp) {
                tp->setCommandSequence(cmd_seq);
                if (method_name == "Pause") {
                    tp->pause();
                } else {
                    tp->stop(rendering::StopReason::ExplicitStop);
                }
            }
        }
        {
            std::lock_guard<std::mutex> lock(mutex_);
            last_error_ = "NOT_PLAYING_LOCALLY";
        }
        PLAYER_REMOTE_LOGI(
            "Command %s marked only_for_local_device=true while remote active -> not_playing_locally",
            method_name.c_str());
        return OutboundForwardOutcome{.intercepted = true, .ok = false};
    }

    const std::string target_device_id = delegate->active_remote_device_id();
    PLAYER_REMOTE_LOGI(
        "Forwarding %s -> endpoint=%s target_device=%s intent_id=%s",
        method_name.c_str(),
        endpoint.c_str(),
        target_device_id.c_str(),
        intent_id.c_str());

    const bool ok = delegate->forward_player_command(endpoint, payload_json, intent_id);
    if (!ok) {
        PLAYER_REMOTE_LOGE(
            "Remote forward FAILED endpoint=%s target_device=%s",
            endpoint.c_str(),
            target_device_id.c_str());
        ErrorCallback err_cb;
        {
            std::lock_guard<std::mutex> lock(mutex_);
            last_error_ = "REMOTE_COMMAND_FAILED";
            err_cb = error_callback_;
        }
        if (err_cb) {
            err_cb(
                "REMOTE_COMMAND_FAILED",
                "Failed to forward " + endpoint + " to remote Connect device");
        }
    }
    return OutboundForwardOutcome{.intercepted = true, .ok = ok};
}

void ContextPlayerImpl::submit_command_async(
        std::string method,
        std::vector<uint8_t> payload,
        AsyncCommandCallback on_complete) {
    post_actor_task(
        [this,
         method = std::move(method),
         payload = std::move(payload),
         on_complete = std::move(on_complete)]() mutable {
            EsperantoCommandResult res =
                handle_command_actor(method, payload.data(), payload.size());
            if (on_complete) {
                on_complete(std::move(res));
            }
        },
        [on_complete]() {
            if (on_complete) {
                EsperantoCommandResult cancelled;
                cancelled.ok = false;
                cancelled.command_accepted = false;
                cancelled.error_message = "CONTEXT_PLAYER_DESTROYED";
                on_complete(std::move(cancelled));
            }
        });
}

EsperantoCommandResult ContextPlayerImpl::handle_command_with_result(
        const std::string& method,
        const uint8_t* payload,
        size_t payload_len) {
    EsperantoCommandResult out;
    std::vector<uint8_t> payload_copy;
    if (payload != nullptr && payload_len > 0) {
        payload_copy.assign(payload, payload + payload_len);
    }
    run_on_actor_sync([this, &method, &payload_copy, &out]() {
        out = handle_command_actor(
            method,
            payload_copy.empty() ? nullptr : payload_copy.data(),
            payload_copy.size());
    });
    return out;
}

bool ContextPlayerImpl::handle_command(
        const std::string& method,
        const uint8_t* payload,
        size_t payload_len) {
    const EsperantoCommandResult res =
        handle_command_with_result(method, payload, payload_len);
    return res.command_accepted;
}

void ContextPlayerImpl::notify_becoming_noisy() {
    run_on_actor_sync([this]() {
        bool should_pause_local = false;
        {
            std::lock_guard<std::mutex> lock(mutex_);
            should_pause_local =
                (origin_ == PlaybackOrigin::kLocal) &&
                is_phase_playing(playback_phase_);
        }
        if (should_pause_local) {
            std::string reason;
            (void)pause_actor(reason);
        }
    });
}

EsperantoCommandResult ContextPlayerImpl::handle_command_actor(
        const std::string& method,
        const uint8_t* payload,
        size_t payload_len) {
    std::string method_name = method;
    const auto slash = method_name.rfind('/');
    if (slash != std::string::npos) {
        method_name = method_name.substr(slash + 1);
    } else {
        const auto dot = method_name.rfind('.');
        if (dot != std::string::npos) {
            method_name = method_name.substr(dot + 1);
        }
    }

    const OutboundForwardOutcome remote_outcome =
        try_forward_remote_command(method_name, payload, payload_len);
    if (remote_outcome.intercepted) {
        if (method_name == "PreparePlay") {
            if (remote_outcome.ok) {
                return make_session_response_result("remote");
            }
            EsperantoCommandResult fail;
            fail.ok = false;
            fail.command_accepted = false;
            std::lock_guard<std::mutex> lock(mutex_);
            fail.error_message =
                last_error_.empty() ? "REMOTE_COMMAND_FAILED" : last_error_;
            return fail;
        }
        if (remote_outcome.ok) {
            return make_response_result(true, EsperantoResponseError::Ok, "");
        }
        std::string err_msg;
        {
            std::lock_guard<std::mutex> lock(mutex_);
            err_msg = last_error_;
        }
        if (err_msg == "NOT_PLAYING_LOCALLY") {
            return make_response_result(
                false, EsperantoResponseError::Ignoring, "not_playing_locally");
        }
        return make_response_result(
            false,
            EsperantoResponseError::Failed,
            err_msg.empty() ? "REMOTE_COMMAND_FAILED" : err_msg);
    }

    if (method_name == "Play") {
        const bool ok = play_actor(payload, payload_len);
        std::string reason;
        if (!ok) {
            std::lock_guard<std::mutex> lock(mutex_);
            reason = last_error_;
        }
        return make_response_result(
            ok,
            ok ? EsperantoResponseError::Ok : EsperantoResponseError::Failed,
            ok ? std::string{} : (reason.empty() ? "PLAY_FAILED" : reason));
    }
    if (method_name == "Pause") {
        std::string reason;
        const EsperantoResponseError err = pause_actor(reason);
        return make_response_result(err == EsperantoResponseError::Ok, err, reason);
    }
    if (method_name == "Resume") {
        std::string reason;
        const bool ok = resume_actor(reason);
        return make_response_result(
            ok,
            ok ? EsperantoResponseError::Ok : EsperantoResponseError::Failed,
            reason);
    }
    if (method_name == "SeekTo") {
        std::string reason;
        const bool ok = seek_to_payload_actor(payload, payload_len, reason);
        return make_response_result(
            ok,
            ok ? EsperantoResponseError::Ok : EsperantoResponseError::Failed,
            reason);
    }
    if (method_name == "SkipNext") {
        DecodedSkipNextRequest req;
        if (payload && payload_len > 0 && !decode_skip_next_request_full(payload, payload_len, req)) {
            LOGW("ContextPlayerImpl.skipNext: failed to decode payload len=%zu", payload_len);
        }
        std::string reason;
        const EsperantoResponseError err =
            skip_next_impl_actor(req.options.override_restrictions, req.target_track, reason);
        return make_response_result(err == EsperantoResponseError::Ok, err, reason);
    }
    if (method_name == "SkipPrev") {
        DecodedSkipPrevRequest req;
        if (payload && payload_len > 0 && !decode_skip_prev_request_full(payload, payload_len, req)) {
            LOGW("ContextPlayerImpl.skipPrev: failed to decode payload len=%zu", payload_len);
        }
        std::string reason;
        const EsperantoResponseError err = skip_prev_impl_actor(
            req.options.override_restrictions, req.allow_seeking, req.target_track, reason);
        return make_response_result(err == EsperantoResponseError::Ok, err, reason);
    }
    if (method_name == "SetOptions") {
        const bool ok = set_options_actor(payload, payload_len);
        return make_response_result(
            ok,
            ok ? EsperantoResponseError::Ok : EsperantoResponseError::Failed,
            ok ? std::string{} : "INVALID_SET_OPTIONS_REQUEST");
    }
    if (method_name == "SetShufflingContext") {
        DecodedBoolCommandRequest req;
        if (!decode_bool_command_request(payload, payload_len, req)) {
            return make_response_result(
                false, EsperantoResponseError::Failed, "INVALID_SET_SHUFFLING_REQUEST");
        }
        set_shuffling_context_actor(req.value);
        return make_response_result(true, EsperantoResponseError::Ok, "");
    }
    if (method_name == "SetRepeatingContext") {
        DecodedBoolCommandRequest req;
        if (!decode_bool_command_request(payload, payload_len, req)) {
            return make_response_result(
                false, EsperantoResponseError::Failed, "INVALID_SET_REPEATING_CONTEXT_REQUEST");
        }
        set_repeating_context_actor(req.value);
        return make_response_result(true, EsperantoResponseError::Ok, "");
    }
    if (method_name == "SetRepeatingTrack") {
        DecodedBoolCommandRequest req;
        if (!decode_bool_command_request(payload, payload_len, req)) {
            return make_response_result(
                false, EsperantoResponseError::Failed, "INVALID_SET_REPEATING_TRACK_REQUEST");
        }
        set_repeating_track_actor(req.value);
        return make_response_result(true, EsperantoResponseError::Ok, "");
    }
    if (method_name == "AddToQueue") {
        std::string reason;
        const EsperantoResponseError err = add_to_queue_actor(payload, payload_len, reason);
        return make_response_result(err == EsperantoResponseError::Ok, err, reason);
    }
    if (method_name == "SetQueue") {
        std::string reason;
        const EsperantoResponseError err = set_queue_actor(payload, payload_len, reason);
        return make_response_result(err == EsperantoResponseError::Ok, err, reason);
    }
    if (method_name == "PlayAsNextInQueue") {
        std::string reason;
        const EsperantoResponseError err = play_as_next_in_queue_actor(payload, payload_len, reason);
        return make_response_result(err == EsperantoResponseError::Ok, err, reason);
    }
    if (method_name == "Stop") {
        std::string reason;
        const EsperantoResponseError err = stop_actor(reason);
        return make_response_result(err == EsperantoResponseError::Ok, err, reason);
    }
    if (method_name == "PreparePlay") {
        const bool ok = prepare_play_actor(payload, payload_len);
        if (!ok) {
            EsperantoCommandResult fail;
            fail.ok = false;
            fail.command_accepted = false;
            std::lock_guard<std::mutex> lock(mutex_);
            fail.error_message =
                last_error_.empty() ? "INVALID_PREPARE_PLAY_REQUEST" : last_error_;
            return fail;
        }
        std::string sid;
        {
            std::lock_guard<std::mutex> lock(mutex_);
            sid = session_id_;
        }
        return make_session_response_result(sid);
    }
    if (method_name == "PlayPrepared") {
        std::string reason;
        const EsperantoResponseError err = play_prepared_actor(payload, payload_len, reason);
        return make_response_result(err == EsperantoResponseError::Ok, err, reason);
    }
    if (method_name == "UpdateContext") {
        const bool ok = update_context_actor(payload, payload_len);
        return make_response_result(
            ok,
            ok ? EsperantoResponseError::Ok : EsperantoResponseError::Failed,
            ok ? std::string{} : "INVALID_UPDATE_CONTEXT_REQUEST");
    }
    if (method_name == "UpdateTrack") {
        const bool ok = update_track_actor(payload, payload_len);
        return make_response_result(
            ok,
            ok ? EsperantoResponseError::Ok : EsperantoResponseError::Failed,
            ok ? std::string{} : "INVALID_UPDATE_TRACK_REQUEST");
    }
    if (method_name == "UpdatePage") {
        const bool ok = update_page_actor(payload, payload_len);
        return make_response_result(
            ok,
            ok ? EsperantoResponseError::Ok : EsperantoResponseError::Failed,
            ok ? std::string{} : "INVALID_UPDATE_PAGE_REQUEST");
    }
    if (method_name == "UpdateViewUri") {
        const bool ok = update_view_uri_actor(payload, payload_len);
        return make_response_result(
            ok,
            ok ? EsperantoResponseError::Ok : EsperantoResponseError::Failed,
            ok ? std::string{} : "INVALID_UPDATE_VIEW_URI_REQUEST");
    }
    if (method_name == "Signal") {
        const bool ok = signal_actor(payload, payload_len);
        std::string reason;
        if (!ok) {
            std::lock_guard<std::mutex> lock(mutex_);
            reason = last_error_.empty() ? "SIGNAL_NOT_AVAILABLE" : last_error_;
        }
        return make_response_result(
            ok,
            ok ? EsperantoResponseError::Ok : EsperantoResponseError::Failed,
            reason);
    }
    if (method_name == "SetSleepTimer") {
        const bool ok = set_sleep_timer_actor(payload, payload_len);
        return make_response_result(
            ok,
            ok ? EsperantoResponseError::Ok : EsperantoResponseError::Failed,
            ok ? std::string{} : "INVALID_SLEEP_TIMER_REQUEST");
    }
    if (method_name == "DeleteSession") {
        const bool ok = delete_session_actor(payload, payload_len);
        return make_response_result(
            ok,
            ok ? EsperantoResponseError::Ok : EsperantoResponseError::Failed,
            ok ? std::string{} : "INVALID_DELETE_SESSION_REQUEST");
    }
    if (method_name == "GetState") {
        const TrackPlayerSnapshot snap = snapshot_track_player_unlocked();
        StateChangedCallback sc_cb;
        std::vector<uint8_t> sc_bytes;
        {
            std::lock_guard<std::mutex> lock(mutex_);
            emit_state_locked(true, &snap);
            sc_cb = state_changed_callback_;
            sc_bytes = cached_state_bytes_;
        }
        if (sc_cb && !sc_bytes.empty()) sc_cb(sc_bytes.data(), sc_bytes.size());
        EsperantoCommandResult res;
        res.ok = true;
        res.command_accepted = true;
        res.payload = std::move(sc_bytes);
        return res;
    }
    if (method_name == "GetQueue") {
        QueueChangedCallback qc_cb;
        std::vector<uint8_t> qc_bytes;
        {
            std::lock_guard<std::mutex> lock(mutex_);
            emit_queue_locked();
            qc_cb = queue_changed_callback_;
            qc_bytes = cached_queue_bytes_;
        }
        if (qc_cb && !qc_bytes.empty()) qc_cb(qc_bytes.data(), qc_bytes.size());
        EsperantoCommandResult res;
        res.ok = true;
        res.command_accepted = true;
        res.payload = std::move(qc_bytes);
        return res;
    }
    if (method_name == "GetError") {
        return make_response_result(true, EsperantoResponseError::Ok, get_error());
    }

    LOGW("ContextPlayer: unhandled command method=%s", method.c_str());
    {
        std::lock_guard<std::mutex> lock(mutex_);
        last_error_ = "UNHANDLED_METHOD";
    }
    return make_response_result(false, EsperantoResponseError::Failed, "UNHANDLED_METHOD");
}

bool ContextPlayerImpl::play(const uint8_t* payload, size_t len) {
    bool ok = false;
    std::vector<uint8_t> copy;
    if (payload && len > 0) copy.assign(payload, payload + len);
    run_on_actor_sync([this, &copy, &ok]() {
        ok = play_actor(copy.empty() ? nullptr : copy.data(), copy.size());
    });
    return ok;
}

bool ContextPlayerImpl::play_actor(const uint8_t* payload, size_t len) {
    if (!payload || len == 0) {
        bool has_cur = false;
        bool paused = false;
        {
            std::lock_guard<std::mutex> lock(mutex_);
            has_cur = current_track_.has_value();
            paused = is_phase_paused(playback_phase_);
        }
        if (paused && has_cur) {
            std::string reason;
            return resume_actor(reason);
        }
        return false;
    }

    DecodedPreparePlay parsed;
    if (!parse_prepare_play_request(payload, len, parsed)) {
        LOGE("ContextPlayerImpl.play: failed to parse PlayRequest wire format");
        std::lock_guard<std::mutex> lock(mutex_);
        last_error_ = "INVALID_PLAY_REQUEST";
        return false;
    }

    const int64_t seek_to_ms = parsed.seek_to_ms.has_value()
                                   ? std::max<int64_t>(0, *parsed.seek_to_ms)
                                   : 0;
    const bool start_paused = parsed.initially_paused.value_or(false);

    std::shared_ptr<rendering::TrackPlayer> tp;
    std::shared_ptr<rendering::CosmosTrackPlayer> cosmos;
    std::optional<rendering::VideoStartContext> video_start_ctx;
    context_view::Entry track_to_play;
    bool should_stop_player = false;
    std::optional<double> updated_speed;
    uint64_t cmd_seq = 0;
    StateChangedCallback sc_cb;
    QueueChangedCallback qc_cb;
    std::vector<uint8_t> sc_bytes, qc_bytes;
    ConnectDispatchBundle connect_bundle;
    std::vector<PendingMetadataRequest> pending_metadata;

    {
        std::lock_guard<std::mutex> lock(mutex_);
        transition_to_local_locked();
        last_error_.clear();

        context_uri_ = parsed.context_uri;
        context_url_ = parsed.context_url;
        context_metadata_ = parsed.context_metadata;
        play_origin_ = parsed.play_origin;
        session_id_ = !parsed.session_id.empty() ? parsed.session_id : generate_session_id_base62();
        session_interaction_id_ = !parsed.logging_params.interaction_ids.empty()
                                      ? parsed.logging_params.interaction_ids.front()
                                      : generate_uuid_v4();
        session_page_instance_id_ = !parsed.logging_params.page_instance_ids.empty()
                                        ? parsed.logging_params.page_instance_ids.front()
                                        : generate_uuid_v4();

        if (parsed.overrides.shuffling_context.has_value()) {
            shuffling_ = *parsed.overrides.shuffling_context;
        }
        apply_repeat_overrides_locked(
            parsed.overrides.repeating_context,
            parsed.overrides.repeating_track);
        if (parsed.overrides.playback_speed.has_value() && *parsed.overrides.playback_speed > 0.0) {
            playback_speed_ = *parsed.overrides.playback_speed;
            updated_speed = playback_speed_;
        } else if (parsed.play_options.playback_speed.has_value() &&
                   *parsed.play_options.playback_speed > 0.0) {
            playback_speed_ = *parsed.play_options.playback_speed;
            updated_speed = playback_speed_;
        }
        for (const auto& [mk, mv] : parsed.overrides.modes) {
            modes_[mk] = mv;
        }

        const int32_t initial_index = resolve_initial_track_index(
            parsed.tracks,
            parsed.skip_to.track_uid,
            parsed.skip_to.track_uri,
            parsed.skip_to.page_index,
            parsed.skip_to.track_index,
            parsed.page_track_offsets);

        if (!shuffling_) {
            context_processor_.set_shuffling(false);
        }
        context_processor_.set_context(
            parsed.context_uri,
            parsed.page_url,
            parsed.tracks,
            parsed.next_page_url,
            initial_index);
        context_processor_.set_shuffling(shuffling_);
        bump_queue_revision_locked();

        if (const auto resolved_cur = context_processor_.get_current_track();
            resolved_cur.has_value() && !resolved_cur->uri.empty()) {
            begin_track_transition_locked(
                *resolved_cur,
                start_paused ? SessionPlaybackPhase::Paused
                             : SessionPlaybackPhase::BufferingPlay);
            position_ms_ = seek_to_ms;
            decorate_local_queue_locked(pending_metadata);
            classify_and_stamp_track_locked(*current_track_);
            LOGI("ContextPlayerImpl.play: context_uri=%s playing uri=%s uid=%s",
                 context_uri_.c_str(),
                 current_track_->uri.c_str(),
                 current_track_->uid.c_str());
            track_to_play = *current_track_;
            tp = track_player_;
            cosmos = cosmos_track_player_;
            video_start_ctx = build_video_start_context_locked(track_to_play);
            cmd_seq = ++command_seq_;
        } else {
            current_track_.reset();
            explicit_prev_tracks_.reset();
            playback_id_.clear();
            playback_phase_ = SessionPlaybackPhase::Idle;
            position_ms_ = 0;
            duration_ms_ = 0;
            decorate_local_queue_locked(pending_metadata);
            tp = track_player_;
            should_stop_player = true;
            cmd_seq = ++command_seq_;
        }

        emit_state_locked(false);
        emit_queue_locked();
        sc_cb = state_changed_callback_;
        qc_cb = queue_changed_callback_;
        sc_bytes = cached_state_bytes_;
        qc_bytes = cached_queue_bytes_;
        capture_connect_dispatch_locked(connect_bundle);
    }

    dispatch_metadata_requests(pending_metadata);

    if (tp && should_stop_player) {
        tp->setCommandSequence(cmd_seq);
        tp->stop(rendering::StopReason::ContextEnded);
    }
    if (sc_cb && !sc_bytes.empty()) sc_cb(sc_bytes.data(), sc_bytes.size());
    if (qc_cb && !qc_bytes.empty()) qc_cb(qc_bytes.data(), qc_bytes.size());
    dispatch_connect_listeners(connect_bundle);
    if (tp && !should_stop_player && !track_to_play.uri.empty()) {
        tp->setCommandSequence(cmd_seq);
        if (updated_speed.has_value()) {
            tp->setPlaybackSpeed(*updated_speed);
        }
        if (cosmos && video_start_ctx.has_value()) {
            cosmos->setNextStartContext(std::move(*video_start_ctx));
        }
        tp->start(track_to_play, rendering::StartReason::PlayCommand, seek_to_ms, start_paused);
    }
    return true;
}

bool ContextPlayerImpl::pause() {
    EsperantoResponseError err = EsperantoResponseError::Failed;
    run_on_actor_sync([this, &err]() {
        std::string reason;
        err = pause_actor(reason);
    });
    return err == EsperantoResponseError::Ok;
}

EsperantoResponseError ContextPlayerImpl::pause_actor(std::string& out_reason) {
    const TrackPlayerSnapshot snap = snapshot_track_player_unlocked();
    std::shared_ptr<rendering::TrackPlayer> tp;
    uint64_t cmd_seq = 0;
    bool is_remote_mirrored = false;
    {
        std::lock_guard<std::mutex> lock(mutex_);
        if (origin_ == PlaybackOrigin::kRemoteMirrored) {
            is_remote_mirrored = true;
            tp = track_player_;
            cmd_seq = ++command_seq_;
        } else {
            transition_to_local_locked();
            tp = track_player_;
            cmd_seq = ++command_seq_;
        }
    }
    if (is_remote_mirrored) {
        if (tp) {
            tp->setCommandSequence(cmd_seq);
            tp->pause();
        }
        {
            std::lock_guard<std::mutex> lock(mutex_);
            if (is_phase_playing(playback_phase_) ||
                playback_phase_ == SessionPlaybackPhase::BufferingPaused) {
                playback_phase_ = SessionPlaybackPhase::Paused;
            }
        }
        out_reason = "not_playing_locally";
        PLAYER_REMOTE_LOGI("pause(): ignoring while origin=kRemoteMirrored (not_playing_locally)");
        return EsperantoResponseError::Ignoring;
    }

    if (tp) {
        tp->setCommandSequence(cmd_seq);
        tp->pause();
    }
    const int64_t post_pause_pos = tp ? tp->getPosition() : snap.state.position_ms;

    StateChangedCallback sc_cb;
    std::vector<uint8_t> sc_bytes;
    ConnectDispatchBundle connect_bundle;
    {
        std::lock_guard<std::mutex> lock(mutex_);
        LOGI("ContextPlayer RoutingTrackPlayer: PauseOrAwaitPause active");
        playback_phase_ = SessionPlaybackPhase::Paused;
        if (post_pause_pos >= 0) {
            position_ms_ = post_pause_pos;
        }
        emit_state_locked(false, &snap);
        sc_cb = state_changed_callback_;
        sc_bytes = cached_state_bytes_;
        capture_connect_dispatch_locked(connect_bundle);
    }
    if (sc_cb && !sc_bytes.empty()) sc_cb(sc_bytes.data(), sc_bytes.size());
    dispatch_connect_listeners(connect_bundle);
    return EsperantoResponseError::Ok;
}

bool ContextPlayerImpl::resume() {
    bool ok = false;
    run_on_actor_sync([this, &ok]() {
        std::string reason;
        ok = resume_actor(reason);
    });
    return ok;
}

bool ContextPlayerImpl::resume_actor(std::string& out_reason) {
    const TrackPlayerSnapshot snap = snapshot_track_player_unlocked();
    std::shared_ptr<rendering::TrackPlayer> tp;
    std::shared_ptr<rendering::CosmosTrackPlayer> cosmos;
    std::optional<rendering::VideoStartContext> video_start_ctx;
    std::optional<context_view::Entry> fallback_track;
    int64_t resume_pos = 0;
    double speed_to_apply = 1.0;
    uint64_t cmd_seq = 0;
    StateChangedCallback sc_cb;
    std::vector<uint8_t> sc_bytes;
    ConnectDispatchBundle connect_bundle;
    {
        std::lock_guard<std::mutex> lock(mutex_);
        transition_to_local_locked();
        if (!current_track_.has_value()) {
            out_reason = "NO_CURRENT_TRACK";
            last_error_ = out_reason;
            return false;
        }
        tp = track_player_;
        cosmos = cosmos_track_player_;
        classify_and_stamp_track_locked(*current_track_);
        fallback_track = current_track_;
        video_start_ctx = build_video_start_context_locked(*current_track_);
        if (snap.has_track && snap.track->uri == current_track_->uri && snap.state.position_ms >= 0) {
            position_ms_ = snap.state.position_ms;
        }
        if (position_ms_ < 0) {
            position_ms_ = 0;
        }
        resume_pos = position_ms_;
        speed_to_apply = playback_speed_;
        LOGI("ContextPlayer RoutingTrackPlayer: PauseOrAwaitPause not active");
        // Keep BufferingPlay until TrackPlayer confirms Playing to avoid optimistic progress drift.
        playback_phase_ = SessionPlaybackPhase::BufferingPlay;
        cmd_seq = ++command_seq_;
        emit_state_locked(false, &snap);
        sc_cb = state_changed_callback_;
        sc_bytes = cached_state_bytes_;
        capture_connect_dispatch_locked(connect_bundle);
    }

    if (sc_cb && !sc_bytes.empty()) sc_cb(sc_bytes.data(), sc_bytes.size());
    dispatch_connect_listeners(connect_bundle);
    bool resumed_ok = false;
    if (tp) {
        tp->setCommandSequence(cmd_seq);
        tp->setPlaybackSpeed(speed_to_apply);
        const bool needs_start =
            !snap.has_track ||
            (fallback_track.has_value() && snap.track->uri != fallback_track->uri) ||
            snap.state.phase == rendering::TrackPlayerPhase::Idle ||
            snap.state.phase == rendering::TrackPlayerPhase::Faulted;
        if (needs_start && fallback_track.has_value()) {
            if (cosmos && video_start_ctx.has_value()) {
                cosmos->setNextStartContext(std::move(*video_start_ctx));
            }
            resumed_ok = tp->start(
                *fallback_track, rendering::StartReason::PlayCommand, resume_pos, false);
        } else {
            resumed_ok = tp->resume();
            if (!resumed_ok && fallback_track.has_value()) {
                if (cosmos && video_start_ctx.has_value()) {
                    cosmos->setNextStartContext(std::move(*video_start_ctx));
                }
                resumed_ok = tp->start(
                    *fallback_track, rendering::StartReason::PlayCommand, resume_pos, false);
            }
        }
    }
    if (!resumed_ok) {
        bool revert_to_paused = false;
        StateChangedCallback fail_cb;
        std::vector<uint8_t> fail_bytes;
        ConnectDispatchBundle fail_bundle;
        {
            std::lock_guard<std::mutex> lock(mutex_);
            if (playback_phase_ == SessionPlaybackPhase::BufferingPlay &&
                command_seq_ == cmd_seq) {
                playback_phase_ = SessionPlaybackPhase::Paused;
                emit_state_locked(false);
                fail_cb = state_changed_callback_;
                fail_bytes = cached_state_bytes_;
                capture_connect_dispatch_locked(fail_bundle);
                revert_to_paused = true;
            }
        }
        if (revert_to_paused) {
            if (fail_cb && !fail_bytes.empty()) fail_cb(fail_bytes.data(), fail_bytes.size());
            dispatch_connect_listeners(fail_bundle);
        }
    }
    return true;
}

bool ContextPlayerImpl::seek_to(int64_t position_ms) {
    bool ok = false;
    run_on_actor_sync([this, position_ms, &ok]() {
        ok = seek_to_actor(position_ms);
    });
    return ok;
}

bool ContextPlayerImpl::seek_to_actor(int64_t position_ms) {
    if (position_ms < 0) {
        position_ms = 0;
    }

    const TrackPlayerSnapshot snap = snapshot_track_player_unlocked();
    std::shared_ptr<rendering::TrackPlayer> tp;
    uint64_t cmd_seq = 0;
    StateChangedCallback sc_cb;
    std::vector<uint8_t> sc_bytes;
    ConnectDispatchBundle connect_bundle;
    {
        std::lock_guard<std::mutex> lock(mutex_);
        transition_to_local_locked();
        if (!current_track_.has_value()) {
            last_error_ = "NO_CURRENT_TRACK";
            return false;
        }
        tp = track_player_;
        LOGI("ContextPlayer RoutingTrackPlayer: Seeking to %lld ms", static_cast<long long>(position_ms));
        position_ms_ = position_ms;
        cmd_seq = ++command_seq_;
        emit_state_locked(false, &snap);
        sc_cb = state_changed_callback_;
        sc_bytes = cached_state_bytes_;
        capture_connect_dispatch_locked(connect_bundle);
    }
    if (sc_cb && !sc_bytes.empty()) sc_cb(sc_bytes.data(), sc_bytes.size());
    dispatch_connect_listeners(connect_bundle);
    if (tp) {
        tp->setCommandSequence(cmd_seq);
        tp->seek(position_ms, rendering::SeekOrigin::User);
    }
    return true;
}

bool ContextPlayerImpl::seek_to(const uint8_t* payload, size_t len) {
    bool ok = false;
    std::vector<uint8_t> copy;
    if (payload && len > 0) copy.assign(payload, payload + len);
    run_on_actor_sync([this, &copy, &ok]() {
        std::string reason;
        ok = seek_to_payload_actor(
            copy.empty() ? nullptr : copy.data(), copy.size(), reason);
    });
    return ok;
}

bool ContextPlayerImpl::seek_to_payload_actor(
    const uint8_t* payload, size_t len, std::string& out_reason) {
    int64_t pos = 0;
    if (payload && len > 0) {
        DecodedSeekToRequest req;
        if (!decode_seek_to_request_full(payload, len, req) || !req.has_position) {
            out_reason = "INVALID_SEEK_TO_REQUEST";
            std::lock_guard<std::mutex> lock(mutex_);
            last_error_ = out_reason;
            return false;
        }
        if (req.relative.has_value() && *req.relative == 1) {
            const TrackPlayerSnapshot snap = snapshot_track_player_unlocked();
            std::lock_guard<std::mutex> lock(mutex_);
            const int64_t base =
                (snap.has_track && current_track_.has_value() &&
                 snap.track->uri == current_track_->uri && snap.state.position_ms >= 0)
                    ? snap.state.position_ms
                    : position_ms_;
            pos = std::max<int64_t>(0, base + req.position_ms);
        } else if (req.relative.has_value() && *req.relative == 2) {
            std::lock_guard<std::mutex> lock(mutex_);
            pos = std::max<int64_t>(0, duration_ms_ + req.position_ms);
        } else {
            pos = req.position_ms;
        }
    }
    const bool ok = seek_to_actor(pos);
    if (!ok) {
        std::lock_guard<std::mutex> lock(mutex_);
        out_reason = last_error_.empty() ? "SEEK_FAILED" : last_error_;
    }
    return ok;
}

bool ContextPlayerImpl::skip_next_impl(
        bool override_restrictions,
        const context_view::Entry& target_track) {
    EsperantoResponseError err = EsperantoResponseError::Failed;
    run_on_actor_sync([this, override_restrictions, &target_track, &err]() {
        std::string reason;
        err = skip_next_impl_actor(override_restrictions, target_track, reason);
    });
    return err == EsperantoResponseError::Ok;
}

EsperantoResponseError ContextPlayerImpl::skip_next_impl_actor(
        bool override_restrictions,
        const context_view::Entry& target_track,
        std::string& out_reason) {
    std::shared_ptr<rendering::TrackPlayer> tp;
    std::shared_ptr<rendering::CosmosTrackPlayer> cosmos;
    std::optional<rendering::VideoStartContext> video_start_ctx;
    context_view::Entry next_track;
    bool should_play = false;
    bool should_stop_context = false;
    uint64_t cmd_seq = 0;
    StateChangedCallback sc_cb;
    QueueChangedCallback qc_cb;
    ErrorCallback err_cb;
    std::vector<uint8_t> sc_bytes, qc_bytes;
    ConnectDispatchBundle connect_bundle;
    std::vector<PendingMetadataRequest> pending_metadata;

    {
        std::lock_guard<std::mutex> lock(mutex_);
        transition_to_local_locked();
        if (!override_restrictions && !restrictions_engine_.get_custom_disallow_skipping_next().empty()) {
            LOGW("ContextPlayer: SkipNext restricted by custom policy");
            last_error_ = "SKIP_TO_NEXT_RESTRICTED";
            out_reason = join_reasons(restrictions_engine_.get_custom_disallow_skipping_next());
            if (out_reason.empty()) out_reason = "SKIP_TO_NEXT_RESTRICTED";
            err_cb = error_callback_;
        } else {
            LOGI("ContextPlayer RoutingTrackPlayer: pause/stop player while advancing");
            tp = track_player_;

            if (current_track_.has_value()) {
                LOGI("advanced_past_track: %s", current_track_->uri.c_str());
            }

            bool handled_target = false;
            if (!target_track.uri.empty() || !target_track.uid.empty()) {
                bool found_in_user_queue = false;
                auto it = user_queue_.end();

                if (!target_track.uid.empty()) {
                    if (target_track.provider != "context") {
                        it = std::find_if(user_queue_.begin(), user_queue_.end(), [&](const context_view::Entry& e) {
                            return e.uid == target_track.uid;
                        });
                        found_in_user_queue = (it != user_queue_.end());
                    }
                } else if (!target_track.uri.empty() &&
                           (target_track.provider == "queue" || target_track.provider.empty())) {
                    it = std::find_if(user_queue_.begin(), user_queue_.end(), [&](const context_view::Entry& e) {
                        return e.uri == target_track.uri;
                    });
                    found_in_user_queue = (it != user_queue_.end());
                }

                if (found_in_user_queue) {
                    const context_view::Entry selected = *it;
                    user_queue_.erase(user_queue_.begin(), it + 1);
                    bump_queue_revision_locked();
                    begin_track_transition_locked(selected, SessionPlaybackPhase::BufferingPlay);
                    decorate_local_queue_locked(pending_metadata);
                    next_track = *current_track_;
                    should_play = true;
                    handled_target = true;
                } else {
                    bool found = false;
                    if (!target_track.uid.empty()) {
                        found = context_processor_.skip_to_uid(target_track.uid);
                    }
                    if (!found && !target_track.uri.empty() && target_track.provider != "queue") {
                        found = context_processor_.skip_to_uri(target_track.uri);
                    }
                    if (found) {
                        auto track = context_processor_.get_current_track();
                        if (track.has_value()) {
                            bump_queue_revision_locked();
                            begin_track_transition_locked(*track, SessionPlaybackPhase::BufferingPlay);
                            decorate_local_queue_locked(pending_metadata);
                            next_track = *current_track_;
                            should_play = true;
                            handled_target = true;
                        }
                    }
                }
            }

            if (!handled_target) {
                if (!user_queue_.empty()) {
                    const context_view::Entry queued_front = user_queue_.front();
                    user_queue_.erase(user_queue_.begin());
                    bump_queue_revision_locked();
                    begin_track_transition_locked(queued_front, SessionPlaybackPhase::BufferingPlay);
                    decorate_local_queue_locked(pending_metadata);
                    next_track = *current_track_;
                    should_play = true;
                    LOGI("preroll_track_advance to user queue track: %s", next_track.uri.c_str());
                } else {
                    bool advanced = context_processor_.skip_next();
                    if (!advanced && repeat_mode_ != SessionRepeatMode::Off) {
                        advanced = context_processor_.skip_to_index(0);
                    }
                    if (advanced) {
                        auto track = context_processor_.get_current_track();
                        if (track.has_value()) {
                            bump_queue_revision_locked();
                            begin_track_transition_locked(*track, SessionPlaybackPhase::BufferingPlay);
                            decorate_local_queue_locked(pending_metadata);
                            next_track = *current_track_;
                            should_play = true;
                            LOGI("preroll_track_advance to context track: %s", next_track.uri.c_str());
                        }
                    } else {
                        if (!context_processor_.get_current_track().has_value()) {
                            current_track_.reset();
                            playback_id_.clear();
                            duration_ms_ = 0;
                        }
                        bump_queue_revision_locked();
                        playback_phase_ = SessionPlaybackPhase::Idle;
                        position_ms_ = 0;
                        should_stop_context = true;
                    }
                }
            }

            if (should_play && current_track_.has_value()) {
                classify_and_stamp_track_locked(*current_track_);
                next_track = *current_track_;
                cosmos = cosmos_track_player_;
                video_start_ctx = build_video_start_context_locked(next_track);
            }

            if (tp && (should_play || should_stop_context)) {
                cmd_seq = ++command_seq_;
            }
            emit_state_locked(false);
            emit_queue_locked();
            sc_cb = state_changed_callback_;
            qc_cb = queue_changed_callback_;
            sc_bytes = cached_state_bytes_;
            qc_bytes = cached_queue_bytes_;
            capture_connect_dispatch_locked(connect_bundle);
        }
    }

    dispatch_metadata_requests(pending_metadata);

    if (err_cb) {
        err_cb("SKIP_TO_NEXT_RESTRICTED", "Skipping to next track is restricted");
        return EsperantoResponseError::Restricted;
    }

    if (sc_cb && !sc_bytes.empty()) sc_cb(sc_bytes.data(), sc_bytes.size());
    if (qc_cb && !qc_bytes.empty()) qc_cb(qc_bytes.data(), qc_bytes.size());
    dispatch_connect_listeners(connect_bundle);
    if (tp) {
        tp->setCommandSequence(cmd_seq);
        if (should_play) {
            if (cosmos && video_start_ctx.has_value()) {
                cosmos->setNextStartContext(std::move(*video_start_ctx));
            }
            tp->start(next_track, rendering::StartReason::SkipNext, 0, false);
        } else if (should_stop_context) {
            tp->stop(rendering::StopReason::ContextEnded);
        }
    }
    if (!should_play && !should_stop_context) {
        out_reason = "NO_NEXT_TRACK";
        return EsperantoResponseError::Failed;
    }
    return EsperantoResponseError::Ok;
}

bool ContextPlayerImpl::skip_next(const uint8_t* payload, size_t len) {
    DecodedSkipNextRequest req;
    if (payload && len > 0) {
        LOGI("ContextPlayerImpl.skipNext: payload_len=%zu", len);
        if (!decode_skip_next_request_full(payload, len, req)) {
            LOGW("ContextPlayerImpl.skipNext: failed to decode payload len=%zu", len);
        }
    }
    return skip_next_impl(req.options.override_restrictions, req.target_track);
}

bool ContextPlayerImpl::skip_prev_impl(
        bool override_restrictions,
        bool allow_seeking,
        const context_view::Entry& target_track) {
    EsperantoResponseError err = EsperantoResponseError::Failed;
    run_on_actor_sync([this, override_restrictions, allow_seeking, &target_track, &err]() {
        std::string reason;
        err = skip_prev_impl_actor(
            override_restrictions, allow_seeking, target_track, reason);
    });
    return err == EsperantoResponseError::Ok;
}

EsperantoResponseError ContextPlayerImpl::skip_prev_impl_actor(
        bool override_restrictions,
        bool allow_seeking,
        const context_view::Entry& target_track,
        std::string& out_reason) {
    const TrackPlayerSnapshot snap = snapshot_track_player_unlocked();
    std::shared_ptr<rendering::TrackPlayer> tp;
    std::shared_ptr<rendering::CosmosTrackPlayer> cosmos;
    std::optional<rendering::VideoStartContext> video_start_ctx;
    context_view::Entry prev_track;
    bool should_play = false;
    bool should_seek_zero = false;
    uint64_t cmd_seq = 0;
    StateChangedCallback sc_cb;
    QueueChangedCallback qc_cb;
    ErrorCallback err_cb;
    std::vector<uint8_t> sc_bytes, qc_bytes;
    ConnectDispatchBundle connect_bundle;
    std::vector<PendingMetadataRequest> pending_metadata;

    bool restart_track_only = false;
    {
        std::lock_guard<std::mutex> lock(mutex_);
        transition_to_local_locked();
        if (!override_restrictions && !restrictions_engine_.get_custom_disallow_skipping_prev().empty()) {
            LOGW("ContextPlayer: SkipPrev restricted by custom policy");
            last_error_ = "SKIP_TO_PREV_RESTRICTED";
            out_reason = join_reasons(restrictions_engine_.get_custom_disallow_skipping_prev());
            if (out_reason.empty()) out_reason = "SKIP_TO_PREV_RESTRICTED";
            err_cb = error_callback_;
        } else {
            tp = track_player_;
            const bool has_explicit_target =
                !target_track.uid.empty() || !target_track.uri.empty();
            const int64_t current_pos =
                (snap.has_track && current_track_.has_value() &&
                 snap.track->uri == current_track_->uri && snap.state.position_ms >= 0)
                    ? snap.state.position_ms
                    : position_ms_;
            if (!has_explicit_target && allow_seeking && current_track_.has_value() && current_pos > 3000) {
                LOGI("ContextPlayer RoutingTrackPlayer: Seeking to 0 ms (skip_prev restart pos=%lld)",
                     static_cast<long long>(current_pos));
                should_seek_zero = true;
                restart_track_only = true;
            } else {
                bool advanced = false;
                if (!target_track.uid.empty()) {
                    advanced = context_processor_.skip_to_uid(target_track.uid);
                }
                if (!advanced && !target_track.uri.empty()) {
                    advanced = context_processor_.skip_to_uri(target_track.uri);
                }
                if (!advanced && !has_explicit_target) {
                    advanced = context_processor_.skip_prev();
                }

                if (advanced) {
                    auto track = context_processor_.get_current_track();
                    if (track.has_value()) {
                        bump_queue_revision_locked();
                        begin_track_transition_locked(*track, SessionPlaybackPhase::BufferingPlay);
                        decorate_local_queue_locked(pending_metadata);
                        prev_track = *current_track_;
                        should_play = true;
                        LOGI("did_advance_to_track: %s", prev_track.uri.c_str());
                    }
                } else if (repeat_mode_ != SessionRepeatMode::Off && current_track_.has_value()) {
                    should_seek_zero = true;
                }
            }

            if (should_play && current_track_.has_value()) {
                classify_and_stamp_track_locked(*current_track_);
                prev_track = *current_track_;
                cosmos = cosmos_track_player_;
                video_start_ctx = build_video_start_context_locked(prev_track);
            }
            if (should_seek_zero) {
                position_ms_ = 0;
            }
            if (tp && (should_seek_zero || should_play)) {
                cmd_seq = ++command_seq_;
            }
            emit_state_locked(false, &snap);
            if (!restart_track_only) {
                emit_queue_locked();
                qc_cb = queue_changed_callback_;
                qc_bytes = cached_queue_bytes_;
            }
            sc_cb = state_changed_callback_;
            sc_bytes = cached_state_bytes_;
            capture_connect_dispatch_locked(connect_bundle);
        }
    }

    dispatch_metadata_requests(pending_metadata);

    if (err_cb) {
        err_cb("SKIP_TO_PREV_RESTRICTED", "Skipping to previous track is restricted");
        return EsperantoResponseError::Restricted;
    }

    if (sc_cb && !sc_bytes.empty()) sc_cb(sc_bytes.data(), sc_bytes.size());
    if (qc_cb && !qc_bytes.empty()) qc_cb(qc_bytes.data(), qc_bytes.size());
    dispatch_connect_listeners(connect_bundle);
    if (tp) {
        tp->setCommandSequence(cmd_seq);
        if (should_seek_zero) {
            tp->seek(0, rendering::SeekOrigin::User);
        } else if (should_play) {
            if (cosmos && video_start_ctx.has_value()) {
                cosmos->setNextStartContext(std::move(*video_start_ctx));
            }
            tp->start(prev_track, rendering::StartReason::SkipPrev, 0, false);
        }
    }
    if (!should_play && !should_seek_zero) {
        out_reason = "NO_PREV_TRACK";
        return EsperantoResponseError::Failed;
    }
    return EsperantoResponseError::Ok;
}

bool ContextPlayerImpl::skip_prev(const uint8_t* payload, size_t len) {
    DecodedSkipPrevRequest req;
    if (payload && len > 0) {
        LOGI("ContextPlayerImpl.skipPrev: payload_len=%zu", len);
        if (!decode_skip_prev_request_full(payload, len, req)) {
            LOGW("ContextPlayerImpl.skipPrev: failed to decode payload len=%zu", len);
        }
    }
    return skip_prev_impl(
        req.options.override_restrictions,
        req.allow_seeking,
        req.target_track);
}

void ContextPlayerImpl::advance_to_next_track(rendering::AdvanceReason reason) {
    run_on_actor_sync([this, reason]() {
        advance_to_next_track_actor(reason, 0);
    });
}

void ContextPlayerImpl::advance_to_next_track_actor(
    rendering::AdvanceReason reason, uint64_t event_command_seq) {
    std::shared_ptr<rendering::TrackPlayer> tp;
    std::shared_ptr<rendering::CosmosTrackPlayer> cosmos;
    std::optional<rendering::VideoStartContext> video_start_ctx;
    context_view::Entry next_track;
    bool should_play = false;
    bool should_repeat_current = false;
    bool should_stop_context = false;
    bool sleep_timer_end_of_track_fired = false;
    uint64_t cmd_seq = 0;
    StateChangedCallback sc_cb;
    QueueChangedCallback qc_cb;
    std::vector<uint8_t> sc_bytes, qc_bytes;
    ConnectDispatchBundle connect_bundle;
    std::vector<PendingMetadataRequest> pending_metadata;

    {
        std::lock_guard<std::mutex> lock(mutex_);
        if (origin_ == PlaybackOrigin::kRemoteMirrored) {
            return;
        }
        if (event_command_seq != 0 && event_command_seq < command_seq_) {
            LOGI("ContextPlayerImpl.advanceToNextTrack ignoring stale seq=%llu < current=%llu",
                 static_cast<unsigned long long>(event_command_seq),
                 static_cast<unsigned long long>(command_seq_));
            return;
        }
        tp = track_player_;
        LOGI("drain_on_end_of_stream: end-of-stream, track_finished_playing");
        LOGI("ContextPlayerImpl.advanceToNextTrack (reason=%d)", static_cast<int>(reason));

        if (reason == rendering::AdvanceReason::EndOfTrack &&
            sleep_timer_.mode == SleepTimerMode::kEndOfTrack) {
            sleep_timer_ = SleepTimerState{};
            playback_phase_ = SessionPlaybackPhase::Paused;
            position_ms_ = 0;
            sleep_timer_end_of_track_fired = true;
            cmd_seq = ++command_seq_;
            emit_state_locked(false);
            sc_cb = state_changed_callback_;
            sc_bytes = cached_state_bytes_;
            capture_connect_dispatch_locked(connect_bundle);
        } else if (repeat_mode_ == SessionRepeatMode::Track &&
                   reason == rendering::AdvanceReason::EndOfTrack &&
                   current_track_.has_value()) {
            position_ms_ = 0;
            playback_phase_ = SessionPlaybackPhase::BufferingPlay;
            should_repeat_current = true;
            cmd_seq = ++command_seq_;
            emit_state_locked(false);
            sc_cb = state_changed_callback_;
            sc_bytes = cached_state_bytes_;
            capture_connect_dispatch_locked(connect_bundle);
        } else {
            if (current_track_.has_value()) {
                LOGI("advanced_past_track: %s", current_track_->uri.c_str());
            }

            if (!user_queue_.empty()) {
                const context_view::Entry queued_front = user_queue_.front();
                user_queue_.erase(user_queue_.begin());
                bump_queue_revision_locked();
                begin_track_transition_locked(queued_front, SessionPlaybackPhase::BufferingPlay);
                decorate_local_queue_locked(pending_metadata);
                next_track = *current_track_;
                should_play = true;
                LOGI("preroll_track_advance to user queue track: %s", next_track.uri.c_str());
            } else {
                bool advanced = context_processor_.skip_next();
                if (!advanced && repeat_mode_ != SessionRepeatMode::Off) {
                    advanced = context_processor_.skip_to_index(0);
                }
                if (advanced) {
                    auto track = context_processor_.get_current_track();
                    if (track.has_value()) {
                        bump_queue_revision_locked();
                        begin_track_transition_locked(*track, SessionPlaybackPhase::BufferingPlay);
                        decorate_local_queue_locked(pending_metadata);
                        next_track = *current_track_;
                        should_play = true;
                        LOGI("preroll_track_advance to context track: %s", next_track.uri.c_str());
                    }
                } else {
                    if (!context_processor_.get_current_track().has_value()) {
                        current_track_.reset();
                        playback_id_.clear();
                        duration_ms_ = 0;
                    }
                    bump_queue_revision_locked();
                    playback_phase_ = SessionPlaybackPhase::Idle;
                    position_ms_ = 0;
                    should_stop_context = true;
                }
            }

            if (should_play && current_track_.has_value()) {
                classify_and_stamp_track_locked(*current_track_);
                next_track = *current_track_;
                cosmos = cosmos_track_player_;
                video_start_ctx = build_video_start_context_locked(next_track);
            }

            if (should_play || should_stop_context) {
                cmd_seq = ++command_seq_;
            }
            if (!should_play) {
                emit_state_locked(false);
                emit_queue_locked();
                sc_cb = state_changed_callback_;
                qc_cb = queue_changed_callback_;
                sc_bytes = cached_state_bytes_;
                qc_bytes = cached_queue_bytes_;
                capture_connect_dispatch_locked(connect_bundle);
            }
        }
    }

    dispatch_metadata_requests(pending_metadata);

    if (sleep_timer_end_of_track_fired) {
        {
            std::lock_guard<std::mutex> slock(sleep_timer_mutex_);
            sleep_timer_mirror_ = SleepTimerState{};
            ++sleep_timer_epoch_;
        }
        sleep_timer_cv_.notify_all();
        PLAYER_REMOTE_LOGI("End-of-track sleep timer triggered -> pausing playback");
        if (sc_cb && !sc_bytes.empty()) sc_cb(sc_bytes.data(), sc_bytes.size());
        dispatch_connect_listeners(connect_bundle);
        if (tp) {
            tp->setCommandSequence(cmd_seq);
            tp->pause();
        }
        return;
    }

    if (should_repeat_current) {
        if (sc_cb && !sc_bytes.empty()) sc_cb(sc_bytes.data(), sc_bytes.size());
        dispatch_connect_listeners(connect_bundle);
        if (tp) {
            tp->setCommandSequence(cmd_seq);
            tp->seek(0, rendering::SeekOrigin::Internal);
            tp->resume();
        }
        return;
    }

    if (should_play && tp) {
        tp->setCommandSequence(cmd_seq);
        if (cosmos && video_start_ctx.has_value()) {
            cosmos->setNextStartContext(std::move(*video_start_ctx));
        }
        tp->advance(next_track, 0);
        const TrackPlayerSnapshot snap_after = snapshot_track_player_unlocked();
        {
            std::lock_guard<std::mutex> lock(mutex_);
            if (snap_after.has_track && current_track_.has_value() &&
                snap_after.track->uri == current_track_->uri &&
                snap_after.state.phase == rendering::TrackPlayerPhase::Playing) {
                playback_phase_ = SessionPlaybackPhase::Playing;
                if (snap_after.state.position_ms >= 0) {
                    position_ms_ = snap_after.state.position_ms;
                }
                if (snap_after.state.duration_ms > 0) {
                    duration_ms_ = snap_after.state.duration_ms;
                }
            }
            emit_state_locked(false, &snap_after);
            emit_queue_locked();
            sc_cb = state_changed_callback_;
            qc_cb = queue_changed_callback_;
            sc_bytes = cached_state_bytes_;
            qc_bytes = cached_queue_bytes_;
            capture_connect_dispatch_locked(connect_bundle);
        }
    } else if (should_play) {
        std::lock_guard<std::mutex> lock(mutex_);
        emit_state_locked(false);
        emit_queue_locked();
        sc_cb = state_changed_callback_;
        qc_cb = queue_changed_callback_;
        sc_bytes = cached_state_bytes_;
        qc_bytes = cached_queue_bytes_;
        capture_connect_dispatch_locked(connect_bundle);
    } else if (tp && should_stop_context) {
        tp->setCommandSequence(cmd_seq);
        tp->stop(rendering::StopReason::ContextEnded);
    }

    if (sc_cb && !sc_bytes.empty()) sc_cb(sc_bytes.data(), sc_bytes.size());
    if (qc_cb && !qc_bytes.empty()) qc_cb(qc_bytes.data(), qc_bytes.size());
    dispatch_connect_listeners(connect_bundle);
}

bool ContextPlayerImpl::set_options(const uint8_t* payload, size_t len) {
    bool ok = false;
    std::vector<uint8_t> copy;
    if (payload && len > 0) copy.assign(payload, payload + len);
    run_on_actor_sync([this, &copy, &ok]() {
        ok = set_options_actor(copy.empty() ? nullptr : copy.data(), copy.size());
    });
    return ok;
}

bool ContextPlayerImpl::set_options_actor(const uint8_t* payload, size_t len) {
    if (!payload || len == 0) return false;
    DecodedSetOptionsRequest req;
    if (decode_set_options_request_full(payload, len, req)) {
        const TrackPlayerSnapshot snap = snapshot_track_player_unlocked();
        std::shared_ptr<rendering::TrackPlayer> tp;
        std::optional<double> updated_speed;
        bool queue_order_or_repeat_changed = false;
        StateChangedCallback sc_cb;
        QueueChangedCallback qc_cb;
        std::vector<uint8_t> sc_bytes, qc_bytes;
        ConnectDispatchBundle connect_bundle;
        std::vector<PendingMetadataRequest> pending_metadata;
        {
            std::lock_guard<std::mutex> lock(mutex_);
            transition_to_local_locked();
            // Sample live position before changing playback_speed_ so UI anchor never jumps.
            if (snap.has_track && current_track_.has_value() &&
                snap.track->uri == current_track_->uri && snap.state.position_ms >= 0) {
                position_ms_ = snap.state.position_ms;
            }
            if (req.overrides.shuffling_context.has_value()) {
                const bool shuffle_changed = (shuffling_ != *req.overrides.shuffling_context);
                shuffling_ = *req.overrides.shuffling_context;
                context_processor_.set_shuffling(shuffling_);
                if (shuffle_changed) {
                    queue_order_or_repeat_changed = true;
                    bump_queue_revision_locked();
                    decorate_local_queue_locked(pending_metadata);
                }
            }
            const auto prev_repeat = repeat_mode_;
            apply_repeat_overrides_locked(
                req.overrides.repeating_context,
                req.overrides.repeating_track);
            if (repeat_mode_ != prev_repeat) {
                queue_order_or_repeat_changed = true;
            }
            if (req.overrides.playback_speed.has_value() && *req.overrides.playback_speed > 0.0) {
                playback_speed_ = *req.overrides.playback_speed;
                updated_speed = playback_speed_;
                tp = track_player_;
            }
            for (const auto& [mk, mv] : req.overrides.modes) {
                modes_[mk] = mv;
            }
            emit_state_locked(false, &snap);
            emit_queue_locked();
            sc_cb = state_changed_callback_;
            qc_cb = queue_changed_callback_;
            sc_bytes = cached_state_bytes_;
            qc_bytes = cached_queue_bytes_;
            capture_connect_dispatch_locked(connect_bundle);
        }
        dispatch_metadata_requests(pending_metadata);
        if (queue_order_or_repeat_changed) {
            invalidate_next_track_unlocked();
        }
        if (tp && updated_speed.has_value()) {
            tp->setPlaybackSpeed(*updated_speed);
        }
        if (sc_cb && !sc_bytes.empty()) sc_cb(sc_bytes.data(), sc_bytes.size());
        if (qc_cb && !qc_bytes.empty()) qc_cb(qc_bytes.data(), qc_bytes.size());
        dispatch_connect_listeners(connect_bundle);
        return true;
    }
    return false;
}

bool ContextPlayerImpl::set_shuffling_context(const uint8_t* payload, size_t len) {
    DecodedBoolCommandRequest req;
    if (decode_bool_command_request(payload, len, req)) {
        set_shuffling_context(req.value);
        return true;
    }
    return false;
}

void ContextPlayerImpl::set_shuffling_context(bool shuffling) {
    run_on_actor_sync([this, shuffling]() {
        set_shuffling_context_actor(shuffling);
    });
}

void ContextPlayerImpl::set_shuffling_context_actor(bool shuffling) {
    const TrackPlayerSnapshot snap = snapshot_track_player_unlocked();
    bool changed = false;
    StateChangedCallback sc_cb;
    QueueChangedCallback qc_cb;
    std::vector<uint8_t> sc_bytes, qc_bytes;
    ConnectDispatchBundle connect_bundle;
    std::vector<PendingMetadataRequest> pending_metadata;
    {
        std::lock_guard<std::mutex> lock(mutex_);
        transition_to_local_locked();
        changed = (shuffling_ != shuffling);
        shuffling_ = shuffling;
        context_processor_.set_shuffling(shuffling);
        if (changed) {
            bump_queue_revision_locked();
            decorate_local_queue_locked(pending_metadata);
        }
        emit_state_locked(true, &snap);
        emit_queue_locked();
        sc_cb = state_changed_callback_;
        qc_cb = queue_changed_callback_;
        sc_bytes = cached_state_bytes_;
        qc_bytes = cached_queue_bytes_;
        capture_connect_dispatch_locked(connect_bundle);
    }
    dispatch_metadata_requests(pending_metadata);
    if (changed) {
        invalidate_next_track_unlocked();
    }
    if (sc_cb && !sc_bytes.empty()) sc_cb(sc_bytes.data(), sc_bytes.size());
    if (qc_cb && !qc_bytes.empty()) qc_cb(qc_bytes.data(), qc_bytes.size());
    dispatch_connect_listeners(connect_bundle);
}

bool ContextPlayerImpl::set_repeating_context(const uint8_t* payload, size_t len) {
    DecodedBoolCommandRequest req;
    if (decode_bool_command_request(payload, len, req)) {
        set_repeating_context(req.value);
        return true;
    }
    return false;
}

void ContextPlayerImpl::set_repeating_context(bool repeating) {
    run_on_actor_sync([this, repeating]() {
        set_repeating_context_actor(repeating);
    });
}

void ContextPlayerImpl::set_repeating_context_actor(bool repeating) {
    const TrackPlayerSnapshot snap = snapshot_track_player_unlocked();
    bool changed = false;
    StateChangedCallback sc_cb;
    std::vector<uint8_t> sc_bytes;
    ConnectDispatchBundle connect_bundle;
    {
        std::lock_guard<std::mutex> lock(mutex_);
        transition_to_local_locked();
        const auto prev = repeat_mode_;
        apply_repeat_overrides_locked(repeating, std::nullopt);
        changed = (repeat_mode_ != prev);
        emit_state_locked(true, &snap);
        sc_cb = state_changed_callback_;
        sc_bytes = cached_state_bytes_;
        capture_connect_dispatch_locked(connect_bundle);
    }
    if (changed) {
        invalidate_next_track_unlocked();
    }
    if (sc_cb && !sc_bytes.empty()) sc_cb(sc_bytes.data(), sc_bytes.size());
    dispatch_connect_listeners(connect_bundle);
}

bool ContextPlayerImpl::set_repeating_track(const uint8_t* payload, size_t len) {
    DecodedBoolCommandRequest req;
    if (decode_bool_command_request(payload, len, req)) {
        set_repeating_track(req.value);
        return true;
    }
    return false;
}

void ContextPlayerImpl::set_repeating_track(bool repeating) {
    run_on_actor_sync([this, repeating]() {
        set_repeating_track_actor(repeating);
    });
}

void ContextPlayerImpl::set_repeating_track_actor(bool repeating) {
    const TrackPlayerSnapshot snap = snapshot_track_player_unlocked();
    bool changed = false;
    StateChangedCallback sc_cb;
    std::vector<uint8_t> sc_bytes;
    ConnectDispatchBundle connect_bundle;
    {
        std::lock_guard<std::mutex> lock(mutex_);
        transition_to_local_locked();
        const auto prev = repeat_mode_;
        apply_repeat_overrides_locked(std::nullopt, repeating);
        changed = (repeat_mode_ != prev);
        emit_state_locked(true, &snap);
        sc_cb = state_changed_callback_;
        sc_bytes = cached_state_bytes_;
        capture_connect_dispatch_locked(connect_bundle);
    }
    if (changed) {
        invalidate_next_track_unlocked();
    }
    if (sc_cb && !sc_bytes.empty()) sc_cb(sc_bytes.data(), sc_bytes.size());
    dispatch_connect_listeners(connect_bundle);
}

bool ContextPlayerImpl::add_to_queue(const uint8_t* payload, size_t len) {
    EsperantoResponseError err = EsperantoResponseError::Failed;
    std::vector<uint8_t> copy;
    if (payload && len > 0) copy.assign(payload, payload + len);
    run_on_actor_sync([this, &copy, &err]() {
        std::string reason;
        err = add_to_queue_actor(
            copy.empty() ? nullptr : copy.data(), copy.size(), reason);
    });
    return err == EsperantoResponseError::Ok;
}

EsperantoResponseError ContextPlayerImpl::add_to_queue_actor(
        const uint8_t* payload, size_t len, std::string& out_reason) {
    if (!payload || len == 0) {
        out_reason = "INVALID_ADD_TO_QUEUE_REQUEST";
        return EsperantoResponseError::Failed;
    }
    DecodedAddToQueueRequest req;
    if (decode_add_to_queue_request_full(payload, len, req)) {
        const TrackPlayerSnapshot snap = snapshot_track_player_unlocked();
        QueueChangedCallback qc_cb;
        std::vector<uint8_t> qc_bytes;
        StateChangedCallback sc_cb;
        std::vector<uint8_t> sc_bytes;
        ConnectDispatchBundle connect_bundle;
        std::vector<PendingMetadataRequest> pending_metadata;
        {
            std::lock_guard<std::mutex> lock(mutex_);
            transition_to_local_locked();
            if (!req.options.override_restrictions) {
                const auto reasons = evaluate_disallow_reasons_locked(22);
                if (!reasons.empty()) {
                    out_reason = join_reasons(reasons);
                    last_error_ = "ADD_TO_QUEUE_RESTRICTED";
                    return EsperantoResponseError::Restricted;
                }
            }
            req.track.uid = generate_hex_track_uid_20();
            req.track.metadata["is_queued"] = "true";
            req.track.provider = "queue";
            req.track.metadata["provider"] = "queue";
            if (!req.logging_params.interaction_ids.empty()) {
                req.track.metadata["interaction_id"] = req.logging_params.interaction_ids.front();
            }
            if (!req.logging_params.page_instance_ids.empty()) {
                req.track.metadata["page_instance_id"] = req.logging_params.page_instance_ids.front();
            }
            user_queue_.push_back(std::move(req.track));
            bump_queue_revision_locked();
            decorate_local_queue_locked(pending_metadata);
            emit_queue_locked();
            emit_state_locked(true, &snap);
            qc_cb = queue_changed_callback_;
            qc_bytes = cached_queue_bytes_;
            sc_cb = state_changed_callback_;
            sc_bytes = cached_state_bytes_;
            capture_connect_dispatch_locked(connect_bundle);
        }
        invalidate_next_track_unlocked();
        dispatch_metadata_requests(pending_metadata);
        if (qc_cb && !qc_bytes.empty()) qc_cb(qc_bytes.data(), qc_bytes.size());
        if (sc_cb && !sc_bytes.empty()) sc_cb(sc_bytes.data(), sc_bytes.size());
        dispatch_connect_listeners(connect_bundle);
        return EsperantoResponseError::Ok;
    }
    out_reason = "INVALID_ADD_TO_QUEUE_REQUEST";
    return EsperantoResponseError::Failed;
}

bool ContextPlayerImpl::set_queue(const uint8_t* payload, size_t len) {
    EsperantoResponseError err = EsperantoResponseError::Failed;
    std::vector<uint8_t> copy;
    if (payload && len > 0) copy.assign(payload, payload + len);
    run_on_actor_sync([this, &copy, &err]() {
        std::string reason;
        err = set_queue_actor(
            copy.empty() ? nullptr : copy.data(), copy.size(), reason);
    });
    return err == EsperantoResponseError::Ok;
}

EsperantoResponseError ContextPlayerImpl::set_queue_actor(
        const uint8_t* payload, size_t len, std::string& out_reason) {
    if (!payload || len == 0) {
        out_reason = "INVALID_SET_QUEUE_REQUEST";
        return EsperantoResponseError::Failed;
    }
    DecodedSetQueueRequest req;
    if (decode_set_queue_request_full(payload, len, req)) {
        const TrackPlayerSnapshot snap = snapshot_track_player_unlocked();
        QueueChangedCallback qc_cb;
        std::vector<uint8_t> qc_bytes;
        StateChangedCallback sc_cb;
        std::vector<uint8_t> sc_bytes;
        ConnectDispatchBundle connect_bundle;
        std::vector<PendingMetadataRequest> pending_metadata;
        {
            std::lock_guard<std::mutex> lock(mutex_);
            transition_to_local_locked();
            if (!req.options.override_restrictions) {
                const auto reasons = evaluate_disallow_reasons_locked(11);
                if (!reasons.empty()) {
                    out_reason = join_reasons(reasons);
                    last_error_ = "SET_QUEUE_RESTRICTED";
                    return EsperantoResponseError::Restricted;
                }
            }
            if (req.has_queue_revision && req.queue_revision != queue_revision_) {
                LOGW("ContextPlayerImpl.setQueue rejected stale revision=%llu current=%llu",
                     static_cast<unsigned long long>(req.queue_revision),
                     static_cast<unsigned long long>(queue_revision_));
                out_reason = "QUEUE_REVISION_MISMATCH";
                last_error_ = "QUEUE_REVISION_MISMATCH";
                return EsperantoResponseError::Failed;
            }
            user_queue_.clear();
            std::vector<context_view::Entry> remaining_context;
            for (auto& t : req.next_tracks) {
                if (t.is_delimiter() ||
                    ContextProcessor::is_delimiter(t.uri) ||
                    t.is_placeholder()) {
                    break;
                }
                if (t.uid.empty()) {
                    t.uid = generate_hex_track_uid_20();
                }
                auto it = t.metadata.find("is_queued");
                if ((it != t.metadata.end() && (it->second == "true" || it->second == "True")) ||
                    t.provider == "queue") {
                    t.provider = "queue";
                    t.metadata["is_queued"] = "true";
                    t.metadata["provider"] = "queue";
                    user_queue_.push_back(std::move(t));
                } else {
                    const bool is_vault = SpotifyPlaybackPolicy::is_vault_entry(t);
                    t.provider = is_vault
                                     ? std::string(SpotifyPlaybackPolicy::kVaultProvider)
                                     : "context";
                    t.metadata.erase("is_queued");
                    t.metadata["provider"] = t.provider;
                    remaining_context.push_back(std::move(t));
                }
            }
            context_processor_.set_next_tracks_slice(
                remaining_context, kDefaultLookaheadMaxCount);
            if (req.has_prev_tracks) {
                explicit_prev_tracks_ = std::move(req.prev_tracks);
            }
            bump_queue_revision_locked();
            decorate_local_queue_locked(pending_metadata);
            emit_queue_locked();
            emit_state_locked(true, &snap);
            qc_cb = queue_changed_callback_;
            qc_bytes = cached_queue_bytes_;
            sc_cb = state_changed_callback_;
            sc_bytes = cached_state_bytes_;
            capture_connect_dispatch_locked(connect_bundle);
        }
        invalidate_next_track_unlocked();
        dispatch_metadata_requests(pending_metadata);
        if (qc_cb && !qc_bytes.empty()) qc_cb(qc_bytes.data(), qc_bytes.size());
        if (sc_cb && !sc_bytes.empty()) sc_cb(sc_bytes.data(), sc_bytes.size());
        dispatch_connect_listeners(connect_bundle);
        return EsperantoResponseError::Ok;
    }
    out_reason = "INVALID_SET_QUEUE_REQUEST";
    return EsperantoResponseError::Failed;
}

bool ContextPlayerImpl::play_as_next_in_queue(const uint8_t* payload, size_t len) {
    EsperantoResponseError err = EsperantoResponseError::Failed;
    std::vector<uint8_t> copy;
    if (payload && len > 0) copy.assign(payload, payload + len);
    run_on_actor_sync([this, &copy, &err]() {
        std::string reason;
        err = play_as_next_in_queue_actor(
            copy.empty() ? nullptr : copy.data(), copy.size(), reason);
    });
    return err == EsperantoResponseError::Ok;
}

EsperantoResponseError ContextPlayerImpl::play_as_next_in_queue_actor(
        const uint8_t* payload, size_t len, std::string& out_reason) {
    if (!payload || len == 0) {
        out_reason = "INVALID_PLAY_AS_NEXT_REQUEST";
        return EsperantoResponseError::Failed;
    }
    DecodedPlayAsNextRequest req;
    if (decode_play_as_next_request_full(payload, len, req)) {
        const TrackPlayerSnapshot snap = snapshot_track_player_unlocked();
        QueueChangedCallback qc_cb;
        std::vector<uint8_t> qc_bytes;
        StateChangedCallback sc_cb;
        std::vector<uint8_t> sc_bytes;
        ConnectDispatchBundle connect_bundle;
        std::vector<PendingMetadataRequest> pending_metadata;
        {
            std::lock_guard<std::mutex> lock(mutex_);
            transition_to_local_locked();
            if (!req.options.override_restrictions) {
                const auto reasons = evaluate_disallow_reasons_locked(26);
                if (!reasons.empty()) {
                    out_reason = join_reasons(reasons);
                    last_error_ = "PLAY_AS_NEXT_RESTRICTED";
                    return EsperantoResponseError::Restricted;
                }
            }
            for (auto& t : req.tracks) {
                t.uid = generate_hex_track_uid_20();
                t.metadata["is_queued"] = "true";
                t.provider = "queue";
                t.metadata["provider"] = "queue";
                if (!req.logging_params.interaction_ids.empty()) {
                    t.metadata["interaction_id"] = req.logging_params.interaction_ids.front();
                }
                if (!req.logging_params.page_instance_ids.empty()) {
                    t.metadata["page_instance_id"] = req.logging_params.page_instance_ids.front();
                }
            }
            user_queue_.insert(user_queue_.begin(), req.tracks.begin(), req.tracks.end());
            bump_queue_revision_locked();
            decorate_local_queue_locked(pending_metadata);
            emit_queue_locked();
            emit_state_locked(true, &snap);
            qc_cb = queue_changed_callback_;
            qc_bytes = cached_queue_bytes_;
            sc_cb = state_changed_callback_;
            sc_bytes = cached_state_bytes_;
            capture_connect_dispatch_locked(connect_bundle);
        }
        invalidate_next_track_unlocked();
        dispatch_metadata_requests(pending_metadata);
        if (qc_cb && !qc_bytes.empty()) qc_cb(qc_bytes.data(), qc_bytes.size());
        if (sc_cb && !sc_bytes.empty()) sc_cb(sc_bytes.data(), sc_bytes.size());
        dispatch_connect_listeners(connect_bundle);
        return EsperantoResponseError::Ok;
    }
    out_reason = "INVALID_PLAY_AS_NEXT_REQUEST";
    return EsperantoResponseError::Failed;
}

bool ContextPlayerImpl::stop() {
    EsperantoResponseError err = EsperantoResponseError::Failed;
    run_on_actor_sync([this, &err]() {
        std::string reason;
        err = stop_actor(reason);
    });
    return err == EsperantoResponseError::Ok;
}

EsperantoResponseError ContextPlayerImpl::stop_actor(std::string& out_reason) {
    std::shared_ptr<rendering::TrackPlayer> tp;
    uint64_t cmd_seq = 0;
    bool is_remote_mirrored = false;
    StateChangedCallback sc_cb;
    QueueChangedCallback qc_cb;
    std::vector<uint8_t> sc_bytes;
    std::vector<uint8_t> qc_bytes;
    ConnectDispatchBundle connect_bundle;
    {
        std::lock_guard<std::mutex> lock(mutex_);
        if (origin_ == PlaybackOrigin::kRemoteMirrored) {
            is_remote_mirrored = true;
            tp = track_player_;
            cmd_seq = ++command_seq_;
        } else {
            transition_to_local_locked();
            tp = track_player_;
            playback_phase_ = SessionPlaybackPhase::Idle;
            position_ms_ = 0;
            duration_ms_ = 0;
            playback_id_.clear();
            current_track_.reset();
            user_queue_.clear();
            explicit_prev_tracks_.reset();
            context_processor_.clear();
            context_processor_.set_shuffling(shuffling_);
            cmd_seq = ++command_seq_;
            context_uri_.clear();
            context_url_.clear();
            context_metadata_.clear();
            page_metadata_.clear();
            session_id_.clear();
            session_interaction_id_.clear();
            session_page_instance_id_.clear();
            session_command_id_.clear();
            signals_.clear();
            video_switch_node_ = VideoSwitchNode{};
            music_video_node_ = MusicVideoNode{};
            video_persistence_state_ = VideoPersistenceState{};
            sleep_timer_ = SleepTimerState{};
            bump_queue_revision_locked();
            emit_state_locked(false);
            emit_queue_locked();
            sc_cb = state_changed_callback_;
            qc_cb = queue_changed_callback_;
            sc_bytes = cached_state_bytes_;
            qc_bytes = cached_queue_bytes_;
            capture_connect_dispatch_locked(connect_bundle);
        }
    }
    if (is_remote_mirrored) {
        if (tp) {
            tp->setCommandSequence(cmd_seq);
            tp->stop(rendering::StopReason::ExplicitStop);
        }
        {
            std::lock_guard<std::mutex> lock(mutex_);
            playback_phase_ = SessionPlaybackPhase::Idle;
        }
        out_reason = "not_playing_locally";
        PLAYER_REMOTE_LOGI("stop(): ignoring while origin=kRemoteMirrored (not_playing_locally)");
        return EsperantoResponseError::Ignoring;
    }
    {
        std::lock_guard<std::mutex> slock(sleep_timer_mutex_);
        sleep_timer_mirror_ = SleepTimerState{};
        ++sleep_timer_epoch_;
    }
    sleep_timer_cv_.notify_all();
    if (tp) {
        tp->setCommandSequence(cmd_seq);
        tp->stop(rendering::StopReason::ExplicitStop);
    }
    if (sc_cb && !sc_bytes.empty()) sc_cb(sc_bytes.data(), sc_bytes.size());
    if (qc_cb && !qc_bytes.empty()) qc_cb(qc_bytes.data(), qc_bytes.size());
    dispatch_connect_listeners(connect_bundle);
    return EsperantoResponseError::Ok;
}

bool ContextPlayerImpl::prepare_play(const uint8_t* payload, size_t len) {
    bool ok = false;
    std::vector<uint8_t> copy;
    if (payload && len > 0) copy.assign(payload, payload + len);
    run_on_actor_sync([this, &copy, &ok]() {
        ok = prepare_play_actor(copy.empty() ? nullptr : copy.data(), copy.size());
    });
    return ok;
}

bool ContextPlayerImpl::prepare_play_actor(const uint8_t* payload, size_t len) {
    if (!payload || len == 0) return false;
    DecodedPreparePlay parsed;
    if (!parse_prepare_play_request(payload, len, parsed)) {
        LOGE("ContextPlayerImpl.preparePlay: failed to parse wire format");
        {
            std::lock_guard<std::mutex> lock(mutex_);
            last_error_ = "INVALID_PREPARE_PLAY_REQUEST";
        }
        return false;
    }

    const int64_t seek_to_ms = parsed.seek_to_ms.has_value()
                                   ? std::max<int64_t>(0, *parsed.seek_to_ms)
                                   : 0;

    std::shared_ptr<rendering::TrackPlayer> tp;
    std::shared_ptr<rendering::CosmosTrackPlayer> cosmos;
    std::optional<rendering::VideoStartContext> video_start_ctx;
    std::optional<context_view::Entry> track_to_prepare;
    bool should_stop_player = false;
    uint64_t cmd_seq = 0;
    StateChangedCallback sc_cb;
    QueueChangedCallback qc_cb;
    std::vector<uint8_t> sc_bytes, qc_bytes;
    ConnectDispatchBundle connect_bundle;
    std::vector<PendingMetadataRequest> pending_metadata;

    {
        std::lock_guard<std::mutex> lock(mutex_);
        transition_to_local_locked();
        last_error_.clear();
        tp = track_player_;
        context_uri_ = parsed.context_uri;
        context_url_ = parsed.context_url;
        context_metadata_ = parsed.context_metadata;
        play_origin_ = parsed.play_origin;
        session_id_ = !parsed.session_id.empty() ? parsed.session_id : generate_session_id_base62();
        session_interaction_id_ = !parsed.logging_params.interaction_ids.empty()
                                      ? parsed.logging_params.interaction_ids.front()
                                      : generate_uuid_v4();
        session_page_instance_id_ = !parsed.logging_params.page_instance_ids.empty()
                                        ? parsed.logging_params.page_instance_ids.front()
                                        : generate_uuid_v4();

        if (parsed.overrides.shuffling_context.has_value()) {
            shuffling_ = *parsed.overrides.shuffling_context;
        }
        apply_repeat_overrides_locked(
            parsed.overrides.repeating_context,
            parsed.overrides.repeating_track);

        const int32_t initial_index = resolve_initial_track_index(
            parsed.tracks,
            parsed.skip_to.track_uid,
            parsed.skip_to.track_uri,
            parsed.skip_to.page_index,
            parsed.skip_to.track_index,
            parsed.page_track_offsets);

        if (!shuffling_) {
            context_processor_.set_shuffling(false);
        }
        context_processor_.set_context(
            parsed.context_uri,
            parsed.page_url,
            parsed.tracks,
            parsed.next_page_url,
            initial_index);
        context_processor_.set_shuffling(shuffling_);
        bump_queue_revision_locked();

        if (const auto resolved_cur = context_processor_.get_current_track();
            resolved_cur.has_value() && !resolved_cur->uri.empty()) {
            begin_track_transition_locked(*resolved_cur, SessionPlaybackPhase::Paused);
            position_ms_ = seek_to_ms;
            decorate_local_queue_locked(pending_metadata);
            classify_and_stamp_track_locked(*current_track_);
            track_to_prepare = current_track_;
            cosmos = cosmos_track_player_;
            video_start_ctx = build_video_start_context_locked(*current_track_);
            auto dur_it = current_track_->metadata.find("duration");
            if (dur_it != current_track_->metadata.end() && !dur_it->second.empty()) {
                char* end = nullptr;
                const int64_t d = std::strtoll(dur_it->second.c_str(), &end, 10);
                if (end != dur_it->second.c_str() && d > 0) duration_ms_ = d;
            }
            cmd_seq = ++command_seq_;
        } else {
            current_track_.reset();
            explicit_prev_tracks_.reset();
            playback_id_.clear();
            playback_phase_ = SessionPlaybackPhase::Idle;
            position_ms_ = 0;
            duration_ms_ = 0;
            decorate_local_queue_locked(pending_metadata);
            should_stop_player = true;
            cmd_seq = ++command_seq_;
        }

        LOGI("ContextPlayerImpl.preparePlay: context_uri=%s (ready to play)", context_uri_.c_str());

        emit_state_locked(false);
        emit_queue_locked();
        sc_cb = state_changed_callback_;
        qc_cb = queue_changed_callback_;
        sc_bytes = cached_state_bytes_;
        qc_bytes = cached_queue_bytes_;
        capture_connect_dispatch_locked(connect_bundle);
    }

    dispatch_metadata_requests(pending_metadata);

    if (tp && should_stop_player) {
        tp->setCommandSequence(cmd_seq);
        tp->stop(rendering::StopReason::ContextEnded);
    }

    if (sc_cb && !sc_bytes.empty()) sc_cb(sc_bytes.data(), sc_bytes.size());
    if (qc_cb && !qc_bytes.empty()) qc_cb(qc_bytes.data(), qc_bytes.size());
    dispatch_connect_listeners(connect_bundle);

    if (tp && track_to_prepare.has_value()) {
        tp->setCommandSequence(cmd_seq);
        if (cosmos && video_start_ctx.has_value()) {
            cosmos->setNextStartContext(std::move(*video_start_ctx));
        }
        tp->start(*track_to_prepare, rendering::StartReason::PreparePlay, seek_to_ms, true);
    }
    return true;
}

bool ContextPlayerImpl::play_prepared(const uint8_t* payload, size_t len) {
    EsperantoResponseError err = EsperantoResponseError::Failed;
    std::vector<uint8_t> copy;
    if (payload && len > 0) copy.assign(payload, payload + len);
    run_on_actor_sync([this, &copy, &err]() {
        std::string reason;
        err = play_prepared_actor(
            copy.empty() ? nullptr : copy.data(), copy.size(), reason);
    });
    return err == EsperantoResponseError::Ok;
}

EsperantoResponseError ContextPlayerImpl::play_prepared_actor(
        const uint8_t* payload, size_t len, std::string& out_reason) {
    DecodedPlayPreparedRequest req;
    if (payload != nullptr && len > 0 && !decode_play_prepared_request_full(payload, len, req)) {
        out_reason = "INVALID_PLAY_PREPARED_REQUEST";
        std::lock_guard<std::mutex> lock(mutex_);
        last_error_ = out_reason;
        return EsperantoResponseError::Failed;
    }

    {
        std::lock_guard<std::mutex> lock(mutex_);
        if (!req.session_id.empty() && !session_id_.empty() && req.session_id != session_id_) {
            LOGW("ContextPlayerImpl.playPrepared session mismatch: incoming=%s active=%s",
                 req.session_id.c_str(), session_id_.c_str());
            out_reason = "SESSION_MISMATCH";
            last_error_ = out_reason;
            return EsperantoResponseError::Failed;
        }
        if (session_id_.empty() && !current_track_.has_value()) {
            out_reason = "NO_PREPARED_SESSION";
            last_error_ = out_reason;
            return EsperantoResponseError::Failed;
        }
        if (req.play_options.playback_speed.has_value() && *req.play_options.playback_speed > 0.0) {
            playback_speed_ = *req.play_options.playback_speed;
        }
        if (!req.logging_params.interaction_ids.empty()) {
            session_interaction_id_ = req.logging_params.interaction_ids.front();
        }
        if (!req.logging_params.page_instance_ids.empty()) {
            session_page_instance_id_ = req.logging_params.page_instance_ids.front();
        }
    }

    LOGI("ContextPlayerImpl.playPrepared");
    const bool ok = resume_actor(out_reason);
    return ok ? EsperantoResponseError::Ok : EsperantoResponseError::Failed;
}

bool ContextPlayerImpl::update_context(const uint8_t* payload, size_t len) {
    bool ok = false;
    std::vector<uint8_t> copy;
    if (payload && len > 0) copy.assign(payload, payload + len);
    run_on_actor_sync([this, &copy, &ok]() {
        ok = update_context_actor(copy.empty() ? nullptr : copy.data(), copy.size());
    });
    return ok;
}

bool ContextPlayerImpl::update_context_actor(const uint8_t* payload, size_t len) {
    if (!payload || len == 0) return false;
    DecodedPreparePlay parsed;
    if (decode_context_submessage(payload, len, parsed) &&
        (!parsed.context_uri.empty() || !parsed.context_url.empty() ||
         !parsed.tracks.empty() || !parsed.context_metadata.empty())) {
        const TrackPlayerSnapshot snap = snapshot_track_player_unlocked();
        bool tracks_updated = false;
        StateChangedCallback sc_cb;
        QueueChangedCallback qc_cb;
        std::vector<uint8_t> sc_bytes, qc_bytes;
        ConnectDispatchBundle connect_bundle;
        std::vector<PendingMetadataRequest> pending_metadata;
        {
            std::lock_guard<std::mutex> lock(mutex_);
            transition_to_local_locked();
            context_uri_ = parsed.context_uri;
            context_url_ = parsed.context_url;
            for (const auto& [k, v] : parsed.context_metadata) {
                context_metadata_[k] = v;
            }
            if (!parsed.tracks.empty()) {
                tracks_updated = true;
                context_processor_.set_context(
                    context_uri_,
                    parsed.page_url,
                    parsed.tracks,
                    parsed.next_page_url,
                    0);
            }
            bump_queue_revision_locked();
            decorate_local_queue_locked(pending_metadata);
            emit_state_locked(true, &snap);
            emit_queue_locked();
            sc_cb = state_changed_callback_;
            qc_cb = queue_changed_callback_;
            sc_bytes = cached_state_bytes_;
            qc_bytes = cached_queue_bytes_;
            capture_connect_dispatch_locked(connect_bundle);
        }
        if (tracks_updated) {
            invalidate_next_track_unlocked();
        }
        dispatch_metadata_requests(pending_metadata);
        if (sc_cb && !sc_bytes.empty()) sc_cb(sc_bytes.data(), sc_bytes.size());
        if (qc_cb && !qc_bytes.empty()) qc_cb(qc_bytes.data(), qc_bytes.size());
        dispatch_connect_listeners(connect_bundle);
        return true;
    }
    return false;
}

bool ContextPlayerImpl::update_track(const uint8_t* payload, size_t len) {
    bool ok = false;
    std::vector<uint8_t> copy;
    if (payload && len > 0) copy.assign(payload, payload + len);
    run_on_actor_sync([this, &copy, &ok]() {
        ok = update_track_actor(copy.empty() ? nullptr : copy.data(), copy.size());
    });
    return ok;
}

bool ContextPlayerImpl::update_track_actor(const uint8_t* payload, size_t len) {
    if (!payload || len == 0) return false;
    context_view::Entry entry;
    if (decode_track_or_provided_track(payload, len, entry)) {
        const TrackPlayerSnapshot snap = snapshot_track_player_unlocked();
        std::shared_ptr<rendering::TrackPlayer> tp;
        std::shared_ptr<rendering::CosmosTrackPlayer> cosmos;
        std::optional<rendering::VideoStartContext> video_start_ctx;
        context_view::Entry handover_track;
        int64_t handover_pos_ms = 0;
        bool handover_paused = false;
        bool should_handover = false;
        uint64_t cmd_seq = 0;
        StateChangedCallback sc_cb;
        QueueChangedCallback qc_cb;
        std::vector<uint8_t> sc_bytes;
        std::vector<uint8_t> qc_bytes;
        ConnectDispatchBundle connect_bundle;
        {
            std::lock_guard<std::mutex> lock(mutex_);
            const auto vault_it = entry.metadata.find("is_vault_track");
            const bool has_vault_mask_flag =
                entry.metadata.find("musify_vault_masked") != entry.metadata.end() ||
                (vault_it != entry.metadata.end() && vault_it->second == "true");
            bool updated = false;

            if (current_track_.has_value() &&
                (current_track_->uri == entry.uri || current_track_->uid == entry.uid)) {
                const std::string prev_player =
                    meta_value_or_empty(*current_track_, "track_player");
                const std::string prev_media_type =
                    meta_value_or_empty(*current_track_, "media.type");
                const bool incoming_has_track_player =
                    entry.metadata.find("track_player") != entry.metadata.end();
                const bool incoming_has_media_type =
                    entry.metadata.find("media.type") != entry.metadata.end();
                const bool incoming_has_override =
                    entry.metadata.find("*track_player_override") != entry.metadata.end();
                const bool incoming_has_live =
                    entry.metadata.find("media.live") != entry.metadata.end();

                if (has_vault_mask_flag) {
                    current_track_->metadata = entry.metadata;
                    if (!is_vault_masked_entry(*current_track_) &&
                        track_info_provider_ != nullptr) {
                        if (const auto cached = track_info_provider_->getCached(current_track_->uri);
                            cached.has_value()) {
                            apply_track_info_locked(*current_track_, *cached);
                        }
                    }
                } else {
                    for (const auto& [k, v] : entry.metadata) {
                        current_track_->metadata[k] = v;
                    }
                }
                auto it = current_track_->metadata.find("duration");
                if (it != current_track_->metadata.end() && !it->second.empty()) {
                    char* end = nullptr;
                    const int64_t d = std::strtoll(it->second.c_str(), &end, 10);
                    if (end != it->second.c_str() && d > 0) duration_ms_ = d;
                }

                // If updated metadata changes `track_player` or `media.type`, re-classify and
                // hand over via `track_player_` if active.
                if (origin_ == PlaybackOrigin::kLocal &&
                    !SpotifyPlaybackPolicy::is_vault_entry(*current_track_) &&
                    !SpotifyPlaybackPolicy::is_local_entry(*current_track_) &&
                    (incoming_has_track_player || incoming_has_media_type ||
                     incoming_has_override || incoming_has_live)) {
                    if (incoming_has_track_player && !incoming_has_media_type && !incoming_has_override) {
                        const std::string explicit_tp =
                            meta_value_or_empty(*current_track_, "track_player");
                        if (!explicit_tp.empty()) {
                            current_track_->metadata["*track_player_override"] = explicit_tp;
                        }
                    }
                    classify_and_stamp_track_locked(*current_track_);
                    const std::string next_player =
                        meta_value_or_empty(*current_track_, "track_player");
                    const std::string next_media_type =
                        meta_value_or_empty(*current_track_, "media.type");
                    if ((next_player != prev_player || next_media_type != prev_media_type) &&
                        !next_player.empty() &&
                        next_player != prev_player &&
                        playback_phase_ != SessionPlaybackPhase::Idle &&
                        playback_phase_ != SessionPlaybackPhase::Halted) {
                        tp = track_player_;
                        cosmos = cosmos_track_player_;
                        if (snap.has_track && current_track_.has_value() &&
                            snap.track->uri == current_track_->uri && snap.state.position_ms >= 0) {
                            position_ms_ = snap.state.position_ms;
                        }
                        handover_pos_ms = position_ms_ > 0 ? position_ms_ : 0;
                        handover_paused = is_phase_paused(playback_phase_);
                        playback_id_ = generate_playback_id_32hex();
                        playback_phase_ = handover_paused ? SessionPlaybackPhase::Paused
                                                          : SessionPlaybackPhase::BufferingPlay;
                        handover_track = *current_track_;
                        video_start_ctx = build_video_start_context_locked(handover_track);
                        should_handover = true;
                        cmd_seq = ++command_seq_;
                    }
                }
                updated = true;
            }

            if (has_vault_mask_flag) {
                for (auto& queued : user_queue_) {
                    if (queued.uri == entry.uri || queued.uid == entry.uid) {
                        queued.metadata = entry.metadata;
                        if (!is_vault_masked_entry(queued) &&
                            track_info_provider_ != nullptr) {
                            if (const auto cached = track_info_provider_->getCached(queued.uri);
                                cached.has_value()) {
                                apply_track_info_locked(queued, *cached);
                            }
                        }
                        updated = true;
                    }
                }
            }

            if (updated && origin_ == PlaybackOrigin::kLocal) {
                bump_queue_revision_locked();
                emit_state_locked(!should_handover, &snap);
                emit_queue_locked();
                sc_cb = state_changed_callback_;
                qc_cb = queue_changed_callback_;
                sc_bytes = cached_state_bytes_;
                qc_bytes = cached_queue_bytes_;
                capture_connect_dispatch_locked(connect_bundle);
            }
        }
        if (sc_cb && !sc_bytes.empty()) sc_cb(sc_bytes.data(), sc_bytes.size());
        if (qc_cb && !qc_bytes.empty()) qc_cb(qc_bytes.data(), qc_bytes.size());
        dispatch_connect_listeners(connect_bundle);
        if (should_handover && tp) {
            tp->setCommandSequence(cmd_seq);
            if (cosmos && video_start_ctx.has_value()) {
                cosmos->setNextStartContext(std::move(*video_start_ctx));
            }
            tp->start(handover_track, rendering::StartReason::PlayCommand, handover_pos_ms, handover_paused);
        }
        return true;
    }
    return false;
}

bool ContextPlayerImpl::update_page(const uint8_t* payload, size_t len) {
    bool ok = false;
    std::vector<uint8_t> copy;
    if (payload && len > 0) copy.assign(payload, payload + len);
    run_on_actor_sync([this, &copy, &ok]() {
        ok = update_page_actor(copy.empty() ? nullptr : copy.data(), copy.size());
    });
    return ok;
}

bool ContextPlayerImpl::update_page_actor(const uint8_t* payload, size_t len) {
    if (!payload || len == 0) return false;
    std::string page_url, next_page_url;
    std::vector<context_view::Entry> tracks;
    if (decode_context_page(payload, len, page_url, next_page_url, tracks)) {
        const TrackPlayerSnapshot snap = snapshot_track_player_unlocked();
        StateChangedCallback sc_cb;
        QueueChangedCallback qc_cb;
        std::vector<uint8_t> sc_bytes;
        std::vector<uint8_t> qc_bytes;
        ConnectDispatchBundle connect_bundle;
        std::vector<PendingMetadataRequest> pending_metadata;
        {
            std::lock_guard<std::mutex> lock(mutex_);
            const int32_t iteration = context_processor_.get_current_iteration();
            context_processor_.parseLoadedContextPage(iteration, page_url, tracks, next_page_url);
            bump_queue_revision_locked();
            if (origin_ == PlaybackOrigin::kLocal) {
                decorate_local_queue_locked(pending_metadata);
                emit_state_locked(true, &snap);
                emit_queue_locked();
                sc_cb = state_changed_callback_;
                qc_cb = queue_changed_callback_;
                sc_bytes = cached_state_bytes_;
                qc_bytes = cached_queue_bytes_;
                capture_connect_dispatch_locked(connect_bundle);
            }
        }
        invalidate_next_track_unlocked();
        dispatch_metadata_requests(pending_metadata);
        if (sc_cb && !sc_bytes.empty()) sc_cb(sc_bytes.data(), sc_bytes.size());
        if (qc_cb && !qc_bytes.empty()) qc_cb(qc_bytes.data(), qc_bytes.size());
        dispatch_connect_listeners(connect_bundle);
        return true;
    }
    return false;
}

bool ContextPlayerImpl::update_view_uri(const uint8_t* payload, size_t len) {
    bool ok = false;
    std::vector<uint8_t> copy;
    if (payload && len > 0) copy.assign(payload, payload + len);
    run_on_actor_sync([this, &copy, &ok]() {
        ok = update_view_uri_actor(copy.empty() ? nullptr : copy.data(), copy.size());
    });
    return ok;
}

bool ContextPlayerImpl::update_view_uri_actor(const uint8_t* payload, size_t len) {
    if (!payload || len == 0) return false;
    std::string uri;
    if (decode_single_string(payload, len, uri)) {
        const TrackPlayerSnapshot snap = snapshot_track_player_unlocked();
        StateChangedCallback sc_cb;
        std::vector<uint8_t> sc_bytes;
        ConnectDispatchBundle connect_bundle;
        {
            std::lock_guard<std::mutex> lock(mutex_);
            view_uri_ = uri;
            if (origin_ == PlaybackOrigin::kLocal) {
                emit_state_locked(true, &snap);
                sc_cb = state_changed_callback_;
                sc_bytes = cached_state_bytes_;
                capture_connect_dispatch_locked(connect_bundle);
            }
        }
        if (sc_cb && !sc_bytes.empty()) sc_cb(sc_bytes.data(), sc_bytes.size());
        dispatch_connect_listeners(connect_bundle);
        return true;
    }
    return false;
}

bool ContextPlayerImpl::apply_signal_value(
        const std::string& signal_id,
        const std::string& parameters) {
    if (signal_id.empty()) {
        return false;
    }
    PLAYER_REMOTE_LOGI(
        "Applying signal signal_id=%s has_params=%d",
        signal_id.c_str(),
        parameters.empty() ? 0 : 1);

    if (signal_id == "pause" || signal_id == "interrupt" || signal_id == "fade-out") {
        {
            std::lock_guard<std::mutex> lock(mutex_);
            transition_to_local_locked();
            if (std::find(signals_.begin(), signals_.end(), signal_id) == signals_.end()) {
                if (signals_.size() >= 32) {
                    signals_.erase(signals_.begin());
                }
                signals_.push_back(signal_id);
            }
        }
        std::string reason;
        return pause_actor(reason) == EsperantoResponseError::Ok;
    }
    if (signal_id == "resume") {
        {
            std::lock_guard<std::mutex> lock(mutex_);
            transition_to_local_locked();
            if (std::find(signals_.begin(), signals_.end(), signal_id) == signals_.end()) {
                if (signals_.size() >= 32) {
                    signals_.erase(signals_.begin());
                }
                signals_.push_back(signal_id);
            }
        }
        std::string reason;
        return resume_actor(reason);
    }
    if (signal_id == "switch-to-video") {
        return handle_video_switch_signal(true);
    }
    if (signal_id == "switch-to-audio") {
        return handle_video_switch_signal(false);
    }

    const TrackPlayerSnapshot snap = snapshot_track_player_unlocked();
    StateChangedCallback sc_cb;
    std::vector<uint8_t> sc_bytes;
    ConnectDispatchBundle connect_bundle;
    {
        std::lock_guard<std::mutex> lock(mutex_);
        transition_to_local_locked();
        if (std::find(signals_.begin(), signals_.end(), signal_id) == signals_.end()) {
            if (signals_.size() >= 32) {
                signals_.erase(signals_.begin());
            }
            signals_.push_back(signal_id);
        }
        if (!parameters.empty()) {
            context_metadata_["signal." + signal_id] = parameters;
        }
        emit_state_locked(true, &snap);
        sc_cb = state_changed_callback_;
        sc_bytes = cached_state_bytes_;
        capture_connect_dispatch_locked(connect_bundle);
    }
    if (sc_cb && !sc_bytes.empty()) sc_cb(sc_bytes.data(), sc_bytes.size());
    dispatch_connect_listeners(connect_bundle);
    return true;
}

bool ContextPlayerImpl::signal(const uint8_t* payload, size_t len) {
    bool ok = false;
    std::vector<uint8_t> copy;
    if (payload && len > 0) copy.assign(payload, payload + len);
    run_on_actor_sync([this, &copy, &ok]() {
        ok = signal_actor(copy.empty() ? nullptr : copy.data(), copy.size());
    });
    return ok;
}

bool ContextPlayerImpl::signal_actor(const uint8_t* payload, size_t len) {
    if (!payload || len == 0) return false;
    DecodedSignalRequest req;
    if (!decode_signal_request_full(payload, len, req)) {
        return false;
    }
    return apply_signal_value(req.signal_id, req.parameters);
}

bool ContextPlayerImpl::set_sleep_timer(const uint8_t* payload, size_t len) {
    bool ok = false;
    std::vector<uint8_t> copy;
    if (payload && len > 0) copy.assign(payload, payload + len);
    run_on_actor_sync([this, &copy, &ok]() {
        ok = set_sleep_timer_actor(copy.empty() ? nullptr : copy.data(), copy.size());
    });
    return ok;
}

bool ContextPlayerImpl::set_sleep_timer_actor(const uint8_t* payload, size_t len) {
    if (!payload || len == 0) return false;
    DecodedSleepTimerRequest req;
    if (!decode_set_sleep_timer_request_full(payload, len, req)) {
        return false;
    }
    SleepTimerState next_timer;
    switch (req.action) {
        case DecodedSleepTimerRequest::Action::kClear:
            next_timer.mode = SleepTimerMode::kOff;
            next_timer.expires_at_ms = 0;
            PLAYER_REMOTE_LOGI("Sleep timer cleared");
            break;
        case DecodedSleepTimerRequest::Action::kDurationSeconds: {
            if (req.duration_seconds <= 0) {
                next_timer.mode = SleepTimerMode::kOff;
                next_timer.expires_at_ms = 0;
                PLAYER_REMOTE_LOGI("Sleep timer cleared (duration_seconds<=0)");
            } else {
                const int64_t now_ms = get_current_timestamp_ms();
                next_timer.mode = SleepTimerMode::kDuration;
                next_timer.expires_at_ms = now_ms + (req.duration_seconds * 1000LL);
                PLAYER_REMOTE_LOGI(
                    "Sleep timer set to duration=%lld s (expires_at=%lld)",
                    static_cast<long long>(req.duration_seconds),
                    static_cast<long long>(next_timer.expires_at_ms));
            }
            break;
        }
        case DecodedSleepTimerRequest::Action::kEndOfTrack:
            next_timer.mode = SleepTimerMode::kEndOfTrack;
            next_timer.expires_at_ms = 0;
            PLAYER_REMOTE_LOGI("Sleep timer set to end_of_track");
            break;
        case DecodedSleepTimerRequest::Action::kUnset:
            return false;
    }
    apply_sleep_timer_state(next_timer);
    return true;
}

bool ContextPlayerImpl::delete_session(const uint8_t* payload, size_t len) {
    bool ok = false;
    std::vector<uint8_t> copy;
    if (payload && len > 0) copy.assign(payload, payload + len);
    run_on_actor_sync([this, &copy, &ok]() {
        ok = delete_session_actor(copy.empty() ? nullptr : copy.data(), copy.size());
    });
    return ok;
}

bool ContextPlayerImpl::delete_session_actor(const uint8_t* payload, size_t len) {
    std::string target_session_id;
    if (!decode_delete_session_request(payload, len, target_session_id)) {
        LOGW("ContextPlayerImpl.deleteSession rejected malformed payload len=%zu", len);
        return false;
    }

    std::shared_ptr<rendering::TrackPlayer> tp;
    uint64_t cmd_seq = 0;
    StateChangedCallback sc_cb;
    QueueChangedCallback qc_cb;
    std::vector<uint8_t> sc_bytes;
    std::vector<uint8_t> qc_bytes;
    ConnectDispatchBundle connect_bundle;
    {
        std::lock_guard<std::mutex> lock(mutex_);
        if (!target_session_id.empty() && target_session_id != session_id_) {
            LOGI("ContextPlayerImpl.deleteSession ignoring mismatched target=%s current=%s",
                 target_session_id.c_str(), session_id_.c_str());
            return true;
        }
        transition_to_local_locked();
        if (!target_session_id.empty()) {
            LOGI("ContextPlayerImpl.deleteSession target=%s current=%s",
                 target_session_id.c_str(), session_id_.c_str());
        } else {
            LOGI("ContextPlayerImpl.deleteSession session_id=%s", session_id_.c_str());
        }
        tp = track_player_;
        session_id_.clear();
        session_interaction_id_.clear();
        session_page_instance_id_.clear();
        session_command_id_.clear();
        playback_id_.clear();
        signals_.clear();
        modes_.clear();
        video_switch_node_ = VideoSwitchNode{};
        music_video_node_ = MusicVideoNode{};
        video_persistence_state_ = VideoPersistenceState{};
        sleep_timer_ = SleepTimerState{};
        playback_phase_ = SessionPlaybackPhase::Idle;
        position_ms_ = 0;
        duration_ms_ = 0;
        current_track_.reset();
        user_queue_.clear();
        explicit_prev_tracks_.reset();
        context_processor_.clear();
        context_processor_.set_shuffling(shuffling_);
        cmd_seq = ++command_seq_;
        context_uri_.clear();
        context_url_.clear();
        context_metadata_.clear();
        page_metadata_.clear();
        bump_queue_revision_locked();
        emit_state_locked(false);
        emit_queue_locked();
        sc_cb = state_changed_callback_;
        qc_cb = queue_changed_callback_;
        sc_bytes = cached_state_bytes_;
        qc_bytes = cached_queue_bytes_;
        capture_connect_dispatch_locked(connect_bundle);
    }
    {
        std::lock_guard<std::mutex> slock(sleep_timer_mutex_);
        sleep_timer_mirror_ = SleepTimerState{};
        ++sleep_timer_epoch_;
    }
    sleep_timer_cv_.notify_all();

    if (tp) {
        tp->setCommandSequence(cmd_seq);
        tp->stop(rendering::StopReason::SessionDeleted);
    }
    if (sc_cb && !sc_bytes.empty()) sc_cb(sc_bytes.data(), sc_bytes.size());
    if (qc_cb && !qc_bytes.empty()) qc_cb(qc_bytes.data(), qc_bytes.size());
    dispatch_connect_listeners(connect_bundle);
    return true;
}

const uint8_t* ContextPlayerImpl::get_state(size_t* out_len) const {
    std::lock_guard<std::mutex> lock(mutex_);
    if (out_len) *out_len = cached_state_bytes_.size();
    return cached_state_bytes_.data();
}

std::vector<uint8_t> ContextPlayerImpl::get_state() const {
    std::lock_guard<std::mutex> lock(mutex_);
    return cached_state_bytes_;
}

const uint8_t* ContextPlayerImpl::get_queue(size_t* out_len) const {
    std::lock_guard<std::mutex> lock(mutex_);
    if (out_len) *out_len = cached_queue_bytes_.size();
    return cached_queue_bytes_.data();
}

std::vector<uint8_t> ContextPlayerImpl::get_queue() const {
    std::lock_guard<std::mutex> lock(mutex_);
    return cached_queue_bytes_;
}

std::string ContextPlayerImpl::get_error() const {
    std::lock_guard<std::mutex> lock(mutex_);
    return last_error_;
}

void ContextPlayerImpl::update_position_and_duration_locked(
        bool sync_position,
        const TrackPlayerSnapshot* player_snap) {
    if (player_snap != nullptr && player_snap->has_track && current_track_.has_value()) {
        const auto& tp_track = *player_snap->track;
        bool player_matches_current = false;
        if (tp_track.uri == current_track_->uri) {
            player_matches_current =
                tp_track.uid.empty() || current_track_->uid.empty() ||
                tp_track.uid == current_track_->uid;
        }
        if (player_matches_current) {
            if (sync_position && player_snap->state.position_ms >= 0) {
                position_ms_ = player_snap->state.position_ms;
            }
            if (player_snap->state.duration_ms > 0) {
                duration_ms_ = player_snap->state.duration_ms;
            }
        }
    }
    if (duration_ms_ <= 0 && current_track_.has_value()) {
        auto it = current_track_->metadata.find("duration");
        if (it != current_track_->metadata.end() && !it->second.empty()) {
            char* end = nullptr;
            const int64_t d = std::strtoll(it->second.c_str(), &end, 10);
            if (end != it->second.c_str() && d > 0) duration_ms_ = d;
        }
        if (duration_ms_ <= 0 && track_info_provider_ != nullptr) {
            if (const auto cached = track_info_provider_->getCached(current_track_->uri);
                cached.has_value() && cached->duration_ms > 0) {
                duration_ms_ = cached->duration_ms;
            }
        }
    }
}

void ContextPlayerImpl::emit_state_locked(
        bool sync_player_position,
        const TrackPlayerSnapshot* player_snap) {
    const int64_t now_ms = get_current_timestamp_ms();

    if (origin_ == PlaybackOrigin::kRemoteMirrored) {
        int64_t remote_duration = mirrored_state_.duration_ms;
        if (remote_duration <= 0 && mirrored_state_.current_track.has_value()) {
            const auto it = mirrored_state_.current_track->metadata.find("duration");
            if (it != mirrored_state_.current_track->metadata.end() && !it->second.empty()) {
                char* end = nullptr;
                const int64_t d = std::strtoll(it->second.c_str(), &end, 10);
                if (end != it->second.c_str() && d > 0) {
                    remote_duration = d;
                }
            }
        }

        // 1:1 with liborbit ConnectManager::onClusterUpdate (0xdb3260) ->
        // adjustTimestamps (0xdb28c0..0xdb2968) -> ConnectPlayer::playerState (0xda97a0):
        // Forward the clock-skew-adjusted timestamp and un-altered position_as_of_timestamp
        // verbatim so Dart's live ticker computes position(now) = pos + speed * (now - ts).
        const int64_t remote_timestamp_ms =
            mirrored_state_.timestamp_ms > 0 ? mirrored_state_.timestamp_ms : now_ms;
        const int64_t remote_position_ms =
            mirrored_state_.position_as_of_timestamp_ms >= 0
                ? mirrored_state_.position_as_of_timestamp_ms
                : 0;
        const bool actively_playing =
            mirrored_state_.is_playing &&
            !mirrored_state_.is_paused &&
            !mirrored_state_.is_buffering;
        const double active_speed =
            actively_playing
                ? (mirrored_state_.playback_speed > 0.0 ? mirrored_state_.playback_speed : 1.0)
                : 0.0;

        PlayerStateData data;
        data.timestamp = remote_timestamp_ms;
        data.context_uri = mirrored_state_.context_uri;
        data.context_url = mirrored_state_.context_url;
        data.context_restrictions = mirrored_state_.context_restrictions_bytes;
        data.restrictions = mirrored_state_.restrictions_bytes;
        data.play_origin = mirrored_state_.play_origin;
        data.page_index = mirrored_state_.page_index;
        data.track_index = mirrored_state_.track_index;
        data.track = mirrored_state_.current_track.has_value()
                         ? &mirrored_state_.current_track.value()
                         : nullptr;
        data.duration_ms = remote_duration;
        data.is_playing = mirrored_state_.is_playing;
        data.is_paused = mirrored_state_.is_paused;
        data.playback_speed = active_speed;
        data.has_playback_speed = true;
        data.position_as_of_timestamp = remote_position_ms;
        data.shuffling_context = mirrored_state_.shuffling;
        data.repeating_context = mirrored_state_.repeating_context;
        data.repeating_track = mirrored_state_.repeating_track;
        data.modes = mirrored_state_.modes;
        data.is_buffering = mirrored_state_.is_buffering;
        data.is_system_initiated = mirrored_state_.is_system_initiated;
        data.suppressions = mirrored_state_.suppressions;
        data.context_metadata = mirrored_state_.context_metadata;
        data.page_metadata = mirrored_state_.page_metadata;
        data.session_id = mirrored_state_.session_id;
        data.signals = mirrored_state_.signals;
        data.session_command_id = mirrored_state_.session_command_id;
        data.queue_revision = mirrored_state_.queue_revision;

        cached_state_bytes_ = StateEmitter::encode_player_state(data);

        // Field 8: playback_id (bytes)
        if (!mirrored_state_.playback_id.empty()) {
            const auto pid_bytes = playback_id_to_proto_bytes(mirrored_state_.playback_id);
            if (!pid_bytes.empty()) {
                encode_submessage_field(cached_state_bytes_, 8, pid_bytes);
            }
        }
        // Field 20: prev_tracks (repeated ProvidedTrack)
        for (const auto& pt : mirrored_state_.prev_tracks) {
            encode_submessage_field(cached_state_bytes_, 20, StateEmitter::encode_provided_track(pt));
        }
        // Field 21: next_tracks (repeated ProvidedTrack)
        for (const auto& nt : mirrored_state_.next_tracks) {
            encode_submessage_field(cached_state_bytes_, 21, StateEmitter::encode_provided_track(nt));
        }

        // Strict echo prevention: mirrored remote state NEVER populates Connect PutState snapshot.
        latest_connect_snapshot_ = ConnectPlayerSnapshot{};
        return;
    }

    update_position_and_duration_locked(sync_player_position, player_snap);

    const auto next_tracks = context_processor_.get_next_tracks(1);
    const bool has_next = !next_tracks.empty();
    const auto prev_tracks = explicit_prev_tracks_.has_value()
                                 ? *explicit_prev_tracks_
                                 : context_processor_.get_prev_tracks();
    const bool has_prev = !prev_tracks.empty();
    const bool has_queue = !user_queue_.empty();

    const bool playing_flag = is_phase_playing(playback_phase_);
    const bool paused_flag = is_phase_paused(playback_phase_);
    const bool buffering_flag = is_phase_buffering(playback_phase_);
    const bool repeating_ctx_flag =
        repeat_mode_ == SessionRepeatMode::Context ||
        repeat_mode_ == SessionRepeatMode::Track;
    const bool repeating_trk_flag =
        repeat_mode_ == SessionRepeatMode::Track;

    const bool supports_playback_speed =
        current_track_.has_value() &&
        (current_track_->uri.rfind("spotify:episode:", 0) == 0 ||
         current_track_->uri.rfind("spotify:show:", 0) == 0);
    const bool has_active_sleep_timer = (sleep_timer_.mode != SleepTimerMode::kOff);

    std::vector<std::string> effective_signals;
    std::unordered_map<std::string, std::vector<std::string>> computed_disallow_signals;
    evaluate_video_signals_and_restrictions_locked(effective_signals, computed_disallow_signals);

    const auto restrictions_bytes = restrictions_engine_.evaluate(
        playing_flag,
        paused_flag,
        has_prev,
        has_next,
        shuffling_,
        repeating_ctx_flag,
        repeating_trk_flag,
        has_queue,
        supports_playback_speed,
        has_active_sleep_timer,
        computed_disallow_signals);

    const context_view::Entry* track_ptr = current_track_.has_value() ? &current_track_.value() : nullptr;

    PlayerStateData data;
    data.timestamp = now_ms;
    data.context_uri = context_uri_;
    data.context_url = context_url_;
    // liborbit @ 0xf85e5c: playback-state restrictions belong on `restrictions` (tag 18),
    // NOT `context_restrictions` (tag 4, empty during normal playlist/collection playback).
    data.context_restrictions.clear();
    data.restrictions = restrictions_bytes;
    data.track = track_ptr;
    data.duration_ms = duration_ms_;
    data.is_playing = playing_flag;
    data.is_paused = paused_flag;
    data.playback_speed = (playback_phase_ == SessionPlaybackPhase::Playing) ? playback_speed_ : 0.0;
    data.has_playback_speed = playing_flag || paused_flag || buffering_flag || current_track_.has_value();
    data.position_as_of_timestamp = position_ms_;
    data.shuffling_context = shuffling_;
    data.repeating_context = repeating_ctx_flag;
    data.repeating_track = repeating_trk_flag;
    data.modes = modes_;
    data.is_buffering = buffering_flag;
    data.context_metadata = context_metadata_;
    data.page_metadata = page_metadata_;
    data.session_id = session_id_;
    data.signals = effective_signals;
    data.session_command_id = session_command_id_;
    data.play_origin = play_origin_;
    data.page_index = 0;
    data.track_index = context_processor_.get_current_index();
    data.queue_revision = queue_revision_;
    const PlaybackQualityData resolved_quality =
        playback_quality_provider_ ? playback_quality_provider_() : PlaybackQualityData{};
    data.playback_quality = resolved_quality;

    cached_state_bytes_ = StateEmitter::encode_player_state(data);
    if (!playback_id_.empty()) {
        const auto pid_bytes = playback_id_to_proto_bytes(playback_id_);
        if (!pid_bytes.empty()) {
            encode_submessage_field(cached_state_bytes_, 8, pid_bytes);
        }
    }

    latest_connect_snapshot_.timestamp_ms = now_ms;
    latest_connect_snapshot_.context_uri = context_uri_;
    latest_connect_snapshot_.context_url = context_url_;
    latest_connect_snapshot_.playback_id = playback_id_;
    latest_connect_snapshot_.session_id = session_id_;
    latest_connect_snapshot_.session_command_id = session_command_id_;
    latest_connect_snapshot_.interaction_id = session_interaction_id_;
    latest_connect_snapshot_.page_instance_id = session_page_instance_id_;
    latest_connect_snapshot_.last_command_sent_by_device_id = last_command_sent_by_device_id_;
    latest_connect_snapshot_.last_command_message_id = last_command_message_id_;
    latest_connect_snapshot_.queue_revision = queue_revision_;
    latest_connect_snapshot_.playback_phase = playback_phase_;
    latest_connect_snapshot_.repeat_mode = repeat_mode_;
    latest_connect_snapshot_.shuffling = shuffling_;
    latest_connect_snapshot_.playback_speed = playback_speed_;
    latest_connect_snapshot_.has_playback_speed_override = (playback_speed_ != 1.0);
    latest_connect_snapshot_.position_ms = position_ms_;
    latest_connect_snapshot_.duration_ms = duration_ms_;
    latest_connect_snapshot_.page_index = 0;
    latest_connect_snapshot_.track_index = data.track_index;
    latest_connect_snapshot_.current_track = current_track_;

    // 1:1 with liborbit `player.arch = "3"` `ListPlayerConfig` (`0x127f4b0`: `0x14` = 20)
    // -> `0x108a0c8` -> `ListState` (`0x10abac4`):
    // Populate up to 20 prev_tracks in OLDEST-TO-NEWEST order (front = oldest,
    // back = immediately preceding track).
    latest_connect_snapshot_.prev_tracks.clear();
    if (explicit_prev_tracks_.has_value()) {
        const auto& exp_prev = *explicit_prev_tracks_;
        const size_t start_idx =
            exp_prev.size() > kConnectMaxPrevTracks
                ? (exp_prev.size() - kConnectMaxPrevTracks)
                : 0;
        latest_connect_snapshot_.prev_tracks.reserve(exp_prev.size() - start_idx);
        for (size_t i = start_idx; i < exp_prev.size(); ++i) {
            latest_connect_snapshot_.prev_tracks.push_back(
                normalize_delimiter_entry(exp_prev[i]));
        }
    } else {
        // ContextProcessor::get_prev_tracks() returns newest-first (index_ - 1 down to 0).
        const size_t take_count = std::min(prev_tracks.size(), kConnectMaxPrevTracks);
        latest_connect_snapshot_.prev_tracks.reserve(take_count);
        for (size_t i = take_count; i > 0; --i) {
            latest_connect_snapshot_.prev_tracks.push_back(
                normalize_delimiter_entry(prev_tracks[i - 1]));
        }
    }

    // 1:1 with liborbit `player.arch = "3"` `ListPlayerConfig` (`0x127f4c8`: `0x50` = 80)
    // -> `0x108a0c8` -> `ListState` (`0x10abac4`):
    // First emit explicit user-queued tracks, then fill remaining capacity up to
    // 80 from chronological context lookahead (preserving spotify:delimiter).
    latest_connect_snapshot_.next_tracks.clear();
    const size_t queued_take = std::min(user_queue_.size(), kConnectMaxNextTracks);
    latest_connect_snapshot_.next_tracks.reserve(kConnectMaxNextTracks);
    for (size_t i = 0; i < queued_take; ++i) {
        latest_connect_snapshot_.next_tracks.push_back(
            normalize_delimiter_entry(user_queue_[i]));
    }
    const size_t remaining_next_cap =
        kConnectMaxNextTracks - latest_connect_snapshot_.next_tracks.size();
    if (remaining_next_cap > 0) {
        const auto lookahead = context_processor_.get_next_tracks(
            static_cast<int32_t>(remaining_next_cap));
        for (const auto& entry : lookahead) {
            if (latest_connect_snapshot_.next_tracks.size() >= kConnectMaxNextTracks) {
                break;
            }
            latest_connect_snapshot_.next_tracks.push_back(
                normalize_delimiter_entry(entry));
        }
    }

    latest_connect_snapshot_.restrictions_bytes = restrictions_bytes;
    latest_connect_snapshot_.play_origin = play_origin_;
    latest_connect_snapshot_.context_metadata = context_metadata_;
    latest_connect_snapshot_.page_metadata = page_metadata_;
    latest_connect_snapshot_.modes = modes_;
    latest_connect_snapshot_.signals = std::move(effective_signals);
    latest_connect_snapshot_.sleep_timer = sleep_timer_;
    latest_connect_snapshot_.playback_quality = resolved_quality;
    latest_connect_snapshot_.has_player_state =
        !context_uri_.empty() || !context_url_.empty() || current_track_.has_value();
}

void ContextPlayerImpl::add_player_state_listener(PlayerStateListener* listener) {
    if (listener == nullptr) {
        return;
    }
    std::lock_guard<std::mutex> lock(mutex_);
    if (std::find(player_state_listeners_.begin(), player_state_listeners_.end(), listener) ==
        player_state_listeners_.end()) {
        player_state_listeners_.push_back(listener);
    }
}

void ContextPlayerImpl::remove_player_state_listener(PlayerStateListener* listener) {
    std::lock_guard<std::mutex> lock(mutex_);
    player_state_listeners_.erase(
        std::remove(player_state_listeners_.begin(), player_state_listeners_.end(), listener),
        player_state_listeners_.end());
}

ContextPlayerImpl::ConnectPlayerSnapshot ContextPlayerImpl::snapshot_for_connect() const {
    std::lock_guard<std::mutex> lock(mutex_);
    if (origin_ == PlaybackOrigin::kRemoteMirrored) {
        return ConnectPlayerSnapshot{};
    }
    return latest_connect_snapshot_;
}

void ContextPlayerImpl::set_session_command_id(const std::string& command_id) {
    std::lock_guard<std::mutex> lock(mutex_);
    session_command_id_ = command_id;
}

void ContextPlayerImpl::capture_connect_dispatch_locked(ConnectDispatchBundle& out) {
    if (origin_ == PlaybackOrigin::kRemoteMirrored) {
        out.listeners.clear();
        out.snapshot = ConnectPlayerSnapshot{};
        out.track_changed = false;
        return;
    }
    out.listeners = player_state_listeners_;
    out.snapshot = latest_connect_snapshot_;
    out.track_changed = (playback_id_ != last_emitted_playback_id_);
    last_emitted_playback_id_ = playback_id_;
}

void ContextPlayerImpl::dispatch_connect_listeners(const ConnectDispatchBundle& bundle) {
    for (auto* listener : bundle.listeners) {
        if (listener != nullptr) {
            listener->on_player_state_changed(bundle.snapshot, bundle.track_changed);
        }
    }
}

bool ContextPlayerImpl::handle_connect_transfer_command(
        const json::JsonValue& parsed,
        const std::string& sent_by_device_id,
        uint32_t message_id,
        uint32_t target_alias_id) {
    std::string b64_data = parsed.get_string("data").value_or(std::string{});
    if (b64_data.empty()) {
        b64_data = parsed.get_string("transfer_state").value_or(std::string{});
    }
    if (b64_data.empty()) {
        PLAYER_REMOTE_LOGE("Connect transfer missing base64 `data` payload");
        std::lock_guard<std::mutex> lock(mutex_);
        last_error_ = "TRANSFER_MISSING_DATA";
        return false;
    }

    const auto decoded_bytes = decode_base64(b64_data);
    if (!decoded_bytes.has_value() || decoded_bytes->empty()) {
        PLAYER_REMOTE_LOGE("Connect transfer invalid base64 payload len=%zu", b64_data.size());
        std::lock_guard<std::mutex> lock(mutex_);
        last_error_ = "TRANSFER_INVALID_BASE64";
        return false;
    }

    TransferStateProto ts;
    if (!decode_transfer_state_proto(decoded_bytes->data(), decoded_bytes->size(), ts)) {
        PLAYER_REMOTE_LOGE(
            "Connect transfer failed to decode TransferState protobuf bytes=%zu",
            decoded_bytes->size());
        std::lock_guard<std::mutex> lock(mutex_);
        last_error_ = "TRANSFER_INVALID_PROTO";
        return false;
    }

    const std::string from_device_id =
        parsed.get_string("from_device_identifier").value_or(std::string{});
    const std::string effective_sender =
        !sent_by_device_id.empty() ? sent_by_device_id : from_device_id;

    // Resolve `options.restore_paused` ("restore" | "resume" | "pause", `liborbit` 0x13b84ec..0x13b8550)
    std::string restore_paused_mode =
        parsed.get_string("restore_paused").value_or(std::string{});
    if (const auto* opts = parsed.find("options"); opts != nullptr && opts->is_object()) {
        if (const auto rp = opts->get_string("restore_paused"); rp.has_value() && !rp->empty()) {
            restore_paused_mode = *rp;
        }
    }

    bool start_paused = ts.playback.is_paused;
    if (restore_paused_mode == "pause") {
        start_paused = true;
    } else if (restore_paused_mode == "resume") {
        start_paused = false;
    } else if (restore_paused_mode == "restore" || restore_paused_mode.empty()) {
        start_paused = ts.playback.is_paused;
    }

    // Extrapolate playback position when source was actively playing.
    int64_t seek_pos_ms = std::max<int64_t>(0, static_cast<int64_t>(ts.playback.position_as_of_timestamp_ms));
    const double transfer_speed =
        (ts.playback.has_playback_speed && ts.playback.playback_speed > 0.0)
            ? ts.playback.playback_speed
            : (ts.options.playback_speed.has_value() && *ts.options.playback_speed > 0.0
                   ? *ts.options.playback_speed
                   : 1.0);
    if (!ts.playback.is_paused && ts.playback.timestamp_ms > 0) {
        const int64_t now_ms = get_current_timestamp_ms();
        if (now_ms > ts.playback.timestamp_ms) {
            const double elapsed = static_cast<double>(now_ms - ts.playback.timestamp_ms) * transfer_speed;
            seek_pos_ms += static_cast<int64_t>(std::llround(elapsed));
        }
    }

    // Select context from session (primary `context`, fallback `main_context`).
    TransferContextProto& active_ctx =
        (!ts.current_session.context.uri.empty() ||
         !ts.current_session.context.url.empty() ||
         !ts.current_session.context.all_tracks.empty())
            ? ts.current_session.context
            : ts.current_session.main_context;

    std::string ctx_uri = active_ctx.uri;
    std::string ctx_url = active_ctx.url;
    std::unordered_map<std::string, std::string> ctx_md = active_ctx.metadata;
    std::unordered_map<std::string, std::string> page_md;
    std::vector<context_view::Entry> tracks = active_ctx.all_tracks;
    std::vector<size_t> page_track_offsets = active_ctx.page_track_offsets;
    std::string page_url = active_ctx.first_page_url;
    std::string next_page_url = active_ctx.first_next_page_url;

    // Resolve missing context tracks via ContextResolveClient OUTSIDE mutex_.
    if (tracks.empty() && (!ctx_url.empty() || !ctx_uri.empty())) {
        const std::string& resolve_target = !ctx_url.empty() ? ctx_url : ctx_uri;
        PLAYER_REMOTE_LOGI(
            "Connect transfer resolving context target=%s from_device=%s restore_paused=%s",
            sanitize_url_for_log(resolve_target).c_str(),
            from_device_id.c_str(),
            restore_paused_mode.c_str());
        const ContextResolveResult resolved = context_resolve_client_.resolve(resolve_target);
        if (resolved.ok && resolved.context.has_value()) {
            const auto& rctx = *resolved.context;
            if (ctx_uri.empty() && !rctx.uri.empty()) ctx_uri = rctx.uri;
            if (ctx_url.empty() && !rctx.url.empty()) ctx_url = rctx.url;
            for (const auto& [k, v] : rctx.metadata) {
                if (ctx_md.find(k) == ctx_md.end()) {
                    ctx_md[k] = v;
                }
            }
            if (!rctx.pages.empty()) {
                page_md = rctx.pages.front().metadata;
            }
            tracks = rctx.all_tracks;
            page_track_offsets = rctx.page_track_offsets;
            page_url = rctx.first_page_url;
            next_page_url = rctx.first_next_page_url;
        } else {
            PLAYER_REMOTE_LOGW(
                "Connect transfer context resolve failed (%s); falling back to current_track if present",
                resolved.error_message.c_str());
        }
    }

    if (tracks.empty() && ts.playback.current_track.has_value() &&
        !ts.playback.current_track->uri.empty()) {
        context_view::Entry cur = *ts.playback.current_track;
        if (cur.uid.empty()) {
            cur.uid = !ts.current_session.current_uid.empty()
                          ? ts.current_session.current_uid
                          : generate_hex_track_uid_20();
        }
        tracks.push_back(std::move(cur));
    }

    if (tracks.empty() && ts.queue.tracks.empty()) {
        PLAYER_REMOTE_LOGE(
            "Connect transfer has zero playable tracks (context_uri=%s)",
            ctx_uri.c_str());
        std::lock_guard<std::mutex> lock(mutex_);
        last_error_ = "TRANSFER_NO_PLAYABLE_TRACKS";
        return false;
    }

    // Merge base options + session option_overrides.
    OptionOverrides merged_opts = ts.options;
    if (ts.current_session.option_overrides.shuffling_context.has_value()) {
        merged_opts.shuffling_context = ts.current_session.option_overrides.shuffling_context;
    }
    if (ts.current_session.option_overrides.repeating_context.has_value()) {
        merged_opts.repeating_context = ts.current_session.option_overrides.repeating_context;
    }
    if (ts.current_session.option_overrides.repeating_track.has_value()) {
        merged_opts.repeating_track = ts.current_session.option_overrides.repeating_track;
    }
    if (ts.current_session.option_overrides.playback_speed.has_value()) {
        merged_opts.playback_speed = ts.current_session.option_overrides.playback_speed;
    }
    for (const auto& [mk, mv] : ts.current_session.option_overrides.modes) {
        merged_opts.modes[mk] = mv;
    }

    const std::string target_uid =
        !ts.current_session.current_uid.empty()
            ? ts.current_session.current_uid
            : (ts.playback.current_track.has_value() ? ts.playback.current_track->uid : std::string{});
    const std::string target_uri =
        ts.playback.current_track.has_value() ? ts.playback.current_track->uri : std::string{};

    std::shared_ptr<rendering::TrackPlayer> tp;
    std::shared_ptr<rendering::CosmosTrackPlayer> cosmos;
    std::optional<rendering::VideoStartContext> video_start_ctx;
    context_view::Entry track_to_play;
    uint64_t cmd_seq = 0;
    bool result_ok = false;
    StateChangedCallback sc_cb;
    QueueChangedCallback qc_cb;
    std::vector<uint8_t> sc_bytes, qc_bytes;
    ConnectDispatchBundle connect_bundle;
    std::vector<PendingMetadataRequest> pending_metadata;
    bool update_sleep_timer_thread = false;

    run_on_actor_sync([&]() {
        {
            std::lock_guard<std::mutex> lock(mutex_);
        transition_to_local_locked();
        last_command_sent_by_device_id_ = effective_sender;
        last_command_message_id_ = message_id;
        last_command_target_alias_id_ = target_alias_id;
        if (auto scid = parsed.get_string("session_command_id"); scid.has_value() && !scid->empty()) {
            session_command_id_ = *scid;
        } else if (message_id > 0) {
            session_command_id_ = "connect-" + std::to_string(message_id);
        }

        context_uri_ = ctx_uri;
        context_url_ = ctx_url;
        context_metadata_ = std::move(ctx_md);
        page_metadata_ = std::move(page_md);
        play_origin_ = ts.current_session.play_origin;
        if (!ts.current_session.original_session_id.empty()) {
            session_id_ = ts.current_session.original_session_id;
        } else {
            session_id_ = generate_session_id_base62();
        }
        session_interaction_id_ = generate_uuid_v4();
        session_page_instance_id_ = generate_uuid_v4();

        if (merged_opts.shuffling_context.has_value()) {
            shuffling_ = *merged_opts.shuffling_context;
        }
        apply_repeat_overrides_locked(
            merged_opts.repeating_context,
            merged_opts.repeating_track);
        playback_speed_ = transfer_speed;
        modes_ = merged_opts.modes;

        user_queue_ = ts.queue.tracks;
        bump_queue_revision_locked();

        const int32_t init_idx = resolve_initial_track_index(
            tracks,
            target_uid,
            target_uri,
            std::nullopt,
            -1,
            page_track_offsets);

        if (!shuffling_) {
            context_processor_.set_shuffling(false);
        }
        context_processor_.set_context(
            context_uri_,
            page_url,
            tracks,
            next_page_url,
            init_idx);
        context_processor_.set_shuffling(shuffling_);

        std::optional<context_view::Entry> chosen_track;
        if (ts.queue.is_playing_queue && ts.playback.current_track.has_value() &&
            !ts.playback.current_track->uri.empty()) {
            chosen_track = ts.playback.current_track;
            if (chosen_track->uid.empty()) {
                chosen_track->uid = generate_hex_track_uid_20();
            }
            chosen_track->provider = "queue";
            chosen_track->metadata["is_queued"] = "true";
            chosen_track->metadata["provider"] = "queue";
            if (!user_queue_.empty() &&
                (user_queue_.front().uid == chosen_track->uid ||
                 user_queue_.front().uri == chosen_track->uri)) {
                user_queue_.erase(user_queue_.begin());
            }
        } else {
            chosen_track = context_processor_.get_current_track();
            if (ts.playback.current_track.has_value() &&
                !ts.playback.current_track->uri.empty() &&
                (!chosen_track.has_value() ||
                 chosen_track->uri != ts.playback.current_track->uri)) {
                chosen_track = ts.playback.current_track;
                if (chosen_track->uid.empty()) {
                    chosen_track->uid = generate_hex_track_uid_20();
                }
            }
        }

        if (ts.sleep_timer.kind == TransferSleepTimerProto::Kind::kNone) {
            sleep_timer_ = SleepTimerState{};
            update_sleep_timer_thread = true;
        } else if (ts.sleep_timer.kind == TransferSleepTimerProto::Kind::kTimestamp &&
                   ts.sleep_timer.timestamp_ms > 0) {
            sleep_timer_.mode = SleepTimerMode::kDuration;
            sleep_timer_.expires_at_ms = ts.sleep_timer.timestamp_ms;
            update_sleep_timer_thread = true;
        } else if (ts.sleep_timer.kind == TransferSleepTimerProto::Kind::kEndOfTrack) {
            sleep_timer_.mode = SleepTimerMode::kEndOfTrack;
            sleep_timer_.expires_at_ms = 0;
            update_sleep_timer_thread = true;
        }

        if (chosen_track.has_value() && !chosen_track->uri.empty()) {
            begin_track_transition_locked(
                *chosen_track,
                start_paused ? SessionPlaybackPhase::Paused
                             : SessionPlaybackPhase::BufferingPlay);
            position_ms_ = seek_pos_ms;
            decorate_local_queue_locked(pending_metadata);
            classify_and_stamp_track_locked(*current_track_);
            track_to_play = *current_track_;
            tp = track_player_;
            cosmos = cosmos_track_player_;
            video_start_ctx = build_video_start_context_locked(track_to_play);
            cmd_seq = ++command_seq_;
        } else {
            current_track_.reset();
            explicit_prev_tracks_.reset();
            playback_id_.clear();
            playback_phase_ = SessionPlaybackPhase::Idle;
            position_ms_ = 0;
            duration_ms_ = 0;
            decorate_local_queue_locked(pending_metadata);
        }

        emit_state_locked(false);
        emit_queue_locked();
        sc_cb = state_changed_callback_;
        qc_cb = queue_changed_callback_;
        sc_bytes = cached_state_bytes_;
        qc_bytes = cached_queue_bytes_;
        capture_connect_dispatch_locked(connect_bundle);
        }

        dispatch_metadata_requests(pending_metadata);

        if (update_sleep_timer_thread) {
            SleepTimerState st_copy;
            {
                std::lock_guard<std::mutex> plock(mutex_);
                st_copy = sleep_timer_;
            }
            {
                std::lock_guard<std::mutex> slock(sleep_timer_mutex_);
                sleep_timer_mirror_ = st_copy;
                ++sleep_timer_epoch_;
                if (st_copy.mode == SleepTimerMode::kDuration && st_copy.expires_at_ms > 0) {
                    ensure_sleep_timer_thread_locked();
                }
            }
            sleep_timer_cv_.notify_all();
        }

        PLAYER_REMOTE_LOGI(
            "Connect transfer applied: uri=%s track=%s pos=%lldms paused=%d queue=%zu from=%s alias=%u",
            ctx_uri.c_str(),
            track_to_play.uri.c_str(),
            static_cast<long long>(seek_pos_ms),
            start_paused ? 1 : 0,
            ts.queue.tracks.size(),
            effective_sender.c_str(),
            target_alias_id);

        if (sc_cb && !sc_bytes.empty()) sc_cb(sc_bytes.data(), sc_bytes.size());
        if (qc_cb && !qc_bytes.empty()) qc_cb(qc_bytes.data(), qc_bytes.size());
        dispatch_connect_listeners(connect_bundle);
        if (tp && !track_to_play.uri.empty()) {
            tp->setCommandSequence(cmd_seq);
            tp->setPlaybackSpeed(transfer_speed);
            if (cosmos && video_start_ctx.has_value()) {
                cosmos->setNextStartContext(std::move(*video_start_ctx));
            }
            tp->start(track_to_play, rendering::StartReason::PlayCommand, seek_pos_ms, start_paused);
        }
        result_ok = !track_to_play.uri.empty();
    });
    return result_ok;
}

bool ContextPlayerImpl::apply_connect_remote_command(
    const std::string& endpoint,
    const std::string& command_json,
    const std::string& sent_by_device_id,
    uint32_t message_id,
    uint32_t target_alias_id) {
    {
        std::lock_guard<std::mutex> lock(mutex_);
        const bool local_vault_active =
            origin_ == PlaybackOrigin::kLocal &&
            (SpotifyPlaybackPolicy::is_vault_context(
                 context_uri_, context_url_, context_metadata_, play_origin_) ||
             (context_uri_.empty() && current_track_.has_value() &&
              SpotifyPlaybackPolicy::is_vault_entry(*current_track_)));
        if (local_vault_active) {
            PLAYER_REMOTE_LOGW(
                "Rejecting inbound Connect command endpoint=%s while Vault context is active",
                endpoint.c_str());
            return false;
        }
    }
    const auto parsed = json::parse_json(command_json);
    const std::string resolved_endpoint =
        !endpoint.empty()
            ? endpoint
            : (parsed.has_value() ? parsed->get_string("endpoint").value_or(std::string{})
                                  : std::string{});
    const uint32_t effective_alias_id =
        resolve_target_alias_id(parsed.has_value() ? &*parsed : nullptr, target_alias_id);

    PLAYER_REMOTE_LOGI(
        "Inbound Connect command endpoint=%s sent_by=%s msg_id=%u alias=%u",
        resolved_endpoint.c_str(),
        sent_by_device_id.c_str(),
        message_id,
        effective_alias_id);

    auto record_command_meta_locked = [&]() {
        last_command_sent_by_device_id_ = sent_by_device_id;
        last_command_message_id_ = message_id;
        last_command_target_alias_id_ = effective_alias_id;
        if (parsed.has_value()) {
            if (auto scid = parsed->get_string("session_command_id");
                scid.has_value() && !scid->empty()) {
                session_command_id_ = std::move(*scid);
            } else if (message_id > 0) {
                session_command_id_ = "connect-" + std::to_string(message_id);
            }
        }
    };

    auto run_actor_with_meta = [&](std::function<bool()> fn) -> bool {
        bool ok = false;
        run_on_actor_sync([&]() {
            {
                std::lock_guard<std::mutex> lock(mutex_);
                record_command_meta_locked();
            }
            if (fn) {
                ok = fn();
            }
        });
        return ok;
    };

    if (resolved_endpoint == "transfer") {
        if (!parsed.has_value() || !parsed->is_object()) {
            PLAYER_REMOTE_LOGE("Connect transfer rejected: malformed JSON");
            return false;
        }
        return handle_connect_transfer_command(
            *parsed, sent_by_device_id, message_id, effective_alias_id);
    }
    if (resolved_endpoint == "pause") {
        return run_actor_with_meta([&]() { return pause(); });
    }
    if (resolved_endpoint == "resume") {
        return run_actor_with_meta([&]() { return resume(); });
    }
    if (resolved_endpoint == "stop") {
        return run_actor_with_meta([&]() { return stop(); });
    }
    if (resolved_endpoint == "skip_next") {
        bool override_restrictions = false;
        context_view::Entry target_track;
        if (parsed.has_value() && parsed->is_object()) {
            if (const auto* opts = parsed->find("options"); opts != nullptr && opts->is_object()) {
                override_restrictions = opts->get_bool("override_restrictions").value_or(false);
            }
            if (const auto* track_obj = parsed->find("track");
                track_obj != nullptr && track_obj->is_object()) {
                if (!parse_connect_json_track(*track_obj, target_track, "")) {
                    PLAYER_REMOTE_LOGW("Inbound skip_next: ignoring malformed target track JSON");
                }
            }
        }
        return run_actor_with_meta([&]() {
            return skip_next_impl(override_restrictions, target_track);
        });
    }
    if (resolved_endpoint == "skip_prev") {
        bool override_restrictions = false;
        bool allow_seeking = true;
        context_view::Entry target_track;
        if (parsed.has_value() && parsed->is_object()) {
            if (const auto top_allow = parsed->get_bool("allow_seeking"); top_allow.has_value()) {
                allow_seeking = *top_allow;
            }
            if (const auto* opts = parsed->find("options"); opts != nullptr && opts->is_object()) {
                override_restrictions = opts->get_bool("override_restrictions").value_or(false);
                if (const auto opt_allow = opts->get_bool("allow_seeking"); opt_allow.has_value()) {
                    allow_seeking = *opt_allow;
                }
            }
            if (const auto* track_obj = parsed->find("track");
                track_obj != nullptr && track_obj->is_object()) {
                if (!parse_connect_json_track(*track_obj, target_track, "")) {
                    PLAYER_REMOTE_LOGW("Inbound skip_prev: ignoring malformed target track JSON");
                }
            }
        }
        return run_actor_with_meta([&]() {
            return skip_prev_impl(override_restrictions, allow_seeking, target_track);
        });
    }
    if (resolved_endpoint == "seek_to") {
        if (!parsed.has_value()) {
            return false;
        }
        auto pos = parsed->get_int64("value");
        if (!pos.has_value()) {
            pos = parsed->get_int64("position");
        }
        if (!pos.has_value()) {
            return false;
        }
        int64_t target_pos = *pos;
        const auto rel = parsed->get_string("relative");
        return run_actor_with_meta([&]() {
            if (rel.has_value()) {
                if (*rel == "current") {
                    const TrackPlayerSnapshot snap = snapshot_track_player_unlocked();
                    std::lock_guard<std::mutex> lock(mutex_);
                    const int64_t base =
                        (snap.has_track && current_track_.has_value() &&
                         snap.track->uri == current_track_->uri && snap.state.position_ms >= 0)
                            ? snap.state.position_ms
                            : position_ms_;
                    target_pos = std::max<int64_t>(0, base + target_pos);
                } else if (*rel == "end") {
                    std::lock_guard<std::mutex> lock(mutex_);
                    target_pos = std::max<int64_t>(0, duration_ms_ + target_pos);
                }
            }
            return seek_to(target_pos);
        });
    }
    if (resolved_endpoint == "set_shuffling_context") {
        if (!parsed.has_value()) {
            return false;
        }
        const auto val = parsed->get_bool("value");
        if (!val.has_value()) {
            return false;
        }
        return run_actor_with_meta([&]() {
            set_shuffling_context(*val);
            return true;
        });
    }
    if (resolved_endpoint == "set_repeating_context") {
        if (!parsed.has_value()) {
            return false;
        }
        const auto val = parsed->get_bool("value");
        if (!val.has_value()) {
            return false;
        }
        return run_actor_with_meta([&]() {
            set_repeating_context(*val);
            return true;
        });
    }
    if (resolved_endpoint == "set_repeating_track") {
        if (!parsed.has_value()) {
            return false;
        }
        const auto val = parsed->get_bool("value");
        if (!val.has_value()) {
            return false;
        }
        return run_actor_with_meta([&]() {
            set_repeating_track(*val);
            return true;
        });
    }
    if (resolved_endpoint == "set_options") {
        if (!parsed.has_value()) {
            return false;
        }
        run_on_actor_sync([&]() {
            const TrackPlayerSnapshot snap = snapshot_track_player_unlocked();
            std::shared_ptr<rendering::TrackPlayer> tp;
            std::optional<double> updated_speed;
            bool queue_or_repeat_changed = false;
            StateChangedCallback sc_cb;
            QueueChangedCallback qc_cb;
            std::vector<uint8_t> sc_bytes, qc_bytes;
            ConnectDispatchBundle connect_bundle;
            std::vector<PendingMetadataRequest> pending_metadata;
            {
                std::lock_guard<std::mutex> lock(mutex_);
                transition_to_local_locked();
                record_command_meta_locked();
                if (snap.has_track && current_track_.has_value() &&
                    snap.track->uri == current_track_->uri && snap.state.position_ms >= 0) {
                    position_ms_ = snap.state.position_ms;
                }
                if (const auto sh = parsed->get_bool("shuffling_context")) {
                    const bool shuffle_changed = (shuffling_ != *sh);
                    shuffling_ = *sh;
                    context_processor_.set_shuffling(shuffling_);
                    if (shuffle_changed) {
                        queue_or_repeat_changed = true;
                        bump_queue_revision_locked();
                        decorate_local_queue_locked(pending_metadata);
                    }
                }
                const auto prev_repeat = repeat_mode_;
                apply_repeat_overrides_locked(
                    parsed->get_bool("repeating_context"),
                    parsed->get_bool("repeating_track"));
                if (repeat_mode_ != prev_repeat) {
                    queue_or_repeat_changed = true;
                }
                if (const auto spd = parsed->get_double("playback_speed");
                    spd.has_value() && *spd > 0.0) {
                    playback_speed_ = *spd;
                    updated_speed = playback_speed_;
                    tp = track_player_;
                }
                if (const auto* modes_obj = parsed->find("modes");
                    modes_obj != nullptr && modes_obj->is_object()) {
                    for (const auto& [mk, mv] : modes_obj->object_value) {
                        if (mv.is_string()) {
                            modes_[mk] = mv.string_value;
                        }
                    }
                }
                emit_state_locked(false, &snap);
                emit_queue_locked();
                sc_cb = state_changed_callback_;
                qc_cb = queue_changed_callback_;
                sc_bytes = cached_state_bytes_;
                qc_bytes = cached_queue_bytes_;
                capture_connect_dispatch_locked(connect_bundle);
            }
            dispatch_metadata_requests(pending_metadata);
            if (queue_or_repeat_changed) {
                invalidate_next_track_unlocked();
            }
            if (tp && updated_speed.has_value()) {
                tp->setPlaybackSpeed(*updated_speed);
            }
            if (sc_cb && !sc_bytes.empty()) sc_cb(sc_bytes.data(), sc_bytes.size());
            if (qc_cb && !qc_bytes.empty()) qc_cb(qc_bytes.data(), qc_bytes.size());
            dispatch_connect_listeners(connect_bundle);
        });
        return true;
    }
    if (resolved_endpoint == "add_to_queue") {
        if (!parsed.has_value()) {
            return false;
        }
        const auto* track_obj = parsed->find("track");
        if (track_obj == nullptr || !track_obj->is_object()) {
            return false;
        }
        context_view::Entry entry;
        if (!parse_connect_json_track(*track_obj, entry, "queue") || entry.uri.empty()) {
            return false;
        }
        entry.provider = "queue";
        entry.metadata["is_queued"] = "true";
        entry.metadata["provider"] = "queue";

        run_on_actor_sync([&]() {
            const TrackPlayerSnapshot snap = snapshot_track_player_unlocked();
            QueueChangedCallback qc_cb;
            std::vector<uint8_t> qc_bytes;
            StateChangedCallback sc_cb;
            std::vector<uint8_t> sc_bytes;
            ConnectDispatchBundle connect_bundle;
            std::vector<PendingMetadataRequest> pending_metadata;
            {
                std::lock_guard<std::mutex> lock(mutex_);
                transition_to_local_locked();
                record_command_meta_locked();
                user_queue_.push_back(std::move(entry));
                bump_queue_revision_locked();
                decorate_local_queue_locked(pending_metadata);
                emit_queue_locked();
                emit_state_locked(true, &snap);
                qc_cb = queue_changed_callback_;
                qc_bytes = cached_queue_bytes_;
                sc_cb = state_changed_callback_;
                sc_bytes = cached_state_bytes_;
                capture_connect_dispatch_locked(connect_bundle);
            }
            invalidate_next_track_unlocked();
            dispatch_metadata_requests(pending_metadata);
            if (qc_cb && !qc_bytes.empty()) qc_cb(qc_bytes.data(), qc_bytes.size());
            if (sc_cb && !sc_bytes.empty()) sc_cb(sc_bytes.data(), sc_bytes.size());
            dispatch_connect_listeners(connect_bundle);
        });
        return true;
    }
    if (resolved_endpoint == "set_queue") {
        if (!parsed.has_value() || !parsed->is_object()) {
            return false;
        }
        const auto* next_arr = parsed->find("next_tracks");
        const auto* prev_arr = parsed->find("prev_tracks");
        if ((next_arr == nullptr || !next_arr->is_array()) &&
            (prev_arr == nullptr || !prev_arr->is_array())) {
            return false;
        }

        std::vector<context_view::Entry> next_tracks;
        if (next_arr != nullptr && next_arr->is_array()) {
            for (const auto& item : next_arr->array_value) {
                context_view::Entry entry;
                if (parse_connect_json_track(item, entry, "context") &&
                    !entry.uri.empty() && !entry.is_delimiter()) {
                    next_tracks.push_back(std::move(entry));
                }
            }
        }
        std::vector<context_view::Entry> prev_tracks;
        const bool has_prev_arr = (prev_arr != nullptr && prev_arr->is_array());
        if (has_prev_arr) {
            for (const auto& item : prev_arr->array_value) {
                context_view::Entry entry;
                if (parse_connect_json_track(item, entry, "context") &&
                    !entry.uri.empty() && !entry.is_delimiter()) {
                    prev_tracks.push_back(std::move(entry));
                }
            }
        }
        const auto incoming_rev = parse_json_uint64_or_string(*parsed, "queue_revision");

        run_on_actor_sync([&]() {
            const TrackPlayerSnapshot snap = snapshot_track_player_unlocked();
            QueueChangedCallback qc_cb;
            std::vector<uint8_t> qc_bytes;
            StateChangedCallback sc_cb;
            std::vector<uint8_t> sc_bytes;
            ConnectDispatchBundle connect_bundle;
            std::vector<PendingMetadataRequest> pending_metadata;
            {
                std::lock_guard<std::mutex> lock(mutex_);
                transition_to_local_locked();
                record_command_meta_locked();
                if (next_arr != nullptr && next_arr->is_array()) {
                    user_queue_.clear();
                    std::vector<context_view::Entry> remaining_context;
                    for (auto& t : next_tracks) {
                        if (t.is_delimiter() ||
                            ContextProcessor::is_delimiter(t.uri) ||
                            t.is_placeholder()) {
                            break;
                        }
                        const auto it = t.metadata.find("is_queued");
                        if ((it != t.metadata.end() && (it->second == "true" || it->second == "True")) ||
                            t.provider == "queue") {
                            t.provider = "queue";
                            t.metadata["is_queued"] = "true";
                            t.metadata["provider"] = "queue";
                            user_queue_.push_back(std::move(t));
                        } else {
                            const bool is_vault = SpotifyPlaybackPolicy::is_vault_entry(t);
                            t.provider = is_vault
                                             ? std::string(SpotifyPlaybackPolicy::kVaultProvider)
                                             : "context";
                            t.metadata["is_queued"] = "false";
                            t.metadata["provider"] = t.provider;
                            remaining_context.push_back(std::move(t));
                        }
                    }
                    context_processor_.set_next_tracks_slice(
                        remaining_context, kDefaultLookaheadMaxCount);
                }
                if (has_prev_arr) {
                    explicit_prev_tracks_ = std::move(prev_tracks);
                }
                if (incoming_rev.has_value() && *incoming_rev > queue_revision_) {
                    queue_revision_ = *incoming_rev;
                } else {
                    bump_queue_revision_locked();
                }
                decorate_local_queue_locked(pending_metadata);
                emit_queue_locked();
                emit_state_locked(true, &snap);
                qc_cb = queue_changed_callback_;
                qc_bytes = cached_queue_bytes_;
                sc_cb = state_changed_callback_;
                sc_bytes = cached_state_bytes_;
                capture_connect_dispatch_locked(connect_bundle);
            }
            invalidate_next_track_unlocked();
            dispatch_metadata_requests(pending_metadata);
            if (qc_cb && !qc_bytes.empty()) qc_cb(qc_bytes.data(), qc_bytes.size());
            if (sc_cb && !sc_bytes.empty()) sc_cb(sc_bytes.data(), sc_bytes.size());
            dispatch_connect_listeners(connect_bundle);
        });
        return true;
    }
    if (resolved_endpoint == "play_as_next_in_queue") {
        if (!parsed.has_value() || !parsed->is_object()) {
            return false;
        }
        std::vector<context_view::Entry> incoming;
        if (const auto* arr = parsed->find("tracks"); arr != nullptr && arr->is_array()) {
            for (const auto& item : arr->array_value) {
                context_view::Entry entry;
                if (parse_connect_json_track(item, entry, "queue") && !entry.uri.empty()) {
                    entry.provider = "queue";
                    entry.metadata["is_queued"] = "true";
                    entry.metadata["provider"] = "queue";
                    incoming.push_back(std::move(entry));
                }
            }
        } else if (const auto* single = parsed->find("track");
                   single != nullptr && single->is_object()) {
            context_view::Entry entry;
            if (parse_connect_json_track(*single, entry, "queue") && !entry.uri.empty()) {
                entry.provider = "queue";
                entry.metadata["is_queued"] = "true";
                entry.metadata["provider"] = "queue";
                incoming.push_back(std::move(entry));
            }
        }
        if (incoming.empty()) {
            return false;
        }

        run_on_actor_sync([&]() {
            const TrackPlayerSnapshot snap = snapshot_track_player_unlocked();
            QueueChangedCallback qc_cb;
            std::vector<uint8_t> qc_bytes;
            StateChangedCallback sc_cb;
            std::vector<uint8_t> sc_bytes;
            ConnectDispatchBundle connect_bundle;
            std::vector<PendingMetadataRequest> pending_metadata;
            {
                std::lock_guard<std::mutex> lock(mutex_);
                transition_to_local_locked();
                record_command_meta_locked();
                user_queue_.insert(user_queue_.begin(), incoming.begin(), incoming.end());
                bump_queue_revision_locked();
                decorate_local_queue_locked(pending_metadata);
                emit_queue_locked();
                emit_state_locked(true, &snap);
                qc_cb = queue_changed_callback_;
                qc_bytes = cached_queue_bytes_;
                sc_cb = state_changed_callback_;
                sc_bytes = cached_state_bytes_;
                capture_connect_dispatch_locked(connect_bundle);
            }
            invalidate_next_track_unlocked();
            dispatch_metadata_requests(pending_metadata);
            if (qc_cb && !qc_bytes.empty()) qc_cb(qc_bytes.data(), qc_bytes.size());
            if (sc_cb && !sc_bytes.empty()) sc_cb(sc_bytes.data(), sc_bytes.size());
            dispatch_connect_listeners(connect_bundle);
        });
        return true;
    }
    if (resolved_endpoint == "update_context") {
        if (!parsed.has_value() || !parsed->is_object()) {
            return false;
        }
        const json::JsonValue* ctx_node = parsed->find("context");
        if (ctx_node == nullptr || !ctx_node->is_object()) {
            ctx_node = &*parsed;
        }
        std::string ctx_uri;
        std::string ctx_url;
        std::unordered_map<std::string, std::string> ctx_md;
        std::unordered_map<std::string, std::string> page_md;
        std::vector<context_view::Entry> tracks;
        std::vector<size_t> page_track_offsets;
        std::string page_url;
        std::string next_page_url;
        parse_connect_json_context_node(
            *ctx_node,
            ctx_uri,
            ctx_url,
            ctx_md,
            page_md,
            tracks,
            page_track_offsets,
            page_url,
            next_page_url);
        if (ctx_uri.empty() && ctx_url.empty() && ctx_md.empty() && page_md.empty() && tracks.empty()) {
            return false;
        }

        bool update_ctx_ok = false;
        run_on_actor_sync([&]() {
            const TrackPlayerSnapshot snap = snapshot_track_player_unlocked();
            bool tracks_updated = false;
            StateChangedCallback sc_cb;
            QueueChangedCallback qc_cb;
            std::vector<uint8_t> sc_bytes, qc_bytes;
            ConnectDispatchBundle connect_bundle;
            std::vector<PendingMetadataRequest> pending_metadata;
            {
                std::lock_guard<std::mutex> lock(mutex_);
                if (!ctx_uri.empty() && !context_uri_.empty() && ctx_uri != context_uri_) {
                    PLAYER_REMOTE_LOGW(
                        "Connect update_context URI mismatch (incoming=%s current=%s)",
                        ctx_uri.c_str(),
                        context_uri_.c_str());
                    update_ctx_ok = false;
                    return;
                }
                transition_to_local_locked();
                record_command_meta_locked();
                if (!ctx_uri.empty()) context_uri_ = std::move(ctx_uri);
                if (!ctx_url.empty()) context_url_ = std::move(ctx_url);
                for (const auto& [k, v] : ctx_md) {
                    context_metadata_[k] = v;
                }
                for (const auto& [k, v] : page_md) {
                    page_metadata_[k] = v;
                }
                if (!tracks.empty()) {
                    tracks_updated = true;
                    int32_t preserve_idx = 0;
                    if (current_track_.has_value()) {
                        preserve_idx = resolve_initial_track_index(
                            tracks,
                            current_track_->uid,
                            current_track_->uri,
                            std::nullopt,
                            -1,
                            page_track_offsets);
                    }
                    context_processor_.set_context(
                        context_uri_, page_url, tracks, next_page_url, preserve_idx);
                    context_processor_.set_shuffling(shuffling_);
                }
                bump_queue_revision_locked();
                decorate_local_queue_locked(pending_metadata);
                emit_state_locked(true, &snap);
                emit_queue_locked();
                sc_cb = state_changed_callback_;
                qc_cb = queue_changed_callback_;
                sc_bytes = cached_state_bytes_;
                qc_bytes = cached_queue_bytes_;
                capture_connect_dispatch_locked(connect_bundle);
            }
            if (tracks_updated) {
                invalidate_next_track_unlocked();
            }
            dispatch_metadata_requests(pending_metadata);
            if (sc_cb && !sc_bytes.empty()) sc_cb(sc_bytes.data(), sc_bytes.size());
            if (qc_cb && !qc_bytes.empty()) qc_cb(qc_bytes.data(), qc_bytes.size());
            dispatch_connect_listeners(connect_bundle);
            update_ctx_ok = true;
        });
        return update_ctx_ok;
    }
    if (resolved_endpoint == "signal") {
        if (!parsed.has_value() || !parsed->is_object()) {
            return false;
        }
        std::string sig_id = parsed->get_string("signal_id").value_or(std::string{});
        if (sig_id.empty()) {
            sig_id = parsed->get_string("signal").value_or(std::string{});
        }
        if (sig_id.empty()) {
            return false;
        }
        const std::string params = parsed->get_string("parameters").value_or(std::string{});
        return run_actor_with_meta([&]() {
            return apply_signal_value(sig_id, params);
        });
    }
    if (resolved_endpoint == "set_sleep_timer") {
        if (!parsed.has_value() || !parsed->is_object()) {
            return false;
        }
        SleepTimerState next_timer;
        bool valid = false;
        if (parsed->find("clear") != nullptr ||
            parsed->get_string("timer_type").value_or(std::string{}) == "clear") {
            next_timer.mode = SleepTimerMode::kOff;
            next_timer.expires_at_ms = 0;
            valid = true;
        } else if (parsed->find("end_of_track") != nullptr ||
                   parsed->get_string("timer_type").value_or(std::string{}) == "end_of_track") {
            const auto* eot = parsed->find("end_of_track");
            if (eot != nullptr && eot->is_bool() && !eot->bool_value) {
                next_timer.mode = SleepTimerMode::kOff;
                next_timer.expires_at_ms = 0;
            } else {
                next_timer.mode = SleepTimerMode::kEndOfTrack;
                next_timer.expires_at_ms = 0;
            }
            valid = true;
        } else if (const auto* dur_obj = parsed->find("duration");
                   dur_obj != nullptr && dur_obj->is_object()) {
            if (const auto secs = dur_obj->get_int64("seconds"); secs.has_value()) {
                if (*secs <= 0) {
                    next_timer.mode = SleepTimerMode::kOff;
                    next_timer.expires_at_ms = 0;
                } else {
                    next_timer.mode = SleepTimerMode::kDuration;
                    next_timer.expires_at_ms = get_current_timestamp_ms() + (*secs * 1000LL);
                }
                valid = true;
            }
        } else if (const auto secs = parsed->get_int64("duration_seconds"); secs.has_value()) {
            if (*secs <= 0) {
                next_timer.mode = SleepTimerMode::kOff;
                next_timer.expires_at_ms = 0;
            } else {
                next_timer.mode = SleepTimerMode::kDuration;
                next_timer.expires_at_ms = get_current_timestamp_ms() + (*secs * 1000LL);
            }
            valid = true;
        } else if (const auto secs = parsed->get_int64("seconds"); secs.has_value()) {
            if (*secs <= 0) {
                next_timer.mode = SleepTimerMode::kOff;
                next_timer.expires_at_ms = 0;
            } else {
                next_timer.mode = SleepTimerMode::kDuration;
                next_timer.expires_at_ms = get_current_timestamp_ms() + (*secs * 1000LL);
            }
            valid = true;
        } else if (const auto ts_ms = parsed->get_int64("timestamp"); ts_ms.has_value()) {
            if (*ts_ms <= 0) {
                next_timer.mode = SleepTimerMode::kOff;
                next_timer.expires_at_ms = 0;
            } else {
                next_timer.mode = SleepTimerMode::kDuration;
                next_timer.expires_at_ms = *ts_ms;
            }
            valid = true;
        }
        if (!valid) {
            return false;
        }
        return run_actor_with_meta([&]() {
            apply_sleep_timer_state(next_timer);
            return true;
        });
    }
    if (resolved_endpoint == "play" || resolved_endpoint == "prepare_play") {
        if (!parsed.has_value()) {
            return false;
        }
        const bool is_prepare_play = (resolved_endpoint == "prepare_play");
        const auto* ctx_node = parsed->find("context");
        if (ctx_node != nullptr && !ctx_node->is_object() && !ctx_node->is_null()) {
            return false;
        }
        const bool has_context_obj = (ctx_node != nullptr && ctx_node->is_object());
        std::string ctx_uri;
        std::string ctx_url;
        std::unordered_map<std::string, std::string> ctx_md;
        std::unordered_map<std::string, std::string> page_md;
        std::vector<context_view::Entry> tracks;
        std::vector<size_t> page_track_offsets;
        std::string page_url;
        std::string next_page_url;
        if (has_context_obj) {
            parse_connect_json_context_node(
                *ctx_node,
                ctx_uri,
                ctx_url,
                ctx_md,
                page_md,
                tracks,
                page_track_offsets,
                page_url,
                next_page_url);
        }

        if (tracks.empty()) {
            if (const auto* top_track = parsed->find("track");
                top_track != nullptr && top_track->is_object()) {
                context_view::Entry entry;
                if (parse_connect_json_track(*top_track, entry, "context") && !entry.uri.empty()) {
                    tracks.push_back(std::move(entry));
                }
            }
        }

        bool initially_paused = is_prepare_play;
        int64_t seek_to_ms = parsed->get_int64("seek_to").value_or(0);
        std::string skip_to_uri;
        std::string skip_to_uid;
        std::optional<int64_t> skip_to_page_index;
        int64_t skip_to_index = -1;
        std::optional<bool> shuf_override;
        std::optional<bool> rep_ctx_override;
        std::optional<bool> rep_trk_override;
        std::optional<double> speed_override;

        if (const auto* opts = parsed->find("options");
            opts != nullptr && opts->is_object()) {
            if (!is_prepare_play) {
                initially_paused = opts->get_bool("initially_paused").value_or(false);
            }
            if (const auto opt_seek = opts->get_int64("seek_to"); opt_seek.has_value()) {
                seek_to_ms = *opt_seek;
            }
            if (const auto* skip_to = opts->find("skip_to");
                skip_to != nullptr && skip_to->is_object()) {
                skip_to_uri = skip_to->get_string("track_uri").value_or(std::string{});
                skip_to_uid = skip_to->get_string("track_uid").value_or(std::string{});
                if (const auto pi = skip_to->get_int64("page_index"); pi.has_value()) {
                    skip_to_page_index = *pi;
                }
                if (const auto ti = skip_to->get_int64("track_index"); ti.has_value()) {
                    skip_to_index = *ti;
                }
            }
            if (const auto* ov = opts->find("player_options_override");
                ov != nullptr && ov->is_object()) {
                shuf_override = ov->get_bool("shuffling_context");
                rep_ctx_override = ov->get_bool("repeating_context");
                rep_trk_override = ov->get_bool("repeating_track");
                if (const auto spd = ov->get_double("playback_speed");
                    spd.has_value() && *spd > 0.0) {
                    speed_override = *spd;
                }
            }
        }
        if (seek_to_ms < 0) {
            seek_to_ms = 0;
        }

        // URI-only play / prepare_play: resolve context tracks via ContextResolveClient OUTSIDE mutex_.
        bool same_loaded_context = false;
        if (tracks.empty() && has_context_obj && (!ctx_uri.empty() || !ctx_url.empty())) {
            {
                std::lock_guard<std::mutex> lock(mutex_);
                const bool uri_matches =
                    (!ctx_uri.empty() && ctx_uri == context_uri_) ||
                    (ctx_uri.empty() && !ctx_url.empty() && ctx_url == context_url_);
                same_loaded_context =
                    uri_matches && context_processor_.get_current_track().has_value();
            }
            if (!same_loaded_context) {
                const std::string& resolve_target = !ctx_url.empty() ? ctx_url : ctx_uri;
                PLAYER_REMOTE_LOGI(
                    "Connect %s resolving URI-only context target=%s",
                    resolved_endpoint.c_str(),
                    sanitize_url_for_log(resolve_target).c_str());
                const ContextResolveResult resolved = context_resolve_client_.resolve(resolve_target);
                if (resolved.ok && resolved.context.has_value()) {
                    const auto& rctx = *resolved.context;
                    if (ctx_uri.empty() && !rctx.uri.empty()) ctx_uri = rctx.uri;
                    if (ctx_url.empty() && !rctx.url.empty()) ctx_url = rctx.url;
                    for (const auto& [k, v] : rctx.metadata) {
                        if (ctx_md.find(k) == ctx_md.end()) {
                            ctx_md[k] = v;
                        }
                    }
                    if (!rctx.pages.empty() && page_md.empty()) {
                        page_md = rctx.pages.front().metadata;
                    }
                    tracks = rctx.all_tracks;
                    page_track_offsets = rctx.page_track_offsets;
                    page_url = rctx.first_page_url;
                    next_page_url = rctx.first_next_page_url;
                } else {
                    PLAYER_REMOTE_LOGW(
                        "Connect %s context resolve failed (%s) target=%s",
                        resolved_endpoint.c_str(),
                        resolved.error_message.c_str(),
                        sanitize_url_for_log(resolve_target).c_str());
                    if (skip_to_uri.empty()) {
                        std::lock_guard<std::mutex> lock(mutex_);
                        last_error_ = "CONTEXT_RESOLVE_FAILED";
                        return false;
                    }
                }
            }
        }

        if (tracks.empty() && !same_loaded_context && !skip_to_uri.empty()) {
            context_view::Entry entry;
            entry.uri = skip_to_uri;
            entry.uid = !skip_to_uid.empty() ? skip_to_uid : generate_hex_track_uid_20();
            entry.provider = "context";
            tracks.push_back(std::move(entry));
        }

        if (tracks.empty() && !has_context_obj) {
            const auto* top_track = parsed->find("track");
            if (top_track != nullptr || is_prepare_play) {
                return false;
            }
            return run_actor_with_meta([&]() { return resume(); });
        }
        if (has_context_obj && tracks.empty() && ctx_uri.empty() && ctx_url.empty()) {
            return false;
        }

        std::shared_ptr<rendering::TrackPlayer> tp;
        std::shared_ptr<rendering::CosmosTrackPlayer> cosmos;
        std::optional<rendering::VideoStartContext> video_start_ctx;
        context_view::Entry track_to_play;
        bool should_stop_player = false;
        uint64_t cmd_seq = 0;
        StateChangedCallback sc_cb;
        QueueChangedCallback qc_cb;
        std::vector<uint8_t> sc_bytes, qc_bytes;
        ConnectDispatchBundle connect_bundle;
        std::vector<PendingMetadataRequest> pending_metadata;
        run_on_actor_sync([&]() {
            {
                std::lock_guard<std::mutex> lock(mutex_);
            transition_to_local_locked();
            record_command_meta_locked();
            const std::string prev_context_uri = context_uri_;
            const std::string prev_context_url = context_url_;
            const bool context_changed =
                (ctx_uri != prev_context_uri) ||
                ((ctx_uri.empty() || (!ctx_url.empty() && !prev_context_url.empty())) &&
                 ctx_url != prev_context_url);
            if (!tracks.empty() || context_changed) {
                context_uri_ = std::move(ctx_uri);
                context_url_ = std::move(ctx_url);
                context_metadata_ = std::move(ctx_md);
                page_metadata_ = std::move(page_md);
            } else {
                if (!ctx_url.empty()) {
                    context_url_ = std::move(ctx_url);
                }
                if (!ctx_md.empty()) {
                    context_metadata_ = std::move(ctx_md);
                }
                if (!page_md.empty()) {
                    page_metadata_ = std::move(page_md);
                }
            }
            if (const auto* po = parsed->find("play_origin");
                po != nullptr && po->is_object()) {
                parse_connect_json_play_origin(*po, play_origin_);
            }
            std::string incoming_session_id;
            if (const auto* opts = parsed->find("options"); opts != nullptr && opts->is_object()) {
                if (const auto sid = opts->get_string("session_id");
                    sid.has_value() && !sid->empty()) {
                    incoming_session_id = *sid;
                }
            }
            session_id_ = !incoming_session_id.empty()
                              ? std::move(incoming_session_id)
                              : generate_session_id_base62();
            session_interaction_id_ = generate_uuid_v4();
            session_page_instance_id_ = generate_uuid_v4();
            apply_repeat_overrides_locked(rep_ctx_override, rep_trk_override);
            if (speed_override.has_value()) {
                playback_speed_ = *speed_override;
            }
            if (!tracks.empty()) {
                const int32_t init_idx = resolve_initial_track_index(
                    tracks,
                    skip_to_uid,
                    skip_to_uri,
                    skip_to_page_index,
                    skip_to_index,
                    page_track_offsets);
                if (shuf_override.has_value()) {
                    shuffling_ = *shuf_override;
                }
                if (!shuffling_) {
                    context_processor_.set_shuffling(false);
                }
                context_processor_.set_context(
                    context_uri_, page_url, tracks, next_page_url, init_idx);
                context_processor_.set_shuffling(shuffling_);
            } else if (has_context_obj) {
                if (context_changed) {
                    context_processor_.clear();
                    if (shuf_override.has_value()) {
                        shuffling_ = *shuf_override;
                    }
                    context_processor_.set_shuffling(shuffling_);
                } else {
                    if (shuf_override.has_value() && !*shuf_override) {
                        shuffling_ = false;
                        context_processor_.set_shuffling(false);
                    }
                    if (!skip_to_uid.empty()) {
                        context_processor_.skip_to_uid(skip_to_uid);
                    } else if (!skip_to_uri.empty()) {
                        context_processor_.skip_to_uri(skip_to_uri);
                    } else if (skip_to_index >= 0 &&
                               skip_to_index <= static_cast<int64_t>(INT32_MAX) &&
                               (!skip_to_page_index.has_value() || *skip_to_page_index == 0)) {
                        context_processor_.skip_to_index(static_cast<int32_t>(skip_to_index));
                    }
                    if (shuf_override.has_value() && *shuf_override) {
                        shuffling_ = true;
                        context_processor_.set_shuffling(true);
                    }
                }
            }
            bump_queue_revision_locked();
            if (const auto resolved_cur = context_processor_.get_current_track();
                resolved_cur.has_value() && !resolved_cur->uri.empty()) {
                begin_track_transition_locked(
                    *resolved_cur,
                    initially_paused ? SessionPlaybackPhase::Paused
                                     : SessionPlaybackPhase::BufferingPlay);
                position_ms_ = seek_to_ms;
                decorate_local_queue_locked(pending_metadata);
                classify_and_stamp_track_locked(*current_track_);
                track_to_play = *current_track_;
                tp = track_player_;
                cosmos = cosmos_track_player_;
                video_start_ctx = build_video_start_context_locked(track_to_play);
                cmd_seq = ++command_seq_;
            } else {
                current_track_.reset();
                explicit_prev_tracks_.reset();
                playback_id_.clear();
                playback_phase_ = SessionPlaybackPhase::Idle;
                position_ms_ = 0;
                duration_ms_ = 0;
                decorate_local_queue_locked(pending_metadata);
                tp = track_player_;
                should_stop_player = true;
                cmd_seq = ++command_seq_;
            }
            emit_state_locked(false);
            emit_queue_locked();
            sc_cb = state_changed_callback_;
            qc_cb = queue_changed_callback_;
            sc_bytes = cached_state_bytes_;
            qc_bytes = cached_queue_bytes_;
            capture_connect_dispatch_locked(connect_bundle);
            }
            dispatch_metadata_requests(pending_metadata);
            if (tp && should_stop_player) {
                tp->setCommandSequence(cmd_seq);
                tp->stop(rendering::StopReason::ContextEnded);
            }
            if (sc_cb && !sc_bytes.empty()) sc_cb(sc_bytes.data(), sc_bytes.size());
            if (qc_cb && !qc_bytes.empty()) qc_cb(qc_bytes.data(), qc_bytes.size());
            dispatch_connect_listeners(connect_bundle);
            if (tp && !should_stop_player && !track_to_play.uri.empty()) {
                tp->setCommandSequence(cmd_seq);
                if (speed_override.has_value()) {
                    tp->setPlaybackSpeed(*speed_override);
                }
                if (cosmos && video_start_ctx.has_value()) {
                    cosmos->setNextStartContext(std::move(*video_start_ctx));
                }
                tp->start(
                    track_to_play,
                    is_prepare_play ? rendering::StartReason::PreparePlay
                                    : rendering::StartReason::PlayCommand,
                    seek_to_ms,
                    initially_paused);
            }
        });
        return true;
    }

    PLAYER_REMOTE_LOGW("Unhandled inbound Connect command endpoint=%s", resolved_endpoint.c_str());
    return false;
}

void ContextPlayerImpl::emit_queue_locked() {
    if (origin_ == PlaybackOrigin::kRemoteMirrored) {
        const context_view::Entry* cur_ptr =
            mirrored_state_.current_track.has_value()
                ? &mirrored_state_.current_track.value()
                : nullptr;
        cached_queue_bytes_ = StateEmitter::encode_queue(
            cur_ptr,
            mirrored_state_.next_tracks,
            mirrored_state_.prev_tracks,
            mirrored_state_.queue_revision);
        return;
    }

    std::vector<context_view::Entry> combined_next;
    combined_next.reserve(user_queue_.size() + 50);

    // User-enqueued tracks precede context tracks in Spotify queue semantics.
    // Object B / Chain 2 (Esperanto EsQueue -> Dart UI, `0x108ad38`) preserves full
    // `TrackInfoProvider` display decoration while normalizing `spotify:delimiter` entries.
    for (const auto& entry : user_queue_) {
        combined_next.push_back(normalize_delimiter_entry(entry));
    }

    // Context lookahead tracks
    const auto ctx_next = context_processor_.get_next_tracks(kDefaultLookaheadMaxCount);
    for (const auto& entry : ctx_next) {
        combined_next.push_back(normalize_delimiter_entry(entry));
    }

    const auto raw_prev_tracks = explicit_prev_tracks_.has_value()
                                     ? *explicit_prev_tracks_
                                     : context_processor_.get_prev_tracks();
    std::vector<context_view::Entry> prev_tracks;
    prev_tracks.reserve(raw_prev_tracks.size());
    for (const auto& entry : raw_prev_tracks) {
        prev_tracks.push_back(normalize_delimiter_entry(entry));
    }
    const context_view::Entry* cur_ptr = current_track_.has_value() ? &current_track_.value() : nullptr;

    cached_queue_bytes_ = StateEmitter::encode_queue(
        cur_ptr,
        combined_next,
        prev_tracks,
        queue_revision_);
}

}  // namespace spotify::player
