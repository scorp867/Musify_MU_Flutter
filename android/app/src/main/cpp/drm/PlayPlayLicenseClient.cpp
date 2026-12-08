#include "PlayPlayLicenseClient.h"

#include "../ProtobufWireHelper.h"

#include <array>
#include <cctype>
#include <chrono>
#include <cstring>
#include <ctime>
#include <thread>

#ifdef __ANDROID__
#include <android/log.h>
#define PP_LOG_TAG "MusifyPlayPlayClient"
#define PP_LOGI(...) __android_log_print(ANDROID_LOG_INFO, PP_LOG_TAG, __VA_ARGS__)
#define PP_LOGW(...) __android_log_print(ANDROID_LOG_WARN, PP_LOG_TAG, __VA_ARGS__)
#else
#define PP_LOGI(...) ((void)0)
#define PP_LOGW(...) ((void)0)
#endif

namespace spotify::drm {
namespace {

constexpr const char* kPrimarySpclient = "https://gae2-spclient.spotify.com";
constexpr const char* kFallbackSpclient = "https://spclient.wg.spotify.com";

constexpr uint64_t kPlayPlayVersion = 5;
constexpr uint64_t kInteractivityInteractive = 1;
constexpr uint64_t kContentTypeAudioTrack = 1;

constexpr std::array<uint8_t, 16> kVersionToken = {
    0x02, 0xc2, 0x6e, 0xc0, 0xf9, 0xad, 0xd8, 0x19,
    0xeb, 0x0b, 0x94, 0x5c, 0x1c, 0xde, 0x1e, 0xaf,
};

bool isHexDigit(char c) noexcept {
    return (c >= '0' && c <= '9') ||
           (c >= 'a' && c <= 'f') ||
           (c >= 'A' && c <= 'F');
}

}  // namespace

PlayPlayLicenseClient::PlayPlayLicenseClient(network::NativeHttpClient& http_client,
                                             cache::DiskCache& disk_cache,
                                             AndroidPlayPlayAuthProvider& android_auth)
    : http_client_(http_client),
      disk_cache_(disk_cache),
      android_auth_(android_auth) {}

PlayPlayLicenseClient& PlayPlayLicenseClient::defaultInstance() {
    static PlayPlayLicenseClient s_instance(
        network::NativeHttpClient::defaultInstance(),
        cache::DiskCache::defaultInstance(),
        AndroidPlayPlayAuthProvider::defaultInstance());
    return s_instance;
}

std::string PlayPlayLicenseClient::normalizeHexFileId(const std::string& raw) {
    if (raw.empty() || (raw.size() % 2 != 0)) {
        return {};
    }
    std::string out;
    out.reserve(raw.size());
    for (const char c : raw) {
        if (!isHexDigit(c)) {
            return {};
        }
        out.push_back(static_cast<char>(std::tolower(static_cast<unsigned char>(c))));
    }
    return out;
}

std::vector<uint8_t> PlayPlayLicenseClient::buildKeyRequestProtobuf(uint64_t timestamp_sec) {
    std::vector<uint8_t> buf;
    buf.reserve(40);

    // field 1: version = 5
    player::encode_varint(buf, (1U << 3U) | 0U);
    player::encode_varint(buf, kPlayPlayVersion);

    // field 2: version token (16 bytes)
    player::encode_varint(buf, (2U << 3U) | 2U);
    player::encode_varint(buf, kVersionToken.size());
    buf.insert(buf.end(), kVersionToken.begin(), kVersionToken.end());

    // field 4: interactivity = INTERACTIVE (1)
    player::encode_varint(buf, (4U << 3U) | 0U);
    player::encode_varint(buf, kInteractivityInteractive);

    // field 5: content_type = AUDIO_TRACK (1)
    player::encode_varint(buf, (5U << 3U) | 0U);
    player::encode_varint(buf, kContentTypeAudioTrack);

    // field 6: client unix timestamp (seconds)
    player::encode_varint(buf, (6U << 3U) | 0U);
    player::encode_varint(buf, timestamp_sec);

    return buf;
}

bool PlayPlayLicenseClient::parseKeyResponseProtobuf(
    const std::vector<uint8_t>& body,
    crypto::keymachine::Payload16& out_f1) {
    if (body.empty()) {
        return false;
    }

    const uint8_t* ptr = body.data();
    const uint8_t* end = ptr + body.size();
    bool found_key = false;

    while (ptr < end) {
        uint64_t tag = 0;
        if (!player::decode_varint(ptr, end, tag)) {
            return false;
        }
        const uint32_t field_num = static_cast<uint32_t>(tag >> 3U);
        const uint32_t wire_type = static_cast<uint32_t>(tag & 0x07U);

        if (field_num == 1U) {
            if (wire_type != 2U) {
                return false;
            }
            uint64_t len = 0;
            if (!player::decode_varint(ptr, end, len) ||
                len != out_f1.size() ||
                static_cast<size_t>(end - ptr) < len) {
                return false;
            }
            std::memcpy(out_f1.data(), ptr, out_f1.size());
            ptr += len;
            found_key = true;
        } else {
            if (!player::skip_field(ptr, end, wire_type)) {
                return false;
            }
        }
    }

    return found_key;
}

void PlayPlayLicenseClient::putRamCacheLocked(
    const std::string& canonical_id,
    const crypto::keymachine::Payload16& f1) {
    if (ram_cache_.size() >= kMaxRamEntries) {
        ram_cache_.clear();
    }
    ram_cache_[canonical_id] = f1;
}

std::optional<crypto::keymachine::Payload16> PlayPlayLicenseClient::tryGetCachedPayload(
    const std::string& file_id_hex) {
    const std::string canonical_id = normalizeHexFileId(file_id_hex);
    if (canonical_id.empty()) {
        return std::nullopt;
    }

    {
        std::lock_guard<std::mutex> lock(mutex_);
        const auto it = ram_cache_.find(canonical_id);
        if (it != ram_cache_.end()) {
            return it->second;
        }
    }

    crypto::keymachine::Payload16 disk_f1{};
    if (disk_cache_.readPlayPlayKey(canonical_id, disk_f1)) {
        std::lock_guard<std::mutex> lock(mutex_);
        putRamCacheLocked(canonical_id, disk_f1);
        return disk_f1;
    }

    return std::nullopt;
}

PlayPlayResult PlayPlayLicenseClient::acquireObfuscatedKey(
    const std::string& file_id_hex,
    network::AcquisitionIntent intent,
    const network::CancelPredicate& cancel_pred) {
    PlayPlayResult result;
    const std::string canonical_id = normalizeHexFileId(file_id_hex);
    if (canonical_id.empty()) {
        return result;
    }

    if (const auto cached = tryGetCachedPayload(canonical_id)) {
        result.status = PlayPlayStatus::Resolved;
        result.obfuscated_key = *cached;
        return result;
    }

    const network::RequestPriority priority =
        (intent == network::AcquisitionIntent::BackgroundPrefetch)
            ? network::RequestPriority::P3_BackgroundBatch
            : network::RequestPriority::P1_PlaybackSetup;
    const network::OfflinePolicy offline_policy =
        (intent == network::AcquisitionIntent::BackgroundPrefetch)
            ? network::OfflinePolicy::FailFastOffline
            : network::OfflinePolicy::WaitForOnline;
    const std::string tag = "playplay:" + canonical_id;
    const std::string endpoint_path = "/playplay/v1/key/" + canonical_id;

    const uint64_t start_generation = generation_.load(std::memory_order_acquire);
    const network::CancelPredicate effective_cancel_pred =
        [this, start_generation, &cancel_pred]() -> bool {
            return generation_.load(std::memory_order_acquire) != start_generation ||
                   (cancel_pred && cancel_pred());
        };

    constexpr int kMaxInteractiveAttempts = 2;
    int interactive_attempts = 0;

    while (!effective_cancel_pred()) {
        auto permit = network::NativeTrafficController::instance().acquirePermit(
            priority,
            offline_policy,
            tag,
            nullptr,
            effective_cancel_pred);
        if (!permit) {
            if (effective_cancel_pred()) {
                result.status = PlayPlayStatus::Canceled;
            }
            return result;
        }

        // Re-check caches in case a concurrent caller resolved this fileId while waiting.
        if (const auto cached = tryGetCachedPayload(canonical_id)) {
            permit.complete(network::TransferOutcome::Success);
            result.status = PlayPlayStatus::Resolved;
            result.obfuscated_key = *cached;
            return result;
        }

        const uint64_t now_sec = static_cast<uint64_t>(std::time(nullptr));
        const std::vector<uint8_t> request_body = buildKeyRequestProtobuf(now_sec);

        network::TransferOutcome batch_outcome = network::TransferOutcome::TransportFailure;
        bool saw_unrecoverable_http = false;
        bool saw_rate_limited = false;
        int32_t last_status = 0;
        const char* hosts[2] = {kPrimarySpclient, kFallbackSpclient};

        for (const char* host : hosts) {
            if (effective_cancel_pred()) {
                permit.complete(network::TransferOutcome::TransportFailure);
                result.status = PlayPlayStatus::Canceled;
                return result;
            }
            if (!network::NativeHttpClient::hasActiveNetworkRoute()) {
                break;
            }

            const std::string url = std::string(host) + endpoint_path;
            network::HttpRequestOptions request_options;
            request_options.connect_timeout_ms = 3500;
            request_options.read_timeout_ms = 6000;
            request_options.include_spotify_auth = false;
            request_options.platform_headers = network::PlatformHeaderPolicy::AndroidApp;
            request_options.cancel_pred = effective_cancel_pred;

            network::HttpResponse resp;
            bool canceled_during_auth = false;
            bool auth_rejected = false;
            bool auth_unavailable = false;

            for (int auth_attempt = 0; auth_attempt < 2; ++auth_attempt) {
                const AndroidAuthAcquireResult auth_res =
                    android_auth_.acquireCredentials(effective_cancel_pred);
                if (auth_res.status == AndroidAuthAcquireStatus::Canceled ||
                    effective_cancel_pred()) {
                    canceled_during_auth = true;
                    break;
                }
                if (!auth_res.isOk()) {
                    PP_LOGW("Android PlayPlay auth unavailable (status=%d) for %s",
                            static_cast<int>(auth_res.status),
                            canonical_id.c_str());
                    if (auth_res.status == AndroidAuthAcquireStatus::AuthRejected ||
                        auth_res.status == AndroidAuthAcquireStatus::Unavailable) {
                        auth_rejected = true;
                    } else {
                        auth_unavailable = true;
                    }
                    break;
                }

                std::vector<std::pair<std::string, std::string>> android_headers = {
                    {"client-token", auth_res.credentials.client_token},
                    {"Authorization", "Bearer " + auth_res.credentials.access_token},
                    {"User-Agent", "Spotify/9.1.92.3058 Android/29 (Pixel 4 XL)"},
                    {"Spotify-App-Version", "9.1.92.3058"},
                    {"App-Platform", "Android"},
                };
                if (!auth_res.credentials.accept_language.empty()) {
                    android_headers.emplace_back(
                        "accept-language", auth_res.credentials.accept_language);
                }
                if (!auth_res.credentials.timezone.empty()) {
                    android_headers.emplace_back(
                        "time-zone", auth_res.credentials.timezone);
                }

                resp = http_client_.post(
                    url,
                    request_body,
                    "text/plain",
                    android_headers,
                    request_options);

                if (auth_attempt == 0 && resp.transport_ok) {
                    const std::string ct_err = resp.getHeader("client-token-error");
                    if (!ct_err.empty()) {
                        PP_LOGW("PlayPlay client-token-error (%s) for %s; refreshing Android client-token",
                                ct_err.c_str(),
                                canonical_id.c_str());
                        android_auth_.invalidateClientToken(auth_res.credentials.generation);
                        continue;
                    }
                    if (resp.status_code == 401) {
                        PP_LOGW("PlayPlay HTTP 401 for %s; refreshing Android OAuth token",
                                canonical_id.c_str());
                        android_auth_.invalidateAccessToken(auth_res.credentials.generation);
                        continue;
                    }
                }
                break;
            }

            if (canceled_during_auth) {
                permit.complete(network::TransferOutcome::TransportFailure);
                result.status = PlayPlayStatus::Canceled;
                return result;
            }
            if (auth_rejected) {
                saw_unrecoverable_http = true;
                result.status = PlayPlayStatus::Failed;
                break;
            }
            if (auth_unavailable) {
                continue;
            }

            if (resp.transport_ok) {
                batch_outcome = network::TransferOutcome::Success;
            }
            last_status = resp.status_code;

            if (!resp.isSuccess() || resp.body.empty()) {
                PP_LOGW("playplay HTTP %d from %s for %s",
                        resp.status_code,
                        host,
                        canonical_id.c_str());
                if (resp.status_code == 429) {
                    saw_rate_limited = true;
                    break;
                }
                if (resp.status_code == 403 || resp.status_code == 404 || resp.status_code == 410) {
                    saw_unrecoverable_http = true;
                    result.status = PlayPlayStatus::Restricted;
                    result.http_status = resp.status_code;
                    break;
                }
                if (resp.status_code == 400 || resp.status_code == 401) {
                    saw_unrecoverable_http = true;
                    result.status = PlayPlayStatus::Failed;
                    result.http_status = resp.status_code;
                    break;
                }
                continue;
            }

            crypto::keymachine::Payload16 parsed_f1{};
            if (!parseKeyResponseProtobuf(resp.body, parsed_f1)) {
                PP_LOGW("playplay malformed protobuf response (%zu bytes) from %s for %s",
                        resp.body.size(),
                        host,
                        canonical_id.c_str());
                continue;
            }

            bool stale_after_reset = false;
            {
                std::lock_guard<std::mutex> lock(mutex_);
                if (generation_.load(std::memory_order_acquire) != start_generation) {
                    stale_after_reset = true;
                } else {
                    putRamCacheLocked(canonical_id, parsed_f1);
                }
            }

            permit.complete(network::TransferOutcome::Success);
            if (stale_after_reset) {
                result.status = PlayPlayStatus::Canceled;
                return result;
            }

            disk_cache_.writePlayPlayKey(canonical_id, parsed_f1);
            PP_LOGI("Resolved and cached PlayPlay f1 payload for fileId=%s", canonical_id.c_str());
            result.status = PlayPlayStatus::Resolved;
            result.obfuscated_key = parsed_f1;
            result.http_status = resp.status_code;
            return result;
        }

        permit.complete(batch_outcome);
        result.http_status = last_status;

        if (saw_rate_limited) {
            result.status = PlayPlayStatus::RateLimited;
            return result;
        }
        if (intent == network::AcquisitionIntent::BackgroundPrefetch || saw_unrecoverable_http) {
            break;
        }
        if (effective_cancel_pred()) {
            result.status = PlayPlayStatus::Canceled;
            return result;
        }

        if (!network::NativeHttpClient::hasActiveNetworkRoute() ||
            !network::NativeTrafficController::instance().isOnline()) {
            if (!network::NativeTrafficController::instance().waitForOnline(
                    nullptr, effective_cancel_pred)) {
                if (effective_cancel_pred()) {
                    result.status = PlayPlayStatus::Canceled;
                }
                return result;
            }
            continue;
        }

        if (++interactive_attempts >= kMaxInteractiveAttempts) {
            break;
        }

        for (int slice = 0; slice < 4; ++slice) {
            if (effective_cancel_pred()) {
                result.status = PlayPlayStatus::Canceled;
                return result;
            }
            std::this_thread::sleep_for(std::chrono::milliseconds(35));
        }
    }

    if (effective_cancel_pred() && result.status == PlayPlayStatus::Failed) {
        result.status = PlayPlayStatus::Canceled;
    }
    return result;
}

void PlayPlayLicenseClient::clearUserState() {
    [[maybe_unused]] size_t evicted = 0;
    {
        std::lock_guard<std::mutex> lock(mutex_);
        evicted = ram_cache_.size();
        ram_cache_.clear();
        generation_.fetch_add(1, std::memory_order_acq_rel);
    }
    network::NativeTrafficController::instance().cancelByTagPrefix("playplay:");
    android_auth_.clearUserState();
    PP_LOGI("Cleared PlayPlayLicenseClient user state (%zu RAM keys evicted)", evicted);
}

}  // namespace spotify::drm
