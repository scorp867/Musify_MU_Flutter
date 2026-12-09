#include "HttpRangeStreamCache.h"

#include "CurlMultiReactor.h"
#include "NativeLog.h"

#include <algorithm>
#include <chrono>
#include <condition_variable>
#include <cstring>
#include <deque>
#include <list>
#include <mutex>
#include <unordered_map>
#include <unordered_set>

#define RSC_LOG_TAG "MusifyRangeCache"
#define RSC_LOGI(...) \
    ::spotify::network::native_log_print(ANDROID_LOG_INFO, RSC_LOG_TAG, "[RANGE-CACHE] ", __VA_ARGS__)
#define RSC_LOGW(...) \
    ::spotify::network::native_log_print(ANDROID_LOG_WARN, RSC_LOG_TAG, "[RANGE-CACHE] ", __VA_ARGS__)
#define RSC_LOGE(...) \
    ::spotify::network::native_log_print(ANDROID_LOG_ERROR, RSC_LOG_TAG, "[RANGE-CACHE] ", __VA_ARGS__)

namespace spotify::network {

namespace {

constexpr int kConnectTimeoutMs = 8000;
constexpr int kReadTimeoutMs = 15000;
constexpr int kMaxRetryRounds = 3;
constexpr int kMaxRateLimitRounds = 2;
constexpr int kMaxUrlRefreshAttempts = 2;
constexpr int64_t kBackoffMs[3] = {150, 400, 900};

enum class BlockTransferPhase : uint8_t {
    Streaming = 0,
    CompletedOk = 1,
    PreemptedBySeek = 2,
    Failed = 3,
    Aborted = 4,
};

struct InFlightBlock {
    std::vector<uint8_t> buffer;
    size_t expected_size{0};
    size_t filled_bytes{0};
    std::shared_ptr<const std::vector<uint8_t>> data;
    BlockTransferPhase phase{BlockTransferPhase::Streaming};
    StreamErrorInfo error;
    uint32_t foreground_waiters{0};
    uint64_t seek_epoch{0};
    bool is_background_prefetch{false};
};

StreamErrorInfo mapTransferError(const AsyncTransferResult& res) {
    StreamErrorInfo info;
    info.http_status = res.http_status;
    info.curl_code = res.curl_code;
    info.message = res.error_message;
    switch (res.error_kind) {
        case AsyncTransferErrorKind::None:
            info.kind = StreamErrorKind::None;
            break;
        case AsyncTransferErrorKind::Canceled:
            info.kind = StreamErrorKind::Canceled;
            break;
        case AsyncTransferErrorKind::Offline:
            info.kind = StreamErrorKind::Offline;
            break;
        case AsyncTransferErrorKind::Timeout:
            info.kind = StreamErrorKind::Timeout;
            break;
        case AsyncTransferErrorKind::TlsError:
            info.kind = StreamErrorKind::TlsError;
            break;
        case AsyncTransferErrorKind::NetworkError:
            info.kind = StreamErrorKind::NetworkError;
            break;
        case AsyncTransferErrorKind::ExpiredOrForbidden:
            info.kind = StreamErrorKind::ExpiredOrForbidden;
            break;
        case AsyncTransferErrorKind::RateLimited:
            info.kind = StreamErrorKind::RateLimited;
            break;
        case AsyncTransferErrorKind::HttpError:
            info.kind = StreamErrorKind::HttpError;
            break;
        case AsyncTransferErrorKind::InvalidArgument:
            info.kind = StreamErrorKind::InvalidArgument;
            break;
    }
    return info;
}

bool isHttp4xxNonRetryable(int32_t http_status) noexcept {
    return http_status >= 400 && http_status < 500 &&
           http_status != 408 && http_status != 429;
}

} // namespace

struct HttpRangeStreamCache::StreamCore final
    : public std::enable_shared_from_this<StreamCore> {
    StreamCore(
        std::vector<std::string> urls,
        std::vector<std::pair<std::string, std::string>> extra_headers,
        UrlRefreshCallback url_refresh_cb,
        NativeHttpClient& http_client,
        cache::DiskCache& disk_cache,
        AcquisitionIntent intent)
        : http_client(http_client),
          disk_cache(disk_cache),
          extra_headers(std::move(extra_headers)),
          url_refresh_cb(std::move(url_refresh_cb)),
          intent(intent),
          urls(std::move(urls)) {
        if (!this->urls.empty()) {
            stream_key = cache::DiskCache::extractStreamCacheKey(this->urls.front());
        }
    }

    [[nodiscard]] bool isCanceledOrClosed() const noexcept {
        return canceled.load(std::memory_order_acquire) ||
               closed.load(std::memory_order_acquire);
    }

    [[nodiscard]] bool isStaleOrCanceled(uint64_t expected_epoch) const noexcept {
        return isCanceledOrClosed() ||
               seek_epoch.load(std::memory_order_acquire) != expected_epoch;
    }

    [[nodiscard]] CurlTransferPriority resolveTransferPriority(
        StreamReadPriority requested,
        bool consume_seek_boost) noexcept {
        if (intent == AcquisitionIntent::BackgroundPrefetch &&
            requested != StreamReadPriority::InteractiveSeek) {
            return CurlTransferPriority::BackgroundPrefetch;
        }
        switch (requested) {
            case StreamReadPriority::InteractiveSeek:
                return CurlTransferPriority::InteractiveSeek;
            case StreamReadPriority::ActiveStream:
                return CurlTransferPriority::ActiveStream;
            case StreamReadPriority::BackgroundPrefetch:
                return CurlTransferPriority::BackgroundPrefetch;
            case StreamReadPriority::Auto:
                break;
        }
        if (seek_scan_mode.load(std::memory_order_acquire)) {
            return CurlTransferPriority::InteractiveSeek;
        }
        if (consume_seek_boost && seek_boost_pending.exchange(false, std::memory_order_acq_rel)) {
            return CurlTransferPriority::InteractiveSeek;
        }
        return (intent == AcquisitionIntent::BackgroundPrefetch)
            ? CurlTransferPriority::BackgroundPrefetch
            : CurlTransferPriority::ActiveStream;
    }

    void touchLruLocked(size_t block_index) {
        if (block_index < kPinnedHeaderBlocks) {
            return;
        }
        auto it = lru_map.find(block_index);
        if (it != lru_map.end()) {
            lru_order.splice(lru_order.end(), lru_order, it->second);
            return;
        }
        lru_order.push_back(block_index);
        auto end_it = lru_order.end();
        --end_it;
        lru_map[block_index] = end_it;
    }

    void insertBlockLocked(size_t block_index, std::shared_ptr<const std::vector<uint8_t>> data) {
        blocks[block_index] = std::move(data);
        touchLruLocked(block_index);

        while (blocks.size() > kMaxCachedBlocks && !lru_order.empty()) {
            const size_t evict_idx = lru_order.front();
            lru_order.pop_front();
            lru_map.erase(evict_idx);
            if (evict_idx >= kPinnedHeaderBlocks) {
                blocks.erase(evict_idx);
            }
        }
    }

    void recordLastErrorLocked(const StreamErrorInfo& err) {
        if (!err.ok()) {
            last_error = err;
        }
    }

    void cancelAllActiveTransfers() noexcept {
        std::vector<uint64_t> ids;
        {
            std::lock_guard<std::mutex> lock(mu);
            ids.assign(active_transfer_ids.begin(), active_transfer_ids.end());
            active_transfer_ids.clear();
        }
        auto& reactor = http_client.asyncReactor();
        for (const uint64_t tid : ids) {
            reactor.cancel(tid);
        }
    }

    void scheduleDiskWrite(size_t block_index, std::shared_ptr<const std::vector<uint8_t>> vec) {
        if (stream_key.empty() || !vec || vec->empty() || isCanceledOrClosed()) {
            return;
        }
        auto self = shared_from_this();
        pending_disk_writes.fetch_add(1, std::memory_order_acq_rel);
        if (!http_client.priorityPool().submit(
                CurlTransferPriority::BackgroundPrefetch,
                [self, block_index, vec = std::move(vec)]() {
                    if (!self->closed.load(std::memory_order_acquire)) {
                        self->disk_cache.writeStreamBlock(
                            self->stream_key, block_index, vec->data(), vec->size());
                    }
                    if (self->pending_disk_writes.fetch_sub(1, std::memory_order_acq_rel) == 1) {
                        std::lock_guard<std::mutex> lk(self->mu);
                        self->disk_cv.notify_all();
                    }
                })) {
            if (pending_disk_writes.fetch_sub(1, std::memory_order_acq_rel) == 1) {
                std::lock_guard<std::mutex> lk(mu);
                disk_cv.notify_all();
            }
        }
    }

    void scheduleTotalSizePersist(int64_t total_size) {
        if (stream_key.empty() || total_size <= 0 || isCanceledOrClosed()) {
            return;
        }
        auto self = shared_from_this();
        pending_disk_writes.fetch_add(1, std::memory_order_acq_rel);
        if (!http_client.priorityPool().submit(
                CurlTransferPriority::ActiveStream,
                [self, total_size]() {
                    if (!self->closed.load(std::memory_order_acquire)) {
                        self->disk_cache.writeStreamTotalSize(
                            self->stream_key, total_size, kBlockSize);
                    }
                    if (self->pending_disk_writes.fetch_sub(1, std::memory_order_acq_rel) == 1) {
                        std::lock_guard<std::mutex> lk(self->mu);
                        self->disk_cv.notify_all();
                    }
                })) {
            if (pending_disk_writes.fetch_sub(1, std::memory_order_acq_rel) == 1) {
                std::lock_guard<std::mutex> lk(mu);
                disk_cv.notify_all();
            }
        }
    }

    UrlRefreshOutcome refreshUrlsLockedSafe(
        uint64_t observed_generation,
        uint64_t expected_seek_epoch = UINT64_MAX) {
        UrlRefreshOutcome out;
        auto is_refresh_canceled = [this, expected_seek_epoch]() -> bool {
            return isCanceledOrClosed() ||
                   (expected_seek_epoch != UINT64_MAX &&
                    seek_epoch.load(std::memory_order_acquire) != expected_seek_epoch);
        };
        if (is_refresh_canceled()) {
            const bool canceled_or_closed = isCanceledOrClosed();
            out.error = {
                canceled_or_closed ? StreamErrorKind::Canceled : StreamErrorKind::PreemptedBySeek,
                0, 0, canceled_or_closed ? "Canceled" : "Preempted by seek"};
            return out;
        }

        UrlRefreshStatusCallback status_cb;
        UrlRefreshCallback legacy_cb;
        {
            std::lock_guard<std::mutex> lock(url_mu);
            status_cb = url_refresh_status_cb;
            legacy_cb = url_refresh_cb;
        }
        if (!status_cb && !legacy_cb) {
            out.error = {StreamErrorKind::ExpiredOrForbidden, 0, 0, "No URL refresh callback available"};
            return out;
        }

        while (!is_refresh_canceled()) {
            if (!NativeTrafficController::instance().isOnline() ||
                !NativeHttpClient::hasActiveNetworkRoute()) {
                if (intent == AcquisitionIntent::BackgroundPrefetch) {
                    out.error = {StreamErrorKind::Offline, 0, 0, "No active network route"};
                    return out;
                }
                if (!NativeTrafficController::instance().waitForOnline(
                        nullptr, is_refresh_canceled)) {
                    break;
                }
                if (!NativeHttpClient::hasActiveNetworkRoute()) {
                    NativeTrafficController::instance().refreshRouteState();
                    if (!NativeHttpClient::hasActiveNetworkRoute()) {
                        std::unique_lock<std::mutex> lk(mu);
                        block_cv.wait_for(lk, std::chrono::milliseconds(50), is_refresh_canceled);
                    }
                    continue;
                }
            }

            std::lock_guard<std::mutex> refresh_lock(refresh_mu);
            {
                std::lock_guard<std::mutex> lock(url_mu);
                if (url_generation != observed_generation && !urls.empty() &&
                    !HttpRangeStreamCache::isOfflineSyntheticUrl(urls.front())) {
                    out.urls = urls;
                    out.error = {};
                    return out;
                }
            }

            out = UrlRefreshOutcome{};
            if (status_cb) {
                out = status_cb();
            } else if (legacy_cb) {
                out.urls = legacy_cb();
                if (out.urls.empty()) {
                    out.error = {StreamErrorKind::ExpiredOrForbidden, 0, 0, "CDN URL refresh returned no URLs"};
                }
            }

            if (is_refresh_canceled()) {
                out.urls.clear();
                const bool canceled_or_closed = isCanceledOrClosed();
                out.error = {
                    canceled_or_closed ? StreamErrorKind::Canceled : StreamErrorKind::PreemptedBySeek,
                    0, 0, canceled_or_closed ? "Canceled" : "Preempted by seek"};
                return out;
            }

            if (!out.urls.empty()) {
                break;
            }

            const bool offline_retry =
                (intent != AcquisitionIntent::BackgroundPrefetch) &&
                (out.error.kind == StreamErrorKind::Offline ||
                 !NativeTrafficController::instance().isOnline() ||
                 !NativeHttpClient::hasActiveNetworkRoute());
            if (offline_retry) {
                continue;
            }
            if (out.error.ok()) {
                out.error = {StreamErrorKind::ExpiredOrForbidden, 0, 0, "CDN URL refresh returned no URLs"};
            }
            return out;
        }

        if (is_refresh_canceled()) {
            out.urls.clear();
            const bool canceled_or_closed = isCanceledOrClosed();
            out.error = {
                canceled_or_closed ? StreamErrorKind::Canceled : StreamErrorKind::PreemptedBySeek,
                0, 0, canceled_or_closed ? "Canceled" : "Preempted by seek"};
            return out;
        }

        std::lock_guard<std::mutex> lock(url_mu);
        if (out.urls == urls) {
            out.error = {StreamErrorKind::ExpiredOrForbidden, 0, 0, "CDN URL refresh returned unchanged URLs"};
            out.urls.clear();
            return out;
        }
        urls = out.urls;
        active_url_index = 0;
        ++url_generation;
        if (stream_key.empty() && !urls.empty()) {
            stream_key = cache::DiskCache::extractStreamCacheKey(urls.front());
        }
        RSC_LOGI("Refreshed CDN URLs (%zu candidates, gen=%llu)",
                 urls.size(), static_cast<unsigned long long>(url_generation));
        return out;
    }

    void launchSpan(
        const std::vector<std::pair<size_t, std::shared_ptr<InFlightBlock>>>& span_flights,
        uint64_t epoch,
        CurlTransferPriority priority,
        std::shared_ptr<std::atomic<bool>> settled = nullptr);

    StreamReadResult readFromBlock(
        size_t block_index,
        size_t in_block_offset,
        uint8_t* dst,
        size_t wanted_len,
        uint64_t caller_seek_epoch,
        StreamReadPriority priority);

    NativeHttpClient& http_client;
    cache::DiskCache& disk_cache;
    std::vector<std::pair<std::string, std::string>> extra_headers;
    UrlRefreshCallback url_refresh_cb;
    UrlRefreshStatusCallback url_refresh_status_cb;
    AcquisitionIntent intent{AcquisitionIntent::InteractivePlayback};
    std::string stream_key;

    mutable std::mutex url_mu;
    std::vector<std::string> urls;
    size_t active_url_index{0};
    uint64_t url_generation{0};
    std::mutex refresh_mu;

    std::atomic<int64_t> total_size{-1};
    std::atomic<bool> canceled{false};
    std::atomic<bool> closed{false};
    std::atomic<bool> seek_scan_mode{false};
    std::atomic<bool> seek_boost_pending{false};
    std::atomic<uint64_t> seek_epoch{0};
    std::atomic<uint32_t> pending_disk_writes{0};
    std::atomic<bool> bg_completion_started{false};

    mutable std::mutex mu;
    std::condition_variable block_cv;
    std::condition_variable disk_cv;
    std::thread bg_completion_thread;

    std::unordered_map<size_t, std::shared_ptr<const std::vector<uint8_t>>> blocks;
    std::list<size_t> lru_order;
    std::unordered_map<size_t, std::list<size_t>::iterator> lru_map;
    std::unordered_map<size_t, std::shared_ptr<InFlightBlock>> in_flight;
    std::unordered_set<uint64_t> active_transfer_ids;
    StreamErrorInfo last_error;
};

struct HttpRangeStreamCache::SpanExecution final
    : public std::enable_shared_from_this<SpanExecution> {
    std::shared_ptr<StreamCore> core;
    uint64_t seek_epoch{0};
    CurlTransferPriority priority{CurlTransferPriority::ActiveStream};
    std::vector<std::pair<size_t, std::shared_ptr<InFlightBlock>>> span_flights;

    std::vector<std::string> urls;
    size_t start_index{0};
    size_t url_offset{0};
    uint64_t url_gen{0};

    int retry_round{0};
    int refresh_attempts{0};
    bool saw_expired_this_round{false};
    bool persisted_total_size{false};
    size_t stream_cursor{0};
    int64_t current_start_offset{0};
    size_t current_span_len{0};
    uint64_t active_transfer_id{0};
    StreamErrorInfo last_error;
    std::shared_ptr<std::atomic<bool>> span_settled;

    void markSettledLocked() noexcept {
        if (span_settled) {
            span_settled->store(true, std::memory_order_release);
        }
    }

    void start() {
        {
            std::lock_guard<std::mutex> lock(core->url_mu);
            urls = core->urls;
            start_index = core->active_url_index;
            url_gen = core->url_generation;
        }
        const bool is_prefetch = (priority == CurlTransferPriority::BackgroundPrefetch);
        const bool only_synthetic =
            urls.empty() ||
            (urls.size() == 1 && HttpRangeStreamCache::isOfflineSyntheticUrl(urls.front()));
        if (only_synthetic) {
            if (is_prefetch &&
                (!NativeTrafficController::instance().isOnline() ||
                 !NativeHttpClient::hasActiveNetworkRoute())) {
                failAllRemainingFlights(
                    BlockTransferPhase::Failed,
                    {StreamErrorKind::Offline, 0, 0, "Reached end of offline cached stream"});
                return;
            }
            triggerUrlRefreshAsync();
            return;
        }
        advance(0);
    }

    void failAllRemainingFlights(BlockTransferPhase terminal_phase, const StreamErrorInfo& err) {
        std::lock_guard<std::mutex> lock(core->mu);
        if (active_transfer_id != 0) {
            core->active_transfer_ids.erase(active_transfer_id);
            active_transfer_id = 0;
        }
        if (!err.ok() &&
            err.kind != StreamErrorKind::PreemptedBySeek &&
            err.kind != StreamErrorKind::Canceled) {
            core->recordLastErrorLocked(err);
        }
        markSettledLocked();
        for (const auto& [b_idx, fl] : span_flights) {
            auto it = core->in_flight.find(b_idx);
            if (it != core->in_flight.end() && it->second == fl) {
                core->in_flight.erase(it);
            }
            if (!fl || fl->phase != BlockTransferPhase::Streaming) {
                continue;
            }
            fl->error = err;
            fl->phase = terminal_phase;
        }
        core->block_cv.notify_all();
    }

    bool prepareRemainingSpanSlice() {
        std::lock_guard<std::mutex> lock(core->mu);
        size_t first_pending = 0;
        while (first_pending < span_flights.size()) {
            const auto& fl = span_flights[first_pending].second;
            if (fl && fl->phase == BlockTransferPhase::Streaming) {
                break;
            }
            ++first_pending;
        }
        if (first_pending >= span_flights.size()) {
            markSettledLocked();
            core->block_cv.notify_all();
            return false;
        }
        if (first_pending > 0) {
            span_flights.erase(
                span_flights.begin(),
                span_flights.begin() + static_cast<std::ptrdiff_t>(first_pending));
        }

        current_start_offset =
            static_cast<int64_t>(static_cast<uint64_t>(span_flights.front().first) * kBlockSize);
        current_span_len = 0;
        for (const auto& [b_idx, fl] : span_flights) {
            (void)b_idx;
            if (!fl) continue;
            current_span_len += (fl->expected_size > 0 ? fl->expected_size : kBlockSize);
        }
        stream_cursor = 0;
        return current_span_len > 0;
    }

    void triggerUrlRefreshAsync() {
        if (core->isStaleOrCanceled(seek_epoch)) {
            const bool canceled_or_closed = core->isCanceledOrClosed();
            failAllRemainingFlights(
                canceled_or_closed ? BlockTransferPhase::Aborted : BlockTransferPhase::PreemptedBySeek,
                {canceled_or_closed ? StreamErrorKind::Canceled : StreamErrorKind::PreemptedBySeek,
                 0, 0, canceled_or_closed ? "Canceled" : "Preempted by seek"});
            return;
        }

        if (refresh_attempts >= kMaxUrlRefreshAttempts) {
            failAllRemainingFlights(
                BlockTransferPhase::Failed,
                last_error.ok()
                    ? StreamErrorInfo{StreamErrorKind::ExpiredOrForbidden, 0, 0, "CDN URL refresh attempts exhausted"}
                    : last_error);
            return;
        }
        ++refresh_attempts;

        auto self = shared_from_this();
        const bool submitted = core->http_client.priorityPool().submit(priority, [self]() {
            if (self->core->isStaleOrCanceled(self->seek_epoch)) {
                const bool canceled_or_closed = self->core->isCanceledOrClosed();
                self->failAllRemainingFlights(
                    canceled_or_closed ? BlockTransferPhase::Aborted : BlockTransferPhase::PreemptedBySeek,
                    {canceled_or_closed ? StreamErrorKind::Canceled : StreamErrorKind::PreemptedBySeek,
                     0, 0, canceled_or_closed ? "Canceled" : "Preempted by seek"});
                return;
            }

            const UrlRefreshOutcome refreshed =
                self->core->refreshUrlsLockedSafe(self->url_gen, self->seek_epoch);
            if (self->core->isStaleOrCanceled(self->seek_epoch)) {
                const bool canceled_or_closed = self->core->isCanceledOrClosed();
                self->failAllRemainingFlights(
                    canceled_or_closed ? BlockTransferPhase::Aborted : BlockTransferPhase::PreemptedBySeek,
                    {canceled_or_closed ? StreamErrorKind::Canceled : StreamErrorKind::PreemptedBySeek,
                     0, 0, canceled_or_closed ? "Canceled" : "Preempted by seek"});
                return;
            }

            if (refreshed.urls.empty()) {
                StreamErrorInfo final_err = self->last_error;
                if (!refreshed.error.ok()) {
                    if (final_err.ok() || refreshed.error.http_status != 0 ||
                        refreshed.error.kind == StreamErrorKind::RateLimited ||
                        refreshed.error.kind == StreamErrorKind::Offline ||
                        refreshed.error.kind == StreamErrorKind::Canceled) {
                        final_err = refreshed.error;
                        if (final_err.http_status == 0) {
                            final_err.http_status = self->last_error.http_status;
                        }
                    }
                }
                self->failAllRemainingFlights(
                    BlockTransferPhase::Failed,
                    final_err.ok()
                        ? StreamErrorInfo{StreamErrorKind::ExpiredOrForbidden, 0, 0, "CDN URL refresh failed"}
                        : final_err);
                return;
            }

            {
                std::lock_guard<std::mutex> lock(self->core->url_mu);
                self->urls = self->core->urls;
                self->start_index = self->core->active_url_index;
                self->url_gen = self->core->url_generation;
            }
            self->url_offset = 0;
            self->saw_expired_this_round = false;
            self->advance(0);
        });
        if (!submitted) {
            const bool canceled_or_closed = core->isCanceledOrClosed();
            failAllRemainingFlights(
                canceled_or_closed ? BlockTransferPhase::Aborted : BlockTransferPhase::Failed,
                canceled_or_closed
                    ? StreamErrorInfo{StreamErrorKind::Canceled, 0, 0, "Canceled"}
                    : (last_error.ok()
                           ? StreamErrorInfo{StreamErrorKind::NetworkError, 0, 0,
                                             "Worker pool unavailable during URL refresh"}
                           : last_error));
        }
    }

    void advance(int64_t delay_ms) {
        if (core->isStaleOrCanceled(seek_epoch)) {
            const bool canceled_or_closed = core->isCanceledOrClosed();
            failAllRemainingFlights(
                canceled_or_closed ? BlockTransferPhase::Aborted : BlockTransferPhase::PreemptedBySeek,
                {canceled_or_closed ? StreamErrorKind::Canceled : StreamErrorKind::PreemptedBySeek,
                 0, 0, canceled_or_closed ? "Canceled" : "Preempted by seek"});
            return;
        }

        if (!prepareRemainingSpanSlice()) {
            return;
        }

        // Advance past empty or synthetic offline URLs cleanly.
        while (url_offset < urls.size()) {
            const size_t idx = (start_index + url_offset) % urls.size();
            if (!urls[idx].empty() && !HttpRangeStreamCache::isOfflineSyntheticUrl(urls[idx])) {
                break;
            }
            ++url_offset;
        }

        const bool is_prefetch = (priority == CurlTransferPriority::BackgroundPrefetch);
        if (url_offset >= urls.size()) {
            if (saw_expired_this_round && refresh_attempts < kMaxUrlRefreshAttempts) {
                triggerUrlRefreshAsync();
                return;
            }
            const int max_rounds = (last_error.kind == StreamErrorKind::RateLimited)
                ? kMaxRateLimitRounds
                : kMaxRetryRounds;
            const bool non_retryable =
                (is_prefetch && last_error.kind == StreamErrorKind::Offline) ||
                last_error.kind == StreamErrorKind::TlsError ||
                last_error.kind == StreamErrorKind::ExpiredOrForbidden ||
                (last_error.kind == StreamErrorKind::HttpError &&
                 isHttp4xxNonRetryable(last_error.http_status));

            if (non_retryable || retry_round >= max_rounds) {
                failAllRemainingFlights(
                    BlockTransferPhase::Failed,
                    last_error.ok()
                        ? StreamErrorInfo{StreamErrorKind::NetworkError, 0, 0, "All CDN retries exhausted"}
                        : last_error);
                return;
            }

            const int64_t round_delay = (delay_ms > 0)
                ? delay_ms
                : kBackoffMs[std::min(retry_round, 2)];
            ++retry_round;
            url_offset = 0;
            saw_expired_this_round = false;
            advance(round_delay);
            return;
        }

        const size_t idx = (start_index + url_offset) % urls.size();
        const std::string& target_url = urls[idx];

        if (is_prefetch &&
            (!NativeTrafficController::instance().isOnline() ||
             !NativeHttpClient::hasActiveNetworkRoute())) {
            failAllRemainingFlights(
                BlockTransferPhase::Failed,
                {StreamErrorKind::Offline, 0, 0, "Device is offline"});
            return;
        }

        AsyncTransferRequest req;
        req.priority = priority;
        req.traffic_priority = (priority == CurlTransferPriority::BackgroundPrefetch)
            ? RequestPriority::P3_BackgroundBatch
            : RequestPriority::P0_PlaybackCritical;
        req.offline_policy = (req.traffic_priority == RequestPriority::P3_BackgroundBatch)
            ? OfflinePolicy::FailFastOffline
            : OfflinePolicy::WaitForOnline;
        req.traffic_tag = !core->stream_key.empty()
            ? ("stream:" + core->stream_key)
            : std::string("stream:active");
        req.url = target_url;
        req.headers = core->extra_headers;
        req.range_offset = current_start_offset;
        req.range_length = current_span_len;
        req.connect_timeout_ms = kConnectTimeoutMs;
        req.read_timeout_ms = kReadTimeoutMs;
        req.low_speed_limit_bytes = 1024L;
        req.low_speed_time_sec = 8L;
        if (delay_ms > 0) {
            req.ready_at = std::chrono::steady_clock::now() + std::chrono::milliseconds(delay_ms);
        }

        auto self = shared_from_this();
        req.cancel_pred = [self]() -> bool {
            return self->core->isStaleOrCanceled(self->seek_epoch);
        };

        req.on_chunk = [self](const uint8_t* chunk_data,
                              size_t chunk_len,
                              int64_t total_resource_size) -> bool {
            return self->handleChunk(chunk_data, chunk_len, total_resource_size);
        };

        req.on_complete = [self, idx](const AsyncTransferResult& res) {
            self->handleComplete(idx, res);
        };

        uint64_t tid = 0;
        bool stale_or_canceled = false;
        {
            std::lock_guard<std::mutex> lock(core->mu);
            if (core->isStaleOrCanceled(seek_epoch)) {
                stale_or_canceled = true;
            } else {
                tid = core->http_client.asyncReactor().submit(std::move(req));
                if (tid != 0) {
                    active_transfer_id = tid;
                    core->active_transfer_ids.insert(tid);
                }
            }
        }
        if (stale_or_canceled) {
            const bool canceled_or_closed = core->isCanceledOrClosed();
            failAllRemainingFlights(
                canceled_or_closed ? BlockTransferPhase::Aborted : BlockTransferPhase::PreemptedBySeek,
                {canceled_or_closed ? StreamErrorKind::Canceled : StreamErrorKind::PreemptedBySeek,
                 0, 0, canceled_or_closed ? "Canceled" : "Preempted by seek"});
            return;
        }
        if (tid == 0) {
            failAllRemainingFlights(
                BlockTransferPhase::Failed,
                {StreamErrorKind::NetworkError, 0, 0, "Failed to submit async transfer"});
            return;
        }
    }

    bool handleChunk(const uint8_t* chunk_data, size_t chunk_len, int64_t total_resource_size) {
        if (core->isStaleOrCanceled(seek_epoch)) {
            return false;
        }

        if (total_resource_size > 0) {
            const int64_t prev_total =
                core->total_size.exchange(total_resource_size, std::memory_order_acq_rel);
            if (prev_total <= 0 && !persisted_total_size) {
                persisted_total_size = true;
                core->scheduleTotalSizePersist(total_resource_size);
            }
        }

        std::vector<std::pair<size_t, std::shared_ptr<const std::vector<uint8_t>>>> completed_blocks;
        size_t chunk_pos = 0;

        while (chunk_pos < chunk_len && stream_cursor < current_span_len) {
            const size_t span_idx = stream_cursor / kBlockSize;
            const size_t offset_in_block = stream_cursor % kBlockSize;
            if (span_idx >= span_flights.size()) {
                break;
            }

            const size_t b_idx = span_flights[span_idx].first;
            auto& flight = span_flights[span_idx].second;

            size_t to_copy = 0;
            {
                std::lock_guard<std::mutex> lock(core->mu);
                if (total_resource_size > 0) {
                    const int64_t b_byte_start =
                        static_cast<int64_t>(static_cast<uint64_t>(b_idx) * kBlockSize);
                    if (b_byte_start < total_resource_size) {
                        const size_t true_exp = static_cast<size_t>(
                            std::min<int64_t>(kBlockSize, total_resource_size - b_byte_start));
                        if (true_exp < flight->expected_size) {
                            flight->expected_size = true_exp;
                        }
                    }
                }

                const size_t max_in_this_block =
                    (flight->expected_size > offset_in_block)
                        ? (flight->expected_size - offset_in_block)
                        : 0;
                to_copy = std::min(chunk_len - chunk_pos, max_in_this_block);
                if (to_copy > 0 && offset_in_block + to_copy <= flight->buffer.size()) {
                    std::memcpy(
                        flight->buffer.data() + offset_in_block,
                        chunk_data + chunk_pos,
                        to_copy);
                    const size_t new_fill = std::min(offset_in_block + to_copy, flight->expected_size);
                    if (new_fill > flight->filled_bytes) {
                        flight->filled_bytes = new_fill;
                    }
                }

                if (flight->phase == BlockTransferPhase::Streaming &&
                    flight->expected_size > 0 &&
                    flight->filled_bytes >= flight->expected_size) {
                    flight->buffer.resize(flight->expected_size);
                    auto shared_vec = std::make_shared<const std::vector<uint8_t>>(flight->buffer);
                    core->insertBlockLocked(b_idx, shared_vec);
                    flight->data = shared_vec;
                    flight->phase = BlockTransferPhase::CompletedOk;
                    auto it = core->in_flight.find(b_idx);
                    if (it != core->in_flight.end() && it->second == flight) {
                        core->in_flight.erase(it);
                    }
                    completed_blocks.emplace_back(b_idx, std::move(shared_vec));
                }
                core->block_cv.notify_all();
            }

            if (to_copy == 0) {
                break;
            }
            chunk_pos += to_copy;
            stream_cursor += to_copy;
        }

        for (auto& [b_idx, vec] : completed_blocks) {
            core->scheduleDiskWrite(b_idx, std::move(vec));
        }
        return true;
    }

    void handleComplete(size_t cdn_idx, const AsyncTransferResult& res) {
        {
            std::lock_guard<std::mutex> lock(core->mu);
            if (active_transfer_id == res.transfer_id) {
                core->active_transfer_ids.erase(res.transfer_id);
                active_transfer_id = 0;
            }
        }

        if (core->isStaleOrCanceled(seek_epoch)) {
            const bool canceled_or_closed = core->isCanceledOrClosed();
            failAllRemainingFlights(
                canceled_or_closed ? BlockTransferPhase::Aborted : BlockTransferPhase::PreemptedBySeek,
                {canceled_or_closed ? StreamErrorKind::Canceled : StreamErrorKind::PreemptedBySeek,
                 0, 0, canceled_or_closed ? "Canceled" : "Preempted by seek"});
            return;
        }

        if (res.isSuccess()) {
            if (res.total_resource_size > 0) {
                const int64_t prev_total =
                    core->total_size.exchange(res.total_resource_size, std::memory_order_acq_rel);
                if (prev_total <= 0 && !persisted_total_size) {
                    persisted_total_size = true;
                    core->scheduleTotalSizePersist(res.total_resource_size);
                }
            } else if (res.http_status == 200 &&
                       current_start_offset == 0 &&
                       stream_cursor > 0 &&
                       stream_cursor < current_span_len &&
                       core->total_size.load(std::memory_order_acquire) <= 0) {
                // Only genuine HTTP 200 short EOF reveals unframed total resource length.
                const int64_t discovered = static_cast<int64_t>(stream_cursor);
                core->total_size.store(discovered, std::memory_order_release);
                if (!persisted_total_size) {
                    persisted_total_size = true;
                    core->scheduleTotalSizePersist(discovered);
                }
            }

            if (url_offset > 0) {
                std::lock_guard<std::mutex> ulock(core->url_mu);
                if (cdn_idx < core->urls.size()) {
                    core->active_url_index = cdn_idx;
                }
            }

            std::vector<std::pair<size_t, std::shared_ptr<const std::vector<uint8_t>>>> to_persist;
            bool has_incomplete_blocks = false;
            const int64_t known_total = core->total_size.load(std::memory_order_acquire);
            {
                std::lock_guard<std::mutex> lock(core->mu);
                for (const auto& [b_idx, fl] : span_flights) {
                    if (!fl || fl->phase != BlockTransferPhase::Streaming) {
                        continue;
                    }
                    if (known_total > 0) {
                        const int64_t b_byte_start =
                            static_cast<int64_t>(static_cast<uint64_t>(b_idx) * kBlockSize);
                        if (b_byte_start >= known_total) {
                            auto it = core->in_flight.find(b_idx);
                            if (it != core->in_flight.end() && it->second == fl) {
                                core->in_flight.erase(it);
                            }
                            fl->expected_size = 0;
                            fl->filled_bytes = 0;
                            fl->phase = BlockTransferPhase::CompletedOk;
                            continue;
                        }
                        const size_t true_exp = static_cast<size_t>(
                            std::min<int64_t>(kBlockSize, known_total - b_byte_start));
                        if (true_exp < fl->expected_size) {
                            fl->expected_size = true_exp;
                        }
                    }

                    if (fl->expected_size > 0 && fl->filled_bytes >= fl->expected_size) {
                        auto it = core->in_flight.find(b_idx);
                        if (it != core->in_flight.end() && it->second == fl) {
                            core->in_flight.erase(it);
                        }
                        fl->buffer.resize(fl->expected_size);
                        auto shared_vec = std::make_shared<const std::vector<uint8_t>>(fl->buffer);
                        core->insertBlockLocked(b_idx, shared_vec);
                        fl->data = shared_vec;
                        fl->phase = BlockTransferPhase::CompletedOk;
                        to_persist.emplace_back(b_idx, std::move(shared_vec));
                    } else {
                        has_incomplete_blocks = true;
                    }
                }
                if (!has_incomplete_blocks) {
                    markSettledLocked();
                }
                if (!to_persist.empty() || !has_incomplete_blocks) {
                    core->block_cv.notify_all();
                }
            }
            for (auto& [b_idx, vec] : to_persist) {
                core->scheduleDiskWrite(b_idx, std::move(vec));
            }
            if (!has_incomplete_blocks) {
                return;
            }

            last_error = {StreamErrorKind::NetworkError,
                          res.http_status,
                          res.curl_code,
                          "Truncated or incomplete range response"};
            RSC_LOGW("Truncated range transfer http=%d off=%lld len=%zu received=%zu cdn_idx=%zu; retrying",
                     static_cast<int>(res.http_status),
                     static_cast<long long>(current_start_offset),
                     current_span_len,
                     stream_cursor,
                     cdn_idx);
            ++url_offset;
            advance(0);
            return;
        }

        if (res.isCanceled()) {
            const bool canceled_or_closed = core->isCanceledOrClosed();
            failAllRemainingFlights(
                canceled_or_closed ? BlockTransferPhase::Aborted : BlockTransferPhase::PreemptedBySeek,
                {canceled_or_closed ? StreamErrorKind::Canceled : StreamErrorKind::PreemptedBySeek,
                 0, 0, canceled_or_closed ? "Canceled" : "Preempted by seek"});
            return;
        }

        const bool is_prefetch = (priority == CurlTransferPriority::BackgroundPrefetch);
        const bool offline_now =
            (res.error_kind == AsyncTransferErrorKind::Offline) ||
            !NativeTrafficController::instance().isOnline() ||
            !NativeHttpClient::hasActiveNetworkRoute();
        if (offline_now) {
            if (is_prefetch) {
                failAllRemainingFlights(
                    BlockTransferPhase::Failed,
                    res.error_kind == AsyncTransferErrorKind::Offline
                        ? mapTransferError(res)
                        : StreamErrorInfo{StreamErrorKind::Offline, 0, 0, "Device is offline"});
                return;
            }
            RSC_LOGW("Async range transfer offline/route lost off=%lld len=%zu cdn_idx=%zu; parking WaitForOnline",
                     static_cast<long long>(current_start_offset),
                     current_span_len,
                     cdn_idx);
            url_offset = 0;
            saw_expired_this_round = false;
            const int64_t guard_ms =
                (NativeTrafficController::instance().isOnline() &&
                 NativeHttpClient::hasActiveNetworkRoute())
                    ? 100
                    : 0;
            advance(guard_ms);
            return;
        }

        last_error = mapTransferError(res);
        if (last_error.kind == StreamErrorKind::ExpiredOrForbidden) {
            saw_expired_this_round = true;
        }

        RSC_LOGW("Async range transfer failed kind=%d http=%d curl=%d off=%lld len=%zu cdn_idx=%zu (%s)",
                 static_cast<int>(last_error.kind),
                 static_cast<int>(last_error.http_status),
                 static_cast<int>(last_error.curl_code),
                 static_cast<long long>(current_start_offset),
                 current_span_len,
                 cdn_idx,
                 last_error.message.c_str());

        ++url_offset;
        int64_t retry_delay = 0;
        if (url_offset >= urls.size() && res.error_kind == AsyncTransferErrorKind::RateLimited) {
            retry_delay = (res.retry_after_ms > 0) ? std::min<int64_t>(res.retry_after_ms, 3000) : 500;
        }
        advance(retry_delay);
    }
};

void HttpRangeStreamCache::StreamCore::launchSpan(
    const std::vector<std::pair<size_t, std::shared_ptr<InFlightBlock>>>& span_flights,
    uint64_t epoch,
    CurlTransferPriority priority,
    std::shared_ptr<std::atomic<bool>> settled) {
    auto exec = std::make_shared<SpanExecution>();
    exec->core = shared_from_this();
    exec->seek_epoch = epoch;
    exec->priority = priority;
    exec->span_flights = span_flights;
    exec->span_settled = std::move(settled);
    exec->start();
}

StreamReadResult HttpRangeStreamCache::StreamCore::readFromBlock(
    size_t block_index,
    size_t in_block_offset,
    uint8_t* dst,
    size_t wanted_len,
    uint64_t caller_seek_epoch,
    StreamReadPriority priority) {
    const int64_t total = total_size.load(std::memory_order_acquire);
    if (total <= 0) {
        std::lock_guard<std::mutex> lock(mu);
        return {-1, false,
                last_error.ok()
                    ? StreamErrorInfo{StreamErrorKind::InvalidArgument, 0, 0, "Stream not opened"}
                    : last_error};
    }

    const int64_t block_offset = static_cast<int64_t>(static_cast<uint64_t>(block_index) * kBlockSize);
    if (block_offset >= total) {
        return {0, true, {}};
    }

    const size_t expected_block_len =
        static_cast<size_t>(std::min<int64_t>(kBlockSize, total - block_offset));
    if (in_block_offset >= expected_block_len) {
        return {0, true, {}};
    }
    const size_t safe_wanted = std::min(wanted_len, expected_block_len - in_block_offset);

    for (;;) {
        std::shared_ptr<InFlightBlock> flight;
        bool check_disk = false;
        {
            std::unique_lock<std::mutex> lock(mu);
            if (isCanceledOrClosed()) {
                return {-1, false, {StreamErrorKind::Canceled, 0, 0, "Canceled"}};
            }
            if (seek_epoch.load(std::memory_order_acquire) != caller_seek_epoch) {
                return {-1, false, {StreamErrorKind::PreemptedBySeek, 0, 0, "Preempted by seek"}};
            }

            // Tier 1: Hot RAM LRU cache hit
            auto cached_it = blocks.find(block_index);
            if (cached_it != blocks.end()) {
                touchLruLocked(block_index);
                const auto& vec = cached_it->second;
                if (in_block_offset >= vec->size()) {
                    return {0, true, {}};
                }
                const size_t to_copy = std::min(safe_wanted, vec->size() - in_block_offset);
                std::memcpy(dst, vec->data() + in_block_offset, to_copy);
                return {static_cast<ssize_t>(to_copy), false, {}};
            }

            // Active in-flight block hit
            auto flight_it = in_flight.find(block_index);
            if (flight_it != in_flight.end() &&
                flight_it->second &&
                flight_it->second->seek_epoch == caller_seek_epoch) {
                flight = flight_it->second;
                flight->foreground_waiters += 1;
            } else {
                check_disk = !stream_key.empty();
            }
        }

        if (!flight) {
            // Tier 2: Persistent DiskCache lookup outside mu
            if (check_disk) {
                auto disk_vec = disk_cache.readStreamBlock(stream_key, block_index, expected_block_len);
                if (disk_vec) {
                    std::lock_guard<std::mutex> lock(mu);
                    if (isCanceledOrClosed()) {
                        return {-1, false, {StreamErrorKind::Canceled, 0, 0, "Canceled"}};
                    }
                    if (seek_epoch.load(std::memory_order_acquire) != caller_seek_epoch) {
                        return {-1, false, {StreamErrorKind::PreemptedBySeek, 0, 0, "Preempted by seek"}};
                    }
                    insertBlockLocked(block_index, disk_vec);
                    if (in_block_offset >= disk_vec->size()) {
                        return {0, true, {}};
                    }
                    const size_t to_copy = std::min(safe_wanted, disk_vec->size() - in_block_offset);
                    std::memcpy(dst, disk_vec->data() + in_block_offset, to_copy);
                    return {static_cast<ssize_t>(to_copy), false, {}};
                }
            }

            // Pre-check trailing disk blocks outside mu so we never re-fetch cached blocks
            const size_t total_blocks =
                static_cast<size_t>((static_cast<uint64_t>(total) + kBlockSize - 1) / kBlockSize);
            const bool scan_active = seek_scan_mode.load(std::memory_order_acquire);
            const size_t desired_blocks = scan_active ? kSeekScanSpanBlocks : kNormalSpanBlocks;
            std::vector<bool> disk_present(desired_blocks, false);
            if (check_disk && desired_blocks > 1) {
                for (size_t k = 1; k < desired_blocks; ++k) {
                    const size_t cand_b = block_index + k;
                    if (cand_b >= total_blocks) break;
                    const int64_t b_off =
                        static_cast<int64_t>(static_cast<uint64_t>(cand_b) * kBlockSize);
                    const size_t exp_b =
                        static_cast<size_t>(std::min<int64_t>(kBlockSize, total - b_off));
                    if (disk_cache.hasStreamBlock(stream_key, cand_b, exp_b)) {
                        disk_present[k] = true;
                        break;
                    }
                }
            }

            std::vector<std::pair<size_t, std::shared_ptr<InFlightBlock>>> to_launch;
            CurlTransferPriority launch_tp = CurlTransferPriority::ActiveStream;
            {
                std::lock_guard<std::mutex> lock(mu);
                if (isCanceledOrClosed()) {
                    return {-1, false, {StreamErrorKind::Canceled, 0, 0, "Canceled"}};
                }
                if (seek_epoch.load(std::memory_order_acquire) != caller_seek_epoch) {
                    return {-1, false, {StreamErrorKind::PreemptedBySeek, 0, 0, "Preempted by seek"}};
                }

                auto cached_it = blocks.find(block_index);
                if (cached_it != blocks.end()) {
                    touchLruLocked(block_index);
                    const auto& vec = cached_it->second;
                    if (in_block_offset >= vec->size()) {
                        return {0, true, {}};
                    }
                    const size_t to_copy = std::min(safe_wanted, vec->size() - in_block_offset);
                    std::memcpy(dst, vec->data() + in_block_offset, to_copy);
                    return {static_cast<ssize_t>(to_copy), false, {}};
                }

                auto flight_it = in_flight.find(block_index);
                if (flight_it != in_flight.end() &&
                    flight_it->second &&
                    flight_it->second->seek_epoch == caller_seek_epoch) {
                    flight = flight_it->second;
                    flight->foreground_waiters += 1;
                } else {
                    const CurlTransferPriority tp = resolveTransferPriority(priority, true);
                    launch_tp = tp;
                    const bool is_bg_flight = (tp == CurlTransferPriority::BackgroundPrefetch);
                    flight = std::make_shared<InFlightBlock>();
                    flight->expected_size = expected_block_len;
                    flight->buffer.resize(expected_block_len);
                    flight->foreground_waiters = 1;
                    flight->seek_epoch = caller_seek_epoch;
                    flight->is_background_prefetch = is_bg_flight;
                    in_flight[block_index] = flight;
                    to_launch.emplace_back(block_index, flight);

                    for (size_t k = 1; k < desired_blocks; ++k) {
                        if (disk_present[k]) break;
                        const size_t next_b = block_index + k;
                        if (next_b >= total_blocks) break;
                        if (blocks.count(next_b) > 0 || in_flight.count(next_b) > 0) break;

                        const int64_t next_off =
                            static_cast<int64_t>(static_cast<uint64_t>(next_b) * kBlockSize);
                        const size_t exp_next =
                            static_cast<size_t>(std::min<int64_t>(kBlockSize, total - next_off));
                        auto next_fl = std::make_shared<InFlightBlock>();
                        next_fl->expected_size = exp_next;
                        next_fl->buffer.resize(exp_next);
                        next_fl->seek_epoch = caller_seek_epoch;
                        next_fl->is_background_prefetch = is_bg_flight;
                        in_flight[next_b] = next_fl;
                        to_launch.emplace_back(next_b, std::move(next_fl));
                    }
                }
            }
            // Must invoke launchSpan outside `mu`: SpanExecution::start() acquires `core->mu`.
            if (!to_launch.empty()) {
                launchSpan(to_launch, caller_seek_epoch, launch_tp);
            }
        }

        // Progressive wait: unblock as soon as `[in_block_offset, in_block_offset + safe_wanted)` arrives.
        const size_t required_fill = in_block_offset + safe_wanted;
        {
            std::unique_lock<std::mutex> lock(mu);
            block_cv.wait(lock, [&]() {
                return flight->filled_bytes >= required_fill ||
                       flight->data != nullptr ||
                       flight->phase != BlockTransferPhase::Streaming ||
                       isCanceledOrClosed() ||
                       seek_epoch.load(std::memory_order_acquire) != caller_seek_epoch;
            });

            if (flight->foreground_waiters > 0) {
                --flight->foreground_waiters;
            }

            if (isCanceledOrClosed()) {
                return {-1, false, {StreamErrorKind::Canceled, 0, 0, "Canceled"}};
            }
            if (seek_epoch.load(std::memory_order_acquire) != caller_seek_epoch) {
                return {-1, false, {StreamErrorKind::PreemptedBySeek, 0, 0, "Preempted by seek"}};
            }

            if (flight->data) {
                const auto& vec = flight->data;
                if (in_block_offset >= vec->size()) {
                    return {0, true, {}};
                }
                const size_t to_copy = std::min(safe_wanted, vec->size() - in_block_offset);
                std::memcpy(dst, vec->data() + in_block_offset, to_copy);
                return {static_cast<ssize_t>(to_copy), false, {}};
            }

            if (flight->filled_bytes >= required_fill) {
                std::memcpy(dst, flight->buffer.data() + in_block_offset, safe_wanted);
                return {static_cast<ssize_t>(safe_wanted), false, {}};
            }

            switch (flight->phase) {
                case BlockTransferPhase::CompletedOk: {
                    if (flight->filled_bytes > in_block_offset) {
                        const size_t avail =
                            std::min(safe_wanted, flight->filled_bytes - in_block_offset);
                        std::memcpy(dst, flight->buffer.data() + in_block_offset, avail);
                        return {static_cast<ssize_t>(avail), false, {}};
                    }
                    return {-1, false,
                            flight->error.ok()
                                ? StreamErrorInfo{StreamErrorKind::NetworkError, 0, 0, "Empty completed block"}
                                : flight->error};
                }
                case BlockTransferPhase::PreemptedBySeek:
                    // Only report PreemptedBySeek when caller_seek_epoch actually changed (checked above).
                    continue;
                case BlockTransferPhase::Failed:
                    if (flight->is_background_prefetch &&
                        priority != StreamReadPriority::BackgroundPrefetch &&
                        intent != AcquisitionIntent::BackgroundPrefetch) {
                        auto cur_it = in_flight.find(block_index);
                        if (cur_it != in_flight.end() && cur_it->second == flight) {
                            in_flight.erase(cur_it);
                        }
                        continue;
                    }
                    [[fallthrough]];
                case BlockTransferPhase::Aborted:
                case BlockTransferPhase::Streaming: {
                    const StreamErrorInfo err =
                        !flight->error.ok()
                            ? flight->error
                            : (!last_error.ok()
                                   ? last_error
                                   : StreamErrorInfo{StreamErrorKind::NetworkError, 0, 0, "Stream transfer failed"});
                    return {-1, false, err};
                }
            }
        }
    }
}

// ===========================================================================
// HttpRangeStreamCache public wrapper methods
// ===========================================================================

HttpRangeStreamCache::HttpRangeStreamCache(
    std::vector<std::string> urls,
    std::vector<std::pair<std::string, std::string>> extra_headers,
    UrlRefreshCallback url_refresh_cb,
    NativeHttpClient& http_client,
    cache::DiskCache& disk_cache,
    AcquisitionIntent intent)
    : core_(std::make_shared<StreamCore>(
          std::move(urls),
          std::move(extra_headers),
          std::move(url_refresh_cb),
          http_client,
          disk_cache,
          intent)) {}

HttpRangeStreamCache::~HttpRangeStreamCache() {
    close();
}

void HttpRangeStreamCache::setUrlRefreshStatusCallback(UrlRefreshStatusCallback cb) {
    std::lock_guard<std::mutex> lock(core_->url_mu);
    core_->url_refresh_status_cb = std::move(cb);
}

bool HttpRangeStreamCache::isOfflineSyntheticUrl(const std::string& url) noexcept {
    const size_t prefix_len = std::strlen(kOfflineSyntheticUrlPrefix);
    return url.size() >= prefix_len &&
           std::memcmp(url.data(), kOfflineSyntheticUrlPrefix, prefix_len) == 0;
}

std::string HttpRangeStreamCache::primaryUrl() const {
    std::lock_guard<std::mutex> lock(core_->url_mu);
    if (core_->urls.empty()) return {};
    return core_->urls[core_->active_url_index % core_->urls.size()];
}

int64_t HttpRangeStreamCache::getSize() const noexcept {
    return core_->total_size.load(std::memory_order_acquire);
}

bool HttpRangeStreamCache::isCanceled() const noexcept {
    return core_->canceled.load(std::memory_order_acquire);
}

StreamErrorInfo HttpRangeStreamCache::lastError() const {
    std::lock_guard<std::mutex> lock(core_->mu);
    return core_->last_error;
}

void HttpRangeStreamCache::cancel() noexcept {
    core_->canceled.store(true, std::memory_order_release);
    core_->seek_epoch.fetch_add(1, std::memory_order_acq_rel);
    core_->cancelAllActiveTransfers();
    if (!core_->stream_key.empty()) {
        NativeTrafficController::instance().cancelByTagPrefix("stream:" + core_->stream_key);
    } else {
        NativeTrafficController::instance().notifyAllWaiters();
    }
    std::lock_guard<std::mutex> lock(core_->mu);
    for (auto& [b_idx, fl] : core_->in_flight) {
        (void)b_idx;
        if (fl && fl->phase == BlockTransferPhase::Streaming) {
            fl->error = {StreamErrorKind::Canceled, 0, 0, "Canceled"};
            fl->phase = BlockTransferPhase::Aborted;
        }
    }
    core_->in_flight.clear();
    core_->block_cv.notify_all();
}

void HttpRangeStreamCache::onSeek() noexcept {
    core_->seek_epoch.fetch_add(1, std::memory_order_acq_rel);
    core_->seek_boost_pending.store(true, std::memory_order_release);
    core_->cancelAllActiveTransfers();
    if (!core_->stream_key.empty()) {
        NativeTrafficController::instance().cancelByTagPrefix("stream:" + core_->stream_key);
    } else {
        NativeTrafficController::instance().notifyAllWaiters();
    }
    std::lock_guard<std::mutex> lock(core_->mu);
    for (auto& [b_idx, fl] : core_->in_flight) {
        (void)b_idx;
        if (fl && fl->phase == BlockTransferPhase::Streaming) {
            fl->error = {StreamErrorKind::PreemptedBySeek, 0, 0, "Preempted by seek"};
            fl->phase = BlockTransferPhase::PreemptedBySeek;
        }
    }
    core_->in_flight.clear();
    core_->block_cv.notify_all();
}

void HttpRangeStreamCache::preemptPrefetch() noexcept {
    onSeek();
}

void HttpRangeStreamCache::setSeekScanMode(bool enabled) noexcept {
    core_->seek_scan_mode.store(enabled, std::memory_order_release);
}

void HttpRangeStreamCache::startBackgroundCompletion() {
    if (core_->isCanceledOrClosed() ||
        core_->stream_key.empty() ||
        !NativeTrafficController::instance().isOnline() ||
        !NativeHttpClient::hasActiveNetworkRoute()) {
        return;
    }
    const std::string primary = primaryUrl();
    if (primary.empty() || isOfflineSyntheticUrl(primary)) {
        return;
    }
    if (core_->bg_completion_started.exchange(true, std::memory_order_acq_rel)) {
        return;
    }

    std::weak_ptr<StreamCore> weak_core = core_;
    std::lock_guard<std::mutex> lock(core_->mu);
    if (core_->isCanceledOrClosed() || core_->bg_completion_thread.joinable()) {
        return;
    }
    core_->bg_completion_thread = std::thread([weak_core]() {
        uint8_t scratch = 0;
        size_t next_block = 0;
        for (;;) {
            auto core = weak_core.lock();
            if (!core || core->isCanceledOrClosed()) {
                return;
            }
            if (!NativeTrafficController::instance().isOnline() ||
                !NativeHttpClient::hasActiveNetworkRoute()) {
                return;
            }

            const int64_t total = core->total_size.load(std::memory_order_acquire);
            if (total <= 0) {
                return;
            }
            const size_t total_blocks =
                static_cast<size_t>((static_cast<uint64_t>(total) + kBlockSize - 1) / kBlockSize);
            while (next_block < total_blocks) {
                const int64_t b_off =
                    static_cast<int64_t>(static_cast<uint64_t>(next_block) * kBlockSize);
                const size_t exp_len =
                    static_cast<size_t>(std::min<int64_t>(kBlockSize, total - b_off));
                if (!core->disk_cache.hasStreamBlock(core->stream_key, next_block, exp_len)) {
                    break;
                }
                ++next_block;
            }
            if (next_block >= total_blocks) {
                if (core->disk_cache.isStreamComplete(core->stream_key, kBlockSize)) {
                    RSC_LOGI("Background stream completion finished key=%s (%zu blocks)",
                             core->stream_key.c_str(),
                             total_blocks);
                    return;
                }
                next_block = 0;
                continue;
            }

            // Yield immediately whenever foreground audio or seek scans are waiting.
            bool should_yield = core->seek_scan_mode.load(std::memory_order_acquire);
            if (!should_yield) {
                std::lock_guard<std::mutex> lk(core->mu);
                for (const auto& [b_idx, fl] : core->in_flight) {
                    (void)b_idx;
                    if (fl && fl->foreground_waiters > 0) {
                        should_yield = true;
                        break;
                    }
                }
            }
            if (should_yield) {
                std::unique_lock<std::mutex> lk(core->mu);
                core->block_cv.wait_for(lk, std::chrono::milliseconds(40), [&]() {
                    return core->isCanceledOrClosed();
                });
                continue;
            }

            const int64_t block_off =
                static_cast<int64_t>(static_cast<uint64_t>(next_block) * kBlockSize);
            const size_t exp_block =
                static_cast<size_t>(std::min<int64_t>(kBlockSize, total - block_off));
            if (core->disk_cache.hasStreamBlock(core->stream_key, next_block, exp_block)) {
                ++next_block;
                continue;
            }

            const uint64_t read_epoch = core->seek_epoch.load(std::memory_order_acquire);
            const StreamReadResult res = core->readFromBlock(
                next_block,
                0,
                &scratch,
                1,
                read_epoch,
                StreamReadPriority::BackgroundPrefetch);
            if (res.bytes_read > 0 || res.eof) {
                ++next_block;
                continue;
            }
            if (res.error.kind == StreamErrorKind::PreemptedBySeek) {
                std::unique_lock<std::mutex> lk(core->mu);
                core->block_cv.wait_for(lk, std::chrono::milliseconds(50), [&]() {
                    return core->isCanceledOrClosed();
                });
                continue;
            }
            return;
        }
    });
}

void HttpRangeStreamCache::close() noexcept {
    core_->closed.store(true, std::memory_order_release);
    core_->canceled.store(true, std::memory_order_release);
    core_->seek_epoch.fetch_add(1, std::memory_order_acq_rel);
    core_->cancelAllActiveTransfers();
    if (!core_->stream_key.empty()) {
        NativeTrafficController::instance().cancelByTagPrefix("stream:" + core_->stream_key);
    } else {
        NativeTrafficController::instance().notifyAllWaiters();
    }

    std::thread bg_to_join;
    {
        std::unique_lock<std::mutex> lock(core_->mu);
        for (auto& [b_idx, fl] : core_->in_flight) {
            (void)b_idx;
            if (fl && fl->phase == BlockTransferPhase::Streaming) {
                fl->error = {StreamErrorKind::Canceled, 0, 0, "Closed"};
                fl->phase = BlockTransferPhase::Aborted;
            }
        }
        core_->in_flight.clear();
        core_->block_cv.notify_all();
        if (core_->bg_completion_thread.joinable()) {
            bg_to_join = std::move(core_->bg_completion_thread);
        }
    }

    if (bg_to_join.joinable() &&
        bg_to_join.get_id() != std::this_thread::get_id()) {
        bg_to_join.join();
    }

    {
        std::unique_lock<std::mutex> lock(core_->mu);
        core_->disk_cv.wait(lock, [this]() {
            return core_->pending_disk_writes.load(std::memory_order_acquire) == 0;
        });

        core_->blocks.clear();
        core_->lru_order.clear();
        core_->lru_map.clear();
    }
}

StreamErrorInfo HttpRangeStreamCache::openWithStatus() {
    if (core_->isCanceledOrClosed()) {
        return {StreamErrorKind::Canceled, 0, 0, "Stream canceled or closed"};
    }

    {
        std::lock_guard<std::mutex> lock(core_->url_mu);
        if (core_->urls.empty() && !core_->url_refresh_cb && !core_->url_refresh_status_cb) {
            StreamErrorInfo err{StreamErrorKind::InvalidArgument, 0, 0, "No CDN URLs or refresh callback"};
            RSC_LOGE("open() failed: %s", err.message.c_str());
            std::lock_guard<std::mutex> mlock(core_->mu);
            core_->recordLastErrorLocked(err);
            return err;
        }
    }

    // 1. Fast path: check persistent DiskCache for stream metadata + Block 0
    if (!core_->stream_key.empty()) {
        const int64_t disk_total = core_->disk_cache.readStreamTotalSize(core_->stream_key);
        if (disk_total > 0) {
            const size_t expected_blk0 =
                static_cast<size_t>(std::min<int64_t>(kBlockSize, disk_total));
            auto blk0 = core_->disk_cache.readStreamBlock(core_->stream_key, 0, expected_blk0);
            if (blk0) {
                core_->total_size.store(disk_total, std::memory_order_release);
                const size_t total_blocks = static_cast<size_t>(
                    (static_cast<uint64_t>(disk_total) + kBlockSize - 1) / kBlockSize);
                const size_t header_limit = std::min(total_blocks, kPinnedHeaderBlocks);
                size_t loaded_header_blocks = 1;
                {
                    std::lock_guard<std::mutex> lock(core_->mu);
                    core_->insertBlockLocked(0, std::move(blk0));
                }
                for (size_t b = 1; b < header_limit; ++b) {
                    const int64_t b_off = static_cast<int64_t>(b * kBlockSize);
                    const size_t exp_b =
                        static_cast<size_t>(std::min<int64_t>(kBlockSize, disk_total - b_off));
                    auto blk_b = core_->disk_cache.readStreamBlock(core_->stream_key, b, exp_b);
                    if (!blk_b) break;
                    std::lock_guard<std::mutex> lock(core_->mu);
                    core_->insertBlockLocked(b, std::move(blk_b));
                    ++loaded_header_blocks;
                }
                RSC_LOGI("Opened range stream from DiskCache HIT total_size=%lld bytes (%zu header blocks warm, key=%s)",
                         static_cast<long long>(disk_total),
                         loaded_header_blocks,
                         core_->stream_key.c_str());
                return {};
            }
        }
    }

    // 2. Async network path via shared CurlMultiReactor: request Block 0..3 span cleanly.
    const uint64_t epoch = core_->seek_epoch.load(std::memory_order_acquire);
    const CurlTransferPriority prio =
        core_->resolveTransferPriority(StreamReadPriority::Auto, false);
    const bool is_bg_flight = (prio == CurlTransferPriority::BackgroundPrefetch);
    auto flight0 = std::make_shared<InFlightBlock>();
    flight0->expected_size = kBlockSize;
    flight0->buffer.resize(kBlockSize);
    flight0->foreground_waiters = 1;
    flight0->seek_epoch = epoch;
    flight0->is_background_prefetch = is_bg_flight;

    std::vector<std::pair<size_t, std::shared_ptr<InFlightBlock>>> span_flights;
    {
        std::lock_guard<std::mutex> lock(core_->mu);
        if (core_->isCanceledOrClosed()) {
            return {StreamErrorKind::Canceled, 0, 0, "Canceled"};
        }
        core_->in_flight[0] = flight0;
        span_flights.emplace_back(0, flight0);
        for (size_t b = 1; b < kNormalSpanBlocks; ++b) {
            auto fl = std::make_shared<InFlightBlock>();
            fl->expected_size = kBlockSize;
            fl->buffer.resize(kBlockSize);
            fl->seek_epoch = epoch;
            fl->is_background_prefetch = is_bg_flight;
            core_->in_flight[b] = fl;
            span_flights.emplace_back(b, std::move(fl));
        }
    }

    auto span_settled = std::make_shared<std::atomic<bool>>(false);
    core_->launchSpan(span_flights, epoch, prio, span_settled);

    {
        std::unique_lock<std::mutex> lock(core_->mu);
        core_->block_cv.wait(lock, [&]() {
            const bool has_size = core_->total_size.load(std::memory_order_acquire) > 0;
            const bool fl0_ready =
                (flight0->filled_bytes > 0 || flight0->data != nullptr ||
                 flight0->phase == BlockTransferPhase::CompletedOk);
            const bool fl0_errored =
                (flight0->phase == BlockTransferPhase::Failed ||
                 flight0->phase == BlockTransferPhase::Aborted ||
                 flight0->phase == BlockTransferPhase::PreemptedBySeek);
            return (has_size && fl0_ready) ||
                   fl0_errored ||
                   span_settled->load(std::memory_order_acquire) ||
                   core_->isCanceledOrClosed() ||
                   core_->seek_epoch.load(std::memory_order_acquire) != epoch;
        });
        if (flight0->foreground_waiters > 0) {
            --flight0->foreground_waiters;
        }

        if (core_->isCanceledOrClosed()) {
            return {StreamErrorKind::Canceled, 0, 0, "Canceled"};
        }
        if (core_->seek_epoch.load(std::memory_order_acquire) != epoch) {
            return {StreamErrorKind::PreemptedBySeek, 0, 0, "Preempted by seek"};
        }

        const int64_t discovered_total = core_->total_size.load(std::memory_order_acquire);
        const bool open_ok =
            discovered_total > 0 &&
            (flight0->filled_bytes > 0 ||
             flight0->data != nullptr ||
             flight0->phase == BlockTransferPhase::CompletedOk);
        if (open_ok) {
            RSC_LOGI("Opened range stream progressively total_size=%lld bytes (key=%s)",
                     static_cast<long long>(discovered_total),
                     core_->stream_key.c_str());
            return {};
        }

        const StreamErrorInfo err =
            !flight0->error.ok()
                ? flight0->error
                : (!core_->last_error.ok()
                       ? core_->last_error
                       : StreamErrorInfo{StreamErrorKind::NetworkError, 0, 0, "Stream open failed"});
        core_->recordLastErrorLocked(err);
        return err;
    }
}

bool HttpRangeStreamCache::open() {
    return openWithStatus().ok();
}

StreamReadResult HttpRangeStreamCache::readAtResult(
    int64_t offset,
    void* buffer,
    size_t size,
    StreamReadPriority priority) {
    if (core_->isCanceledOrClosed()) {
        return {-1, false, {StreamErrorKind::Canceled, 0, 0, "Canceled"}};
    }
    if (offset < 0 || buffer == nullptr) {
        return {-1, false, {StreamErrorKind::InvalidArgument, 0, 0, "Invalid offset or buffer"}};
    }

    const int64_t total = core_->total_size.load(std::memory_order_acquire);
    if (total <= 0) {
        std::lock_guard<std::mutex> lock(core_->mu);
        return {-1, false,
                core_->last_error.ok()
                    ? StreamErrorInfo{StreamErrorKind::InvalidArgument, 0, 0, "Stream not opened"}
                    : core_->last_error};
    }
    if (offset >= total) {
        return {0, true, {}};
    }
    if (size == 0) {
        return {0, false, {}};
    }

    const uint64_t caller_epoch = core_->seek_epoch.load(std::memory_order_acquire);
    const uint64_t remaining_u64 = static_cast<uint64_t>(total - offset);
    const size_t target_bytes = static_cast<size_t>(std::min<uint64_t>(size, remaining_u64));

    auto* dst = static_cast<uint8_t*>(buffer);
    size_t copied = 0;
    int64_t cursor = offset;

    while (copied < target_bytes) {
        if (core_->isCanceledOrClosed()) {
            return {-1, false, {StreamErrorKind::Canceled, 0, 0, "Canceled"}};
        }
        if (core_->seek_epoch.load(std::memory_order_acquire) != caller_epoch) {
            return {-1, false, {StreamErrorKind::PreemptedBySeek, 0, 0, "Preempted by seek"}};
        }

        const size_t block_index = static_cast<size_t>(static_cast<uint64_t>(cursor) / kBlockSize);
        const size_t in_block_offset = static_cast<size_t>(static_cast<uint64_t>(cursor) % kBlockSize);
        const int64_t block_start_byte =
            static_cast<int64_t>(static_cast<uint64_t>(block_index) * kBlockSize);
        if (block_start_byte >= total) {
            break;
        }
        const size_t expected_block_len =
            static_cast<size_t>(std::min<int64_t>(kBlockSize, total - block_start_byte));
        if (in_block_offset >= expected_block_len) {
            break;
        }

        const size_t avail_in_block = expected_block_len - in_block_offset;
        const size_t wanted_from_block = std::min(target_bytes - copied, avail_in_block);

        const StreamReadResult part = core_->readFromBlock(
            block_index,
            in_block_offset,
            dst + copied,
            wanted_from_block,
            caller_epoch,
            priority);

        if (part.bytes_read <= 0) {
            if (core_->isCanceledOrClosed()) {
                return {-1, false, {StreamErrorKind::Canceled, 0, 0, "Canceled"}};
            }
            if (core_->seek_epoch.load(std::memory_order_acquire) != caller_epoch) {
                return {-1, false, {StreamErrorKind::PreemptedBySeek, 0, 0, "Preempted by seek"}};
            }
            if (copied > 0) {
                return {static_cast<ssize_t>(copied), false, {}};
            }
            if (part.eof) {
                return {0, true, {}};
            }
            return {-1, false, part.error};
        }

        copied += static_cast<size_t>(part.bytes_read);
        cursor += static_cast<int64_t>(part.bytes_read);
    }

    return {static_cast<ssize_t>(copied), false, {}};
}

ssize_t HttpRangeStreamCache::readAt(int64_t offset, void* buffer, size_t size) {
    const StreamReadResult res = readAtResult(offset, buffer, size, StreamReadPriority::Auto);
    return res.bytes_read;
}

} // namespace spotify::network
