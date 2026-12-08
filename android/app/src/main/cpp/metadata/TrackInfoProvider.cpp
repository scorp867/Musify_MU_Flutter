// ============================================================================
// 1:1 Replicated Spotify Native TrackInfoProvider & Extended-Metadata Client
// Sources:
// - `liborbit-jni-spotify.so` `TrackInfoProviderSetupImpl` (`0x383a92`, xref `0xf455d8`)
// - `liborbit-jni-spotify.so` `extended-metadata/v0/extended-metadata` (`0x36a5ea`, xref `0xc8c0ac`)
// - `liborbit-jni-spotify.so` `core-context-track-exts` `max_fetch_batch_size = 100` (`0x3e3851`, `0xf3d6c0..0xf3d6e4`)
// - `liborbit-jni-spotify.so` `core-mdata` `metadata_max_uri_extensions_per_batch = 0` (`0x3dbcb7`, `0x15d0744`, `0xc8b658`)
// - `com/spotify/extendedmetadata/proto/BatchedExtensionResponse.java`
// - `com/spotify/metadata/proto/Metadata$Track.java`, `com/spotify/metadata/proto/Metadata$Episode.java`
// ============================================================================

#include "TrackInfoProvider.h"

#include "../ProtobufWireHelper.h"
#include "../cache/DiskCache.h"

#include <algorithm>
#include <cctype>
#include <chrono>
#include <cstddef>
#include <cstring>
#include <string_view>

#ifdef __ANDROID__
#include <android/log.h>
#define TIP_LOG_TAG "MusifyTrackInfo"
#define TIP_LOGI(...) __android_log_print(ANDROID_LOG_INFO, TIP_LOG_TAG, __VA_ARGS__)
#define TIP_LOGW(...) __android_log_print(ANDROID_LOG_WARN, TIP_LOG_TAG, __VA_ARGS__)
#else
#define TIP_LOGI(...) do {} while (false)
#define TIP_LOGW(...) do {} while (false)
#endif

namespace spotify::metadata {

namespace {
constexpr const char* kExtendedMetadataPath = "/extended-metadata/v0/extended-metadata";

constexpr int32_t kKindTrackV4 = 10;
constexpr int32_t kKindEpisodeV4 = 12;
constexpr int32_t kKindCanvasV1 = 16;
constexpr int32_t kKindOriginalVideo = 85;
constexpr int32_t kKindAudioAssociations = 98;
constexpr int32_t kKindVideoAssociations = 99;
constexpr int32_t kKindPlaybackTrait = 212;

void updateDerivedMediaType(TrackInfo& target) {
    const bool has_audio = !target.files.empty() || !target.pass_through_url.empty();
    const bool has_video = !target.video_manifest_id.empty();
    if (has_video && has_audio) {
        target.media_type = "mixed";
    } else if (has_video) {
        target.media_type = "video";
    } else if (has_audio && target.media_type.empty()) {
        target.media_type = "audio";
    }
}

const char* mapCanvasTypeEnum(uint64_t raw_type) noexcept {
    switch (raw_type) {
        case 0:
            return "IMAGE";
        case 1:
            return "VIDEO";
        case 2:
            return "VIDEO_LOOPING";
        case 3:
            return "VIDEO_LOOPING_RANDOM";
        default:
            return "";
    }
}

std::optional<std::string> normalizeSpclientBaseUrl(std::string_view raw) {
    size_t start = 0;
    while (start < raw.size() && std::isspace(static_cast<unsigned char>(raw[start]))) {
        ++start;
    }
    size_t end = raw.size();
    while (end > start && std::isspace(static_cast<unsigned char>(raw[end - 1]))) {
        --end;
    }
    const std::string_view trimmed = raw.substr(start, end - start);
    if (trimmed.empty()) {
        return std::nullopt;
    }
    for (char c : trimmed) {
        if (static_cast<unsigned char>(c) <= 0x20U) {
            return std::nullopt;
        }
    }
    const auto starts_with_ci = [](std::string_view s, std::string_view prefix) -> bool {
        if (s.size() < prefix.size()) return false;
        for (size_t i = 0; i < prefix.size(); ++i) {
            if (std::tolower(static_cast<unsigned char>(s[i])) !=
                std::tolower(static_cast<unsigned char>(prefix[i]))) {
                return false;
            }
        }
        return true;
    };
    if (!starts_with_ci(trimmed, "https://") && !starts_with_ci(trimmed, "http://")) {
        return std::nullopt;
    }
    const size_t scheme_sep = trimmed.find("://");
    if (scheme_sep == std::string_view::npos || scheme_sep + 3 >= trimmed.size()) {
        return std::nullopt;
    }
    std::string out(trimmed);
    while (out.size() > scheme_sep + 3 && out.back() == '/') {
        out.pop_back();
    }
    if (out.size() <= scheme_sep + 3) {
        return std::nullopt;
    }
    return out;
}

int32_t decodeZigZag32(uint64_t raw) noexcept {
    const auto n = static_cast<uint32_t>(raw);
    return static_cast<int32_t>((n >> 1) ^ (~(n & 1U) + 1U));
}

std::string bytesToLowerHex(const uint8_t* bytes, size_t len) {
    static constexpr const char kHex[] = "0123456789abcdef";
    std::string out;
    out.resize(len * 2);
    for (size_t i = 0; i < len; ++i) {
        out[i * 2] = kHex[(bytes[i] >> 4) & 0x0F];
        out[i * 2 + 1] = kHex[bytes[i] & 0x0F];
    }
    return out;
}

std::string encode16ByteGidBase62(const uint8_t* gid16) {
    static constexpr const char kAlphabet[] =
        "0123456789abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ";
    uint8_t acc[16];
    std::memcpy(acc, gid16, 16);
    char out[22];
    for (int pos = 21; pos >= 0; --pos) {
        uint32_t rem = 0;
        for (int b = 0; b < 16; ++b) {
            const uint32_t cur = (rem << 8) | acc[b];
            acc[b] = static_cast<uint8_t>(cur / 62U);
            rem = cur % 62U;
        }
        out[pos] = kAlphabet[rem];
    }
    return std::string(out, 22);
}

void parseImageMessage(const uint8_t* data,
                       size_t len,
                       std::string& default_url,
                       std::string& small_url,
                       std::string& large_url,
                       std::string& xlarge_url) {
    const uint8_t* ptr = data;
    const uint8_t* end = data + len;
    std::string hex_id;
    uint64_t size_enum = 0;

    while (ptr < end) {
        uint64_t tag = 0;
        if (!player::decode_varint(ptr, end, tag)) return;
        const uint32_t field_num = static_cast<uint32_t>(tag >> 3);
        const uint32_t wire_type = static_cast<uint32_t>(tag & 0x07);

        if (field_num == 1 && wire_type == 2) {
            uint64_t blen = 0;
            if (!player::decode_varint(ptr, end, blen) || ptr + blen > end) return;
            if (blen > 0) {
                hex_id = bytesToLowerHex(ptr, static_cast<size_t>(blen));
            }
            ptr += blen;
        } else if (field_num == 2 && wire_type == 0) {
            if (!player::decode_varint(ptr, end, size_enum)) return;
        } else {
            if (!player::skip_field(ptr, end, wire_type)) return;
        }
    }

    if (hex_id.empty()) return;
    const std::string url = "https://i.scdn.co/image/" + hex_id;
    switch (size_enum) {
        case 0:
            if (default_url.empty()) default_url = url;
            break;
        case 1:
            if (small_url.empty()) small_url = url;
            break;
        case 2:
            if (large_url.empty()) large_url = url;
            break;
        case 3:
            if (xlarge_url.empty()) xlarge_url = url;
            break;
        default:
            if (default_url.empty()) default_url = url;
            break;
    }
}

void parseImageGroupMessage(const uint8_t* data,
                            size_t len,
                            TrackInfo& target) {
    const uint8_t* ptr = data;
    const uint8_t* end = data + len;
    while (ptr < end) {
        uint64_t tag = 0;
        if (!player::decode_varint(ptr, end, tag)) return;
        const uint32_t field_num = static_cast<uint32_t>(tag >> 3);
        const uint32_t wire_type = static_cast<uint32_t>(tag & 0x07);

        if (field_num == 1 && wire_type == 2) {
            uint64_t ilen = 0;
            if (!player::decode_varint(ptr, end, ilen) || ptr + ilen > end) return;
            parseImageMessage(
                ptr,
                static_cast<size_t>(ilen),
                target.image_url,
                target.image_small_url,
                target.image_large_url,
                target.image_xlarge_url);
            ptr += ilen;
        } else {
            if (!player::skip_field(ptr, end, wire_type)) return;
        }
    }
    if (target.image_url.empty()) {
        if (!target.image_large_url.empty()) target.image_url = target.image_large_url;
        else if (!target.image_small_url.empty()) target.image_url = target.image_small_url;
        else if (!target.image_xlarge_url.empty()) target.image_url = target.image_xlarge_url;
    }
}

bool parseAudioFileMsg(const uint8_t* data, size_t len, AudioFileDescriptor& out_file) {
    const uint8_t* ptr = data;
    const uint8_t* end = data + len;
    bool has_id = false;
    bool has_fmt = false;

    while (ptr < end) {
        uint64_t tag = 0;
        if (!player::decode_varint(ptr, end, tag)) return false;
        const uint32_t field_num = static_cast<uint32_t>(tag >> 3);
        const uint32_t wire_type = static_cast<uint32_t>(tag & 0x07);

        if (field_num == 1 && wire_type == 2) {
            uint64_t blen = 0;
            if (!player::decode_varint(ptr, end, blen) || ptr + blen > end) return false;
            if (blen > 0) {
                out_file.file_id_hex = bytesToLowerHex(ptr, static_cast<size_t>(blen));
                has_id = !out_file.file_id_hex.empty();
            }
            ptr += blen;
        } else if (field_num == 2 && wire_type == 0) {
            uint64_t fmt = 0;
            if (!player::decode_varint(ptr, end, fmt)) return false;
            out_file.format = static_cast<int32_t>(fmt);
            has_fmt = true;
        } else {
            if (!player::skip_field(ptr, end, wire_type)) return false;
        }
    }
    return has_id && has_fmt;
}

std::vector<uint8_t> buildBatchedExtendedMetadataRequest(
    const std::string& country,
    const std::string& catalogue,
    const std::vector<std::string>& uris) {
    std::vector<uint8_t> req;

    std::vector<uint8_t> header;
    player::encode_string_field(header, 1, country.empty() ? "US" : country);
    player::encode_string_field(header, 2, catalogue.empty() ? "free" : catalogue);
    player::encode_submessage_field(req, 1, header);

    for (const auto& uri : uris) {
        std::vector<uint8_t> entity_req;
        player::encode_string_field(entity_req, 1, uri);

        auto append_query = [&entity_req](uint32_t kind) {
            std::vector<uint8_t> q;
            player::encode_varint(q, (1U << 3) | 0U);
            player::encode_varint(q, kind);
            player::encode_submessage_field(entity_req, 2, q);
        };

        if (uri.rfind("spotify:episode:", 0) == 0) {
            append_query(static_cast<uint32_t>(kKindEpisodeV4));
            append_query(static_cast<uint32_t>(kKindPlaybackTrait));
            append_query(static_cast<uint32_t>(kKindOriginalVideo));
        } else {
            append_query(static_cast<uint32_t>(kKindTrackV4));
            append_query(static_cast<uint32_t>(kKindPlaybackTrait));
            append_query(static_cast<uint32_t>(kKindCanvasV1));
            append_query(static_cast<uint32_t>(kKindVideoAssociations));
            append_query(static_cast<uint32_t>(kKindAudioAssociations));
        }

        player::encode_submessage_field(req, 2, entity_req);
    }

    return req;
}

std::vector<uint8_t> buildPlaybackTraitBatchRequest(
    const std::string& country,
    const std::string& catalogue,
    const std::vector<std::string>& uris) {
    std::vector<uint8_t> req;

    std::vector<uint8_t> header;
    if (!country.empty()) player::encode_string_field(header, 1, country);
    if (!catalogue.empty()) player::encode_string_field(header, 2, catalogue);
    if (!header.empty()) {
        player::encode_submessage_field(req, 1, header);
    }

    for (const auto& uri : uris) {
        std::vector<uint8_t> entity_req;
        player::encode_string_field(entity_req, 1, uri);
        std::vector<uint8_t> q;
        player::encode_varint(q, (1U << 3) | 0U);
        player::encode_varint(q, static_cast<uint32_t>(kKindPlaybackTrait));
        player::encode_submessage_field(entity_req, 2, q);
        player::encode_submessage_field(req, 2, entity_req);
    }

    return req;
}

} // namespace

namespace {

constexpr uint8_t kTrackInfoMagic[4] = {'M', 'T', 'I', '1'};

void appendU32(std::vector<uint8_t>& out, uint32_t v) {
    out.push_back(static_cast<uint8_t>(v & 0xFFU));
    out.push_back(static_cast<uint8_t>((v >> 8) & 0xFFU));
    out.push_back(static_cast<uint8_t>((v >> 16) & 0xFFU));
    out.push_back(static_cast<uint8_t>((v >> 24) & 0xFFU));
}

void appendI64(std::vector<uint8_t>& out, int64_t v) {
    const uint64_t u = static_cast<uint64_t>(v);
    for (int i = 0; i < 8; ++i) {
        out.push_back(static_cast<uint8_t>((u >> (i * 8)) & 0xFFU));
    }
}

void appendStr(std::vector<uint8_t>& out, const std::string& s) {
    const uint32_t len = static_cast<uint32_t>(s.size());
    appendU32(out, len);
    if (len > 0) {
        out.insert(out.end(), s.begin(), s.end());
    }
}

bool readU32(const uint8_t*& p, const uint8_t* end, uint32_t& out) {
    if (static_cast<size_t>(end - p) < 4) return false;
    out = static_cast<uint32_t>(p[0]) |
          (static_cast<uint32_t>(p[1]) << 8) |
          (static_cast<uint32_t>(p[2]) << 16) |
          (static_cast<uint32_t>(p[3]) << 24);
    p += 4;
    return true;
}

bool readI64(const uint8_t*& p, const uint8_t* end, int64_t& out) {
    if (static_cast<size_t>(end - p) < 8) return false;
    uint64_t u = 0;
    for (int i = 0; i < 8; ++i) {
        u |= (static_cast<uint64_t>(p[i]) << (i * 8));
    }
    p += 8;
    out = static_cast<int64_t>(u);
    return true;
}

bool readStr(const uint8_t*& p, const uint8_t* end, std::string& out) {
    uint32_t len = 0;
    if (!readU32(p, end, len)) return false;
    if (len > static_cast<size_t>(end - p)) return false;
    out.assign(reinterpret_cast<const char*>(p), len);
    p += len;
    return true;
}

std::vector<uint8_t> serializeTrackInfoBlob(const spotify::metadata::TrackInfo& ti) {
    std::vector<uint8_t> out;
    out.reserve(512);
    out.insert(out.end(), std::begin(kTrackInfoMagic), std::end(kTrackInfoMagic));
    appendU32(out, 1U);  // version
    appendStr(out, ti.uri);
    appendStr(out, ti.title);
    appendStr(out, ti.artist_name);
    appendStr(out, ti.artist_uri);
    appendStr(out, ti.album_title);
    appendStr(out, ti.album_uri);
    appendStr(out, ti.image_small_url);
    appendStr(out, ti.image_url);
    appendStr(out, ti.image_large_url);
    appendStr(out, ti.image_xlarge_url);
    appendI64(out, ti.duration_ms);
    out.push_back(ti.is_explicit ? 1U : 0U);
    appendStr(out, ti.pass_through_url);
    appendStr(out, ti.video_manifest_id);
    appendStr(out, ti.associated_video_id);
    appendStr(out, ti.video_association_uri);
    appendStr(out, ti.audio_association_uri);
    appendStr(out, ti.media_type);
    appendStr(out, ti.canvas_url);
    appendStr(out, ti.canvas_type);
    appendStr(out, ti.canvas_file_id);
    appendStr(out, ti.canvas_id);
    appendStr(out, ti.canvas_artist_name);
    appendStr(out, ti.canvas_artist_uri);
    appendStr(out, ti.canvas_artist_avatar);
    out.push_back(ti.canvas_explicit ? 1U : 0U);
    out.push_back(ti.allow_background_playback ? 1U : 0U);
    out.push_back(ti.has_allow_background_playback ? 1U : 0U);
    out.push_back(ti.track_v4_resolved ? 1U : 0U);
    out.push_back(ti.episode_v4_resolved ? 1U : 0U);
    out.push_back(ti.playback_trait_resolved ? 1U : 0U);

    appendU32(out, static_cast<uint32_t>(ti.files.size()));
    for (const auto& f : ti.files) {
        appendStr(out, f.file_id_hex);
        appendU32(out, static_cast<uint32_t>(f.format));
    }
    return out;
}

bool deserializeTrackInfoBlob(const std::vector<uint8_t>& blob,
                              spotify::metadata::TrackInfo& out) {
    if (blob.size() < 8 || std::memcmp(blob.data(), kTrackInfoMagic, 4) != 0) {
        return false;
    }
    const uint8_t* p = blob.data() + 4;
    const uint8_t* end = blob.data() + blob.size();
    uint32_t version = 0;
    if (!readU32(p, end, version) || version != 1U) {
        return false;
    }

    spotify::metadata::TrackInfo ti;
    if (!readStr(p, end, ti.uri) ||
        !readStr(p, end, ti.title) ||
        !readStr(p, end, ti.artist_name) ||
        !readStr(p, end, ti.artist_uri) ||
        !readStr(p, end, ti.album_title) ||
        !readStr(p, end, ti.album_uri) ||
        !readStr(p, end, ti.image_small_url) ||
        !readStr(p, end, ti.image_url) ||
        !readStr(p, end, ti.image_large_url) ||
        !readStr(p, end, ti.image_xlarge_url) ||
        !readI64(p, end, ti.duration_ms)) {
        return false;
    }
    if (static_cast<size_t>(end - p) < 1) return false;
    ti.is_explicit = (*p++ != 0);
    if (!readStr(p, end, ti.pass_through_url) ||
        !readStr(p, end, ti.video_manifest_id) ||
        !readStr(p, end, ti.associated_video_id) ||
        !readStr(p, end, ti.video_association_uri) ||
        !readStr(p, end, ti.audio_association_uri) ||
        !readStr(p, end, ti.media_type) ||
        !readStr(p, end, ti.canvas_url) ||
        !readStr(p, end, ti.canvas_type) ||
        !readStr(p, end, ti.canvas_file_id) ||
        !readStr(p, end, ti.canvas_id) ||
        !readStr(p, end, ti.canvas_artist_name) ||
        !readStr(p, end, ti.canvas_artist_uri) ||
        !readStr(p, end, ti.canvas_artist_avatar)) {
        return false;
    }
    if (static_cast<size_t>(end - p) < 6) return false;
    ti.canvas_explicit = (*p++ != 0);
    ti.allow_background_playback = (*p++ != 0);
    ti.has_allow_background_playback = (*p++ != 0);
    ti.track_v4_resolved = (*p++ != 0);
    ti.episode_v4_resolved = (*p++ != 0);
    ti.playback_trait_resolved = (*p++ != 0);

    uint32_t file_count = 0;
    if (!readU32(p, end, file_count) || file_count > 64U) {
        return false;
    }
    ti.files.reserve(file_count);
    for (uint32_t i = 0; i < file_count; ++i) {
        spotify::metadata::AudioFileDescriptor desc;
        uint32_t fmt_raw = 0;
        if (!readStr(p, end, desc.file_id_hex) || !readU32(p, end, fmt_raw)) {
            return false;
        }
        desc.format = static_cast<int32_t>(fmt_raw);
        if (!desc.file_id_hex.empty()) {
            ti.files.push_back(std::move(desc));
        }
    }
    if (ti.uri.empty()) {
        return false;
    }
    out = std::move(ti);
    return true;
}

} // namespace

TrackInfoProvider::TrackInfoProvider(network::AuthSessionStore& auth_store,
                                     network::NativeHttpClient& http_client,
                                     cache::DiskCache* disk_cache)
    : auth_store_(auth_store),
      http_client_(&http_client),
      disk_cache_(disk_cache),
      worker_thread_(&TrackInfoProvider::workerLoop, this) {}

TrackInfoProvider::TrackInfoProvider(network::AuthSessionStore& auth_store,
                                     PostTransportFn post_transport_fn,
                                     cache::DiskCache* disk_cache)
    : auth_store_(auth_store),
      http_client_(nullptr),
      post_transport_fn_(std::move(post_transport_fn)),
      disk_cache_(disk_cache),
      worker_thread_(&TrackInfoProvider::workerLoop, this) {}

TrackInfoProvider::~TrackInfoProvider() {
    stop_worker_.store(true, std::memory_order_release);
    network::NativeTrafficController::instance().cancelByTagPrefix("metadata:");
    worker_cv_.notify_all();
    if (worker_thread_.joinable()) {
        worker_thread_.join();
    }
}

void TrackInfoProvider::set_spclient_base_url(const std::string& base_url) {
    const auto normalized = normalizeSpclientBaseUrl(base_url);
    if (!normalized.has_value()) {
        TIP_LOGW("Ignoring invalid spclient base URL");
        return;
    }
    std::lock_guard<std::mutex> lock(mutex_);
    if (spclient_base_url_ == *normalized) {
        return;
    }
    spclient_base_url_ = *normalized;
    TIP_LOGI("TrackInfoProvider spclient base URL set to %s", spclient_base_url_.c_str());
}

std::string TrackInfoProvider::spclient_base_url() const {
    std::lock_guard<std::mutex> lock(mutex_);
    return spclient_base_url_;
}

void TrackInfoProvider::persistTrackInfo(const TrackInfo& info) const {
    if (disk_cache_ == nullptr || info.uri.empty()) {
        return;
    }
    if (!info.hasPlayableSource() && !info.hasDisplayMetadata()) {
        return;
    }
    const std::vector<uint8_t> blob = serializeTrackInfoBlob(info);
    if (!blob.empty()) {
        disk_cache_->writeTrackInfoBlob(info.uri, blob.data(), blob.size());
    }
}

bool TrackInfoProvider::persistCachedTrackInfo(const std::string& entity_uri) const {
    if (disk_cache_ == nullptr || entity_uri.empty()) {
        return false;
    }
    std::optional<TrackInfo> snap;
    {
        std::lock_guard<std::mutex> lock(mutex_);
        auto it = store_.find(entity_uri);
        if (it != store_.end()) {
            snap = it->second;
        }
    }
    if (!snap.has_value()) {
        snap = getCached(entity_uri);
    }
    if (!snap.has_value() || (!snap->hasPlayableSource() && !snap->hasDisplayMetadata())) {
        return false;
    }
    const std::vector<uint8_t> blob = serializeTrackInfoBlob(*snap);
    if (blob.empty()) {
        return false;
    }
    disk_cache_->writeTrackInfoBlob(snap->uri, blob.data(), blob.size());
    return true;
}

void TrackInfoProvider::seedExtensionPayload(int32_t extension_kind,
                                             const std::string& entity_uri,
                                             const uint8_t* payload,
                                             size_t payload_len) {
    if (entity_uri.empty() || !payload || payload_len == 0) return;

    TrackInfo snapshot;
    bool changed = false;
    {
        std::lock_guard<std::mutex> lock(mutex_);
        changed = applyExtensionLocked(extension_kind, entity_uri, payload, payload_len, snapshot);
    }
    if (changed) {
        persistTrackInfo(snapshot);
        notifyBatch({{entity_uri, snapshot}});
    }
}

std::optional<TrackInfo> TrackInfoProvider::getCached(const std::string& entity_uri) const {
    if (entity_uri.empty()) return std::nullopt;
    {
        std::lock_guard<std::mutex> lock(mutex_);
        auto it = store_.find(entity_uri);
        if (it != store_.end()) {
            return it->second;
        }
    }
    if (disk_cache_ == nullptr) {
        return std::nullopt;
    }
    std::vector<uint8_t> blob;
    if (!disk_cache_->readTrackInfoBlob(entity_uri, blob)) {
        return std::nullopt;
    }
    TrackInfo decoded;
    if (!deserializeTrackInfoBlob(blob, decoded)) {
        return std::nullopt;
    }
    std::lock_guard<std::mutex> lock(mutex_);
    auto existing = store_.find(entity_uri);
    if (existing != store_.end()) {
        return existing->second;
    }
    auto [inserted, ok] = store_.emplace(entity_uri, std::move(decoded));
    (void)ok;
    return inserted->second;
}

bool TrackInfoProvider::enqueueLocked(const std::string& entity_uri,
                                      network::AcquisitionIntent intent,
                                      bool is_online,
                                      bool& out_interactive_added) {
    if (entity_uri.empty()) return false;
    const bool is_track = entity_uri.rfind("spotify:track:", 0) == 0;
    const bool is_episode = entity_uri.rfind("spotify:episode:", 0) == 0;
    if (!is_track && !is_episode) return false;

    if (intent == network::AcquisitionIntent::BackgroundPrefetch && !is_online) {
        return false;
    }

    auto it = store_.find(entity_uri);
    if (it != store_.end() &&
        it->second.hasPlayableSource() &&
        it->second.hasDisplayMetadata()) {
        return false;
    }

    if (queued_or_inflight_.find(entity_uri) != queued_or_inflight_.end()) {
        if (intent == network::AcquisitionIntent::InteractivePlayback) {
            auto p_it = std::find(prefetch_queue_.begin(), prefetch_queue_.end(), entity_uri);
            if (p_it != prefetch_queue_.end()) {
                prefetch_queue_.erase(p_it);
                interactive_queue_.push_front(entity_uri);
                out_interactive_added = true;
                return true;
            }
            auto i_it = std::find(interactive_queue_.begin(), interactive_queue_.end(), entity_uri);
            if (i_it != interactive_queue_.end()) {
                if (i_it != interactive_queue_.begin()) {
                    interactive_queue_.erase(i_it);
                    interactive_queue_.push_front(entity_uri);
                    out_interactive_added = true;
                    return true;
                }
                return false;
            }
            // Currently in-flight in fetchBatch: record promotion in case of transient retry.
            promoted_while_inflight_.insert(entity_uri);
        }
        return false;
    }

    queued_or_inflight_.insert(entity_uri);
    if (intent == network::AcquisitionIntent::InteractivePlayback) {
        interactive_queue_.push_front(entity_uri);
        out_interactive_added = true;
    } else {
        prefetch_queue_.push_back(entity_uri);
    }
    return true;
}

void TrackInfoProvider::requestResolution(const std::string& entity_uri,
                                          network::AcquisitionIntent intent) {
    if (entity_uri.empty()) return;
    if (const auto warmed = getCached(entity_uri);
        warmed.has_value() && warmed->hasPlayableSource() && warmed->hasDisplayMetadata()) {
        return;
    }
    const bool is_online =
        (intent == network::AcquisitionIntent::InteractivePlayback)
            ? true
            : network::NativeTrafficController::instance().isOnline();
    if (intent == network::AcquisitionIntent::BackgroundPrefetch && !is_online) {
        return;
    }

    bool should_notify = false;
    bool interactive_added = false;
    {
        std::lock_guard<std::mutex> lock(mutex_);
        should_notify = enqueueLocked(entity_uri, intent, is_online, interactive_added);
    }
    if (interactive_added) {
        network::NativeTrafficController::instance().cancelByTagPrefix("metadata:prefetch");
    }
    if (should_notify) {
        worker_cv_.notify_one();
    }
}

void TrackInfoProvider::requestResolutionBatch(const std::vector<ResolutionRequest>& requests) {
    if (requests.empty()) return;
    const bool is_online = network::NativeTrafficController::instance().isOnline();

    bool any_enqueued = false;
    bool any_interactive_added = false;
    {
        std::lock_guard<std::mutex> lock(mutex_);
        for (const auto& req : requests) {
            if (enqueueLocked(req.uri, req.intent, is_online, any_interactive_added)) {
                any_enqueued = true;
            }
        }
    }
    if (any_interactive_added) {
        network::NativeTrafficController::instance().cancelByTagPrefix("metadata:prefetch");
    }
    if (any_enqueued) {
        worker_cv_.notify_one();
    }
}

void TrackInfoProvider::cancelResolution(const std::string& entity_uri) {
    if (entity_uri.empty()) return;
    bool interactive_empty = false;
    {
        std::lock_guard<std::mutex> lock(mutex_);
        promoted_while_inflight_.erase(entity_uri);
        interactive_retry_counts_.erase(entity_uri);
        auto i_it = std::find(interactive_queue_.begin(), interactive_queue_.end(), entity_uri);
        if (i_it != interactive_queue_.end()) {
            interactive_queue_.erase(i_it);
            queued_or_inflight_.erase(entity_uri);
            interactive_empty = interactive_queue_.empty();
        } else {
            auto p_it = std::find(prefetch_queue_.begin(), prefetch_queue_.end(), entity_uri);
            if (p_it != prefetch_queue_.end()) {
                prefetch_queue_.erase(p_it);
                queued_or_inflight_.erase(entity_uri);
            }
        }
    }
    if (interactive_empty) {
        network::NativeTrafficController::instance().cancelByTagPrefix("metadata:interactive");
    }
}

void TrackInfoProvider::clearCache() {
    size_t cleared_entries = 0;
    {
        std::lock_guard<std::mutex> lock(mutex_);
        cleared_entries = store_.size();
        cache_generation_.fetch_add(1, std::memory_order_acq_rel);
        store_.clear();
        interactive_queue_.clear();
        prefetch_queue_.clear();
        queued_or_inflight_.clear();
        promoted_while_inflight_.clear();
        interactive_retry_counts_.clear();
    }
    network::NativeTrafficController::instance().cancelByTagPrefix("metadata:");
    worker_cv_.notify_all();
    (void)cleared_entries;
    TIP_LOGI("Cleared TrackInfoProvider cache (%zu entries evicted)", cleared_entries);
}

int32_t TrackInfoProvider::addListener(MetadataChangedCallback callback) {
    std::lock_guard<std::mutex> lock(listener_mutex_);
    const int32_t id = next_listener_id_++;
    listeners_[id] = std::move(callback);
    return id;
}

void TrackInfoProvider::removeListener(int32_t listener_id) {
    std::lock_guard<std::mutex> lock(listener_mutex_);
    listeners_.erase(listener_id);
}

int32_t TrackInfoProvider::addBatchListener(MetadataBatchChangedCallback callback) {
    std::lock_guard<std::mutex> lock(listener_mutex_);
    const int32_t id = next_listener_id_++;
    batch_listeners_[id] = std::move(callback);
    return id;
}

void TrackInfoProvider::removeBatchListener(int32_t listener_id) {
    std::lock_guard<std::mutex> lock(listener_mutex_);
    batch_listeners_.erase(listener_id);
}

int32_t TrackInfoProvider::addBatchSettledListener(BatchSettledCallback callback) {
    std::lock_guard<std::mutex> lock(listener_mutex_);
    const int32_t id = next_listener_id_++;
    batch_settled_listeners_[id] = std::move(callback);
    return id;
}

void TrackInfoProvider::removeBatchSettledListener(int32_t listener_id) {
    std::lock_guard<std::mutex> lock(listener_mutex_);
    batch_settled_listeners_.erase(listener_id);
}

int32_t TrackInfoProvider::addFailureListener(ResolutionFailedCallback callback) {
    std::lock_guard<std::mutex> lock(listener_mutex_);
    const int32_t id = next_listener_id_++;
    failure_listeners_[id] = std::move(callback);
    return id;
}

void TrackInfoProvider::removeFailureListener(int32_t listener_id) {
    std::lock_guard<std::mutex> lock(listener_mutex_);
    failure_listeners_.erase(listener_id);
}

void TrackInfoProvider::notifyBatchSettled(const std::vector<std::string>& uris,
                                             bool transient_network_failure) {
    if (uris.empty()) return;
    std::vector<BatchSettledCallback> cbs;
    {
        std::lock_guard<std::mutex> lock(listener_mutex_);
        cbs.reserve(batch_settled_listeners_.size());
        for (const auto& kv : batch_settled_listeners_) {
            if (kv.second) cbs.push_back(kv.second);
        }
    }
    for (const auto& cb : cbs) {
        cb(uris, transient_network_failure);
    }
}

void TrackInfoProvider::notifyFailure(const std::string& uri,
                                      int32_t error_code,
                                      const std::string& message) {
    if (uri.empty()) return;
    std::vector<ResolutionFailedCallback> cbs;
    {
        std::lock_guard<std::mutex> lock(listener_mutex_);
        cbs.reserve(failure_listeners_.size());
        for (const auto& kv : failure_listeners_) {
            if (kv.second) cbs.push_back(kv.second);
        }
    }
    for (const auto& cb : cbs) {
        cb(uri, error_code, message);
    }
}

void TrackInfoProvider::notifyBatch(
    const std::vector<std::pair<std::string, TrackInfo>>& updates) {
    if (updates.empty()) return;
    std::vector<MetadataChangedCallback> single_copy;
    std::vector<MetadataBatchChangedCallback> batch_copy;
    {
        std::lock_guard<std::mutex> lock(listener_mutex_);
        single_copy.reserve(listeners_.size());
        for (const auto& kv : listeners_) {
            if (kv.second) single_copy.push_back(kv.second);
        }
        batch_copy.reserve(batch_listeners_.size());
        for (const auto& kv : batch_listeners_) {
            if (kv.second) batch_copy.push_back(kv.second);
        }
    }
    for (const auto& [uri, info] : updates) {
        for (const auto& cb : single_copy) {
            cb(uri, info);
        }
    }
    for (const auto& bcb : batch_copy) {
        bcb(updates);
    }
}

void TrackInfoProvider::workerLoop() {
    static_assert(kMaxEntitiesPerHttpRequest > 0, "Batch chunk size must be positive");

    while (!stop_worker_.load(std::memory_order_acquire)) {
        bool has_interactive = false;
        {
            std::unique_lock<std::mutex> lock(mutex_);
            worker_cv_.wait(lock, [this]() {
                return stop_worker_.load(std::memory_order_acquire) ||
                       !interactive_queue_.empty() ||
                       !prefetch_queue_.empty();
            });
            if (stop_worker_.load(std::memory_order_acquire)) break;
            has_interactive = !interactive_queue_.empty();
        }

        // Interactive metadata parks in WaitForOnline when offline; background prefetch fails fast.
        const network::RequestPriority priority = has_interactive
            ? network::RequestPriority::P2_InteractiveMetadata
            : network::RequestPriority::P3_BackgroundBatch;
        const network::OfflinePolicy offline_policy = has_interactive
            ? network::OfflinePolicy::WaitForOnline
            : network::OfflinePolicy::FailFastOffline;
        const char* permit_tag = has_interactive
            ? "metadata:interactive"
            : "metadata:prefetch";

        auto permit = network::NativeTrafficController::instance().acquirePermit(
            priority,
            offline_policy,
            permit_tag,
            &stop_worker_);
        if (!permit) {
            if (stop_worker_.load(std::memory_order_acquire)) break;
            if (!has_interactive) {
                std::vector<std::string> dropped;
                {
                    std::lock_guard<std::mutex> lock(mutex_);
                    while (!prefetch_queue_.empty()) {
                        const std::string u = std::move(prefetch_queue_.front());
                        prefetch_queue_.pop_front();
                        queued_or_inflight_.erase(u);
                        dropped.push_back(u);
                    }
                }
                notifyBatchSettled(dropped, /*transient_network_failure=*/true);
            }
            continue;
        }

        std::vector<std::string> batch;
        bool batch_is_interactive = false;
        uint64_t batch_generation = 0;
        {
            std::lock_guard<std::mutex> lock(mutex_);
            if (stop_worker_.load(std::memory_order_acquire)) break;
            batch_generation = cache_generation_.load(std::memory_order_acquire);
            if (!interactive_queue_.empty()) {
                batch_is_interactive = true;
                batch.reserve(std::min(interactive_queue_.size(), kMaxEntitiesPerHttpRequest));
                while (!interactive_queue_.empty() && batch.size() < kMaxEntitiesPerHttpRequest) {
                    batch.push_back(std::move(interactive_queue_.front()));
                    interactive_queue_.pop_front();
                }
            } else if (!prefetch_queue_.empty()) {
                batch.reserve(std::min(prefetch_queue_.size(), kMaxEntitiesPerHttpRequest));
                while (!prefetch_queue_.empty() && batch.size() < kMaxEntitiesPerHttpRequest) {
                    batch.push_back(std::move(prefetch_queue_.front()));
                    prefetch_queue_.pop_front();
                }
            }
        }

        if (batch.empty()) {
            permit.release();
            continue;
        }

        const BatchFetchResult result = fetchBatch(batch, permit, batch_generation);
        bool cache_reset_during_batch = false;
        bool should_backoff_retry = false;
        std::vector<std::string> failed_interactive;
        {
            std::lock_guard<std::mutex> lock(mutex_);
            cache_reset_during_batch =
                (cache_generation_.load(std::memory_order_acquire) != batch_generation);
            if (!cache_reset_during_batch) {
                if (result == BatchFetchResult::TransientNetworkFailure &&
                    !stop_worker_.load(std::memory_order_acquire)) {
                    for (const auto& u : batch) {
                        const bool promoted = promoted_while_inflight_.erase(u) > 0;
                        auto it = store_.find(u);
                        const bool has_source =
                            (it != store_.end() && it->second.hasPlayableSource());
                        if (has_source) {
                            queued_or_inflight_.erase(u);
                            interactive_retry_counts_.erase(u);
                            continue;
                        }
                        if (batch_is_interactive || promoted) {
                            const bool net_online_now =
                                network::NativeTrafficController::instance().isOnline() &&
                                (post_transport_fn_ ||
                                 network::NativeHttpClient::hasActiveNetworkRoute());
                            if (!net_online_now) {
                                interactive_queue_.push_back(u);
                            } else {
                                const int retries = ++interactive_retry_counts_[u];
                                if (retries < 2) {
                                    interactive_queue_.push_back(u);
                                    should_backoff_retry = true;
                                } else {
                                    interactive_retry_counts_.erase(u);
                                    queued_or_inflight_.erase(u);
                                    failed_interactive.push_back(u);
                                }
                            }
                        } else {
                            queued_or_inflight_.erase(u);
                        }
                    }
                } else {
                    for (const auto& u : batch) {
                        promoted_while_inflight_.erase(u);
                        interactive_retry_counts_.erase(u);
                        queued_or_inflight_.erase(u);
                    }
                }
            }
        }

        if (!cache_reset_during_batch && !stop_worker_.load(std::memory_order_acquire)) {
            notifyBatchSettled(batch, result == BatchFetchResult::TransientNetworkFailure);
        }

        if (!cache_reset_during_batch && !failed_interactive.empty() &&
            !stop_worker_.load(std::memory_order_acquire)) {
            const bool net_online =
                network::NativeTrafficController::instance().isOnline() &&
                (post_transport_fn_ || network::NativeHttpClient::hasActiveNetworkRoute());
            const int32_t err_code = net_online ? -4 : -8;
            const std::string err_msg = net_online
                ? "Unable to reach Spotify metadata service"
                : "Device is offline and track metadata is not cached";
            for (const auto& u : failed_interactive) {
                notifyFailure(u, err_code, err_msg);
            }
        }

        if (!cache_reset_during_batch && should_backoff_retry &&
            !stop_worker_.load(std::memory_order_acquire)) {
            std::unique_lock<std::mutex> lock(mutex_);
            worker_cv_.wait_for(lock, std::chrono::milliseconds(150), [this, batch_generation]() {
                return stop_worker_.load(std::memory_order_acquire) ||
                       cache_generation_.load(std::memory_order_acquire) != batch_generation;
            });
        }
    }
}

network::HttpResponse TrackInfoProvider::executePost(
    const std::string& url,
    const std::vector<uint8_t>& body,
    uint64_t expected_generation) const {
    const std::vector<std::pair<std::string, std::string>> headers = {
        {"Accept", "application/x-protobuf"},
    };
    if (post_transport_fn_) {
        return post_transport_fn_(url, body, "application/x-protobuf", headers);
    }
    if (http_client_ != nullptr) {
        const network::CancelPredicate cancel_pred = [this, expected_generation]() -> bool {
            return stop_worker_.load(std::memory_order_acquire) ||
                   cache_generation_.load(std::memory_order_acquire) != expected_generation;
        };
        return http_client_->post(
            url,
            body,
            "application/x-protobuf",
            headers,
            8000,
            12000,
            true,
            cancel_pred);
    }
    return network::HttpResponse{};
}

TrackInfoProvider::BatchFetchResult TrackInfoProvider::fetchBatch(
    const std::vector<std::string>& uris,
    network::TrafficPermit& permit,
    uint64_t expected_generation) {
    if (stop_worker_.load(std::memory_order_acquire) ||
        cache_generation_.load(std::memory_order_acquire) != expected_generation) {
        permit.release();
        return BatchFetchResult::Completed;
    }

    const auto creds = auth_store_.snapshot();
    const std::vector<uint8_t> req_bytes =
        buildBatchedExtendedMetadataRequest(creds.country, creds.catalogue, uris);

    std::vector<std::string> hosts;
    const std::string configured_base = spclient_base_url();
    if (!configured_base.empty()) {
        hosts.push_back(configured_base);
    }
    if (configured_base != kDefaultSpclientBaseUrl) {
        hosts.emplace_back(kDefaultSpclientBaseUrl);
    }

    network::HttpResponse resp;
    for (const auto& host : hosts) {
        if (stop_worker_.load(std::memory_order_acquire) ||
            cache_generation_.load(std::memory_order_acquire) != expected_generation) {
            permit.release();
            return BatchFetchResult::Completed;
        }
        resp = executePost(host + kExtendedMetadataPath, req_bytes, expected_generation);
        if (resp.isSuccess() && !resp.body.empty()) break;
    }

    if (cache_generation_.load(std::memory_order_acquire) != expected_generation) {
        permit.release();
        return BatchFetchResult::Completed;
    }

    if (!resp.isSuccess() || resp.body.empty()) {
        permit.complete(resp.transport_ok
                            ? network::TransferOutcome::Success
                            : network::TransferOutcome::TransportFailure);
        TIP_LOGW("Native extended-metadata POST failed (status=%d, transport_ok=%d)",
                 resp.status_code,
                 resp.transport_ok ? 1 : 0);
        if (!resp.transport_ok || resp.status_code == 0 || resp.status_code >= 500 ||
            resp.status_code == 408 || resp.status_code == 429) {
            return BatchFetchResult::TransientNetworkFailure;
        }
        return BatchFetchResult::Completed;
    }

    permit.complete(network::TransferOutcome::Success);

    struct ParsedCell {
        int32_t kind{0};
        std::string uri;
        const uint8_t* value_ptr{nullptr};
        size_t value_len{0};
    };
    std::vector<ParsedCell> cells;

    const uint8_t* ptr = resp.body.data();
    const uint8_t* end = ptr + resp.body.size();
    while (ptr < end) {
        uint64_t tag = 0;
        if (!player::decode_varint(ptr, end, tag)) break;
        const uint32_t field_num = static_cast<uint32_t>(tag >> 3);
        const uint32_t wire_type = static_cast<uint32_t>(tag & 0x07);

        if (field_num == 2 && wire_type == 2) {
            uint64_t arr_len = 0;
            if (!player::decode_varint(ptr, end, arr_len) || ptr + arr_len > end) break;
            const uint8_t* a_ptr = ptr;
            const uint8_t* a_end = ptr + arr_len;
            ptr += arr_len;

            uint64_t ext_kind = 0;
            struct RawItem {
                const uint8_t* ptr;
                size_t len;
            };
            std::vector<RawItem> raw_items;

            while (a_ptr < a_end) {
                uint64_t a_tag = 0;
                if (!player::decode_varint(a_ptr, a_end, a_tag)) break;
                const uint32_t a_field = static_cast<uint32_t>(a_tag >> 3);
                const uint32_t a_wire = static_cast<uint32_t>(a_tag & 0x07);
                if (a_field == 2 && a_wire == 0) {
                    if (!player::decode_varint(a_ptr, a_end, ext_kind)) break;
                } else if (a_field == 3 && a_wire == 2) {
                    uint64_t d_len = 0;
                    if (!player::decode_varint(a_ptr, a_end, d_len) || a_ptr + d_len > a_end) break;
                    raw_items.push_back(RawItem{a_ptr, static_cast<size_t>(d_len)});
                    a_ptr += d_len;
                } else {
                    if (!player::skip_field(a_ptr, a_end, a_wire)) break;
                }
            }

            for (const auto& item : raw_items) {
                const uint8_t* d_ptr = item.ptr;
                const uint8_t* d_end = item.ptr + item.len;
                int32_t status_code = 200;
                std::string entity_uri;
                const uint8_t* any_val_ptr = nullptr;
                size_t any_val_len = 0;

                while (d_ptr < d_end) {
                    uint64_t d_tag = 0;
                    if (!player::decode_varint(d_ptr, d_end, d_tag)) break;
                    const uint32_t d_field = static_cast<uint32_t>(d_tag >> 3);
                    const uint32_t d_wire = static_cast<uint32_t>(d_tag & 0x07);

                    if (d_field == 1 && d_wire == 2) {
                        uint64_t h_len = 0;
                        if (!player::decode_varint(d_ptr, d_end, h_len) || d_ptr + h_len > d_end) break;
                        const uint8_t* h_ptr = d_ptr;
                        const uint8_t* h_end = d_ptr + h_len;
                        d_ptr += h_len;
                        while (h_ptr < h_end) {
                            uint64_t h_tag = 0;
                            if (!player::decode_varint(h_ptr, h_end, h_tag)) break;
                            if ((h_tag >> 3) == 1 && (h_tag & 0x07) == 0) {
                                uint64_t sc = 0;
                                if (!player::decode_varint(h_ptr, h_end, sc)) break;
                                status_code = static_cast<int32_t>(sc);
                            } else {
                                if (!player::skip_field(h_ptr, h_end, static_cast<uint32_t>(h_tag & 0x07))) break;
                            }
                        }
                    } else if (d_field == 2 && d_wire == 2) {
                        uint64_t u_len = 0;
                        if (!player::decode_varint(d_ptr, d_end, u_len) || d_ptr + u_len > d_end) break;
                        entity_uri.assign(reinterpret_cast<const char*>(d_ptr), u_len);
                        d_ptr += u_len;
                    } else if (d_field == 3 && d_wire == 2) {
                        uint64_t any_len = 0;
                        if (!player::decode_varint(d_ptr, d_end, any_len) || d_ptr + any_len > d_end) break;
                        const uint8_t* y_ptr = d_ptr;
                        const uint8_t* y_end = d_ptr + any_len;
                        d_ptr += any_len;
                        while (y_ptr < y_end) {
                            uint64_t y_tag = 0;
                            if (!player::decode_varint(y_ptr, y_end, y_tag)) break;
                            if ((y_tag >> 3) == 2 && (y_tag & 0x07) == 2) {
                                uint64_t v_len = 0;
                                if (!player::decode_varint(y_ptr, y_end, v_len) || y_ptr + v_len > y_end) break;
                                any_val_ptr = y_ptr;
                                any_val_len = static_cast<size_t>(v_len);
                                y_ptr += v_len;
                            } else {
                                if (!player::skip_field(y_ptr, y_end, static_cast<uint32_t>(y_tag & 0x07))) break;
                            }
                        }
                    } else {
                        if (!player::skip_field(d_ptr, d_end, d_wire)) break;
                    }
                }

                if (status_code == 200 && !entity_uri.empty() && any_val_ptr && any_val_len > 0) {
                    cells.push_back(ParsedCell{
                        static_cast<int32_t>(ext_kind),
                        std::move(entity_uri),
                        any_val_ptr,
                        any_val_len,
                    });
                }
            }
        } else {
            if (!player::skip_field(ptr, end, wire_type)) break;
        }
    }

    std::vector<std::string> updated_uri_order;
    std::unordered_set<std::string> updated_uri_set;
    std::unordered_map<std::string, std::string> relink_map; // original_uri -> alt_uri

    {
        std::lock_guard<std::mutex> lock(mutex_);
        if (cache_generation_.load(std::memory_order_acquire) != expected_generation) {
            return BatchFetchResult::Completed;
        }
        for (const auto& cell : cells) {
            TrackInfo snap;
            if (applyExtensionLocked(cell.kind, cell.uri, cell.value_ptr, cell.value_len, snap)) {
                if (updated_uri_set.insert(cell.uri).second) {
                    updated_uri_order.push_back(cell.uri);
                }
                if (cell.kind == kKindTrackV4 && snap.files.empty() && !snap.alternative_uris.empty()) {
                    const std::string& alt = snap.alternative_uris.front();
                    if (!alt.empty() && alt != cell.uri) {
                        relink_map[cell.uri] = alt;
                    }
                }
            }
        }
    }

    // Relink fallback: fetch alternative track metadata in API-safe chunks if primary TrackV4 had empty files
    if (!relink_map.empty()) {
        std::vector<std::string> alt_uris;
        alt_uris.reserve(relink_map.size());
        std::unordered_set<std::string> alt_seen;
        for (const auto& kv : relink_map) {
            if (alt_seen.insert(kv.second).second) {
                alt_uris.push_back(kv.second);
            }
        }

        std::unordered_map<std::string, TrackInfo> alt_infos;
        for (size_t offset = 0; offset < alt_uris.size(); offset += kMaxEntitiesPerHttpRequest) {
            if (stop_worker_.load(std::memory_order_acquire) ||
                cache_generation_.load(std::memory_order_acquire) != expected_generation) {
                break;
            }
            const size_t chunk_end = std::min(alt_uris.size(), offset + kMaxEntitiesPerHttpRequest);
            const std::vector<std::string> alt_chunk(
                alt_uris.begin() + static_cast<std::ptrdiff_t>(offset),
                alt_uris.begin() + static_cast<std::ptrdiff_t>(chunk_end));
            const std::vector<uint8_t> alt_req =
                buildBatchedExtendedMetadataRequest(creds.country, creds.catalogue, alt_chunk);
            network::HttpResponse alt_resp;
            for (const auto& host : hosts) {
                if (stop_worker_.load(std::memory_order_acquire) ||
                    cache_generation_.load(std::memory_order_acquire) != expected_generation) {
                    break;
                }
                alt_resp = executePost(host + kExtendedMetadataPath, alt_req, expected_generation);
                if (alt_resp.isSuccess() && !alt_resp.body.empty()) break;
            }

            if (!alt_resp.isSuccess() || alt_resp.body.empty()) {
                continue;
            }

            const uint8_t* aptr = alt_resp.body.data();
            const uint8_t* aend = aptr + alt_resp.body.size();

            while (aptr < aend) {
                uint64_t tag = 0;
                if (!player::decode_varint(aptr, aend, tag)) break;
                if ((tag >> 3) == 2 && (tag & 0x07) == 2) {
                    uint64_t arr_len = 0;
                    if (!player::decode_varint(aptr, aend, arr_len) || aptr + arr_len > aend) break;
                    const uint8_t* sub_p = aptr;
                    const uint8_t* sub_e = aptr + arr_len;
                    aptr += arr_len;

                    while (sub_p < sub_e) {
                        uint64_t stag = 0;
                        if (!player::decode_varint(sub_p, sub_e, stag)) break;
                        if ((stag >> 3) == 3 && (stag & 0x07) == 2) {
                            uint64_t dlen = 0;
                            if (!player::decode_varint(sub_p, sub_e, dlen) || sub_p + dlen > sub_e) break;
                            const uint8_t* dp = sub_p;
                            const uint8_t* de = sub_p + dlen;
                            sub_p += dlen;
                            std::string e_uri;
                            const uint8_t* vp = nullptr;
                            size_t vl = 0;
                            while (dp < de) {
                                uint64_t dtag = 0;
                                if (!player::decode_varint(dp, de, dtag)) break;
                                if ((dtag >> 3) == 2 && (dtag & 0x07) == 2) {
                                    uint64_t ul = 0;
                                    if (!player::decode_varint(dp, de, ul) || dp + ul > de) break;
                                    e_uri.assign(reinterpret_cast<const char*>(dp), ul);
                                    dp += ul;
                                } else if ((dtag >> 3) == 3 && (dtag & 0x07) == 2) {
                                    uint64_t al = 0;
                                    if (!player::decode_varint(dp, de, al) || dp + al > de) break;
                                    const uint8_t* yp = dp;
                                    const uint8_t* ye = dp + al;
                                    dp += al;
                                    while (yp < ye) {
                                        uint64_t ytag = 0;
                                        if (!player::decode_varint(yp, ye, ytag)) break;
                                        if ((ytag >> 3) == 2 && (ytag & 0x07) == 2) {
                                            uint64_t vlen = 0;
                                            if (!player::decode_varint(yp, ye, vlen) || yp + vlen > ye) break;
                                            vp = yp;
                                            vl = static_cast<size_t>(vlen);
                                            yp += vlen;
                                        } else {
                                            if (!player::skip_field(yp, ye, static_cast<uint32_t>(ytag & 0x07))) break;
                                        }
                                    }
                                } else {
                                    if (!player::skip_field(dp, de, static_cast<uint32_t>(dtag & 0x07))) break;
                                }
                            }
                            if (!e_uri.empty() && vp && vl > 0) {
                                TrackInfo alt_ti;
                                alt_ti.uri = e_uri;
                                if (parseTrackV4Wire(vp, vl, alt_ti)) {
                                    alt_infos[e_uri] = std::move(alt_ti);
                                }
                            }
                        } else {
                            if (!player::skip_field(sub_p, sub_e, static_cast<uint32_t>(stag & 0x07))) break;
                        }
                    }
                } else {
                    if (!player::skip_field(aptr, aend, static_cast<uint32_t>(tag & 0x07))) break;
                }
            }
        }

        if (!alt_infos.empty()) {
            std::lock_guard<std::mutex> lock(mutex_);
            if (cache_generation_.load(std::memory_order_acquire) != expected_generation) {
                return BatchFetchResult::Completed;
            }
            for (const auto& [orig_uri, alt_uri] : relink_map) {
                auto it_alt = alt_infos.find(alt_uri);
                if (it_alt != alt_infos.end() && !it_alt->second.files.empty()) {
                    auto& target = store_[orig_uri];
                    for (const auto& af : it_alt->second.files) {
                        bool exists = false;
                        for (const auto& existing : target.files) {
                            if (existing.format == af.format && existing.file_id_hex == af.file_id_hex) {
                                exists = true;
                                break;
                            }
                        }
                        if (!exists) {
                            target.files.push_back(af);
                        }
                    }
                    if (target.title.empty()) target.title = it_alt->second.title;
                    if (target.artist_name.empty()) target.artist_name = it_alt->second.artist_name;
                    if (target.artist_uri.empty()) target.artist_uri = it_alt->second.artist_uri;
                    if (target.album_title.empty()) target.album_title = it_alt->second.album_title;
                    if (target.album_uri.empty()) target.album_uri = it_alt->second.album_uri;
                    if (target.image_small_url.empty()) target.image_small_url = it_alt->second.image_small_url;
                    if (target.image_url.empty()) target.image_url = it_alt->second.image_url;
                    if (target.image_large_url.empty()) target.image_large_url = it_alt->second.image_large_url;
                    if (target.image_xlarge_url.empty()) target.image_xlarge_url = it_alt->second.image_xlarge_url;
                    if (target.duration_ms <= 0) target.duration_ms = it_alt->second.duration_ms;
                    if (target.video_manifest_id.empty()) {
                        target.video_manifest_id = it_alt->second.video_manifest_id;
                    }
                    if (target.associated_video_id.empty()) {
                        target.associated_video_id = it_alt->second.associated_video_id;
                    }
                    if (target.video_association_uri.empty()) {
                        target.video_association_uri = it_alt->second.video_association_uri;
                    }
                    if (target.audio_association_uri.empty()) {
                        target.audio_association_uri = it_alt->second.audio_association_uri;
                    }
                    if (target.media_type.empty()) {
                        target.media_type = it_alt->second.media_type;
                    }
                    if (!target.track_v4_resolved) target.track_v4_resolved = it_alt->second.track_v4_resolved;
                    if (updated_uri_set.insert(orig_uri).second) {
                        updated_uri_order.push_back(orig_uri);
                    }
                }
            }
        }
    }

    // Resolve `video_association_uri` -> `associated_video_id` (`PlaybackTrait.video` manifest_id)
    // so tapping "Switch to video" on a real Spotify music track already has a playable manifest ID.
    std::unordered_map<std::string, std::string> video_assoc_map;
    {
        std::lock_guard<std::mutex> lock(mutex_);
        if (cache_generation_.load(std::memory_order_acquire) != expected_generation) {
            return BatchFetchResult::Completed;
        }
        for (const auto& orig_uri : updated_uri_order) {
            const auto it = store_.find(orig_uri);
            if (it == store_.end()) continue;
            const auto& ti = it->second;
            if (!ti.video_association_uri.empty() && ti.associated_video_id.empty()) {
                const auto cached_vid = store_.find(ti.video_association_uri);
                if (cached_vid != store_.end() && !cached_vid->second.video_manifest_id.empty()) {
                    store_[orig_uri].associated_video_id = cached_vid->second.video_manifest_id;
                } else {
                    video_assoc_map[orig_uri] = ti.video_association_uri;
                }
            }
        }
    }

    if (!video_assoc_map.empty()) {
        std::vector<std::string> vid_uris;
        vid_uris.reserve(video_assoc_map.size());
        std::unordered_set<std::string> vid_seen;
        for (const auto& kv : video_assoc_map) {
            if (vid_seen.insert(kv.second).second) {
                vid_uris.push_back(kv.second);
            }
        }

        std::unordered_map<std::string, std::string> vid_manifest_by_uri;
        for (size_t offset = 0; offset < vid_uris.size(); offset += kMaxEntitiesPerHttpRequest) {
            if (stop_worker_.load(std::memory_order_acquire) ||
                cache_generation_.load(std::memory_order_acquire) != expected_generation) {
                break;
            }
            const size_t chunk_end = std::min(vid_uris.size(), offset + kMaxEntitiesPerHttpRequest);
            const std::vector<std::string> vid_chunk(
                vid_uris.begin() + static_cast<std::ptrdiff_t>(offset),
                vid_uris.begin() + static_cast<std::ptrdiff_t>(chunk_end));
            const std::vector<uint8_t> vid_req =
                buildPlaybackTraitBatchRequest(creds.country, creds.catalogue, vid_chunk);
            network::HttpResponse vid_resp;
            for (const auto& host : hosts) {
                if (stop_worker_.load(std::memory_order_acquire) ||
                    cache_generation_.load(std::memory_order_acquire) != expected_generation) {
                    break;
                }
                vid_resp = executePost(host + kExtendedMetadataPath, vid_req, expected_generation);
                if (vid_resp.isSuccess() && !vid_resp.body.empty()) break;
            }
            if (!vid_resp.isSuccess() || vid_resp.body.empty()) {
                continue;
            }

            const uint8_t* vptr = vid_resp.body.data();
            const uint8_t* vend = vptr + vid_resp.body.size();
            while (vptr < vend) {
                uint64_t tag = 0;
                if (!player::decode_varint(vptr, vend, tag)) break;
                if ((tag >> 3) == 2 && (tag & 0x07) == 2) {
                    uint64_t arr_len = 0;
                    if (!player::decode_varint(vptr, vend, arr_len) || vptr + arr_len > vend) break;
                    const uint8_t* sub_p = vptr;
                    const uint8_t* sub_e = vptr + arr_len;
                    vptr += arr_len;
                    int32_t ext_kind = 0;
                    while (sub_p < sub_e) {
                        uint64_t stag = 0;
                        if (!player::decode_varint(sub_p, sub_e, stag)) break;
                        const uint32_t sfield = static_cast<uint32_t>(stag >> 3);
                        const uint32_t swire = static_cast<uint32_t>(stag & 0x07);
                        if (sfield == 1 && swire == 0) {
                            uint64_t kv = 0;
                            if (!player::decode_varint(sub_p, sub_e, kv)) break;
                            ext_kind = static_cast<int32_t>(kv);
                        } else if (sfield == 3 && swire == 2) {
                            uint64_t dlen = 0;
                            if (!player::decode_varint(sub_p, sub_e, dlen) || sub_p + dlen > sub_e) break;
                            const uint8_t* dp = sub_p;
                            const uint8_t* de = sub_p + dlen;
                            sub_p += dlen;
                            std::string e_uri;
                            const uint8_t* vp = nullptr;
                            size_t vl = 0;
                            while (dp < de) {
                                uint64_t dtag = 0;
                                if (!player::decode_varint(dp, de, dtag)) break;
                                if ((dtag >> 3) == 2 && (dtag & 0x07) == 2) {
                                    uint64_t ul = 0;
                                    if (!player::decode_varint(dp, de, ul) || dp + ul > de) break;
                                    e_uri.assign(reinterpret_cast<const char*>(dp), ul);
                                    dp += ul;
                                } else if ((dtag >> 3) == 3 && (dtag & 0x07) == 2) {
                                    uint64_t al = 0;
                                    if (!player::decode_varint(dp, de, al) || dp + al > de) break;
                                    const uint8_t* yp = dp;
                                    const uint8_t* ye = dp + al;
                                    dp += al;
                                    while (yp < ye) {
                                        uint64_t ytag = 0;
                                        if (!player::decode_varint(yp, ye, ytag)) break;
                                        if ((ytag >> 3) == 2 && (ytag & 0x07) == 2) {
                                            uint64_t vlen = 0;
                                            if (!player::decode_varint(yp, ye, vlen) || yp + vlen > ye) break;
                                            vp = yp;
                                            vl = static_cast<size_t>(vlen);
                                            yp += vlen;
                                        } else {
                                            if (!player::skip_field(yp, ye, static_cast<uint32_t>(ytag & 0x07))) break;
                                        }
                                    }
                                } else {
                                    if (!player::skip_field(dp, de, static_cast<uint32_t>(dtag & 0x07))) break;
                                }
                            }
                            if ((ext_kind == 0 || ext_kind == kKindPlaybackTrait) &&
                                !e_uri.empty() && vp != nullptr && vl > 0) {
                                TrackInfo vid_ti;
                                vid_ti.uri = e_uri;
                                if (parsePlaybackTraitWire(vp, vl, vid_ti) &&
                                    !vid_ti.video_manifest_id.empty()) {
                                    vid_manifest_by_uri[e_uri] = vid_ti.video_manifest_id;
                                }
                            }
                        } else {
                            if (!player::skip_field(sub_p, sub_e, swire)) break;
                        }
                    }
                } else {
                    if (!player::skip_field(vptr, vend, static_cast<uint32_t>(tag & 0x07))) break;
                }
            }
        }

        if (!vid_manifest_by_uri.empty()) {
            std::lock_guard<std::mutex> lock(mutex_);
            if (cache_generation_.load(std::memory_order_acquire) != expected_generation) {
                return BatchFetchResult::Completed;
            }
            for (const auto& [vid_uri, manifest_id] : vid_manifest_by_uri) {
                auto& cached_vid = store_[vid_uri];
                cached_vid.uri = vid_uri;
                if (cached_vid.video_manifest_id.empty()) {
                    cached_vid.video_manifest_id = manifest_id;
                }
                updateDerivedMediaType(cached_vid);
            }
            for (const auto& [orig_uri, vid_uri] : video_assoc_map) {
                const auto vit = vid_manifest_by_uri.find(vid_uri);
                if (vit != vid_manifest_by_uri.end()) {
                    auto& target = store_[orig_uri];
                    if (target.associated_video_id.empty()) {
                        target.associated_video_id = vit->second;
                    }
                    if (updated_uri_set.insert(orig_uri).second) {
                        updated_uri_order.push_back(orig_uri);
                    }
                }
            }
        }
    }

    // Coalesce to a single final merged TrackInfo snapshot per updated URI in this batch.
    std::vector<std::pair<std::string, TrackInfo>> notifications;
    if (!updated_uri_order.empty()) {
        std::lock_guard<std::mutex> lock(mutex_);
        if (cache_generation_.load(std::memory_order_acquire) != expected_generation) {
            return BatchFetchResult::Completed;
        }
        notifications.reserve(updated_uri_order.size());
        for (const auto& uri : updated_uri_order) {
            auto it = store_.find(uri);
            if (it != store_.end()) {
                notifications.emplace_back(uri, it->second);
            }
        }
    }

    if (!notifications.empty()) {
        for (const auto& [u, info_snap] : notifications) {
            (void)u;
            persistTrackInfo(info_snap);
        }
        notifyBatch(notifications);
    }
    return BatchFetchResult::Completed;
}

bool TrackInfoProvider::applyExtensionLocked(int32_t extension_kind,
                                             const std::string& entity_uri,
                                             const uint8_t* payload,
                                             size_t payload_len,
                                             TrackInfo& out_snapshot) {
    TrackInfo& entry = store_[entity_uri];
    entry.uri = entity_uri;

    bool ok = false;
    if (extension_kind == kKindTrackV4) {
        ok = parseTrackV4Wire(payload, payload_len, entry);
    } else if (extension_kind == kKindEpisodeV4) {
        ok = parseEpisodeV4Wire(payload, payload_len, entry);
    } else if (extension_kind == kKindPlaybackTrait) {
        ok = parsePlaybackTraitWire(payload, payload_len, entry);
    } else if (extension_kind == kKindCanvasV1) {
        ok = parseCanvasV1Wire(payload, payload_len, entry);
    } else if (extension_kind == kKindOriginalVideo) {
        ok = parseOriginalVideoWire(payload, payload_len, entry);
    } else if (extension_kind == kKindAudioAssociations) {
        ok = parseAudioAssociationsWire(payload, payload_len, entry);
    } else if (extension_kind == kKindVideoAssociations) {
        ok = parseVideoAssociationsWire(payload, payload_len, entry);
    }

    if (ok) {
        out_snapshot = entry;
    }
    return ok;
}

bool TrackInfoProvider::parseTrackV4Wire(const uint8_t* data, size_t len, TrackInfo& target) {
    const uint8_t* ptr = data;
    const uint8_t* end = data + len;

    std::vector<AudioFileDescriptor> direct_files;
    std::vector<AudioFileDescriptor> alt_embedded_files;
    std::vector<std::string> alt_uris;
    std::string artist_joined;
    std::string first_artist_uri;

    while (ptr < end) {
        uint64_t tag = 0;
        if (!player::decode_varint(ptr, end, tag)) return false;
        const uint32_t field_num = static_cast<uint32_t>(tag >> 3);
        const uint32_t wire_type = static_cast<uint32_t>(tag & 0x07);

        if (field_num == 2 && wire_type == 2) { // name
            uint64_t slen = 0;
            if (!player::decode_varint(ptr, end, slen) || ptr + slen > end) return false;
            target.title.assign(reinterpret_cast<const char*>(ptr), slen);
            ptr += slen;
        } else if (field_num == 3 && wire_type == 2) { // album
            uint64_t alen = 0;
            if (!player::decode_varint(ptr, end, alen) || ptr + alen > end) return false;
            const uint8_t* ap = ptr;
            const uint8_t* ae = ptr + alen;
            ptr += alen;
            while (ap < ae) {
                uint64_t atag = 0;
                if (!player::decode_varint(ap, ae, atag)) break;
                const uint32_t afield = static_cast<uint32_t>(atag >> 3);
                const uint32_t awire = static_cast<uint32_t>(atag & 0x07);
                if (afield == 1 && awire == 2) {
                    uint64_t glen = 0;
                    if (!player::decode_varint(ap, ae, glen) || ap + glen > ae) break;
                    if (glen == 16) {
                        target.album_uri = "spotify:album:" + encode16ByteGidBase62(ap);
                    }
                    ap += glen;
                } else if (afield == 2 && awire == 2) {
                    uint64_t nlen = 0;
                    if (!player::decode_varint(ap, ae, nlen) || ap + nlen > ae) break;
                    target.album_title.assign(reinterpret_cast<const char*>(ap), nlen);
                    ap += nlen;
                } else if (afield == 9 && awire == 2) {
                    uint64_t ilen = 0;
                    if (!player::decode_varint(ap, ae, ilen) || ap + ilen > ae) break;
                    parseImageMessage(
                        ap,
                        static_cast<size_t>(ilen),
                        target.image_url,
                        target.image_small_url,
                        target.image_large_url,
                        target.image_xlarge_url);
                    ap += ilen;
                } else if (afield == 17 && awire == 2) {
                    uint64_t iglen = 0;
                    if (!player::decode_varint(ap, ae, iglen) || ap + iglen > ae) break;
                    parseImageGroupMessage(ap, static_cast<size_t>(iglen), target);
                    ap += iglen;
                } else {
                    if (!player::skip_field(ap, ae, awire)) break;
                }
            }
        } else if (field_num == 4 && wire_type == 2) { // artist
            uint64_t arlen = 0;
            if (!player::decode_varint(ptr, end, arlen) || ptr + arlen > end) return false;
            const uint8_t* arp = ptr;
            const uint8_t* are = ptr + arlen;
            ptr += arlen;
            std::string ar_name;
            std::string ar_uri;
            while (arp < are) {
                uint64_t artag = 0;
                if (!player::decode_varint(arp, are, artag)) break;
                const uint32_t arf = static_cast<uint32_t>(artag >> 3);
                const uint32_t arw = static_cast<uint32_t>(artag & 0x07);
                if (arf == 1 && arw == 2) {
                    uint64_t glen = 0;
                    if (!player::decode_varint(arp, are, glen) || arp + glen > are) break;
                    if (glen == 16) {
                        ar_uri = "spotify:artist:" + encode16ByteGidBase62(arp);
                    }
                    arp += glen;
                } else if (arf == 2 && arw == 2) {
                    uint64_t nlen = 0;
                    if (!player::decode_varint(arp, are, nlen) || arp + nlen > are) break;
                    ar_name.assign(reinterpret_cast<const char*>(arp), nlen);
                    arp += nlen;
                } else {
                    if (!player::skip_field(arp, are, arw)) break;
                }
            }
            if (!ar_name.empty()) {
                if (!artist_joined.empty()) artist_joined += ", ";
                artist_joined += ar_name;
            }
            if (first_artist_uri.empty() && !ar_uri.empty()) {
                first_artist_uri = std::move(ar_uri);
            }
        } else if (field_num == 7 && wire_type == 0) { // sint32 duration (ZigZag!)
            uint64_t raw_dur = 0;
            if (!player::decode_varint(ptr, end, raw_dur)) return false;
            const int32_t dur_ms = decodeZigZag32(raw_dur);
            if (dur_ms > 0) target.duration_ms = static_cast<int64_t>(dur_ms);
        } else if (field_num == 9 && wire_type == 0) { // bool explicit
            uint64_t exp_val = 0;
            if (!player::decode_varint(ptr, end, exp_val)) return false;
            target.is_explicit = (exp_val != 0);
        } else if (field_num == 12 && wire_type == 2) { // repeated AudioFile file
            uint64_t flen = 0;
            if (!player::decode_varint(ptr, end, flen) || ptr + flen > end) return false;
            AudioFileDescriptor desc;
            if (parseAudioFileMsg(ptr, static_cast<size_t>(flen), desc)) {
                direct_files.push_back(std::move(desc));
            }
            ptr += flen;
        } else if (field_num == 13 && wire_type == 2) { // repeated Track alternative
            uint64_t alt_len = 0;
            if (!player::decode_varint(ptr, end, alt_len) || ptr + alt_len > end) return false;
            const uint8_t* alt_p = ptr;
            const uint8_t* alt_e = ptr + alt_len;
            ptr += alt_len;
            while (alt_p < alt_e) {
                uint64_t atag = 0;
                if (!player::decode_varint(alt_p, alt_e, atag)) break;
                const uint32_t af = static_cast<uint32_t>(atag >> 3);
                const uint32_t aw = static_cast<uint32_t>(atag & 0x07);
                if (af == 1 && aw == 2) {
                    uint64_t glen = 0;
                    if (!player::decode_varint(alt_p, alt_e, glen) || alt_p + glen > alt_e) break;
                    if (glen == 16) {
                        alt_uris.push_back("spotify:track:" + encode16ByteGidBase62(alt_p));
                    }
                    alt_p += glen;
                } else if (af == 12 && aw == 2) {
                    uint64_t flen = 0;
                    if (!player::decode_varint(alt_p, alt_e, flen) || alt_p + flen > alt_e) break;
                    AudioFileDescriptor desc;
                    if (alt_embedded_files.empty() &&
                        parseAudioFileMsg(alt_p, static_cast<size_t>(flen), desc)) {
                        alt_embedded_files.push_back(std::move(desc));
                    } else if (!alt_embedded_files.empty()) {
                        AudioFileDescriptor extra_desc;
                        if (parseAudioFileMsg(alt_p, static_cast<size_t>(flen), extra_desc)) {
                            alt_embedded_files.push_back(std::move(extra_desc));
                        }
                    }
                    alt_p += flen;
                } else {
                    if (!player::skip_field(alt_p, alt_e, aw)) break;
                }
            }
        } else if (field_num == 38 && wire_type == 2) { // repeated Video original_video
            uint64_t vlen = 0;
            if (!player::decode_varint(ptr, end, vlen) || ptr + vlen > end) return false;
            const uint8_t* vp = ptr;
            const uint8_t* ve = ptr + vlen;
            ptr += vlen;
            while (vp < ve) {
                uint64_t vtag = 0;
                if (!player::decode_varint(vp, ve, vtag)) break;
                const uint32_t vf = static_cast<uint32_t>(vtag >> 3);
                const uint32_t vw = static_cast<uint32_t>(vtag & 0x07);
                if (vf == 1 && vw == 2) { // optional bytes gid
                    uint64_t glen = 0;
                    if (!player::decode_varint(vp, ve, glen) || vp + glen > ve) break;
                    if (glen > 0 && target.associated_video_id.empty()) {
                        target.associated_video_id = bytesToLowerHex(vp, static_cast<size_t>(glen));
                    }
                    vp += glen;
                } else {
                    if (!player::skip_field(vp, ve, vw)) break;
                }
            }
        } else {
            if (!player::skip_field(ptr, end, wire_type)) return false;
        }
    }

    if (!artist_joined.empty()) target.artist_name = std::move(artist_joined);
    if (!first_artist_uri.empty()) target.artist_uri = std::move(first_artist_uri);

    // Merge incoming Vorbis / alternative files into target.files without discarding any existing hosted MP4 files
    const auto& incoming = !direct_files.empty() ? direct_files : alt_embedded_files;
    for (const auto& inf : incoming) {
        bool exists = false;
        for (const auto& existing : target.files) {
            if (existing.format == inf.format && existing.file_id_hex == inf.file_id_hex) {
                exists = true;
                break;
            }
        }
        if (!exists) {
            target.files.push_back(inf);
        }
    }

    if (!alt_uris.empty()) {
        target.alternative_uris = std::move(alt_uris);
    }
    updateDerivedMediaType(target);
    target.track_v4_resolved = true;
    return true;
}

bool TrackInfoProvider::parseEpisodeV4Wire(const uint8_t* data, size_t len, TrackInfo& target) {
    const uint8_t* ptr = data;
    const uint8_t* end = data + len;

    std::vector<AudioFileDescriptor> episode_audio_files;

    while (ptr < end) {
        uint64_t tag = 0;
        if (!player::decode_varint(ptr, end, tag)) return false;
        const uint32_t field_num = static_cast<uint32_t>(tag >> 3);
        const uint32_t wire_type = static_cast<uint32_t>(tag & 0x07);

        if (field_num == 2 && wire_type == 2) { // name
            uint64_t slen = 0;
            if (!player::decode_varint(ptr, end, slen) || ptr + slen > end) return false;
            target.title.assign(reinterpret_cast<const char*>(ptr), slen);
            ptr += slen;
        } else if (field_num == 7 && wire_type == 0) { // sint32 duration
            uint64_t raw_dur = 0;
            if (!player::decode_varint(ptr, end, raw_dur)) return false;
            const int32_t dur_ms = decodeZigZag32(raw_dur);
            if (dur_ms > 0) target.duration_ms = static_cast<int64_t>(dur_ms);
        } else if (field_num == 12 && wire_type == 2) { // repeated AudioFile audio
            uint64_t flen = 0;
            if (!player::decode_varint(ptr, end, flen) || ptr + flen > end) return false;
            AudioFileDescriptor desc;
            if (parseAudioFileMsg(ptr, static_cast<size_t>(flen), desc)) {
                episode_audio_files.push_back(std::move(desc));
            }
            ptr += flen;
        } else if (field_num == 70 && wire_type == 0) { // bool explicit
            uint64_t exp_val = 0;
            if (!player::decode_varint(ptr, end, exp_val)) return false;
            target.is_explicit = (exp_val != 0);
        } else if (field_num == 68 && wire_type == 2) { // ImageGroup cover_image
            uint64_t ilen = 0;
            if (!player::decode_varint(ptr, end, ilen) || ptr + ilen > end) return false;
            parseImageGroupMessage(ptr, static_cast<size_t>(ilen), target);
            ptr += ilen;
        } else if (field_num == 71 && wire_type == 2) { // Show show
            uint64_t slen = 0;
            if (!player::decode_varint(ptr, end, slen) || ptr + slen > end) return false;
            const uint8_t* sp = ptr;
            const uint8_t* se = ptr + slen;
            ptr += slen;
            while (sp < se) {
                uint64_t stag = 0;
                if (!player::decode_varint(sp, se, stag)) break;
                const uint32_t sf = static_cast<uint32_t>(stag >> 3);
                const uint32_t sw = static_cast<uint32_t>(stag & 0x07);
                if (sf == 1 && sw == 2) {
                    uint64_t glen = 0;
                    if (!player::decode_varint(sp, se, glen) || sp + glen > se) break;
                    if (glen == 16) {
                        target.album_uri = "spotify:show:" + encode16ByteGidBase62(sp);
                    }
                    sp += glen;
                } else if (sf == 2 && sw == 2) {
                    uint64_t nlen = 0;
                    if (!player::decode_varint(sp, se, nlen) || sp + nlen > se) break;
                    target.album_title.assign(reinterpret_cast<const char*>(sp), nlen);
                    sp += nlen;
                } else if (sf == 66 && sw == 2) { // publisher
                    uint64_t plen = 0;
                    if (!player::decode_varint(sp, se, plen) || sp + plen > se) break;
                    target.artist_name.assign(reinterpret_cast<const char*>(sp), plen);
                    sp += plen;
                } else {
                    if (!player::skip_field(sp, se, sw)) break;
                }
            }
        } else if (field_num == 72 && wire_type == 2) { // repeated VideoFile video
            uint64_t vlen = 0;
            if (!player::decode_varint(ptr, end, vlen) || ptr + vlen > end) return false;
            const uint8_t* vp = ptr;
            const uint8_t* ve = ptr + vlen;
            ptr += vlen;
            while (vp < ve) {
                uint64_t vtag = 0;
                if (!player::decode_varint(vp, ve, vtag)) break;
                const uint32_t vf = static_cast<uint32_t>(vtag >> 3);
                const uint32_t vw = static_cast<uint32_t>(vtag & 0x07);
                if (vf == 1 && vw == 2) { // bytes file_id
                    uint64_t flen = 0;
                    if (!player::decode_varint(vp, ve, flen) || vp + flen > ve) break;
                    if (flen > 0 && target.video_manifest_id.empty()) {
                        target.video_manifest_id = bytesToLowerHex(vp, static_cast<size_t>(flen));
                    }
                    vp += flen;
                } else {
                    if (!player::skip_field(vp, ve, vw)) break;
                }
            }
        } else if (field_num == 81 && wire_type == 0) { // bool allow_background_playback
            uint64_t bg_val = 0;
            if (!player::decode_varint(ptr, end, bg_val)) return false;
            target.allow_background_playback = (bg_val != 0);
            target.has_allow_background_playback = true;
        } else if (field_num == 83 && wire_type == 2) { // string external_url
            uint64_t ulen = 0;
            if (!player::decode_varint(ptr, end, ulen) || ptr + ulen > end) return false;
            if (ulen > 0 && target.pass_through_url.empty()) {
                target.pass_through_url.assign(reinterpret_cast<const char*>(ptr), ulen);
            }
            ptr += ulen;
        } else {
            if (!player::skip_field(ptr, end, wire_type)) return false;
        }
    }

    for (auto& af : episode_audio_files) {
        bool exists = false;
        for (const auto& existing : target.files) {
            if (existing.format == af.format && existing.file_id_hex == af.file_id_hex) {
                exists = true;
                break;
            }
        }
        if (!exists) {
            target.files.push_back(std::move(af));
        }
    }
    updateDerivedMediaType(target);
    target.episode_v4_resolved = true;
    return true;
}

bool TrackInfoProvider::parsePlaybackTraitWire(const uint8_t* data, size_t len, TrackInfo& target) {
    const uint8_t* ptr = data;
    const uint8_t* end = data + len;

    std::vector<AudioFileDescriptor> hosted_files;
    std::string pass_through;
    std::string video_manifest;

    while (ptr < end) {
        uint64_t tag = 0;
        if (!player::decode_varint(ptr, end, tag)) return false;
        const uint32_t field_num = static_cast<uint32_t>(tag >> 3);
        const uint32_t wire_type = static_cast<uint32_t>(tag & 0x07);

        if (field_num == 1 && wire_type == 2) { // repeated AudioMapEntry audio
            uint64_t elen = 0;
            if (!player::decode_varint(ptr, end, elen) || ptr + elen > end) return false;
            const uint8_t* ep = ptr;
            const uint8_t* ee = ptr + elen;
            ptr += elen;

            while (ep < ee) {
                uint64_t etag = 0;
                if (!player::decode_varint(ep, ee, etag)) break;
                const uint32_t ef = static_cast<uint32_t>(etag >> 3);
                const uint32_t ew = static_cast<uint32_t>(etag & 0x07);

                if (ef == 2 && ew == 2) { // AudioPlayback value
                    uint64_t vlen = 0;
                    if (!player::decode_varint(ep, ee, vlen) || ep + vlen > ee) break;
                    const uint8_t* vp = ep;
                    const uint8_t* ve = ep + vlen;
                    ep += vlen;

                    while (vp < ve) {
                        uint64_t vtag = 0;
                        if (!player::decode_varint(vp, ve, vtag)) break;
                        const uint32_t vf = static_cast<uint32_t>(vtag >> 3);
                        const uint32_t vw = static_cast<uint32_t>(vtag & 0x07);

                        if (vf == 1 && vw == 2) { // AudioPassThrough
                            uint64_t plen = 0;
                            if (!player::decode_varint(vp, ve, plen) || vp + plen > ve) break;
                            const uint8_t* pp = vp;
                            const uint8_t* pe = vp + plen;
                            vp += plen;
                            while (pp < pe) {
                                uint64_t ptag = 0;
                                if (!player::decode_varint(pp, pe, ptag)) break;
                                if ((ptag >> 3) == 1 && (ptag & 0x07) == 2) { // FlatFile
                                    uint64_t flen = 0;
                                    if (!player::decode_varint(pp, pe, flen) || pp + flen > pe) break;
                                    const uint8_t* fp = pp;
                                    const uint8_t* fe = pp + flen;
                                    pp += flen;
                                    while (fp < fe) {
                                        uint64_t ftag = 0;
                                        if (!player::decode_varint(fp, fe, ftag)) break;
                                        if ((ftag >> 3) == 1 && (ftag & 0x07) == 2) {
                                            uint64_t ulen = 0;
                                            if (!player::decode_varint(fp, fe, ulen) || fp + ulen > fe) break;
                                            if (pass_through.empty() && ulen > 0) {
                                                pass_through.assign(reinterpret_cast<const char*>(fp), ulen);
                                            }
                                            fp += ulen;
                                        } else {
                                            if (!player::skip_field(fp, fe, static_cast<uint32_t>(ftag & 0x07))) break;
                                        }
                                    }
                                } else {
                                    if (!player::skip_field(pp, pe, static_cast<uint32_t>(ptag & 0x07))) break;
                                }
                            }
                        } else if (vf == 2 && vw == 2) { // AudioHosted
                            uint64_t hlen = 0;
                            if (!player::decode_varint(vp, ve, hlen) || vp + hlen > ve) break;
                            const uint8_t* hp = vp;
                            const uint8_t* he = vp + hlen;
                            vp += hlen;
                            while (hp < he) {
                                uint64_t htag = 0;
                                if (!player::decode_varint(hp, he, htag)) break;
                                const uint32_t hf = static_cast<uint32_t>(htag >> 3);
                                const uint32_t hw = static_cast<uint32_t>(htag & 0x07);
                                if (hf == 1 && hw == 2) { // repeated AudioFile files
                                    uint64_t aflen = 0;
                                    if (!player::decode_varint(hp, he, aflen) || hp + aflen > he) break;
                                    AudioFileDescriptor desc;
                                    if (parseAudioFileMsg(hp, static_cast<size_t>(aflen), desc)) {
                                        hosted_files.push_back(std::move(desc));
                                    }
                                    hp += aflen;
                                } else {
                                    if (!player::skip_field(hp, he, hw)) break;
                                }
                            }
                        } else {
                            if (!player::skip_field(vp, ve, vw)) break;
                        }
                    }
                } else {
                    if (!player::skip_field(ep, ee, ew)) break;
                }
            }
        } else if (field_num == 2 && wire_type == 2) { // repeated VideoMapEntry video
            uint64_t elen = 0;
            if (!player::decode_varint(ptr, end, elen) || ptr + elen > end) return false;
            const uint8_t* ep = ptr;
            const uint8_t* ee = ptr + elen;
            ptr += elen;

            while (ep < ee) {
                uint64_t etag = 0;
                if (!player::decode_varint(ep, ee, etag)) break;
                const uint32_t ef = static_cast<uint32_t>(etag >> 3);
                const uint32_t ew = static_cast<uint32_t>(etag & 0x07);

                if (ef == 2 && ew == 2) { // VideoPlayback value
                    uint64_t vlen = 0;
                    if (!player::decode_varint(ep, ee, vlen) || ep + vlen > ee) break;
                    const uint8_t* vp = ep;
                    const uint8_t* ve = ep + vlen;
                    ep += vlen;

                    while (vp < ve) {
                        uint64_t vtag = 0;
                        if (!player::decode_varint(vp, ve, vtag)) break;
                        const uint32_t vf = static_cast<uint32_t>(vtag >> 3);
                        const uint32_t vw = static_cast<uint32_t>(vtag & 0x07);

                        if (vf == 1 && vw == 2) { // VideoHosted hosted
                            uint64_t hlen = 0;
                            if (!player::decode_varint(vp, ve, hlen) || vp + hlen > ve) break;
                            const uint8_t* hp = vp;
                            const uint8_t* he = vp + hlen;
                            vp += hlen;
                            while (hp < he) {
                                uint64_t htag = 0;
                                if (!player::decode_varint(hp, he, htag)) break;
                                const uint32_t hf = static_cast<uint32_t>(htag >> 3);
                                const uint32_t hw = static_cast<uint32_t>(htag & 0x07);
                                if (hf == 1 && hw == 2) { // bytes video_id
                                    uint64_t id_len = 0;
                                    if (!player::decode_varint(hp, he, id_len) || hp + id_len > he) break;
                                    if (id_len > 0 && video_manifest.empty()) {
                                        video_manifest = bytesToLowerHex(hp, static_cast<size_t>(id_len));
                                    }
                                    hp += id_len;
                                } else {
                                    if (!player::skip_field(hp, he, hw)) break;
                                }
                            }
                        } else {
                            if (!player::skip_field(vp, ve, vw)) break;
                        }
                    }
                } else {
                    if (!player::skip_field(ep, ee, ew)) break;
                }
            }
        } else {
            if (!player::skip_field(ptr, end, wire_type)) return false;
        }
    }

    // Merge hosted MP4 files into target.files without discarding existing Ogg Vorbis files
    if (!hosted_files.empty()) {
        for (auto& hf : hosted_files) {
            bool exists = false;
            for (const auto& existing : target.files) {
                if (existing.format == hf.format && existing.file_id_hex == hf.file_id_hex) {
                    exists = true;
                    break;
                }
            }
            if (!exists) {
                target.files.push_back(std::move(hf));
            }
        }
    }
    if (!pass_through.empty()) {
        target.pass_through_url = std::move(pass_through);
    }
    if (!video_manifest.empty()) {
        target.video_manifest_id = std::move(video_manifest);
    }
    updateDerivedMediaType(target);
    target.playback_trait_resolved = true;
    TIP_LOGI("Seeded PlaybackTrait for %s (hostedFiles=%zu, passThrough=%d, videoManifest=%d, totalFiles=%zu)",
             target.uri.c_str(),
             hosted_files.size(),
             target.pass_through_url.empty() ? 0 : 1,
             target.video_manifest_id.empty() ? 0 : 1,
             target.files.size());
    return true;
}

bool TrackInfoProvider::parseCanvasV1Wire(const uint8_t* data, size_t len, TrackInfo& target) {
    // 1:1 with com.spotify.extendedmetadata.extensions.canvasimpl.proto.EntityCanvazResponse$Canvaz
    const uint8_t* ptr = data;
    const uint8_t* end = data + len;
    bool parsed_any = false;

    while (ptr < end) {
        uint64_t tag = 0;
        if (!player::decode_varint(ptr, end, tag)) return false;
        const uint32_t field_num = static_cast<uint32_t>(tag >> 3);
        const uint32_t wire_type = static_cast<uint32_t>(tag & 0x07);

        if (field_num == 1 && wire_type == 2) { // id
            uint64_t slen = 0;
            if (!player::decode_varint(ptr, end, slen) || ptr + slen > end) return false;
            target.canvas_id.assign(reinterpret_cast<const char*>(ptr), slen);
            ptr += slen;
            parsed_any = true;
        } else if (field_num == 2 && wire_type == 2) { // url
            uint64_t slen = 0;
            if (!player::decode_varint(ptr, end, slen) || ptr + slen > end) return false;
            target.canvas_url.assign(reinterpret_cast<const char*>(ptr), slen);
            ptr += slen;
            parsed_any = true;
        } else if (field_num == 3 && wire_type == 2) { // file_id
            uint64_t slen = 0;
            if (!player::decode_varint(ptr, end, slen) || ptr + slen > end) return false;
            target.canvas_file_id.assign(reinterpret_cast<const char*>(ptr), slen);
            ptr += slen;
            parsed_any = true;
        } else if (field_num == 4 && wire_type == 0) { // type (d5e1 enum)
            uint64_t type_val = 0;
            if (!player::decode_varint(ptr, end, type_val)) return false;
            const char* mapped = mapCanvasTypeEnum(type_val);
            if (mapped[0] != '\0') {
                target.canvas_type = mapped;
                parsed_any = true;
            }
        } else if (field_num == 6 && wire_type == 2) { // Artist artist
            uint64_t alen = 0;
            if (!player::decode_varint(ptr, end, alen) || ptr + alen > end) return false;
            const uint8_t* ap = ptr;
            const uint8_t* ae = ptr + alen;
            ptr += alen;
            while (ap < ae) {
                uint64_t atag = 0;
                if (!player::decode_varint(ap, ae, atag)) break;
                const uint32_t af = static_cast<uint32_t>(atag >> 3);
                const uint32_t aw = static_cast<uint32_t>(atag & 0x07);
                if ((af == 1 || af == 2 || af == 3) && aw == 2) {
                    uint64_t flen = 0;
                    if (!player::decode_varint(ap, ae, flen) || ap + flen > ae) break;
                    if (af == 1) {
                        target.canvas_artist_uri.assign(reinterpret_cast<const char*>(ap), flen);
                    } else if (af == 2) {
                        target.canvas_artist_name.assign(reinterpret_cast<const char*>(ap), flen);
                    } else if (af == 3) {
                        target.canvas_artist_avatar.assign(reinterpret_cast<const char*>(ap), flen);
                    }
                    ap += flen;
                    parsed_any = true;
                } else {
                    if (!player::skip_field(ap, ae, aw)) break;
                }
            }
        } else if (field_num == 7 && wire_type == 0) { // bool explicit
            uint64_t exp_val = 0;
            if (!player::decode_varint(ptr, end, exp_val)) return false;
            target.canvas_explicit = (exp_val != 0);
            parsed_any = true;
        } else {
            if (!player::skip_field(ptr, end, wire_type)) return false;
        }
    }
    return parsed_any;
}

bool TrackInfoProvider::parseOriginalVideoWire(const uint8_t* data, size_t len, TrackInfo& target) {
    // 1:1 with com.spotify.bumblebee.originalvideo.v1.OriginalVideo (`field 1: repeated bytes video_gid`)
    const uint8_t* ptr = data;
    const uint8_t* end = data + len;
    bool parsed_any = false;

    while (ptr < end) {
        uint64_t tag = 0;
        if (!player::decode_varint(ptr, end, tag)) return false;
        const uint32_t field_num = static_cast<uint32_t>(tag >> 3);
        const uint32_t wire_type = static_cast<uint32_t>(tag & 0x07);

        if (field_num == 1 && wire_type == 2) {
            uint64_t glen = 0;
            if (!player::decode_varint(ptr, end, glen) || ptr + glen > end) return false;
            if (glen > 0 && target.associated_video_id.empty()) {
                target.associated_video_id = bytesToLowerHex(ptr, static_cast<size_t>(glen));
                parsed_any = true;
            }
            ptr += glen;
        } else {
            if (!player::skip_field(ptr, end, wire_type)) return false;
        }
    }
    return parsed_any;
}

bool TrackInfoProvider::parseAudioAssociationsWire(const uint8_t* data, size_t len, TrackInfo& target) {
    // 1:1 with com.spotify.extendedmetadata.extensions.audioassociationsimpl.proto.AudioAssociations
    // field 1: repeated AudioAssociation { field 1: string track_uri }
    const uint8_t* ptr = data;
    const uint8_t* end = data + len;
    bool parsed_any = false;

    while (ptr < end) {
        uint64_t tag = 0;
        if (!player::decode_varint(ptr, end, tag)) return false;
        const uint32_t field_num = static_cast<uint32_t>(tag >> 3);
        const uint32_t wire_type = static_cast<uint32_t>(tag & 0x07);

        if (field_num == 1 && wire_type == 2) {
            uint64_t alen = 0;
            if (!player::decode_varint(ptr, end, alen) || ptr + alen > end) return false;
            const uint8_t* ap = ptr;
            const uint8_t* ae = ptr + alen;
            ptr += alen;
            while (ap < ae) {
                uint64_t atag = 0;
                if (!player::decode_varint(ap, ae, atag)) break;
                const uint32_t af = static_cast<uint32_t>(atag >> 3);
                const uint32_t aw = static_cast<uint32_t>(atag & 0x07);
                if (af == 1 && aw == 2) {
                    uint64_t ulen = 0;
                    if (!player::decode_varint(ap, ae, ulen) || ap + ulen > ae) break;
                    if (ulen > 0 && target.audio_association_uri.empty()) {
                        target.audio_association_uri.assign(reinterpret_cast<const char*>(ap), ulen);
                        parsed_any = true;
                    }
                    ap += ulen;
                } else {
                    if (!player::skip_field(ap, ae, aw)) break;
                }
            }
        } else {
            if (!player::skip_field(ptr, end, wire_type)) return false;
        }
    }
    return parsed_any;
}

bool TrackInfoProvider::parseVideoAssociationsWire(const uint8_t* data, size_t len, TrackInfo& target) {
    // 1:1 with com.spotify.extendedmetadata.extensions.videoassociationsimpl.proto.VideoAssociations
    // field 1: repeated VideoAssociation { field 1: string track_uri }
    const uint8_t* ptr = data;
    const uint8_t* end = data + len;
    bool parsed_any = false;

    while (ptr < end) {
        uint64_t tag = 0;
        if (!player::decode_varint(ptr, end, tag)) return false;
        const uint32_t field_num = static_cast<uint32_t>(tag >> 3);
        const uint32_t wire_type = static_cast<uint32_t>(tag & 0x07);

        if (field_num == 1 && wire_type == 2) {
            uint64_t alen = 0;
            if (!player::decode_varint(ptr, end, alen) || ptr + alen > end) return false;
            const uint8_t* ap = ptr;
            const uint8_t* ae = ptr + alen;
            ptr += alen;
            while (ap < ae) {
                uint64_t atag = 0;
                if (!player::decode_varint(ap, ae, atag)) break;
                const uint32_t af = static_cast<uint32_t>(atag >> 3);
                const uint32_t aw = static_cast<uint32_t>(atag & 0x07);
                if (af == 1 && aw == 2) { // string track_uri
                    uint64_t ulen = 0;
                    if (!player::decode_varint(ap, ae, ulen) || ap + ulen > ae) break;
                    if (ulen > 0) {
                        std::string assoc_uri(reinterpret_cast<const char*>(ap), ulen);
                        if (target.media_type == "video") {
                            if (target.audio_association_uri.empty()) {
                                target.audio_association_uri = std::move(assoc_uri);
                                parsed_any = true;
                            }
                        } else {
                            if (target.video_association_uri.empty()) {
                                target.video_association_uri = std::move(assoc_uri);
                                parsed_any = true;
                            }
                        }
                    }
                    ap += ulen;
                } else {
                    if (!player::skip_field(ap, ae, aw)) break;
                }
            }
        } else {
            if (!player::skip_field(ptr, end, wire_type)) return false;
        }
    }
    return parsed_any;
}

} // namespace spotify::metadata
