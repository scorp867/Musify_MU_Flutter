#pragma once

#include "../cache/DiskCache.h"
#include "NativeHttpClient.h"
#include "NativeTrafficController.h"

#include <atomic>
#include <cstddef>
#include <cstdint>
#include <functional>
#include <memory>
#include <string>
#include <utility>
#include <vector>

namespace spotify::network {

enum class StreamErrorKind : int32_t {
    None = 0,
    Canceled = 1,
    PreemptedBySeek = 2,
    Offline = 3,
    Timeout = 4,
    TlsError = 5,
    NetworkError = 6,
    ExpiredOrForbidden = 7, // HTTP 401/403/404/410
    RateLimited = 8,        // HTTP 429
    HttpError = 9,          // Other HTTP 4xx/5xx
    InvalidArgument = 10,
};

struct StreamErrorInfo {
    StreamErrorKind kind{StreamErrorKind::None};
    int32_t http_status{0};
    int32_t curl_code{0};
    std::string message;

    [[nodiscard]] bool ok() const noexcept {
        return kind == StreamErrorKind::None;
    }

    [[nodiscard]] bool isAuthOrExpired() const noexcept {
        return kind == StreamErrorKind::ExpiredOrForbidden;
    }

    [[nodiscard]] bool isTransient() const noexcept {
        return kind == StreamErrorKind::Timeout ||
               kind == StreamErrorKind::NetworkError ||
               kind == StreamErrorKind::RateLimited;
    }
};

struct StreamReadResult {
    ssize_t bytes_read{0};
    bool eof{false};
    StreamErrorInfo error;

    [[nodiscard]] bool ok() const noexcept {
        return bytes_read >= 0 && error.ok();
    }
};

enum class StreamReadPriority : uint8_t {
    Auto = 0,
    InteractiveSeek = 1,
    ActiveStream = 2,
    BackgroundPrefetch = 3,
};

struct UrlRefreshOutcome {
    std::vector<std::string> urls;
    StreamErrorInfo error;
};

/// Optional callback invoked when all known CDN URLs return an authorization/expiry error
/// (HTTP 401/403/404/410) or when a stream opened offline from DiskCache needs live CDN URLs.
using UrlRefreshCallback = std::function<std::vector<std::string>()>;

/// Richer refresh callback allowing callers to distinguish HTTP 429 / 403 / Offline from empty URLs.
using UrlRefreshStatusCallback = std::function<UrlRefreshOutcome()>;

/// Thread-safe, two-tier (RAM + Disk) block-aligned HTTPS byte-range stream cache implementing
/// strictly demand-driven progressive sub-block random-access reads using the shared app-wide
/// `CurlMultiReactor` + `SharedPriorityPool` (zero per-stream worker threads).
///
/// Design properties:
/// - Aligned 64 KiB sparse blocks with pinned 256 KiB header window (Blocks 0..3)
/// - Two-tier lookup: 12 MiB in-memory hot LRU (`blocks_`) backed by 256 MiB persistent `DiskCache`
/// - Prioritizes `InteractiveSeek > ActiveStream > BackgroundPrefetch` on `CurlMultiReactor`
/// - Bounded retries with reactor-driven exponential backoff (no infinite 300ms loops) and explicit
///   typed errors (`StreamErrorKind`) distinguishing EOF from Timeout/TLS/Offline/HTTP 403/410/429.
class HttpRangeStreamCache {
public:
    static constexpr size_t kBlockSize = 64 * 1024;
    static constexpr size_t kPinnedHeaderBlocks = 4;
    static constexpr size_t kMaxCachedBlocks = 192;
    static constexpr size_t kNormalSpanBlocks = 4;
    static constexpr size_t kSeekScanSpanBlocks = 16;
    static constexpr const char* kOfflineSyntheticUrlPrefix =
        "https://offline-cache.spotify.local/audio/";

    HttpRangeStreamCache(
        std::vector<std::string> urls,
        std::vector<std::pair<std::string, std::string>> extra_headers = {},
        UrlRefreshCallback url_refresh_cb = nullptr,
        NativeHttpClient& http_client = NativeHttpClient::defaultInstance(),
        cache::DiskCache& disk_cache = cache::DiskCache::defaultInstance(),
        AcquisitionIntent intent = AcquisitionIntent::InteractivePlayback);

    ~HttpRangeStreamCache();

    HttpRangeStreamCache(const HttpRangeStreamCache&) = delete;
    HttpRangeStreamCache& operator=(const HttpRangeStreamCache&) = delete;

    /// Optional typed URL-refresh callback providing explicit HTTP 429/403/Offline error context.
    void setUrlRefreshStatusCallback(UrlRefreshStatusCallback cb);

    /// Opens the stream (from DiskCache in <1ms if cached, or via async P0 Block 0 fetch)
    /// and returns an explicit typed status (`StreamErrorKind::None` on success).
    [[nodiscard]] StreamErrorInfo openWithStatus();

    /// Backwards-compatible boolean wrapper around `openWithStatus()`.
    [[nodiscard]] bool open();

    /// Typed random-access read:
    /// - Returns `bytes_read > 0, eof=false, error=None` on partial or full read
    /// - Returns `bytes_read == 0, eof=true, error=None` on strict EOF (`total > 0 && offset >= total`)
    /// - Returns `bytes_read == -1, eof=false, error=<typed>` on error, cancel, or seek preemption
    [[nodiscard]] StreamReadResult readAtResult(
        int64_t offset,
        void* buffer,
        size_t size,
        StreamReadPriority priority = StreamReadPriority::Auto);

    /// Synchronous random-access read adhering strictly to AMediaDataSource::readAt contract:
    /// - Returns > 0: exact byte count copied into `buffer`
    /// - Returns   0: strict EOF (offset >= totalSize) or zero-length request
    /// - Returns  -1: canceled, superseded by a newer seek epoch, or I/O/Auth error (see `lastError()`)
    [[nodiscard]] ssize_t readAt(int64_t offset, void* buffer, size_t size);

    /// Returns the most recent error encountered on this stream (or `StreamErrorKind::None`).
    [[nodiscard]] StreamErrorInfo lastError() const;

    /// Total resource byte length discovered during open(), or -1 if unknown/unopened.
    [[nodiscard]] int64_t getSize() const noexcept;

    /// Signals cancellation immediately. Wakes all blocked readers and cancels active transfers
    /// on `CurlMultiReactor` in <1ms.
    void cancel() noexcept;

    /// Increments the seek epoch, aborts stale transfers from prior seeks, boosts next read
    /// priority to `InteractiveSeek`, and wakes any thread blocked on a superseded seek read.
    void onSeek() noexcept;

    /// Alias for onSeek() used by IAudioDataSource::preemptPrefetch().
    void preemptPrefetch() noexcept;

    /// Enables multi-block parallel read-ahead spans during sequential seek-table scans.
    void setSeekScanMode(bool enabled) noexcept;

    /// Launches a low-priority (`P3_BackgroundBatch`) sequential fill of remaining
    /// missing blocks into `DiskCache`, yielding to active reads and seek scans.
    void startBackgroundCompletion();

    /// Cancels active transfers, waits for any in-flight off-reactor disk writes, and clears RAM blocks.
    void close() noexcept;

    [[nodiscard]] bool isCanceled() const noexcept;

    [[nodiscard]] std::string primaryUrl() const;

    [[nodiscard]] static bool isOfflineSyntheticUrl(const std::string& url) noexcept;

private:
    struct StreamCore;
    struct SpanExecution;

    std::shared_ptr<StreamCore> core_;
};

} // namespace spotify::network
