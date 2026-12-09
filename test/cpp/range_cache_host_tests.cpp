#include "network/HttpRangeStreamCache.h"
#include "network/CurlMultiReactor.h"
#include "network/NativeHttpClient.h"
#include "network/NativeTrafficController.h"

#include <algorithm>
#include <atomic>
#include <chrono>
#include <condition_variable>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <deque>
#include <filesystem>
#include <future>
#include <iostream>
#include <memory>
#include <mutex>
#include <string>
#include <thread>
#include <unordered_set>
#include <vector>

#include <unistd.h>

#define TEST_CHECK(cond)                                                     \
    do {                                                                     \
        if (!(cond)) {                                                       \
            std::fprintf(stderr, "TEST_CHECK FAILED at %s:%d: %s\n",         \
                         __FILE__, __LINE__, #cond);                         \
            std::abort();                                                    \
        }                                                                    \
    } while (0)

namespace spotify::network {

namespace {
std::atomic<bool> g_mock_online{true};
std::vector<uint8_t> g_mock_payload;
std::atomic<bool> g_block_first_transfer{false};
std::mutex g_block_gate_mu;
std::condition_variable g_block_gate_cv;
bool g_block_gate_open = false;

void initMockPayload(size_t size) {
    g_mock_payload.resize(size);
    for (size_t i = 0; i < size; ++i) {
        g_mock_payload[i] = static_cast<uint8_t>((i * 131U + 17U) & 0xFFU);
    }
}
}  // namespace

AuthSessionStore& AuthSessionStore::instance() {
    static AuthSessionStore inst;
    return inst;
}

SharedPriorityPool::SharedPriorityPool(size_t worker_count) {
    const size_t n = std::max<size_t>(1, worker_count);
    workers_.reserve(n);
    for (size_t i = 0; i < n; ++i) {
        workers_.emplace_back(&SharedPriorityPool::workerLoop, this);
    }
}

SharedPriorityPool::~SharedPriorityPool() { shutdown(); }

bool SharedPriorityPool::submit(CurlTransferPriority priority, std::function<void()> task) {
    if (!task) return false;
    std::lock_guard<std::mutex> lock(mutex_);
    if (stopping_) return false;
    queue_.push_back(TaskItem{priority, next_seq_++, std::move(task)});
    cv_.notify_one();
    return true;
}

void SharedPriorityPool::shutdown() noexcept {
    {
        std::lock_guard<std::mutex> lock(mutex_);
        if (stopping_) return;
        stopping_ = true;
        queue_.clear();
    }
    cv_.notify_all();
    for (auto& w : workers_) {
        if (w.joinable()) w.join();
    }
    workers_.clear();
}

void SharedPriorityPool::workerLoop() {
    while (true) {
        std::function<void()> fn;
        {
            std::unique_lock<std::mutex> lock(mutex_);
            cv_.wait(lock, [this]() { return stopping_ || !queue_.empty(); });
            if (stopping_ && queue_.empty()) return;
            auto best_it = std::min_element(
                queue_.begin(), queue_.end(),
                [](const TaskItem& a, const TaskItem& b) {
                    if (a.priority != b.priority) {
                        return static_cast<uint8_t>(a.priority) <
                               static_cast<uint8_t>(b.priority);
                    }
                    return a.sequence < b.sequence;
                });
            fn = std::move(best_it->fn);
            queue_.erase(best_it);
        }
        if (fn) fn();
    }
}

struct CurlMultiReactor::Impl {
    std::mutex mu;
    std::condition_variable cv;
    std::deque<std::pair<uint64_t, AsyncTransferRequest>> queue;
    std::unordered_set<uint64_t> canceled_ids;
    uint64_t next_id{1};
    bool stopping{false};
    std::thread worker;

    Impl() {
        worker = std::thread([this]() { loop(); });
    }

    ~Impl() { shutdown(); }

    void shutdown() noexcept {
        {
            std::lock_guard<std::mutex> lk(mu);
            if (stopping) return;
            stopping = true;
            queue.clear();
        }
        cv.notify_all();
        if (worker.joinable()) worker.join();
    }

    uint64_t submit(AsyncTransferRequest req) {
        std::lock_guard<std::mutex> lk(mu);
        if (stopping) return 0;
        const uint64_t id = next_id++;
        queue.emplace_back(id, std::move(req));
        cv.notify_one();
        return id;
    }

    void cancel(uint64_t id) noexcept {
        std::lock_guard<std::mutex> lk(mu);
        canceled_ids.insert(id);
        g_block_gate_cv.notify_all();
        cv.notify_all();
    }

    bool isCanceledLocked(uint64_t id) const {
        return stopping || canceled_ids.count(id) > 0;
    }

    void loop() {
        while (true) {
            std::pair<uint64_t, AsyncTransferRequest> item;
            bool canceled = false;
            {
                std::unique_lock<std::mutex> lk(mu);
                cv.wait(lk, [this]() { return stopping || !queue.empty(); });
                if (stopping && queue.empty()) return;
                item = std::move(queue.front());
                queue.pop_front();
                canceled = isCanceledLocked(item.first);
            }

            if (g_block_first_transfer.exchange(false, std::memory_order_acq_rel)) {
                std::unique_lock<std::mutex> glk(g_block_gate_mu);
                g_block_gate_cv.wait(glk, [&]() {
                    std::lock_guard<std::mutex> lk(mu);
                    return g_block_gate_open || isCanceledLocked(item.first) ||
                           (item.second.cancel_pred && item.second.cancel_pred());
                });
            }

            const bool cancelled_now = canceled ||
                [&]() {
                    std::lock_guard<std::mutex> lk(mu);
                    return isCanceledLocked(item.first);
                }() ||
                (item.second.cancel_pred && item.second.cancel_pred());

            AsyncTransferResult res;
            res.transfer_id = item.first;
            res.effective_url = item.second.url;
            if (cancelled_now) {
                res.error_kind = AsyncTransferErrorKind::Canceled;
                res.error_message = "Canceled";
                if (item.second.on_complete) item.second.on_complete(res);
                continue;
            }
            if (!g_mock_online.load(std::memory_order_acquire)) {
                res.error_kind = AsyncTransferErrorKind::Offline;
                res.error_message = "Offline";
                if (item.second.on_complete) item.second.on_complete(res);
                continue;
            }

            const int64_t total = static_cast<int64_t>(g_mock_payload.size());
            const int64_t start = std::max<int64_t>(0, item.second.range_offset);
            const size_t avail =
                (start < total) ? static_cast<size_t>(total - start) : 0;
            const size_t to_send = (item.second.range_length > 0)
                ? std::min(avail, item.second.range_length)
                : avail;

            size_t sent = 0;
            bool aborted = false;
            while (sent < to_send) {
                {
                    std::lock_guard<std::mutex> lk(mu);
                    if (isCanceledLocked(item.first)) {
                        aborted = true;
                        break;
                    }
                }
                if (item.second.cancel_pred && item.second.cancel_pred()) {
                    aborted = true;
                    break;
                }
                const size_t chunk = std::min<size_t>(16384, to_send - sent);
                if (item.second.on_chunk) {
                    if (!item.second.on_chunk(
                            g_mock_payload.data() + start + sent, chunk, total)) {
                        aborted = true;
                        break;
                    }
                }
                sent += chunk;
            }

            if (aborted) {
                res.error_kind = AsyncTransferErrorKind::Canceled;
                res.error_message = "Aborted";
            } else {
                res.error_kind = AsyncTransferErrorKind::None;
                res.http_status = 206;
                res.total_resource_size = total;
                res.bytes_delivered = static_cast<int64_t>(sent);
            }
            if (item.second.on_complete) {
                item.second.on_complete(res);
            }
        }
    }
};

CurlMultiReactor::CurlMultiReactor(NativeTrafficController&)
    : impl_(std::make_unique<Impl>()) {}
CurlMultiReactor::~CurlMultiReactor() = default;
uint64_t CurlMultiReactor::submit(AsyncTransferRequest request) {
    return impl_ ? impl_->submit(std::move(request)) : 0;
}
void CurlMultiReactor::cancel(uint64_t transfer_id) noexcept {
    if (impl_) impl_->cancel(transfer_id);
}
void CurlMultiReactor::shutdown() noexcept {
    if (impl_) impl_->shutdown();
}
size_t CurlMultiReactor::pendingCount() const noexcept { return 0; }
size_t CurlMultiReactor::activeCount() const noexcept { return 0; }

NativeHttpClient::NativeHttpClient(AuthSessionStore& auth_store)
    : auth_store_(auth_store) {}
NativeHttpClient& NativeHttpClient::defaultInstance() {
    static NativeHttpClient inst(AuthSessionStore::instance());
    return inst;
}
CurlMultiReactor& NativeHttpClient::asyncReactor() const {
    static CurlMultiReactor reactor;
    return reactor;
}
SharedPriorityPool& NativeHttpClient::priorityPool() const {
    static SharedPriorityPool pool(2);
    return pool;
}
bool NativeHttpClient::hasActiveNetworkRoute() noexcept {
    return g_mock_online.load(std::memory_order_acquire);
}

void TrafficPermit::complete(TransferOutcome) noexcept { release(); }
void TrafficPermit::release() noexcept {
    controller_ = nullptr;
    state_ = PermitLifecycleState::ReleasedSlot;
}

NativeTrafficController& NativeTrafficController::instance() {
    static NativeTrafficController inst([]() {
        return g_mock_online.load(std::memory_order_acquire);
    });
    return inst;
}
NativeTrafficController::NativeTrafficController() = default;
NativeTrafficController::NativeTrafficController(RouteProbeFn fn)
    : route_probe_fn_(std::move(fn)) {
    quality_.store(NetworkQuality::Fast, std::memory_order_release);
}
NativeTrafficController::~NativeTrafficController() {
    lifecycle_.store(ControllerLifecycle::ShuttingDown, std::memory_order_release);
    cv_.notify_all();
}
TrafficPermit NativeTrafficController::acquirePermit(RequestPriority,
                                                     OfflinePolicy,
                                                     std::string,
                                                     const std::atomic<bool>*,
                                                     const CancelPredicate&) {
    return {};
}
bool NativeTrafficController::waitForOnline(const std::atomic<bool>*,
                                            const CancelPredicate&) {
    return g_mock_online.load(std::memory_order_acquire);
}
void NativeTrafficController::cancelByTagPrefix(std::string_view) noexcept {
    cv_.notify_all();
}
void NativeTrafficController::notifyAllWaiters() noexcept { cv_.notify_all(); }
RouteStatus NativeTrafficController::refreshRouteState() noexcept {
    return g_mock_online.load(std::memory_order_acquire)
        ? RouteStatus::Online
        : RouteStatus::Offline;
}
void NativeTrafficController::releaseSlot(RequestPriority,
                                          std::chrono::steady_clock::time_point,
                                          PermitLifecycleState) noexcept {}

}  // namespace spotify::network

namespace {

using namespace spotify::network;
using namespace spotify::cache;

struct TempCacheDir {
    std::string path;
    TempCacheDir() {
        char tmpl[] = "/tmp/musify_range_test_XXXXXX";
        char* dir = ::mkdtemp(tmpl);
        TEST_CHECK(dir != nullptr);
        path = dir;
    }
    ~TempCacheDir() {
        std::error_code ec;
        std::filesystem::remove_all(path, ec);
    }
};

void test_read_past_initial_span_and_concurrent_bg_cancel_close() {
    initMockPayload(512 * 1024);  // 8 blocks of 64 KiB
    TempCacheDir tmp;
    DiskCache disk_cache;
    disk_cache.setBaseCacheDir(tmp.path);

    // 1. Open Block 0..3 span, then read Block 4 (256 KiB) and Block 7 (448 KiB)
    //    Reproduces the exact readFromBlock -> launchSpan(core->mu) self-deadlock regression.
    {
        auto cache = std::make_shared<HttpRangeStreamCache>(
            std::vector<std::string>{"https://cdn.example.com/audio/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa?token=1"},
            std::vector<std::pair<std::string, std::string>>{},
            nullptr,
            NativeHttpClient::defaultInstance(),
            disk_cache,
            AcquisitionIntent::InteractivePlayback);

        auto fut = std::async(std::launch::async, [&]() {
            const StreamErrorInfo open_err = cache->openWithStatus();
            TEST_CHECK(open_err.ok());
            TEST_CHECK(cache->getSize() == static_cast<int64_t>(g_mock_payload.size()));

            // Read inside Block 0 (head/open span)
            std::vector<uint8_t> buf(4096);
            StreamReadResult r0 = cache->readAtResult(0, buf.data(), buf.size());
            TEST_CHECK(r0.bytes_read == static_cast<ssize_t>(buf.size()));
            TEST_CHECK(std::memcmp(buf.data(), g_mock_payload.data(), buf.size()) == 0);

            // Read Block 4 (256 KiB) - NOT covered by initial openWithStatus span!
            StreamReadResult r4 = cache->readAtResult(256 * 1024, buf.data(), buf.size());
            TEST_CHECK(r4.bytes_read == static_cast<ssize_t>(buf.size()));
            TEST_CHECK(std::memcmp(buf.data(), g_mock_payload.data() + 256 * 1024, buf.size()) == 0);

            // Read tail in Block 7 (last block / Vorbis EOF seek simulation)
            const int64_t tail_off = 512 * 1024 - 1024;
            StreamReadResult r7 = cache->readAtResult(tail_off, buf.data(), 1024);
            TEST_CHECK(r7.bytes_read == 1024);
            TEST_CHECK(std::memcmp(buf.data(), g_mock_payload.data() + tail_off, 1024) == 0);

            cache->close();
        });
        TEST_CHECK(fut.wait_for(std::chrono::seconds(5)) == std::future_status::ready);
        fut.get();
    }

    // 2. Concurrent background completion + foreground read + rapid cancel()/close() on track switch
    for (int iter = 0; iter < 5; ++iter) {
        const std::string fid = "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb" + std::to_string(iter);
        auto cache = std::make_shared<HttpRangeStreamCache>(
            std::vector<std::string>{"https://cdn.example.com/audio/" + fid + "?token=2"},
            std::vector<std::pair<std::string, std::string>>{},
            nullptr,
            NativeHttpClient::defaultInstance(),
            disk_cache,
            AcquisitionIntent::InteractivePlayback);

        auto fut = std::async(std::launch::async, [&]() {
            TEST_CHECK(cache->openWithStatus().ok());
            cache->startBackgroundCompletion();

            // Block the next span in CurlMultiReactor briefly, read Block 4 in another thread,
            // and cancel/close concurrently (simulating instant track switch during buffering).
            {
                std::lock_guard<std::mutex> glk(g_block_gate_mu);
                g_block_gate_open = false;
            }
            g_block_first_transfer.store(true, std::memory_order_release);

            std::thread reader([&]() {
                std::vector<uint8_t> b(4096);
                (void)cache->readAtResult(256 * 1024, b.data(), b.size());
            });
            std::this_thread::sleep_for(std::chrono::milliseconds(15));
            cache->cancel();
            cache->close();
            if (reader.joinable()) reader.join();
            {
                std::lock_guard<std::mutex> glk(g_block_gate_mu);
                g_block_gate_open = true;
            }
            g_block_gate_cv.notify_all();
        });
        TEST_CHECK(fut.wait_for(std::chrono::seconds(5)) == std::future_status::ready);
        fut.get();
    }

    std::cout << "[PASS] test_read_past_initial_span_and_concurrent_bg_cancel_close\n";
}

}  // namespace

int main() {
    test_read_past_initial_span_and_concurrent_bg_cancel_close();
    std::cout << "[ALL_RANGE_CACHE_HOST_TESTS_PASSED]\n";
    return 0;
}
