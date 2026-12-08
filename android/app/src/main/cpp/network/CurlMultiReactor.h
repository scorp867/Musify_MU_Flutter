#pragma once

#include "NativeHttpClient.h"
#include "NativeTrafficController.h"

#include <atomic>
#include <chrono>
#include <condition_variable>
#include <cstddef>
#include <cstdint>
#include <deque>
#include <functional>
#include <memory>
#include <mutex>
#include <string>
#include <thread>
#include <utility>
#include <vector>

namespace spotify::network {

/// Priority tiers for unified async HTTP transfers and off-reactor worker tasks.
/// Strictly ordered: InteractiveSeek > ActiveStream > BackgroundPrefetch.
enum class CurlTransferPriority : uint8_t {
    InteractiveSeek = 0,
    ActiveStream = 1,
    BackgroundPrefetch = 2,
};

enum class AsyncTransferErrorKind : int32_t {
    None = 0,
    Canceled = 1,
    Offline = 2,
    Timeout = 3,
    TlsError = 4,
    NetworkError = 5,
    ExpiredOrForbidden = 6, // HTTP 401/403/404/410
    RateLimited = 7,        // HTTP 429
    HttpError = 8,          // Other HTTP 4xx/5xx
    InvalidArgument = 9,
};

struct AsyncTransferResult {
    uint64_t transfer_id{0};
    AsyncTransferErrorKind error_kind{AsyncTransferErrorKind::None};
    int32_t http_status{0};
    int32_t curl_code{0};
    int64_t total_resource_size{-1};
    int64_t bytes_delivered{0};
    int64_t retry_after_ms{0};
    std::string effective_url;
    std::string error_message;

    [[nodiscard]] bool isSuccess() const noexcept {
        return error_kind == AsyncTransferErrorKind::None;
    }

    [[nodiscard]] bool isCanceled() const noexcept {
        return error_kind == AsyncTransferErrorKind::Canceled;
    }
};

struct AsyncTransferRequest {
    CurlTransferPriority priority{CurlTransferPriority::ActiveStream};
    RequestPriority traffic_priority{RequestPriority::P0_PlaybackCritical};
    OfflinePolicy offline_policy{OfflinePolicy::WaitForOnline};
    std::string traffic_tag;
    std::string url;
    std::vector<std::pair<std::string, std::string>> headers;

    /// Optional byte-range bounds. When `range_offset >= 0 && range_length > 0`, sets
    /// `CURLOPT_RANGE` and delivers ONLY the `[range_offset, range_offset + range_length)` slice
    /// even if the CDN ignores Range and replies HTTP 200.
    int64_t range_offset{-1};
    size_t range_length{0};

    int connect_timeout_ms{8000};
    int read_timeout_ms{15000};
    long low_speed_limit_bytes{1024};
    long low_speed_time_sec{8};
    bool follow_redirects{true};

    /// Optional delayed execution timestamp (for non-blocking reactor-driven retry backoff).
    std::chrono::steady_clock::time_point ready_at{std::chrono::steady_clock::time_point::min()};

    /// Optional passive cancellation predicate checked alongside explicit `cancel(id)`.
    CancelPredicate cancel_pred{nullptr};

    /// Invoked progressively on the reactor thread as payload chunks arrive.
    /// Must NOT block on disk I/O or network; return false to abort immediately.
    std::function<bool(const uint8_t* data, size_t len, int64_t total_resource_size)> on_chunk;

    /// Invoked once outside reactor locks when transfer completes, fails, or is canceled.
    std::function<void(const AsyncTransferResult& result)> on_complete;
};

/// Shared app-wide priority worker pool (3 threads) for off-reactor work:
/// DiskCache persistence (`fsync`), HeadFile atomic finalization, and PlayPlay setup tasks.
/// Network transfers themselves NEVER block these worker threads (they run async on `CurlMultiReactor`).
class SharedPriorityPool {
public:
    static constexpr size_t kDefaultWorkers = 3;

    explicit SharedPriorityPool(size_t worker_count = kDefaultWorkers);
    ~SharedPriorityPool();

    SharedPriorityPool(const SharedPriorityPool&) = delete;
    SharedPriorityPool& operator=(const SharedPriorityPool&) = delete;

    bool submit(CurlTransferPriority priority, std::function<void()> task);
    void shutdown() noexcept;

    [[nodiscard]] size_t workerCount() const noexcept {
        return workers_.size();
    }

private:
    struct TaskItem {
        CurlTransferPriority priority{CurlTransferPriority::ActiveStream};
        uint64_t sequence{0};
        std::function<void()> fn;
    };

    void workerLoop();

    mutable std::mutex mutex_;
    std::condition_variable cv_;
    std::vector<TaskItem> queue_;
    uint64_t next_seq_{1};
    bool stopping_{false};
    std::vector<std::thread> workers_;
};

/// Single shared app-wide `curl_multi` I/O reactor (1 event-driven I/O thread) multiplexing
/// HTTP/2 + TLS transfers in strict `InteractiveSeek > ActiveStream > BackgroundPrefetch` order.
/// Uses `curl_multi_poll()` + `curl_multi_wakeup()` and `NativeTrafficController` event
/// listeners for zero polling sleeps and <1ms seek/cancel preemption.
class CurlMultiReactor {
public:
    explicit CurlMultiReactor(NativeTrafficController& traffic_ctrl = NativeTrafficController::instance());
    ~CurlMultiReactor();

    CurlMultiReactor(const CurlMultiReactor&) = delete;
    CurlMultiReactor& operator=(const CurlMultiReactor&) = delete;

    /// Enqueues an async HTTP transfer and wakes the reactor immediately.
    /// Returns a unique non-zero `transfer_id` (or 0 if reactor is shutting down / invalid arg).
    [[nodiscard]] uint64_t submit(AsyncTransferRequest request);

    /// Cancels a pending or active transfer and wakes `curl_multi_poll()` in <1ms.
    void cancel(uint64_t transfer_id) noexcept;

    /// Cancels all pending and active transfers and joins the reactor thread.
    void shutdown() noexcept;

    [[nodiscard]] size_t pendingCount() const noexcept;
    [[nodiscard]] size_t activeCount() const noexcept;

private:
    struct Impl;
    std::unique_ptr<Impl> impl_;
};

} // namespace spotify::network
