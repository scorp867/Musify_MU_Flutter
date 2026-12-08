#include "HeadFileManager.h"

#include "../network/CurlMultiReactor.h"
#include "../network/NativeLog.h"

#include <algorithm>
#include <cerrno>
#include <chrono>
#include <condition_variable>
#include <cstdio>
#include <cstring>
#include <fcntl.h>
#include <mutex>
#include <sys/stat.h>
#include <unistd.h>
#include <unordered_map>
#include <vector>

#define HF_LOG_TAG "MusifyHeadFile"
#define HF_LOGI(...) \
    ::spotify::network::native_log_print(ANDROID_LOG_INFO, HF_LOG_TAG, "[HEAD-FILE] ", __VA_ARGS__)
#define HF_LOGW(...) \
    ::spotify::network::native_log_print(ANDROID_LOG_WARN, HF_LOG_TAG, "[HEAD-FILE] ", __VA_ARGS__)
#define HF_LOGE(...) \
    ::spotify::network::native_log_print(ANDROID_LOG_ERROR, HF_LOG_TAG, "[HEAD-FILE] ", __VA_ARGS__)

namespace spotify::content_delivery {

namespace {

constexpr const char* kHeadCdnBase = "https://heads-fa-tls13.spotifycdn.com/head/";
constexpr off_t kMinHeadFileSize = 512;
constexpr int64_t kInitialReadyBytes = 4096;
constexpr auto kReadyWaitTimeout = std::chrono::milliseconds(1500);

/// Deterministic state machine for an in-flight Chunk 0 Ogg head download.
enum class HeadDownloadPhase : uint8_t {
    Connecting = 0,
    StreamingHeaderReady = 1, // >= 4 KiB flushed to disk; decoder can open immediately
    Completed = 2,            // Full head file fsynced and atomically renamed
    Failed = 3,               // Network, cancel, or I/O failure
};

void ensureParentDirectories(const std::string& file_path) {
    const size_t last_slash = file_path.find_last_of('/');
    if (last_slash == std::string::npos || last_slash == 0) return;

    const std::string dir = file_path.substr(0, last_slash);
    std::string current;
    current.reserve(dir.size());
    for (size_t i = 0; i < dir.size(); ++i) {
        current.push_back(dir[i]);
        if (dir[i] == '/' || i + 1 == dir.size()) {
            if (!current.empty() && current != "/") {
                (void)::mkdir(current.c_str(), 0755);
            }
        }
    }
}

std::string normalizeTargetPath(const std::string& path) {
    if (path.size() > 5 && path.compare(path.size() - 5, 5, ".part") == 0) {
        return path.substr(0, path.size() - 5);
    }
    return path;
}

bool writeAllWithEintr(int fd, const uint8_t* data, size_t len) noexcept {
    size_t offset = 0;
    while (offset < len) {
        const ssize_t n = ::write(fd, data + offset, len - offset);
        if (n < 0) {
            if (errno == EINTR) continue;
            return false;
        }
        if (n == 0) {
            return false;
        }
        offset += static_cast<size_t>(n);
    }
    return true;
}

bool fsyncWithEintr(int fd) noexcept {
    while (::fsync(fd) != 0) {
        if (errno == EINTR) continue;
        return false;
    }
    return true;
}

struct InFlightHeadState {
    std::mutex mutex;
    std::condition_variable cv;
    HeadDownloadPhase phase{HeadDownloadPhase::Connecting};
    int64_t written_bytes{0};
    std::atomic<uint32_t> active_waiters{0};
    std::atomic<bool> canceled{false};
    std::atomic<uint64_t> transfer_id{0};
    uint64_t part_gen{0};
    network::NativeHttpClient* http_client{nullptr};
    cache::DiskCache* disk_cache{nullptr};
    int part_fd{-1};
    bool write_error{false};
};

std::mutex& registryMutex() {
    static std::mutex m;
    return m;
}

std::unordered_map<std::string, std::shared_ptr<InFlightHeadState>>& activeDownloadsById() {
    static std::unordered_map<std::string, std::shared_ptr<InFlightHeadState>> map;
    return map;
}

std::unordered_map<std::string, std::shared_ptr<InFlightHeadState>>& activeDownloadsByPath() {
    static std::unordered_map<std::string, std::shared_ptr<InFlightHeadState>> map;
    return map;
}

std::unordered_map<std::string, uint64_t>& activePartGenByPath() {
    static std::unordered_map<std::string, uint64_t> map;
    return map;
}

uint64_t nextPartGenerationLocked() {
    static uint64_t seq = 1;
    return seq++;
}

void unregisterDownload(const std::string& file_id_hex,
                        const std::string& norm_target,
                        const std::shared_ptr<InFlightHeadState>& state,
                        const std::string& unlink_part_path = {}) {
    std::lock_guard<std::mutex> reg_lk(registryMutex());
    auto id_it = activeDownloadsById().find(file_id_hex);
    if (id_it != activeDownloadsById().end() && id_it->second == state) {
        activeDownloadsById().erase(id_it);
    }
    for (auto it = activeDownloadsByPath().begin(); it != activeDownloadsByPath().end();) {
        if (it->second == state) {
            it = activeDownloadsByPath().erase(it);
        } else {
            ++it;
        }
    }
    auto gen_it = activePartGenByPath().find(norm_target);
    if (gen_it != activePartGenByPath().end() && state && gen_it->second == state->part_gen) {
        if (!unlink_part_path.empty()) {
            (void)::unlink(unlink_part_path.c_str());
        }
        activePartGenByPath().erase(gen_it);
    }
}

} // namespace

struct HeadFileManager::InstanceCore final
    : public std::enable_shared_from_this<InstanceCore> {
    std::atomic<bool> alive{true};
    std::atomic<uint64_t> session_gen{1};
    std::atomic<uint32_t> pending_jobs{0};
    std::mutex jobs_mutex;
    std::condition_variable jobs_cv;
    std::vector<std::shared_ptr<InFlightHeadState>> owned_jobs;

    void trackJob(const std::shared_ptr<InFlightHeadState>& job) {
        std::lock_guard<std::mutex> lk(jobs_mutex);
        owned_jobs.erase(
            std::remove_if(owned_jobs.begin(), owned_jobs.end(),
                           [](const std::shared_ptr<InFlightHeadState>& existing) {
                               if (!existing) return true;
                               std::lock_guard<std::mutex> jlk(existing->mutex);
                               return existing->phase == HeadDownloadPhase::Completed ||
                                      existing->phase == HeadDownloadPhase::Failed;
                           }),
            owned_jobs.end());
        owned_jobs.push_back(job);
    }

    void cancelAllOwned() {
        session_gen.fetch_add(1, std::memory_order_acq_rel);
        std::vector<std::shared_ptr<InFlightHeadState>> snapshot;
        {
            std::lock_guard<std::mutex> lk(jobs_mutex);
            snapshot.swap(owned_jobs);
        }
        for (const auto& job : snapshot) {
            if (!job) continue;
            job->canceled.store(true, std::memory_order_release);
            const uint64_t tid = job->transfer_id.load(std::memory_order_acquire);
            if (tid != 0 && job->http_client) {
                job->http_client->asyncReactor().cancel(tid);
            }
            {
                std::lock_guard<std::mutex> jlk(job->mutex);
                if (job->phase != HeadDownloadPhase::Completed) {
                    job->phase = HeadDownloadPhase::Failed;
                }
                job->cv.notify_all();
            }
        }
    }
    static bool startDownload(
        network::NativeHttpClient& http_client,
        const std::string& file_id_hex,
        const std::string& norm_target,
        network::AcquisitionIntent intent,
        cache::DiskCache& disk_cache,
        const std::string& head_cdn_base,
        const std::shared_ptr<InstanceCore>& owner_core,
        std::shared_ptr<InFlightHeadState>& out_state);

    static bool streamHead(
        network::NativeHttpClient& http_client,
        const std::string& file_id_hex,
        const std::string& target_path,
        network::AcquisitionIntent intent,
        const network::CancelPredicate& cancel_pred,
        cache::DiskCache* disk_cache,
        const std::string& head_cdn_base,
        const std::shared_ptr<InstanceCore>& owner_core);
};

bool HeadFileManager::InstanceCore::startDownload(
    network::NativeHttpClient& http_client,
    const std::string& file_id_hex,
    const std::string& norm_target,
    network::AcquisitionIntent intent,
    cache::DiskCache& disk_cache,
    const std::string& head_cdn_base,
    const std::shared_ptr<InstanceCore>& owner_core,
    std::shared_ptr<InFlightHeadState>& out_state) {
    const std::string part_path = norm_target + ".part";
    ensureParentDirectories(norm_target);

    std::shared_ptr<InFlightHeadState> state;
    {
        std::lock_guard<std::mutex> reg_lk(registryMutex());
        auto it = activeDownloadsById().find(file_id_hex);
        if (it != activeDownloadsById().end() && it->second) {
            std::lock_guard<std::mutex> jlk(it->second->mutex);
            if (!it->second->canceled.load(std::memory_order_acquire) &&
                it->second->phase != HeadDownloadPhase::Failed) {
                out_state = it->second;
                activeDownloadsByPath()[norm_target] = out_state;
                return true;
            }
            activeDownloadsById().erase(it);
        }

        const int fd = ::open(part_path.c_str(), O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, 0644);
        if (fd < 0) {
            HF_LOGE("Failed to open head part file %s (errno=%d)", part_path.c_str(), errno);
            return false;
        }

        state = std::make_shared<InFlightHeadState>();
        state->http_client = &http_client;
        state->disk_cache = &disk_cache;
        state->part_fd = fd;
        state->part_gen = nextPartGenerationLocked();
        activePartGenByPath()[norm_target] = state->part_gen;
        activeDownloadsById()[file_id_hex] = state;
        activeDownloadsByPath()[norm_target] = state;
    }

    if (owner_core) {
        owner_core->pending_jobs.fetch_add(1, std::memory_order_acq_rel);
        owner_core->trackJob(state);
    }

    const uint64_t expected_gen = owner_core
        ? owner_core->session_gen.load(std::memory_order_acquire)
        : 0;
    const std::string& base_url = head_cdn_base.empty()
        ? std::string(kHeadCdnBase)
        : head_cdn_base;
    const std::string url = base_url + file_id_hex;
    HF_LOGI("Streaming head file via CurlMultiReactor: %s -> %s", url.c_str(), norm_target.c_str());

    network::AsyncTransferRequest req;
    req.priority = (intent == network::AcquisitionIntent::BackgroundPrefetch)
        ? network::CurlTransferPriority::BackgroundPrefetch
        : network::CurlTransferPriority::ActiveStream;
    req.traffic_priority = (intent == network::AcquisitionIntent::BackgroundPrefetch)
        ? network::RequestPriority::P3_BackgroundBatch
        : network::RequestPriority::P0_PlaybackCritical;
    req.offline_policy = network::OfflinePolicy::FailFastOffline;
    req.traffic_tag = "head:" + file_id_hex;
    req.url = url;
    req.headers = {{"User-Agent", "Spotify/8.9.18 Android/34"}};
    req.connect_timeout_ms = 5000;
    req.read_timeout_ms = 10000;
    req.low_speed_limit_bytes = 512L;
    req.low_speed_time_sec = 8L;

    req.cancel_pred = [state, owner_core, expected_gen]() -> bool {
        if (state->canceled.load(std::memory_order_acquire)) {
            return true;
        }
        if (owner_core) {
            if (!owner_core->alive.load(std::memory_order_acquire) ||
                owner_core->session_gen.load(std::memory_order_acquire) != expected_gen) {
                return true;
            }
        }
        return false;
    };

    req.on_chunk = [state](const uint8_t* data, size_t len, int64_t /*expected_total*/) -> bool {
        if (state->canceled.load(std::memory_order_acquire) || state->part_fd < 0) {
            return false;
        }
        if (!writeAllWithEintr(state->part_fd, data, len)) {
            state->write_error = true;
            return false;
        }
        std::lock_guard<std::mutex> lk(state->mutex);
        state->written_bytes += static_cast<int64_t>(len);
        if (state->written_bytes >= kInitialReadyBytes &&
            state->phase == HeadDownloadPhase::Connecting) {
            state->phase = HeadDownloadPhase::StreamingHeaderReady;
        }
        state->cv.notify_all();
        return true;
    };

    auto finish_owner = [owner_core]() {
        if (owner_core) {
            if (owner_core->pending_jobs.fetch_sub(1, std::memory_order_acq_rel) == 1) {
                std::lock_guard<std::mutex> lk(owner_core->jobs_mutex);
                owner_core->jobs_cv.notify_all();
            }
        }
    };

    req.on_complete = [state, file_id_hex, norm_target, part_path, owner_core, expected_gen,
                       &http_client, &disk_cache, finish_owner](
                          const network::AsyncTransferResult& res) {
        const auto pool_prio = (state->active_waiters.load(std::memory_order_acquire) > 0)
            ? network::CurlTransferPriority::ActiveStream
            : network::CurlTransferPriority::BackgroundPrefetch;

        auto finalize_fn = [state, res, file_id_hex, norm_target, part_path,
                            owner_core, expected_gen, &disk_cache,
                            finish_owner]() {
            const bool owner_invalidated = owner_core &&
                (!owner_core->alive.load(std::memory_order_acquire) ||
                 owner_core->session_gen.load(std::memory_order_acquire) != expected_gen);
            const bool was_canceled =
                state->canceled.load(std::memory_order_acquire) || owner_invalidated;

            bool sync_ok = false;
            int64_t final_len = 0;
            if (state->part_fd >= 0) {
                if (!was_canceled && !state->write_error && res.isSuccess()) {
                    sync_ok = fsyncWithEintr(state->part_fd);
                }
                const int close_rc = ::close(state->part_fd);
                state->part_fd = -1;
                if (close_rc != 0) {
                    sync_ok = false;
                }
            }

            struct stat part_st{};
            const bool part_ok = (::stat(part_path.c_str(), &part_st) == 0);
            final_len = part_ok ? static_cast<int64_t>(part_st.st_size) : 0;

            const bool expected_match =
                !was_canceled && !state->write_error && sync_ok && res.isSuccess() && part_ok &&
                (res.total_resource_size > 0
                     ? (final_len == res.total_resource_size)
                     : (final_len >= kMinHeadFileSize));

            HeadDownloadPhase final_phase = HeadDownloadPhase::Failed;
            std::string unlink_path;
            if (expected_match && ::rename(part_path.c_str(), norm_target.c_str()) == 0) {
                final_phase = HeadDownloadPhase::Completed;
                if (!owner_invalidated) {
                    disk_cache.onHeadStored(file_id_hex);
                }
                HF_LOGI("Head file complete: %s (size=%lld)",
                        norm_target.c_str(), static_cast<long long>(final_len));
            } else {
                if (!was_canceled) {
                    HF_LOGE("Head stream failed for %s (kind=%d http=%d len=%lld expected=%lld)",
                            file_id_hex.c_str(),
                            static_cast<int>(res.error_kind),
                            static_cast<int>(res.http_status),
                            static_cast<long long>(final_len),
                            static_cast<long long>(res.total_resource_size));
                }
                unlink_path = part_path;
            }

            {
                std::lock_guard<std::mutex> lk(state->mutex);
                state->written_bytes = (final_phase == HeadDownloadPhase::Completed) ? final_len : 0;
                state->phase = final_phase;
                state->cv.notify_all();
            }

            unregisterDownload(file_id_hex, norm_target, state, unlink_path);
            finish_owner();
        };

        if (!http_client.priorityPool().submit(pool_prio, finalize_fn)) {
            finalize_fn();
        }
    };

    const uint64_t tid = http_client.asyncReactor().submit(std::move(req));
    if (tid == 0) {
        if (state->part_fd >= 0) {
            ::close(state->part_fd);
            state->part_fd = -1;
        }
        {
            std::lock_guard<std::mutex> lk(state->mutex);
            state->phase = HeadDownloadPhase::Failed;
            state->cv.notify_all();
        }
        unregisterDownload(file_id_hex, norm_target, state, part_path);
        finish_owner();
        return false;
    }

    state->transfer_id.store(tid, std::memory_order_release);
    if (state->canceled.load(std::memory_order_acquire) ||
        (owner_core && !owner_core->alive.load(std::memory_order_acquire))) {
        http_client.asyncReactor().cancel(tid);
    }

    out_state = std::move(state);
    return true;
}

bool HeadFileManager::InstanceCore::streamHead(
    network::NativeHttpClient& http_client,
    const std::string& file_id_hex,
    const std::string& target_path,
    network::AcquisitionIntent intent,
    const network::CancelPredicate& cancel_pred,
    cache::DiskCache* disk_cache,
    const std::string& head_cdn_base,
    const std::shared_ptr<InstanceCore>& owner_core) {
    if (file_id_hex.empty() || target_path.empty()) return false;
    if (cancel_pred && cancel_pred()) return false;

    const std::string norm_target = normalizeTargetPath(target_path);

    struct stat st{};
    if (::stat(norm_target.c_str(), &st) == 0) {
        if (st.st_size >= kMinHeadFileSize) {
            return true;
        }
        (void)::unlink(norm_target.c_str());
    }

    if (!network::NativeTrafficController::instance().isOnline()) {
        return false;
    }

    cache::DiskCache& target_cache = disk_cache ? *disk_cache : cache::DiskCache::defaultInstance();
    std::shared_ptr<InFlightHeadState> state;
    if (!startDownload(
            http_client, file_id_hex, norm_target, intent, target_cache,
            head_cdn_base, owner_core, state) ||
        !state) {
        return false;
    }

    std::unique_lock<std::mutex> lk(state->mutex);
    state->active_waiters.fetch_add(1, std::memory_order_acq_rel);
    const bool signaled = state->cv.wait_for(lk, kReadyWaitTimeout, [&]() {
        return state->phase != HeadDownloadPhase::Connecting ||
               state->canceled.load(std::memory_order_acquire) ||
               (cancel_pred && cancel_pred());
    });
    const uint32_t remaining_waiters =
        state->active_waiters.fetch_sub(1, std::memory_order_acq_rel) - 1;

    if (cancel_pred && cancel_pred()) {
        if (remaining_waiters == 0) {
            state->canceled.store(true, std::memory_order_release);
            const uint64_t tid = state->transfer_id.load(std::memory_order_acquire);
            if (tid != 0 && state->http_client) {
                state->http_client->asyncReactor().cancel(tid);
            }
        }
        return false;
    }

    if (!signaled || state->canceled.load(std::memory_order_acquire)) {
        return false;
    }

    switch (state->phase) {
        case HeadDownloadPhase::StreamingHeaderReady:
        case HeadDownloadPhase::Completed:
            return true;
        case HeadDownloadPhase::Connecting:
        case HeadDownloadPhase::Failed:
            return false;
    }
    return false;
}

HeadFileManager::HeadFileManager(cache::DiskCache& disk_cache,
                                 network::AuthSessionStore& auth_store,
                                 network::NativeHttpClient& http_client,
                                 std::string head_cdn_base)
    : disk_cache_(disk_cache),
      auth_store_(auth_store),
      http_client_(http_client),
      head_cdn_base_(head_cdn_base.empty() ? std::string(kHeadCdnBase) : std::move(head_cdn_base)),
      core_(std::make_shared<InstanceCore>()) {}

HeadFileManager::~HeadFileManager() {
    if (!core_) return;
    core_->alive.store(false, std::memory_order_release);
    core_->cancelAllOwned();
    wakeAllWaiters();

    std::unique_lock<std::mutex> lk(core_->jobs_mutex);
    core_->jobs_cv.wait(lk, [this]() {
        return core_->pending_jobs.load(std::memory_order_acquire) == 0;
    });
}

bool HeadFileManager::streamHeadFile(
    network::NativeHttpClient& http_client,
    const std::string& file_id_hex,
    const std::string& target_path,
    network::AcquisitionIntent intent,
    const network::CancelPredicate& cancel_pred,
    cache::DiskCache* disk_cache) {
    return InstanceCore::streamHead(
        http_client, file_id_hex, target_path, intent, cancel_pred, disk_cache, {}, nullptr);
}

bool HeadFileManager::waitForHeadBytes(const std::string& part_or_target_path,
                                       int64_t required_bytes,
                                       int timeout_ms,
                                       const std::atomic<bool>& cancel_flag) {
    if (cancel_flag.load(std::memory_order_acquire)) {
        return false;
    }

    const std::string norm_target = normalizeTargetPath(part_or_target_path);
    std::shared_ptr<InFlightHeadState> state;
    {
        std::lock_guard<std::mutex> reg_lk(registryMutex());
        auto it = activeDownloadsByPath().find(norm_target);
        if (it != activeDownloadsByPath().end()) {
            state = it->second;
        }
    }

    if (!state) {
        struct stat st{};
        const int64_t min_needed = std::max<int64_t>(kMinHeadFileSize, required_bytes);
        return (::stat(norm_target.c_str(), &st) == 0 &&
                static_cast<int64_t>(st.st_size) >= min_needed);
    }

    std::unique_lock<std::mutex> lk(state->mutex);
    state->cv.wait_for(lk, std::chrono::milliseconds(std::max(1, timeout_ms)), [&]() {
        return cancel_flag.load(std::memory_order_acquire) ||
               state->canceled.load(std::memory_order_acquire) ||
               state->written_bytes >= required_bytes ||
               state->phase == HeadDownloadPhase::Completed ||
               state->phase == HeadDownloadPhase::Failed;
    });

    if (cancel_flag.load(std::memory_order_acquire) ||
        state->canceled.load(std::memory_order_acquire) ||
        state->phase == HeadDownloadPhase::Failed) {
        return false;
    }
    if (state->phase == HeadDownloadPhase::Completed) {
        return state->written_bytes >= kMinHeadFileSize;
    }
    return state->written_bytes >= required_bytes;
}

void HeadFileManager::wakeAllWaiters() {
    std::vector<std::shared_ptr<InFlightHeadState>> snapshot;
    {
        std::lock_guard<std::mutex> reg_lk(registryMutex());
        snapshot.reserve(activeDownloadsById().size());
        for (const auto& [id, st] : activeDownloadsById()) {
            (void)id;
            if (st) snapshot.push_back(st);
        }
    }
    for (const auto& st : snapshot) {
        std::lock_guard<std::mutex> lk(st->mutex);
        st->cv.notify_all();
    }
}

void HeadFileManager::resetSessionState() {
    if (core_) {
        core_->cancelAllOwned();
    }

    std::vector<std::shared_ptr<InFlightHeadState>> snapshot;
    {
        std::lock_guard<std::mutex> reg_lk(registryMutex());
        snapshot.reserve(activeDownloadsById().size());
        for (const auto& [id, st] : activeDownloadsById()) {
            (void)id;
            if (st) {
                st->canceled.store(true, std::memory_order_release);
                snapshot.push_back(st);
            }
        }
        activeDownloadsById().clear();
        activeDownloadsByPath().clear();
        activePartGenByPath().clear();
    }
    network::NativeTrafficController::instance().cancelByTagPrefix("head:");
    for (const auto& st : snapshot) {
        const uint64_t tid = st->transfer_id.load(std::memory_order_acquire);
        if (tid != 0 && st->http_client) {
            st->http_client->asyncReactor().cancel(tid);
        }
        std::lock_guard<std::mutex> lk(st->mutex);
        if (st->phase != HeadDownloadPhase::Completed) {
            st->phase = HeadDownloadPhase::Failed;
        }
        st->cv.notify_all();
    }
    HF_LOGI("Reset HeadFileManager session state (%zu active head downloads canceled)",
            snapshot.size());
}

void HeadFileManager::syncCacheDir() const {
    const auto creds = auth_store_.snapshot();
    if (!creds.cache_dir.empty()) {
        disk_cache_.setBaseCacheDir(creds.cache_dir);
    }
}

std::string HeadFileManager::currentCacheDir() const {
    const auto creds = auth_store_.snapshot();
    if (!creds.cache_dir.empty()) {
        return creds.cache_dir;
    }
    return "/data/data/um.musify.mu.musify_mu/cache";
}

std::string HeadFileManager::lookupCachedHeadFile(const std::string& file_id_hex) const {
    if (file_id_hex.empty()) return {};
    syncCacheDir();
    return disk_cache_.lookupValidHead(file_id_hex);
}

std::string HeadFileManager::acquireHeadFile(
    const std::string& file_id_hex,
    const network::CancelPredicate& cancel_pred) {
    if (file_id_hex.empty() || (cancel_pred && cancel_pred())) return {};
    syncCacheDir();

    std::string existing = disk_cache_.lookupValidHead(file_id_hex);
    if (!existing.empty()) {
        return existing;
    }

    const std::string target_path = disk_cache_.resolveHeadPath(file_id_hex);
    if (InstanceCore::streamHead(
            http_client_,
            file_id_hex,
            target_path,
            network::AcquisitionIntent::InteractivePlayback,
            cancel_pred,
            &disk_cache_,
            head_cdn_base_,
            core_)) {
        return target_path;
    }
    return {};
}

void HeadFileManager::prefetchHeadAsync(const std::string& file_id_hex) {
    if (file_id_hex.empty() || !core_ || !core_->alive.load(std::memory_order_acquire)) {
        return;
    }
    syncCacheDir();

    if (!disk_cache_.lookupValidHead(file_id_hex).empty()) {
        return;
    }

    if (!network::NativeTrafficController::instance().isOnline()) {
        return;
    }

    const std::string target_path = disk_cache_.resolveHeadPath(file_id_hex);
    std::shared_ptr<InFlightHeadState> state;
    (void)InstanceCore::startDownload(
        http_client_,
        file_id_hex,
        target_path,
        network::AcquisitionIntent::BackgroundPrefetch,
        disk_cache_,
        head_cdn_base_,
        core_,
        state);
}

} // namespace spotify::content_delivery
