#include "WidevineLicenseClient.h"

#include <android/log.h>
#include <cctype>
#include <cstdlib>
#include <cstring>
#include <thread>

#define WV_LOG_TAG "MusifyWidevineClient"
#define WV_LOGI(...) __android_log_print(ANDROID_LOG_INFO, WV_LOG_TAG, __VA_ARGS__)
#define WV_LOGW(...) __android_log_print(ANDROID_LOG_WARN, WV_LOG_TAG, __VA_ARGS__)
#define WV_LOGE(...) __android_log_print(ANDROID_LOG_ERROR, WV_LOG_TAG, __VA_ARGS__)

namespace spotify::drm {

namespace {
constexpr uint8_t kWidevineUuid[16] = {
    0xed, 0xef, 0x8b, 0xa9, 0x79, 0xd6, 0x4a, 0xce,
    0xa3, 0xc8, 0x27, 0xdc, 0xd5, 0x1d, 0x21, 0xed
};

constexpr const char* kPrimarySpclient = "https://gae2-spclient.spotify.com";
constexpr const char* kFallbackSpclient = "https://spclient.wg.spotify.com";
constexpr const char* kMelodyAudioPath =
    "/melody/v1/license_url?keysystem=com.widevine.alpha&mediatype=audio&sdk_name=harmony&sdk_version=4.81.1";
constexpr const char* kMelodyVideoPath =
    "/melody/v1/license_url?keysystem=com.widevine.alpha&mediatype=video&sdk_name=harmony&sdk_version=4.81.1";
constexpr const char* kDirectFallbackAudioLicenseUrl =
    "https://gae2-spclient.spotify.com/widevine-license/v1/audio/license";
constexpr const char* kDirectFallbackVideoLicenseUrl =
    "https://gae2-spclient.spotify.com/widevine-license/v1/video/license";
constexpr int64_t kBaseBackoffMs = 350;

constexpr const char* melodyPathFor(MediaType media_type) noexcept {
    return media_type == MediaType::Video ? kMelodyVideoPath : kMelodyAudioPath;
}

constexpr const char* directFallbackUrlFor(MediaType media_type) noexcept {
    return media_type == MediaType::Video
               ? kDirectFallbackVideoLicenseUrl
               : kDirectFallbackAudioLicenseUrl;
}

constexpr const char* keyRequestMimeTypeFor(MediaType media_type) noexcept {
    return media_type == MediaType::Video ? "video/mp4" : "audio/mp4";
}

bool isPsshBox(const std::vector<uint8_t>& bytes) noexcept {
    if (bytes.size() < 32) return false;
    return bytes[4] == static_cast<uint8_t>('p') &&
           bytes[5] == static_cast<uint8_t>('s') &&
           bytes[6] == static_cast<uint8_t>('s') &&
           bytes[7] == static_cast<uint8_t>('h');
}

std::vector<uint8_t> wrapInPsshBox(const std::vector<uint8_t>& payload) {
    const uint32_t data_len = static_cast<uint32_t>(payload.size());
    const uint32_t total_size = 32u + data_len;
    std::vector<uint8_t> out;
    out.reserve(total_size);

    out.push_back(static_cast<uint8_t>((total_size >> 24) & 0xFF));
    out.push_back(static_cast<uint8_t>((total_size >> 16) & 0xFF));
    out.push_back(static_cast<uint8_t>((total_size >> 8) & 0xFF));
    out.push_back(static_cast<uint8_t>(total_size & 0xFF));

    out.push_back(static_cast<uint8_t>('p'));
    out.push_back(static_cast<uint8_t>('s'));
    out.push_back(static_cast<uint8_t>('s'));
    out.push_back(static_cast<uint8_t>('h'));

    // Version 0, flags 0
    out.push_back(0x00);
    out.push_back(0x00);
    out.push_back(0x00);
    out.push_back(0x00);

    out.insert(out.end(), kWidevineUuid, kWidevineUuid + 16);

    out.push_back(static_cast<uint8_t>((data_len >> 24) & 0xFF));
    out.push_back(static_cast<uint8_t>((data_len >> 16) & 0xFF));
    out.push_back(static_cast<uint8_t>((data_len >> 8) & 0xFF));
    out.push_back(static_cast<uint8_t>(data_len & 0xFF));

    out.insert(out.end(), payload.begin(), payload.end());
    return out;
}

std::string bytesToHex(const std::vector<uint8_t>& bytes) {
    static constexpr char kHexDigits[] = "0123456789abcdef";
    std::string out;
    out.reserve(bytes.size() * 2);
    for (uint8_t b : bytes) {
        out.push_back(kHexDigits[(b >> 4) & 0x0F]);
        out.push_back(kHexDigits[b & 0x0F]);
    }
    return out;
}

std::string trimAscii(const std::string& s) {
    size_t start = 0;
    while (start < s.size() && std::isspace(static_cast<unsigned char>(s[start]))) {
        ++start;
    }
    size_t end = s.size();
    while (end > start && std::isspace(static_cast<unsigned char>(s[end - 1]))) {
        --end;
    }
    return s.substr(start, end - start);
}

bool startsWithIgnoreCase(const std::string& str, const char* prefix) {
    size_t i = 0;
    while (prefix[i] != '\0') {
        if (i >= str.size()) return false;
        if (std::tolower(static_cast<unsigned char>(str[i])) !=
            std::tolower(static_cast<unsigned char>(prefix[i]))) {
            return false;
        }
        ++i;
    }
    return true;
}

void appendExtraAuthHeaders(
    const std::string& auth_header,
    bool has_store_token,
    std::vector<std::pair<std::string, std::string>>& headers) {
    if (auth_header.empty() || has_store_token) {
        return;
    }
    size_t pos = 0;
    while (pos < auth_header.size()) {
        size_t next = auth_header.find('\n', pos);
        if (next == std::string::npos) {
            next = auth_header.size();
        }
        const std::string line = trimAscii(auth_header.substr(pos, next - pos));
        pos = next + 1;
        if (line.empty()) continue;

        if (startsWithIgnoreCase(line, "client-token:")) {
            const std::string token = trimAscii(line.substr(13));
            if (!token.empty()) {
                headers.emplace_back("client-token", token);
            }
        } else if (startsWithIgnoreCase(line, "authorization:")) {
            std::string val = trimAscii(line.substr(14));
            if (!val.empty()) {
                if (!startsWithIgnoreCase(val, "Bearer ")) {
                    val = "Bearer " + val;
                }
                headers.emplace_back("Authorization", val);
            }
        } else if (startsWithIgnoreCase(line, "Bearer ")) {
            headers.emplace_back("Authorization", line);
        } else if (line.find(':') == std::string::npos) {
            headers.emplace_back("Authorization", "Bearer " + line);
        }
    }
}

std::string extractJsonStringField(const std::string& json, const char* field_name) {
    const std::string needle = std::string("\"") + field_name + "\"";
    const size_t key_pos = json.find(needle);
    if (key_pos == std::string::npos) return {};
    const size_t colon_pos = json.find(':', key_pos + needle.size());
    if (colon_pos == std::string::npos) return {};
    const size_t q1 = json.find('"', colon_pos + 1);
    if (q1 == std::string::npos) return {};
    std::string out;
    for (size_t i = q1 + 1; i < json.size(); ++i) {
        if (json[i] == '\\' && i + 1 < json.size()) {
            out.push_back(json[i + 1]);
            ++i;
            continue;
        }
        if (json[i] == '"') break;
        out.push_back(json[i]);
    }
    return out;
}

int64_t extractJsonIntField(const std::string& json, const char* field_name, int64_t fallback_val) {
    const std::string needle = std::string("\"") + field_name + "\"";
    const size_t key_pos = json.find(needle);
    if (key_pos == std::string::npos) return fallback_val;
    const size_t colon_pos = json.find(':', key_pos + needle.size());
    if (colon_pos == std::string::npos) return fallback_val;
    size_t i = colon_pos + 1;
    while (i < json.size() && (json[i] == ' ' || json[i] == '\t' || json[i] == '\n' || json[i] == '\r')) {
        ++i;
    }
    if (i >= json.size()) return fallback_val;
    char* end_ptr = nullptr;
    const long long parsed = std::strtoll(json.c_str() + i, &end_ptr, 10);
    if (end_ptr == json.c_str() + i) return fallback_val;
    return static_cast<int64_t>(parsed);
}
} // namespace

WidevineLicenseClient::WidevineLicenseClient(
    network::AuthSessionStore& auth_store,
    network::NativeHttpClient& http_client)
    : auth_store_(auth_store),
      http_client_(http_client) {}

WidevineLicenseClient::~WidevineLicenseClient() {
    std::lock_guard<std::mutex> lock(drm_mutex_);
    evictAllSessionsLocked();
    if (media_drm_) {
        AMediaDrm_release(media_drm_);
        media_drm_ = nullptr;
    }
}

WidevineLicenseClient& WidevineLicenseClient::defaultInstance() {
    static WidevineLicenseClient s_instance(
        network::AuthSessionStore::instance(),
        network::NativeHttpClient::defaultInstance());
    return s_instance;
}

bool WidevineLicenseClient::ensureMediaDrmLocked() {
    if (media_drm_) {
        return true;
    }
    if (!AMediaDrm_isCryptoSchemeSupported(kWidevineUuid, nullptr)) {
        WV_LOGE("Widevine crypto scheme is not supported on this device");
        return false;
    }
    media_drm_ = AMediaDrm_createByUUID(kWidevineUuid);
    if (!media_drm_) {
        WV_LOGE("AMediaDrm_createByUUID failed for Widevine");
        return false;
    }
    // Mirror Spotify gbu.java:57-58 and BetamaxDrmBridge.kt: force securityLevel="L3" so audio
    // (C++ AMediaDrm) and video (Media3 FrameworkMediaDrm) present the same Widevine L3 client
    // identity instead of alternating between L1 hardware TEE and L3 software certificates.
    const char* current_level = nullptr;
    const media_status_t lvl_st =
        AMediaDrm_getPropertyString(media_drm_, "securityLevel", &current_level);
    if (lvl_st != AMEDIA_OK || !current_level || std::strcmp(current_level, "L3") != 0) {
        const media_status_t set_st =
            AMediaDrm_setPropertyString(media_drm_, "securityLevel", "L3");
        WV_LOGI("Instantiated native NDK AMediaDrm for Widevine (securityLevel %s -> L3, status=%d)",
                (lvl_st == AMEDIA_OK && current_level) ? current_level : "unknown",
                static_cast<int>(set_st));
    } else {
        WV_LOGI("Instantiated native NDK AMediaDrm for Widevine (securityLevel=L3)");
    }
    return true;
}

void WidevineLicenseClient::closeRawSessionLocked(
    AMediaDrm* drm,
    const std::vector<uint8_t>& session_id) noexcept {
    if (!drm || session_id.empty()) return;
    const AMediaDrmSessionId sid{session_id.data(), session_id.size()};
    (void)AMediaDrm_closeSession(drm, &sid);
}

void WidevineLicenseClient::evictAllSessionsLocked() {
    if (media_drm_) {
        for (const auto& entry : session_lru_) {
            closeRawSessionLocked(media_drm_, entry.session_id);
        }
    }
    session_lru_.clear();
}

void WidevineLicenseClient::putCachedSessionLocked(
    const std::string& key,
    const std::vector<uint8_t>& session_id) {
    for (auto it = session_lru_.begin(); it != session_lru_.end(); ++it) {
        if (it->cache_key == key) {
            if (it->session_id != session_id && media_drm_) {
                closeRawSessionLocked(media_drm_, it->session_id);
            }
            session_lru_.erase(it);
            break;
        }
    }
    session_lru_.push_front(CachedSessionEntry{key, session_id});

    while (session_lru_.size() > kMaxConcurrentSessions) {
        const auto eldest = std::move(session_lru_.back());
        session_lru_.pop_back();
        if (media_drm_) {
            WV_LOGI("LRU pool evicting and closing old AMediaDrm session to free hardware CDM slot");
            closeRawSessionLocked(media_drm_, eldest.session_id);
        }
    }
}

bool WidevineLicenseClient::hasWarmSession(const std::vector<uint8_t>& pssh_bytes) {
    if (pssh_bytes.empty()) return false;
    const std::vector<uint8_t> formatted_pssh =
        isPsshBox(pssh_bytes) ? pssh_bytes : wrapInPsshBox(pssh_bytes);
    const std::string cache_key = bytesToHex(formatted_pssh);

    std::lock_guard<std::mutex> lock(drm_mutex_);
    if (!ensureMediaDrmLocked()) {
        return false;
    }
    for (auto it = session_lru_.begin(); it != session_lru_.end(); ++it) {
        if (it->cache_key == cache_key) {
            const AMediaDrmSessionId cached_sid{it->session_id.data(), it->session_id.size()};
            AMediaDrmKeyValue status_pairs[16]{};
            size_t num_pairs = 16;
            const media_status_t qst =
                AMediaDrm_queryKeyStatus(media_drm_, &cached_sid, status_pairs, &num_pairs);
            if (qst == AMEDIA_OK || qst == AMEDIA_DRM_SHORT_BUFFER) {
                return true;
            }
            break;
        }
    }
    return false;
}

bool WidevineLicenseClient::handleProvisioningLocked(const network::CancelPredicate& cancel_pred) {
    if (!media_drm_) return false;

    const uint8_t* prov_req_ptr = nullptr;
    size_t prov_req_size = 0;
    const char* server_url = nullptr;

    const media_status_t st = AMediaDrm_getProvisionRequest(
        media_drm_,
        &prov_req_ptr,
        &prov_req_size,
        &server_url);
    if (st != AMEDIA_OK || !prov_req_ptr || prov_req_size == 0 || !server_url) {
        WV_LOGE("AMediaDrm_getProvisionRequest failed: status=%d", static_cast<int>(st));
        return false;
    }

    const std::string default_url(server_url);
    const std::vector<uint8_t> req_bytes(prov_req_ptr, prov_req_ptr + prov_req_size);

    auto permit = network::NativeTrafficController::instance().acquirePermit(
        network::RequestPriority::P1_PlaybackSetup,
        network::OfflinePolicy::WaitForOnline,
        "drm:provision",
        nullptr,
        cancel_pred);
    if (!permit) {
        return false;
    }

    const auto resp = executeProvisioningPost(default_url, req_bytes);
    permit.complete(resp.transport_ok
                        ? network::TransferOutcome::Success
                        : network::TransferOutcome::TransportFailure);
    if (!resp.isSuccess() || resp.body.empty()) {
        WV_LOGE("Widevine provisioning HTTP exchange failed");
        return false;
    }

    const media_status_t prov_st = AMediaDrm_provideProvisionResponse(
        media_drm_,
        resp.body.data(),
        resp.body.size());
    if (prov_st != AMEDIA_OK) {
        WV_LOGE("AMediaDrm_provideProvisionResponse failed: status=%d", static_cast<int>(prov_st));
        return false;
    }

    WV_LOGI("Native AMediaDrm device provisioning completed and certificate installed");
    return true;
}

std::vector<uint8_t> WidevineLicenseClient::acquireStreamingSession(
    const std::vector<uint8_t>& pssh_bytes,
    const std::string& license_url,
    const std::string& auth_header,
    int max_retries,
    const network::CancelPredicate& cancel_pred,
    MediaType media_type,
    int32_t* out_http_status) {
    if (out_http_status) {
        *out_http_status = 0;
    }
    if (pssh_bytes.empty()) {
        WV_LOGE("acquireStreamingSession called with empty PSSH bytes");
        return {};
    }

    const std::vector<uint8_t> formatted_pssh =
        isPsshBox(pssh_bytes) ? pssh_bytes : wrapInPsshBox(pssh_bytes);
    const std::string cache_key = bytesToHex(formatted_pssh);

    std::vector<uint8_t> session_id;
    std::vector<uint8_t> challenge;
    uint64_t start_drm_generation = 0;

    {
        std::lock_guard<std::mutex> lock(drm_mutex_);
        start_drm_generation = drm_generation_.load(std::memory_order_acquire);
        if (!ensureMediaDrmLocked()) {
            return {};
        }

        // 1. Check LRU session cache and verify session liveness via AMediaDrm_queryKeyStatus.
        for (auto it = session_lru_.begin(); it != session_lru_.end(); ++it) {
            if (it->cache_key == cache_key) {
                const AMediaDrmSessionId cached_sid{it->session_id.data(), it->session_id.size()};
                AMediaDrmKeyValue status_pairs[16]{};
                size_t num_pairs = 16;
                const media_status_t qst =
                    AMediaDrm_queryKeyStatus(media_drm_, &cached_sid, status_pairs, &num_pairs);
                if (qst == AMEDIA_OK || qst == AMEDIA_DRM_SHORT_BUFFER) {
                    std::vector<uint8_t> hit_id = it->session_id;
                    session_lru_.splice(session_lru_.begin(), session_lru_, it);
                    WV_LOGI("Native AMediaDrm session cache HIT for track PSSH (0 network calls)");
                    return hit_id;
                }
                WV_LOGW("Cached AMediaDrm session no longer valid (status=%d), evicting",
                        static_cast<int>(qst));
                closeRawSessionLocked(media_drm_, it->session_id);
                session_lru_.erase(it);
                break;
            }
        }

        // 2. Open a fresh hardware Widevine session.
        AMediaDrmSessionId raw_sid{nullptr, 0};
        media_status_t open_st = AMediaDrm_openSession(media_drm_, &raw_sid);
        if (open_st == AMEDIA_DRM_NOT_PROVISIONED) {
            WV_LOGW("Device not provisioned for Widevine, executing native provisioning...");
            if (handleProvisioningLocked(cancel_pred)) {
                open_st = AMediaDrm_openSession(media_drm_, &raw_sid);
            }
        } else if (open_st == AMEDIA_DRM_RESOURCE_BUSY) {
            WV_LOGW("AMediaDrm resource busy, evicting cached sessions and retrying...");
            evictAllSessionsLocked();
            open_st = AMediaDrm_openSession(media_drm_, &raw_sid);
            if (open_st != AMEDIA_OK) {
                AMediaDrm_release(media_drm_);
                media_drm_ = nullptr;
                if (ensureMediaDrmLocked()) {
                    open_st = AMediaDrm_openSession(media_drm_, &raw_sid);
                }
            }
        }

        if (open_st != AMEDIA_OK || !raw_sid.ptr || raw_sid.length == 0) {
            WV_LOGE("AMediaDrm_openSession failed: status=%d", static_cast<int>(open_st));
            return {};
        }

        session_id.assign(raw_sid.ptr, raw_sid.ptr + raw_sid.length);
        const AMediaDrmSessionId sid{session_id.data(), session_id.size()};

        // 3. Generate Widevine streaming key request challenge.
        const uint8_t* key_req_ptr = nullptr;
        size_t key_req_size = 0;
        const char* const init_mime = keyRequestMimeTypeFor(media_type);
        media_status_t kr_st = AMediaDrm_getKeyRequest(
            media_drm_,
            &sid,
            formatted_pssh.data(),
            formatted_pssh.size(),
            init_mime,
            KEY_TYPE_STREAMING,
            nullptr,
            0,
            &key_req_ptr,
            &key_req_size);
        if (kr_st == AMEDIA_DRM_NOT_PROVISIONED) {
            WV_LOGW("AMediaDrm_getKeyRequest returned NOT_PROVISIONED, provisioning and retrying...");
            if (handleProvisioningLocked(cancel_pred)) {
                kr_st = AMediaDrm_getKeyRequest(
                    media_drm_,
                    &sid,
                    formatted_pssh.data(),
                    formatted_pssh.size(),
                    init_mime,
                    KEY_TYPE_STREAMING,
                    nullptr,
                    0,
                    &key_req_ptr,
                    &key_req_size);
            }
        }

        if (kr_st != AMEDIA_OK || !key_req_ptr || key_req_size == 0) {
            WV_LOGE("AMediaDrm_getKeyRequest failed: status=%d", static_cast<int>(kr_st));
            closeRawSessionLocked(media_drm_, session_id);
            return {};
        }

        challenge.assign(key_req_ptr, key_req_ptr + key_req_size);
    }

    // 4. Execute license POST over C++ libcurl + mbedTLS governed by NativeTrafficController
    // (P1_PlaybackSetup, WaitForOnline), without holding drm_mutex_ across network waits.
    const network::CancelPredicate effective_cancel_pred =
        [this, start_drm_generation, &cancel_pred]() -> bool {
            return drm_generation_.load(std::memory_order_acquire) != start_drm_generation ||
                   (cancel_pred && cancel_pred());
        };
    const int attempts_allowed = max_retries > 0 ? max_retries : 1;
    network::HttpResponse license_resp;
    int64_t delay_ms = kBaseBackoffMs;
    int http_attempt = 0;

    while (!effective_cancel_pred()) {
        auto permit = network::NativeTrafficController::instance().acquirePermit(
            network::RequestPriority::P1_PlaybackSetup,
            network::OfflinePolicy::WaitForOnline,
            "drm:" + cache_key,
            nullptr,
            effective_cancel_pred);
        if (!permit) {
            break;
        }

        license_resp = executeLicensePost(license_url, auth_header, challenge, media_type);
        if (out_http_status && license_resp.status_code > 0) {
            *out_http_status = license_resp.status_code;
        }
        permit.complete(license_resp.transport_ok
                            ? network::TransferOutcome::Success
                            : network::TransferOutcome::TransportFailure);

        if (license_resp.isSuccess() && !license_resp.body.empty()) {
            break;
        }
        if (license_resp.status_code == 429 ||
            (license_resp.status_code >= 400 && license_resp.status_code < 500 &&
             license_resp.status_code != 408)) {
            WV_LOGE("Widevine license server returned HTTP %d; aborting retries",
                    license_resp.status_code);
            break;
        }

        if (effective_cancel_pred()) {
            break;
        }

        if (!network::NativeHttpClient::hasActiveNetworkRoute()) {
            // Device went offline mid-request; wait for kernel route restoration without burning retry count.
            if (!network::NativeTrafficController::instance().waitForOnline(nullptr, effective_cancel_pred)) {
                break;
            }
            continue;
        }

        if (!license_resp.transport_ok) {
            // Transient socket/DNS warm-up right after connectivity restoration; retry without burning HTTP attempt count.
            for (int64_t waited = 0; waited < kBaseBackoffMs; waited += 40) {
                if (effective_cancel_pred()) {
                    break;
                }
                std::this_thread::sleep_for(std::chrono::milliseconds(40));
            }
            continue;
        }

        ++http_attempt;
        if (http_attempt >= attempts_allowed) {
            break;
        }
        for (int64_t waited = 0; waited < delay_ms; waited += 40) {
            if (effective_cancel_pred()) {
                break;
            }
            std::this_thread::sleep_for(std::chrono::milliseconds(40));
        }
        delay_ms *= 2;
    }

    std::lock_guard<std::mutex> lock(drm_mutex_);
    if (!media_drm_) {
        return {};
    }

    if (effective_cancel_pred() || !license_resp.isSuccess() || license_resp.body.empty()) {
        if (!license_resp.isSuccess() &&
            drm_generation_.load(std::memory_order_acquire) == start_drm_generation) {
            WV_LOGE("Widevine license exchange did not complete (canceled or failed)");
        }
        closeRawSessionLocked(media_drm_, session_id);
        return {};
    }

    // 5. Provide license response to hardware CDM.
    const AMediaDrmSessionId sid{session_id.data(), session_id.size()};
    AMediaDrmKeySetId key_set_id{nullptr, 0};
    const media_status_t pkr_st = AMediaDrm_provideKeyResponse(
        media_drm_,
        &sid,
        license_resp.body.data(),
        license_resp.body.size(),
        &key_set_id);
    if (pkr_st != AMEDIA_OK) {
        WV_LOGE("AMediaDrm_provideKeyResponse failed: status=%d", static_cast<int>(pkr_st));
        closeRawSessionLocked(media_drm_, session_id);
        return {};
    }

    WV_LOGI("Widevine license installed natively via AMediaDrm + C++ HTTP/2 stack");
    putCachedSessionLocked(cache_key, session_id);
    return session_id;
}

void WidevineLicenseClient::closeSession(const std::vector<uint8_t>& session_id) {
    if (session_id.empty()) return;
    std::lock_guard<std::mutex> lock(drm_mutex_);
    for (auto it = session_lru_.begin(); it != session_lru_.end(); ++it) {
        if (it->session_id == session_id) {
            session_lru_.erase(it);
            break;
        }
    }
    if (media_drm_) {
        closeRawSessionLocked(media_drm_, session_id);
        WV_LOGI("AMediaDrm session explicitly closed");
    }
}

void WidevineLicenseClient::closeAllSessions() {
    std::lock_guard<std::mutex> lock(drm_mutex_);
    evictAllSessionsLocked();
}

void WidevineLicenseClient::clearUserState() {
    {
        std::lock_guard<std::mutex> lock(mutex_);
        cached_audio_url_.clear();
        audio_expires_at_ = std::chrono::steady_clock::time_point{};
        cached_video_url_.clear();
        video_expires_at_ = std::chrono::steady_clock::time_point{};
        url_generation_.fetch_add(1, std::memory_order_acq_rel);
    }
    size_t evicted_sessions = 0;
    {
        std::lock_guard<std::mutex> lock(drm_mutex_);
        evicted_sessions = session_lru_.size();
        drm_generation_.fetch_add(1, std::memory_order_acq_rel);
        evictAllSessionsLocked();
    }
    network::NativeTrafficController::instance().cancelByTagPrefix("drm:");
    WV_LOGI("Cleared WidevineLicenseClient user state (%zu DRM sessions evicted)",
            evicted_sessions);
}

WidevineLicenseContext WidevineLicenseClient::resolveLicenseContext(MediaType media_type) {
    WidevineLicenseContext ctx;
    ctx.license_url = resolveLicenseUrl(media_type);

    const auto creds = auth_store_.snapshot();
    if (!creds.access_token.empty()) {
        ctx.auth_header = "Authorization: Bearer " + creds.access_token;
        if (!creds.client_token.empty()) {
            ctx.auth_header += "\r\nclient-token: " + creds.client_token;
        }
    }
    return ctx;
}

network::HttpResponse WidevineLicenseClient::executeLicensePost(
    const std::string& license_url,
    const std::string& auth_header,
    const std::vector<uint8_t>& challenge,
    MediaType media_type) const {
    const std::string target_url =
        license_url.empty() ? std::string(directFallbackUrlFor(media_type)) : license_url;

    const auto creds = auth_store_.snapshot();
    const auto profile = auth_store_.client_profile();
    const bool has_store_token = !creds.access_token.empty();

    std::vector<std::pair<std::string, std::string>> headers = {
        {"Accept", "*/*"},
    };
    if (profile.send_origin_headers) {
        headers.emplace_back("Origin", "https://open.spotify.com");
        headers.emplace_back("Referer", "https://open.spotify.com/");
        headers.emplace_back("Sec-Fetch-Dest", "empty");
        headers.emplace_back("Sec-Fetch-Mode", "cors");
        headers.emplace_back("Sec-Fetch-Site", "same-site");
        headers.emplace_back("Priority", "u=4");
        headers.emplace_back("TE", "trailers");
    }
    appendExtraAuthHeaders(auth_header, has_store_token, headers);

    WV_LOGI("Executing native C++ Widevine license POST: url=%s challenge=%zu bytes",
            target_url.c_str(), challenge.size());

    auto resp = http_client_.post(
        target_url,
        challenge,
        "application/octet-stream",
        headers,
        6000,
        10000,
        has_store_token);

    if (!resp.isSuccess()) {
        const std::string retry_after = resp.getHeader("retry-after");
        WV_LOGE("Widevine license POST failed: status=%d retry_after=%s transport_ok=%d body_len=%zu",
                resp.status_code,
                retry_after.empty() ? "-" : retry_after.c_str(),
                resp.transport_ok ? 1 : 0,
                resp.body.size());
    } else {
        WV_LOGI("Widevine license POST succeeded: status=%d response=%zu bytes",
                resp.status_code, resp.body.size());
    }
    return resp;
}

network::HttpResponse WidevineLicenseClient::executeProvisioningPost(
    const std::string& provisioning_url,
    const std::vector<uint8_t>& request_data) const {
    if (provisioning_url.empty()) {
        return network::HttpResponse{};
    }

    const std::string signed_request(
        reinterpret_cast<const char*>(request_data.data()), request_data.size());
    const char sep = (provisioning_url.find('?') != std::string::npos) ? '&' : '?';
    const std::string full_url = provisioning_url + sep + "signedRequest=" + signed_request;

    WV_LOGI("Executing native C++ Widevine provisioning POST: %s", full_url.c_str());

    const std::vector<uint8_t> empty_body;
    const std::vector<std::pair<std::string, std::string>> headers = {
        {"Accept", "*/*"},
    };

    auto resp = http_client_.post(
        full_url,
        empty_body,
        "application/octet-stream",
        headers,
        8000,
        12000,
        false);

    if (!resp.isSuccess()) {
        WV_LOGE("Widevine provisioning POST failed: status=%d transport_ok=%d",
                resp.status_code, resp.transport_ok ? 1 : 0);
    } else {
        WV_LOGI("Widevine provisioning POST succeeded: status=%d bytes=%zu",
                resp.status_code, resp.body.size());
    }
    return resp;
}

std::string WidevineLicenseClient::resolveLicenseUrl(MediaType media_type) {
    const auto now = std::chrono::steady_clock::now();
    uint64_t start_url_generation = 0;
    {
        std::lock_guard<std::mutex> lock(mutex_);
        start_url_generation = url_generation_.load(std::memory_order_acquire);
        const std::string& cached_url =
            media_type == MediaType::Video ? cached_video_url_ : cached_audio_url_;
        const auto expires_at =
            media_type == MediaType::Video ? video_expires_at_ : audio_expires_at_;
        if (!cached_url.empty() && expires_at > now) {
            return cached_url;
        }
    }

    const char* const melody_path = melodyPathFor(media_type);
    const char* const direct_fallback_url = directFallbackUrlFor(media_type);

    // When offline, return the deterministic direct Widevine license endpoint immediately
    // without blocking so warm AMediaDrm LRU session hits resolve in 0ms.
    auto permit = network::NativeTrafficController::instance().acquirePermit(
        network::RequestPriority::P1_PlaybackSetup,
        network::OfflinePolicy::FailFastOffline,
        media_type == MediaType::Video ? "drm:melody_url_video" : "drm:melody_url");
    if (!permit) {
        return direct_fallback_url;
    }

    bool any_transport_ok = false;
    const char* hosts[2] = {kPrimarySpclient, kFallbackSpclient};
    for (const char* host : hosts) {
        const std::string req_url = std::string(host) + melody_path;
        const auto resp = http_client_.get(
            req_url,
            {{"Accept", "application/json"}},
            6000,
            10000,
            true);

        if (resp.transport_ok) {
            any_transport_ok = true;
        }

        if (!resp.isSuccess() || resp.body.empty()) {
            const std::string retry_after = resp.getHeader("retry-after");
            WV_LOGW("melody license_url HTTP %d (retry_after=%s) from %s",
                    resp.status_code,
                    retry_after.empty() ? "-" : retry_after.c_str(),
                    host);
            if (resp.status_code == 429) {
                break;
            }
            continue;
        }

        const std::string json(reinterpret_cast<const char*>(resp.body.data()), resp.body.size());
        std::string uri = extractJsonStringField(json, "uri");
        if (uri.empty()) continue;

        if (uri.rfind("hm://", 0) == 0) {
            uri = uri.substr(5);
        }
        if (uri.rfind("https://widevine-license", 0) == 0) {
            uri = uri.substr(std::string("https://").size());
        } else if (uri.rfind("http://widevine-license", 0) == 0) {
            uri = uri.substr(std::string("http://").size());
        }

        if (uri.rfind("http://", 0) != 0 && uri.rfind("https://", 0) != 0) {
            if (!uri.empty() && uri[0] == '/') {
                uri = std::string(host) + uri;
            } else {
                uri = std::string(host) + "/" + uri;
            }
        }

        int64_t ttl_secs = extractJsonIntField(json, "expires", 300);
        if (ttl_secs < 60) ttl_secs = 60;
        if (ttl_secs > 3600) ttl_secs = 3600;
        const int64_t safe_ttl = ttl_secs > 90 ? (ttl_secs - 30) : ttl_secs;

        {
            std::lock_guard<std::mutex> lock(mutex_);
            if (url_generation_.load(std::memory_order_acquire) == start_url_generation) {
                if (media_type == MediaType::Video) {
                    cached_video_url_ = uri;
                    video_expires_at_ =
                        std::chrono::steady_clock::now() + std::chrono::seconds(safe_ttl);
                } else {
                    cached_audio_url_ = uri;
                    audio_expires_at_ =
                        std::chrono::steady_clock::now() + std::chrono::seconds(safe_ttl);
                }
            }
        }
        permit.complete(network::TransferOutcome::Success);
        WV_LOGI("Resolved Widevine license URL (%s): %s (ttl=%llds)",
                media_type == MediaType::Video ? "video" : "audio",
                uri.c_str(),
                static_cast<long long>(safe_ttl));
        return uri;
    }

    permit.complete(any_transport_ok
                        ? network::TransferOutcome::Success
                        : network::TransferOutcome::TransportFailure);
    WV_LOGW("Falling back to direct Widevine license endpoint (%s)",
            media_type == MediaType::Video ? "video" : "audio");
    return direct_fallback_url;
}

} // namespace spotify::drm
