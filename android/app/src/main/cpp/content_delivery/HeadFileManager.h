#pragma once

#include "../cache/DiskCache.h"
#include "../network/AuthSessionStore.h"
#include "../network/NativeHttpClient.h"
#include "../network/NativeTrafficController.h"

#include <atomic>
#include <cstdint>
#include <memory>
#include <string>

namespace spotify::content_delivery {

/// Resolves or progressively streams Chunk 0 Ogg Vorbis head files in pure C++
/// over the shared `CurlMultiReactor` + `SharedPriorityPool` (zero detached threads).
class HeadFileManager {
public:
    HeadFileManager(cache::DiskCache& disk_cache,
                    network::AuthSessionStore& auth_store,
                    network::NativeHttpClient& http_client,
                    std::string head_cdn_base = {});
    ~HeadFileManager();

    HeadFileManager(const HeadFileManager&) = delete;
    HeadFileManager& operator=(const HeadFileManager&) = delete;

    /// Downloads or joins an active async download for `file_id_hex` into `target_path`,
    /// returning true once at least 4 KiB is flushed to disk (for <30ms decoder open)
    /// or the complete head file already exists.
    static bool streamHeadFile(
        network::NativeHttpClient& http_client,
        const std::string& file_id_hex,
        const std::string& target_path,
        network::AcquisitionIntent intent = network::AcquisitionIntent::InteractivePlayback,
        const network::CancelPredicate& cancel_pred = nullptr,
        cache::DiskCache* disk_cache = nullptr);

    /// Returns the local path if `file_id_hex` is already validly cached on disk, or empty string.
    [[nodiscard]] std::string lookupCachedHeadFile(const std::string& file_id_hex) const;

    /// Waits on the active download condition variable until `part_or_target_path` has
    /// at least `required_bytes` written to disk, the download completes, `cancel_flag` becomes
    /// true, or `timeout_ms` elapses. Returns false if canceled, failed, or missing on disk.
    static bool waitForHeadBytes(const std::string& part_or_target_path,
                                 int64_t required_bytes,
                                 int timeout_ms,
                                 const std::atomic<bool>& cancel_flag);

    /// Wakes all threads currently waiting in `waitForHeadBytes()` or `streamHeadFile()`.
    static void wakeAllWaiters();

    /// Cancels all active/queued head file downloads and wakes waiting threads
    /// on logout or account switch while keeping the manager reusable.
    void resetSessionState();

    /// Synchronously ensures the head file for `file_id_hex` is cached or has at least 4 KiB
    /// streamed to disk for immediate decoder open. Returns local file path or empty on failure.
    [[nodiscard]] std::string acquireHeadFile(
        const std::string& file_id_hex,
        const network::CancelPredicate& cancel_pred = nullptr);

    /// Asynchronously prefetches `file_id_hex` into `DiskCache` on the shared `CurlMultiReactor`.
    void prefetchHeadAsync(const std::string& file_id_hex);

    [[nodiscard]] std::string currentCacheDir() const;

    [[nodiscard]] cache::DiskCache& diskCache() noexcept {
        return disk_cache_;
    }

    [[nodiscard]] const cache::DiskCache& diskCache() const noexcept {
        return disk_cache_;
    }

    [[nodiscard]] network::NativeHttpClient& httpClient() noexcept {
        return http_client_;
    }

private:
    struct InstanceCore;

    void syncCacheDir() const;

    cache::DiskCache& disk_cache_;
    network::AuthSessionStore& auth_store_;
    network::NativeHttpClient& http_client_;
    std::string head_cdn_base_;
    std::shared_ptr<InstanceCore> core_;
};

} // namespace spotify::content_delivery
