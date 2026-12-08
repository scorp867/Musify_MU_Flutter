#pragma once

#include "../network/NativeHttpClient.h"
#include "../network/NativeTrafficController.h"

#include <atomic>
#include <chrono>
#include <condition_variable>
#include <cstdint>
#include <mutex>
#include <string>
#include <unordered_map>
#include <vector>

namespace spotify::content_delivery {

/// Explicit resolution state machine for a `/storage-resolve` lookup.
enum class StorageResolveStatus : uint8_t {
    Unresolved = 0,
    Resolved = 1,
    Restricted = 2,
    RateLimited = 3,
    NotFound = 4,
    NetworkError = 5,
    Offline = 6,
    Timeout = 7,
    TlsError = 8,
    Canceled = 9,
    AuthError = 10,
};

struct StorageResolveResult {
    StorageResolveStatus status{StorageResolveStatus::Unresolved};
    std::vector<std::string> cdn_urls;
    int32_t http_status{0};
    int32_t curl_code{0};
    std::string error_message;

    [[nodiscard]] bool isResolved() const noexcept {
        return status == StorageResolveStatus::Resolved && !cdn_urls.empty();
    }

    [[nodiscard]] bool isRestricted() const noexcept {
        return status == StorageResolveStatus::Restricted;
    }

    [[nodiscard]] bool isRateLimited() const noexcept {
        return status == StorageResolveStatus::RateLimited;
    }

    [[nodiscard]] bool isNotFound() const noexcept {
        return status == StorageResolveStatus::NotFound;
    }

    [[nodiscard]] bool isCanceled() const noexcept {
        return status == StorageResolveStatus::Canceled;
    }

    [[nodiscard]] bool isOffline() const noexcept {
        return status == StorageResolveStatus::Offline;
    }
};

/// Native C++ client for `/storage-resolve/v2/files/audio/{interactive|interactive_prefetch}/<format>/<fileId>`.
/// Governed by `NativeTrafficController` (`P1_PlaybackSetup` for `InteractivePlayback`,
/// `P3_BackgroundBatch` for `BackgroundPrefetch`).
class StorageResolveClient {
public:
    explicit StorageResolveClient(
        network::NativeHttpClient& http_client,
        std::vector<std::string> base_urls = {});
    ~StorageResolveClient() = default;

    StorageResolveClient(const StorageResolveClient&) = delete;
    StorageResolveClient& operator=(const StorageResolveClient&) = delete;

    /// Returns cached CDN URLs for `(format_code, file_id_hex)` in 0ms if present and unexpired.
    [[nodiscard]] StorageResolveResult tryGetCached(
        int32_t format_code,
        const std::string& file_id_hex);

    /// Invalidates the cached CDN URL entry for `(format_code, file_id_hex)` so expired or
    /// 403/410 CDN responses force a fresh `/storage-resolve` request instead of reusing stale URLs.
    void invalidate(int32_t format_code, const std::string& file_id_hex);

    /// Invalidates all cached format entries for `file_id_hex`.
    void invalidateFileId(const std::string& file_id_hex);

    /// Resolves signed CDN URLs for `(format_code, file_id_hex)` according to `intent`.
    /// When `force_refresh` is true, evicts any cached entry for that key first.
    [[nodiscard]] StorageResolveResult resolveAudioFile(
        int32_t format_code,
        const std::string& file_id_hex,
        network::AcquisitionIntent intent = network::AcquisitionIntent::InteractivePlayback,
        const network::CancelPredicate& cancel_pred = nullptr,
        bool force_refresh = false);

    /// Thread-safely evicts all cached CDN URLs and cancels pending storage-resolve
    /// permits on logout or account switch.
    void clearCache();

private:
    struct CachedEntry {
        std::vector<std::string> cdn_urls;
        std::chrono::steady_clock::time_point expires_at;
    };

    static bool parseProtobufResponse(const std::vector<uint8_t>& body,
                                      StorageResolveResult& out);
    static bool parseJsonFallback(const std::vector<uint8_t>& body,
                                  StorageResolveResult& out);

    network::NativeHttpClient& http_client_;
    std::vector<std::string> base_urls_;
    std::mutex mutex_;
    std::condition_variable retry_cv_;
    std::unordered_map<std::string, CachedEntry> cache_;
    std::unordered_map<std::string, uint64_t> key_invalidation_gen_;
    std::atomic<uint64_t> cache_generation_{0};
};

} // namespace spotify::content_delivery
