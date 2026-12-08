#include "StorageResolveClient.h"

#include "../ProtobufWireHelper.h"
#include "../network/NativeLog.h"

#include <cstdio>
#include <curl/curl.h>

#define SR_LOG_TAG "MusifyStorageResolve"
#define SR_LOGI(...) \
    ::spotify::network::native_log_print(ANDROID_LOG_INFO, SR_LOG_TAG, "[STORAGE-RESOLVE] ", __VA_ARGS__)
#define SR_LOGW(...) \
    ::spotify::network::native_log_print(ANDROID_LOG_WARN, SR_LOG_TAG, "[STORAGE-RESOLVE] ", __VA_ARGS__)

namespace spotify::content_delivery {

namespace {

constexpr const char* kPrimarySpclient = "https://gae2-spclient.spotify.com";
constexpr const char* kFallbackSpclient = "https://spclient.wg.spotify.com";
constexpr auto kCdnUrlTtl = std::chrono::minutes(45);

bool isCurlTlsCode(int32_t curl_code) noexcept {
    switch (curl_code) {
        case CURLE_SSL_CONNECT_ERROR:
        case CURLE_PEER_FAILED_VERIFICATION:
        case CURLE_SSL_CERTPROBLEM:
        case CURLE_SSL_CIPHER:
        case CURLE_SSL_CACERT_BADFILE:
        case CURLE_SSL_PINNEDPUBKEYNOTMATCH:
        case CURLE_SSL_INVALIDCERTSTATUS:
        case CURLE_SSL_ISSUER_ERROR:
            return true;
        default:
            return false;
    }
}

std::string makeCacheKey(int32_t format_code, const std::string& file_id_hex) {
    return std::to_string(format_code) + ":" + file_id_hex;
}

} // namespace

StorageResolveClient::StorageResolveClient(
    network::NativeHttpClient& http_client,
    std::vector<std::string> base_urls)
    : http_client_(http_client),
      base_urls_(std::move(base_urls)) {
    if (base_urls_.empty()) {
        base_urls_ = {kPrimarySpclient, kFallbackSpclient};
    }
}

void StorageResolveClient::clearCache() {
    size_t evicted = 0;
    {
        std::lock_guard<std::mutex> lock(mutex_);
        evicted = cache_.size();
        cache_.clear();
        key_invalidation_gen_.clear();
        cache_generation_.fetch_add(1, std::memory_order_acq_rel);
    }
    retry_cv_.notify_all();
    network::NativeTrafficController::instance().cancelByTagPrefix("storage:");
    SR_LOGI("Cleared StorageResolveClient RAM cache (%zu entries evicted)", evicted);
}

void StorageResolveClient::invalidate(int32_t format_code, const std::string& file_id_hex) {
    if (file_id_hex.empty() || format_code < 0) return;
    const std::string cache_key = makeCacheKey(format_code, file_id_hex);
    bool erased = false;
    {
        std::lock_guard<std::mutex> lock(mutex_);
        erased = cache_.erase(cache_key) > 0;
        key_invalidation_gen_[cache_key] += 1;
    }
    if (erased) {
        SR_LOGI("Invalidated cached CDN URLs for key=%s", cache_key.c_str());
    }
}

void StorageResolveClient::invalidateFileId(const std::string& file_id_hex) {
    if (file_id_hex.empty()) return;
    const std::string suffix = ":" + file_id_hex;
    std::lock_guard<std::mutex> lock(mutex_);
    for (auto it = cache_.begin(); it != cache_.end();) {
        if (it->first.size() >= suffix.size() &&
            it->first.compare(it->first.size() - suffix.size(), suffix.size(), suffix) == 0) {
            key_invalidation_gen_[it->first] += 1;
            it = cache_.erase(it);
        } else {
            ++it;
        }
    }
}

StorageResolveResult StorageResolveClient::tryGetCached(
    int32_t format_code,
    const std::string& file_id_hex) {
    StorageResolveResult result;
    if (file_id_hex.empty() || format_code < 0) {
        return result;
    }

    const std::string cache_key = makeCacheKey(format_code, file_id_hex);
    const auto now = std::chrono::steady_clock::now();
    std::lock_guard<std::mutex> lock(mutex_);
    auto it = cache_.find(cache_key);
    if (it != cache_.end()) {
        if (it->second.expires_at > now && !it->second.cdn_urls.empty()) {
            result.status = StorageResolveStatus::Resolved;
            result.cdn_urls = it->second.cdn_urls;
            return result;
        }
        cache_.erase(it);
    }
    return result;
}

StorageResolveResult StorageResolveClient::resolveAudioFile(
    int32_t format_code,
    const std::string& file_id_hex,
    network::AcquisitionIntent intent,
    const network::CancelPredicate& cancel_pred,
    bool force_refresh) {
    StorageResolveResult result;
    if (file_id_hex.empty() || format_code < 0) {
        return result;
    }

    if (force_refresh) {
        invalidate(format_code, file_id_hex);
    } else {
        result = tryGetCached(format_code, file_id_hex);
        if (result.isResolved()) {
            return result;
        }
    }

    const std::string cache_key = makeCacheKey(format_code, file_id_hex);
    uint64_t start_key_inval_gen = 0;
    {
        std::lock_guard<std::mutex> lock(mutex_);
        auto it = key_invalidation_gen_.find(cache_key);
        if (it != key_invalidation_gen_.end()) {
            start_key_inval_gen = it->second;
        }
    }

    const char* mode = (intent == network::AcquisitionIntent::BackgroundPrefetch)
        ? "interactive_prefetch"
        : "interactive";
    char path_buf[256];
    std::snprintf(
        path_buf,
        sizeof(path_buf),
        "/storage-resolve/v2/files/audio/%s/%d/%s?product=0",
        mode,
        static_cast<int>(format_code),
        file_id_hex.c_str());

    const network::RequestPriority priority =
        (intent == network::AcquisitionIntent::BackgroundPrefetch)
            ? network::RequestPriority::P3_BackgroundBatch
            : network::RequestPriority::P1_PlaybackSetup;
    const network::OfflinePolicy offline_policy =
        (intent == network::AcquisitionIntent::BackgroundPrefetch)
            ? network::OfflinePolicy::FailFastOffline
            : network::OfflinePolicy::WaitForOnline;
    const std::string tag = "storage:" + file_id_hex;

    const uint64_t start_generation = cache_generation_.load(std::memory_order_acquire);
    const network::CancelPredicate effective_cancel_pred =
        [this, start_generation, &cancel_pred]() -> bool {
            return cache_generation_.load(std::memory_order_acquire) != start_generation ||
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
                result.status = StorageResolveStatus::Canceled;
                result.error_message = "Storage resolve canceled";
            } else if (!network::NativeTrafficController::instance().isOnline()) {
                result.status = StorageResolveStatus::Offline;
                result.error_message = "Device is offline";
            }
            return result;
        }

        // Re-check RAM cache in case a concurrent caller resolved the same fileId while waiting
        // (and after any force_refresh invalidation).
        {
            std::lock_guard<std::mutex> lock(mutex_);
            uint64_t cur_key_gen = 0;
            if (auto git = key_invalidation_gen_.find(cache_key); git != key_invalidation_gen_.end()) {
                cur_key_gen = git->second;
            }
            if (cur_key_gen == start_key_inval_gen) {
                auto it = cache_.find(cache_key);
                if (it != cache_.end() &&
                    it->second.expires_at > std::chrono::steady_clock::now() &&
                    !it->second.cdn_urls.empty()) {
                    permit.complete(network::TransferOutcome::Success);
                    result.status = StorageResolveStatus::Resolved;
                    result.cdn_urls = it->second.cdn_urls;
                    return result;
                }
            } else {
                start_key_inval_gen = cur_key_gen;
            }
        }

        network::TransferOutcome batch_outcome = network::TransferOutcome::TransportFailure;
        bool saw_unrecoverable_http = false;
        bool saw_rate_limited = false;
        StorageResolveResult last_err;

        for (const std::string& host : base_urls_) {
            if (effective_cancel_pred()) {
                permit.complete(network::TransferOutcome::Canceled);
                result.status = StorageResolveStatus::Canceled;
                result.error_message = "Storage resolve canceled";
                return result;
            }
            if (!network::NativeHttpClient::hasActiveNetworkRoute()) {
                last_err.status = StorageResolveStatus::Offline;
                last_err.error_message = "No active network route";
                break;
            }

            const std::string url = std::string(host) + path_buf;
            const auto resp = http_client_.get(
                url,
                {{"Accept", "application/x-protobuf"}},
                3500,
                6000,
                true,
                effective_cancel_pred);

            if (effective_cancel_pred()) {
                permit.complete(network::TransferOutcome::Canceled);
                result.status = StorageResolveStatus::Canceled;
                result.error_message = "Storage resolve canceled";
                return result;
            }

            if (resp.transport_ok) {
                batch_outcome = network::TransferOutcome::Success;
            }

            if (!resp.transport_ok) {
                last_err.http_status = resp.status_code;
                last_err.curl_code = resp.curl_code;
                last_err.error_message = resp.error_message;
                if (isCurlTlsCode(resp.curl_code)) {
                    last_err.status = StorageResolveStatus::TlsError;
                    saw_unrecoverable_http = true;
                    break;
                }
                if (resp.curl_code == CURLE_OPERATION_TIMEDOUT) {
                    last_err.status = StorageResolveStatus::Timeout;
                    batch_outcome = network::TransferOutcome::TimedOut;
                } else if (!network::NativeHttpClient::hasActiveNetworkRoute()) {
                    last_err.status = StorageResolveStatus::Offline;
                    break;
                } else {
                    last_err.status = StorageResolveStatus::NetworkError;
                }
                continue;
            }

            if (!resp.isSuccess() || resp.body.empty()) {
                const std::string retry_after = resp.getHeader("retry-after");
                SR_LOGW("storage-resolve HTTP %d (retry_after=%s) from %s for %s",
                        resp.status_code,
                        retry_after.empty() ? "-" : retry_after.c_str(),
                        host.c_str(),
                        file_id_hex.c_str());
                last_err.http_status = resp.status_code;
                last_err.error_message = "storage-resolve HTTP " + std::to_string(resp.status_code);
                if (resp.status_code == 429) {
                    saw_rate_limited = true;
                    last_err.status = StorageResolveStatus::RateLimited;
                    break;
                }
                if (resp.status_code == 403) {
                    saw_unrecoverable_http = true;
                    last_err.status = StorageResolveStatus::Restricted;
                    break;
                }
                if (resp.status_code == 404 || resp.status_code == 410) {
                    saw_unrecoverable_http = true;
                    last_err.status = StorageResolveStatus::NotFound;
                    break;
                }
                if (resp.status_code == 401) {
                    saw_unrecoverable_http = true;
                    last_err.status = StorageResolveStatus::AuthError;
                    break;
                }
                if (resp.status_code == 400) {
                    saw_unrecoverable_http = true;
                    last_err.status = StorageResolveStatus::Unresolved;
                    break;
                }
                last_err.status = StorageResolveStatus::Unresolved;
                continue;
            }

            StorageResolveResult parsed;
            if (resp.body[0] == '{') {
                parseJsonFallback(resp.body, parsed);
            } else {
                if (!parseProtobufResponse(resp.body, parsed)) {
                    parseJsonFallback(resp.body, parsed);
                }
            }

            if (parsed.isRestricted()) {
                parsed.http_status = resp.status_code;
                parsed.error_message = "Spotify storage-resolve restricted";
                permit.complete(network::TransferOutcome::Success);
                return parsed;
            }

            if (parsed.isResolved()) {
                bool stale_after_reset = false;
                {
                    std::lock_guard<std::mutex> lock(mutex_);
                    uint64_t cur_key_gen = 0;
                    if (auto git = key_invalidation_gen_.find(cache_key);
                        git != key_invalidation_gen_.end()) {
                        cur_key_gen = git->second;
                    }
                    if (cache_generation_.load(std::memory_order_acquire) != start_generation) {
                        stale_after_reset = true;
                    } else if (cur_key_gen == start_key_inval_gen) {
                        if (cache_.size() > 512) {
                            cache_.clear();
                        }
                        cache_[cache_key] = CachedEntry{
                            parsed.cdn_urls,
                            std::chrono::steady_clock::now() + kCdnUrlTtl,
                        };
                    }
                }
                permit.complete(network::TransferOutcome::Success);
                if (stale_after_reset) {
                    StorageResolveResult canceled;
                    canceled.status = StorageResolveStatus::Canceled;
                    return canceled;
                }
                parsed.http_status = resp.status_code;
                SR_LOGI("Resolved %zu CDN URLs for fileId=%s (format=%d)",
                        parsed.cdn_urls.size(),
                        file_id_hex.c_str(),
                        static_cast<int>(format_code));
                return parsed;
            }
        }

        permit.complete(batch_outcome);
        result = last_err;

        if (saw_rate_limited) {
            result.status = StorageResolveStatus::RateLimited;
            return result;
        }
        if (intent == network::AcquisitionIntent::BackgroundPrefetch || saw_unrecoverable_http) {
            break;
        }
        if (effective_cancel_pred()) {
            result.status = StorageResolveStatus::Canceled;
            return result;
        }

        if (!network::NativeHttpClient::hasActiveNetworkRoute() ||
            !network::NativeTrafficController::instance().isOnline()) {
            if (!network::NativeTrafficController::instance().waitForOnline(
                    nullptr, effective_cancel_pred)) {
                result.status = effective_cancel_pred()
                    ? StorageResolveStatus::Canceled
                    : StorageResolveStatus::Offline;
                if (result.error_message.empty()) {
                    result.error_message = "No active network route";
                }
                return result;
            }
            continue;
        }

        if (++interactive_attempts >= kMaxInteractiveAttempts) {
            break;
        }

        std::unique_lock<std::mutex> lock(mutex_);
        retry_cv_.wait_for(lock, std::chrono::milliseconds(150), [&]() {
            return effective_cancel_pred();
        });
    }

    if (effective_cancel_pred() && !result.isResolved()) {
        result.status = StorageResolveStatus::Canceled;
    }
    return result;
}

bool StorageResolveClient::parseProtobufResponse(
    const std::vector<uint8_t>& body,
    StorageResolveResult& out) {
    const uint8_t* ptr = body.data();
    const uint8_t* end = ptr + body.size();
    uint64_t result_enum = 0;

    while (ptr < end) {
        uint64_t tag = 0;
        if (!player::decode_varint(ptr, end, tag)) return false;
        const uint32_t field_num = static_cast<uint32_t>(tag >> 3);
        const uint32_t wire_type = static_cast<uint32_t>(tag & 0x07);

        if (field_num == 1 && wire_type == 0) {
            if (!player::decode_varint(ptr, end, result_enum)) return false;
        } else if (field_num == 2 && wire_type == 2) {
            uint64_t len = 0;
            if (!player::decode_varint(ptr, end, len) || ptr + len > end) return false;
            if (len > 0) {
                out.cdn_urls.emplace_back(reinterpret_cast<const char*>(ptr), len);
            }
            ptr += len;
        } else {
            if (!player::skip_field(ptr, end, wire_type)) return false;
        }
    }

    if (result_enum == 3) {
        out.status = StorageResolveStatus::Restricted;
        return true;
    }

    if (!out.cdn_urls.empty()) {
        out.status = StorageResolveStatus::Resolved;
        return true;
    }
    out.status = StorageResolveStatus::Unresolved;
    return false;
}

bool StorageResolveClient::parseJsonFallback(
    const std::vector<uint8_t>& body,
    StorageResolveResult& out) {
    const std::string text(reinterpret_cast<const char*>(body.data()), body.size());
    const size_t key_pos = text.find("\"cdnurl\"");
    if (key_pos == std::string::npos) return false;

    const size_t bracket_start = text.find('[', key_pos);
    const size_t bracket_end = text.find(']', bracket_start == std::string::npos ? key_pos : bracket_start);
    if (bracket_start == std::string::npos || bracket_end == std::string::npos || bracket_end <= bracket_start) {
        return false;
    }

    auto parseHex4 = [](const char* p, uint32_t& code_out) -> bool {
        uint32_t val = 0;
        for (int k = 0; k < 4; ++k) {
            const char c = p[k];
            uint32_t nib = 0;
            if (c >= '0' && c <= '9') nib = static_cast<uint32_t>(c - '0');
            else if (c >= 'a' && c <= 'f') nib = static_cast<uint32_t>(c - 'a' + 10);
            else if (c >= 'A' && c <= 'F') nib = static_cast<uint32_t>(c - 'A' + 10);
            else return false;
            val = (val << 4) | nib;
        }
        code_out = val;
        return true;
    };
    auto appendUtf8 = [](std::string& dst, uint32_t cp) {
        if (cp <= 0x7Fu) {
            dst.push_back(static_cast<char>(cp));
        } else if (cp <= 0x7FFu) {
            dst.push_back(static_cast<char>(0xC0u | (cp >> 6)));
            dst.push_back(static_cast<char>(0x80u | (cp & 0x3Fu)));
        } else if (cp <= 0xFFFFu) {
            dst.push_back(static_cast<char>(0xE0u | (cp >> 12)));
            dst.push_back(static_cast<char>(0x80u | ((cp >> 6) & 0x3Fu)));
            dst.push_back(static_cast<char>(0x80u | (cp & 0x3Fu)));
        } else {
            dst.push_back(static_cast<char>(0xF0u | (cp >> 18)));
            dst.push_back(static_cast<char>(0x80u | ((cp >> 12) & 0x3Fu)));
            dst.push_back(static_cast<char>(0x80u | ((cp >> 6) & 0x3Fu)));
            dst.push_back(static_cast<char>(0x80u | (cp & 0x3Fu)));
        }
    };

    size_t pos = bracket_start + 1;
    while (pos < bracket_end) {
        const size_t q1 = text.find('"', pos);
        if (q1 == std::string::npos || q1 >= bracket_end) break;
        std::string url;
        size_t i = q1 + 1;
        while (i < bracket_end) {
            if (text[i] == '\\' && i + 1 < bracket_end) {
                const char esc = text[i + 1];
                if (esc == 'u' && i + 5 < bracket_end) {
                    uint32_t u1 = 0;
                    if (parseHex4(&text[i + 2], u1)) {
                        i += 6;
                        if (u1 >= 0xD800u && u1 <= 0xDBFFu &&
                            i + 5 < bracket_end && text[i] == '\\' && text[i + 1] == 'u') {
                            uint32_t u2 = 0;
                            if (parseHex4(&text[i + 2], u2) && u2 >= 0xDC00u && u2 <= 0xDFFFu) {
                                const uint32_t cp =
                                    0x10000u + (((u1 - 0xD800u) << 10) | (u2 - 0xDC00u));
                                appendUtf8(url, cp);
                                i += 6;
                                continue;
                            }
                        }
                        appendUtf8(url, u1);
                        continue;
                    }
                }
                switch (esc) {
                    case '"':  url.push_back('"'); break;
                    case '\\': url.push_back('\\'); break;
                    case '/':  url.push_back('/'); break;
                    case 'b':  url.push_back('\b'); break;
                    case 'f':  url.push_back('\f'); break;
                    case 'n':  url.push_back('\n'); break;
                    case 'r':  url.push_back('\r'); break;
                    case 't':  url.push_back('\t'); break;
                    default:   url.push_back(esc); break;
                }
                i += 2;
                continue;
            }
            if (text[i] == '"') {
                break;
            }
            url.push_back(text[i]);
            ++i;
        }
        if (!url.empty()) {
            out.cdn_urls.push_back(std::move(url));
        }
        pos = i + 1;
    }

    if (!out.cdn_urls.empty()) {
        out.status = StorageResolveStatus::Resolved;
        return true;
    }
    out.status = StorageResolveStatus::Unresolved;
    return false;
}

} // namespace spotify::content_delivery
