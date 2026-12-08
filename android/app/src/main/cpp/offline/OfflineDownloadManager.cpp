#include "OfflineDownloadManager.h"

#include "../network/HttpRangeStreamCache.h"
#include "../network/NativeLog.h"
#include "../streamer/UserAudioQualityPolicy.h"

#include <algorithm>
#include <cmath>
#include <cstdio>
#include <cstring>
#include <fcntl.h>
#include <sys/stat.h>
#include <unistd.h>

#define ODM_LOG_TAG "MusifyOfflineMgr"
#define ODM_LOGI(...) \
    ::spotify::network::native_log_print(ANDROID_LOG_INFO, ODM_LOG_TAG, "[OFFLINE] ", __VA_ARGS__)
#define ODM_LOGW(...) \
    ::spotify::network::native_log_print(ANDROID_LOG_WARN, ODM_LOG_TAG, "[OFFLINE] ", __VA_ARGS__)

namespace spotify::offline {

namespace {

constexpr size_t kBlockSize = network::HttpRangeStreamCache::kBlockSize;
constexpr uint8_t kQueueMagic[4] = {'M', 'O', 'Q', '1'};
constexpr uint32_t kQueueVersion = 1U;
constexpr uint32_t kMaxQueueContexts = 100000U;
constexpr uint32_t kMaxQueueTracksPerContext = 200000U;
constexpr uint32_t kMaxQueueStringLen = 4096U;

void appendU32(std::vector<uint8_t>& out, uint32_t v) {
    out.push_back(static_cast<uint8_t>(v & 0xFFU));
    out.push_back(static_cast<uint8_t>((v >> 8) & 0xFFU));
    out.push_back(static_cast<uint8_t>((v >> 16) & 0xFFU));
    out.push_back(static_cast<uint8_t>((v >> 24) & 0xFFU));
}

void appendStr(std::vector<uint8_t>& out, const std::string& s) {
    const uint32_t len = static_cast<uint32_t>(s.size());
    appendU32(out, len);
    if (len > 0) {
        out.insert(out.end(), s.begin(), s.end());
    }
}

bool readU32(const uint8_t*& p, const uint8_t* end, uint32_t& out) noexcept {
    if (static_cast<size_t>(end - p) < 4) return false;
    out = static_cast<uint32_t>(p[0]) |
          (static_cast<uint32_t>(p[1]) << 8) |
          (static_cast<uint32_t>(p[2]) << 16) |
          (static_cast<uint32_t>(p[3]) << 24);
    p += 4;
    return true;
}

bool readStr(const uint8_t*& p, const uint8_t* end, std::string& out) {
    uint32_t len = 0;
    if (!readU32(p, end, len)) return false;
    if (len > kMaxQueueStringLen || len > static_cast<size_t>(end - p)) return false;
    out.assign(reinterpret_cast<const char*>(p), len);
    p += len;
    return true;
}

bool writeAllAtomic(const std::string& path, const void* data, size_t len) noexcept {
    if (path.empty()) return false;
    static std::atomic<uint64_t> s_seq{1};
    const std::string tmp = path + ".tmp." + std::to_string(s_seq.fetch_add(1, std::memory_order_relaxed));
    const int fd = ::open(tmp.c_str(), O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, 0600);
    if (fd < 0) return false;

    const auto* bytes = static_cast<const uint8_t*>(data);
    size_t written = 0;
    bool ok = true;
    while (written < len) {
        const ssize_t n = ::write(fd, bytes + written, len - written);
        if (n < 0) {
            if (errno == EINTR) continue;
            ok = false;
            break;
        }
        if (n == 0) {
            ok = false;
            break;
        }
        written += static_cast<size_t>(n);
    }
    if (ok) {
        while (::fsync(fd) != 0) {
            if (errno == EINTR) continue;
            ok = false;
            break;
        }
    }
    if (::close(fd) != 0) {
        ok = false;
    }
    if (!ok || ::rename(tmp.c_str(), path.c_str()) != 0) {
        ::unlink(tmp.c_str());
        return false;
    }
    return true;
}

void appendJsonEscaped(std::string& out, const std::string& raw) {
    out.push_back('"');
    for (const unsigned char ch : raw) {
        switch (ch) {
            case '"': out.append("\\\""); break;
            case '\\': out.append("\\\\"); break;
            case '\b': out.append("\\b"); break;
            case '\f': out.append("\\f"); break;
            case '\n': out.append("\\n"); break;
            case '\r': out.append("\\r"); break;
            case '\t': out.append("\\t"); break;
            default:
                if (ch < 0x20U) {
                    char buf[8];
                    std::snprintf(buf, sizeof(buf), "\\u%04x", static_cast<unsigned int>(ch));
                    out.append(buf);
                } else {
                    out.push_back(static_cast<char>(ch));
                }
                break;
        }
    }
    out.push_back('"');
}

void appendPercentJson(std::string& out, double raw_percent) {
    double clamped = std::isfinite(raw_percent) ? raw_percent : 0.0;
    if (clamped < 0.0) clamped = 0.0;
    if (clamped > 100.0) clamped = 100.0;
    const auto hundredths = static_cast<int64_t>(std::llround(clamped * 100.0));
    const int64_t whole = hundredths / 100;
    const int64_t frac = hundredths % 100;
    char buf[32];
    std::snprintf(buf, sizeof(buf), "%lld.%02lld",
                  static_cast<long long>(whole),
                  static_cast<long long>(frac));
    out.append(buf);
}

void appendItemJsonFields(std::string& out, const OfflineItemSnapshot& item) {
    out.append("\"trackUri\":");
    appendJsonEscaped(out, item.track_uri);
    out.append(",\"state\":");
    out.append(std::to_string(static_cast<int32_t>(item.state)));
    out.append(",\"progress\":");
    out.append(std::to_string(item.progress));
    out.append(",\"sizeBytes\":");
    out.append(std::to_string(item.size_bytes));
    out.append(",\"tier\":");
    out.append(std::to_string(item.tier));
    out.append(",\"playability\":");
    out.append(std::to_string(static_cast<int32_t>(item.playability)));
    out.append(",\"errorCode\":");
    out.append(std::to_string(static_cast<int32_t>(item.error_code)));
}

void appendContextJsonFields(std::string& out, const OfflineContextSnapshot& ctx) {
    out.append("\"contextUri\":");
    appendJsonEscaped(out, ctx.context_uri);
    out.append(",\"state\":");
    out.append(std::to_string(static_cast<int32_t>(ctx.state)));
    out.append(",\"percent\":");
    appendPercentJson(out, ctx.percent);
    out.append(",\"downloadedTracks\":");
    out.append(std::to_string(ctx.downloaded_tracks));
    out.append(",\"totalTracks\":");
    out.append(std::to_string(ctx.total_tracks));
    out.append(",\"downloadedBytes\":");
    out.append(std::to_string(ctx.downloaded_bytes));
    out.append(",\"totalBytes\":");
    out.append(std::to_string(ctx.total_bytes));
    out.append(",\"waitingReason\":");
    out.append(std::to_string(static_cast<int32_t>(ctx.waiting_reason)));
    out.append(",\"errorCode\":");
    out.append(std::to_string(static_cast<int32_t>(ctx.error_code)));
}

void appendTotalJsonFields(std::string& out, const OfflineTotalProgress& total) {
    out.append("\"downloading\":");
    out.append(total.downloading ? "true" : "false");
    out.append(",\"percent\":");
    appendPercentJson(out, total.percent);
    out.append(",\"downloadedTracks\":");
    out.append(std::to_string(total.downloaded_tracks));
    out.append(",\"totalTracks\":");
    out.append(std::to_string(total.total_tracks));
    out.append(",\"downloadedBytes\":");
    out.append(std::to_string(total.downloaded_bytes));
    out.append(",\"totalBytes\":");
    out.append(std::to_string(total.total_bytes));
}

void appendStorageJsonFields(std::string& out, const cache::StorageStats& st) {
    out.append("\"volatileBytes\":");
    out.append(std::to_string(st.volatile_bytes));
    out.append(",\"lockedBytes\":");
    out.append(std::to_string(st.locked_bytes));
    out.append(",\"freeBytes\":");
    out.append(std::to_string(st.free_bytes));
}

}  // namespace

OfflineDownloadManager::OfflineDownloadManager(
    cache::DiskCache& disk_cache,
    metadata::TrackInfoProvider& track_info_provider,
    content_delivery::HeadFileManager& head_manager,
    content_delivery::StorageResolveClient& storage_resolve,
    drm::PlayPlayLicenseClient& playplay_client,
    network::AuthSessionStore& auth_store,
    network::NativeHttpClient& http_client,
    std::shared_ptr<streamer::IAudioQualityPolicy> quality_policy,
    streamer::FileStreamerImpl& file_streamer,
    RangeFetchFn range_fetch_fn,
    HeadFetchFn head_fetch_fn)
    : disk_cache_(disk_cache),
      track_info_provider_(track_info_provider),
      head_manager_(head_manager),
      storage_resolve_(storage_resolve),
      playplay_client_(playplay_client),
      auth_store_(auth_store),
      http_client_(http_client),
      quality_policy_(std::move(quality_policy)),
      file_streamer_(file_streamer),
      range_fetch_fn_(std::move(range_fetch_fn)),
      head_fetch_fn_(std::move(head_fetch_fn)) {
    if (!range_fetch_fn_) {
        range_fetch_fn_ = [this](const std::string& url,
                                 int64_t offset,
                                 size_t length,
                                 const network::CancelPredicate& cancel_pred) {
            network::HttpRangeResult out;
            if (cancel_pred && cancel_pred()) {
                out.status = network::RangeFetchStatus::Canceled;
                return out;
            }
            auto permit = network::NativeTrafficController::instance().acquirePermit(
                network::RequestPriority::P3_BackgroundBatch,
                network::OfflinePolicy::FailFastOffline,
                "offline:range",
                nullptr,
                cancel_pred);
            if (!permit) {
                out.status = (cancel_pred && cancel_pred())
                    ? network::RangeFetchStatus::Canceled
                    : network::RangeFetchStatus::Offline;
                return out;
            }
            out = http_client_.streamByteRange(
                url,
                offset,
                length,
                nullptr,
                {},
                nullptr,
                cancel_pred,
                8000,
                15000);
            if (out.isSuccess()) {
                permit.complete(network::TransferOutcome::Success);
            } else if (out.status == network::RangeFetchStatus::Canceled) {
                permit.complete(network::TransferOutcome::Canceled);
            } else if (out.status == network::RangeFetchStatus::Timeout) {
                permit.complete(network::TransferOutcome::TimedOut);
            } else {
                permit.complete(network::TransferOutcome::TransportFailure);
            }
            return out;
        };
    }

    if (!head_fetch_fn_) {
        head_fetch_fn_ = [this](const std::string& file_id_hex,
                                const std::string& target_path,
                                const network::CancelPredicate& cancel_pred) {
            return content_delivery::HeadFileManager::streamHeadFile(
                http_client_,
                file_id_hex,
                target_path,
                network::AcquisitionIntent::BackgroundPrefetch,
                cancel_pred,
                &disk_cache_);
        };
    }

    tip_batch_listener_id_ = track_info_provider_.addBatchListener(
        [this](const std::vector<std::pair<std::string, metadata::TrackInfo>>& updates) {
            bool wake = false;
            {
                std::lock_guard<std::mutex> lock(mutex_);
                for (const auto& [uri, info] : updates) {
                    (void)info;
                    if (items_.find(uri) != items_.end()) {
                        metadata_settled_transient_[uri] = false;
                        wake = true;
                    }
                }
            }
            if (wake) {
                worker_cv_.notify_all();
            }
        });

    tip_settled_listener_id_ = track_info_provider_.addBatchSettledListener(
        [this](const std::vector<std::string>& uris, bool transient_network_failure) {
            bool wake = false;
            {
                std::lock_guard<std::mutex> lock(mutex_);
                for (const auto& uri : uris) {
                    if (items_.find(uri) != items_.end()) {
                        metadata_settled_transient_[uri] = transient_network_failure;
                        wake = true;
                    }
                }
            }
            if (wake) {
                worker_cv_.notify_all();
            }
        });

    traffic_listener_id_ = network::NativeTrafficController::instance().addEventListener(
        [this]() { onEnvironmentChanged(); });

    worker_thread_ = std::thread(&OfflineDownloadManager::workerLoop, this);
}

OfflineDownloadManager::~OfflineDownloadManager() {
    stop_worker_.store(true, std::memory_order_release);
    cancel_active_track_.store(true, std::memory_order_release);

    track_info_provider_.removeBatchListener(tip_batch_listener_id_);
    track_info_provider_.removeBatchSettledListener(tip_settled_listener_id_);
    network::NativeTrafficController::instance().removeEventListener(traffic_listener_id_);
    network::NativeTrafficController::instance().cancelByTagPrefix("offline:");

    worker_cv_.notify_all();
    if (worker_thread_.joinable()) {
        worker_thread_.join();
    }
}

void OfflineDownloadManager::setEventCallback(EventCallback cb) {
    {
        std::lock_guard<std::mutex> emit_lk(emit_mutex_);
        event_callback_ = std::move(cb);
    }
    if (event_callback_) {
        emitFullSnapshot();
    }
}

std::string OfflineDownloadManager::extractTrackId(const std::string& track_uri) {
    const size_t pos = track_uri.find_last_of(':');
    if (pos != std::string::npos && pos + 1 < track_uri.size()) {
        return track_uri.substr(pos + 1);
    }
    return track_uri;
}

uint64_t OfflineDownloadManager::estimateTrackBytes(
    const std::optional<metadata::TrackInfo>& info,
    int32_t format_code) {
    int64_t duration_ms = (info.has_value() && info->duration_ms > 0) ? info->duration_ms : 210000;
    uint64_t bytes_per_sec = 20000ULL;  // 160 kbps default
    if (format_code == streamer::kOggVorbis96) {
        bytes_per_sec = 12000ULL;
    } else if (format_code == streamer::kOggVorbis320) {
        bytes_per_sec = 40000ULL;
    }
    const uint64_t est = (static_cast<uint64_t>(duration_ms) * bytes_per_sec) / 1000ULL;
    return std::max<uint64_t>(est, 128ULL * 1024ULL);
}

WaitingReason OfflineDownloadManager::evaluateBlockingReason() const {
    if (quality_policy_ && quality_policy_->offlineModeSnapshot()) {
        return WaitingReason::OfflineMode;
    }
    const auto transport = quality_policy_
        ? quality_policy_->transportSnapshot()
        : streamer::NetworkTransportKind::Unknown;
    if (!network::NativeTrafficController::instance().isOnline() ||
        transport == streamer::NetworkTransportKind::Offline) {
        return WaitingReason::NoConnection;
    }
    const bool allow_cellular = quality_policy_
        ? quality_policy_->settingsSnapshot().download_over_cellular
        : false;
    if (transport == streamer::NetworkTransportKind::Cellular && !allow_cellular) {
        return WaitingReason::SyncNotAllowed;
    }
    return WaitingReason::None;
}

TrackPlayability OfflineDownloadManager::computePlayabilityForUriLocked(
    const std::string& track_uri,
    const ItemRecord* item_opt) const {
    if (track_uri.empty()) return TrackPlayability::Unavailable;
    if (item_opt != nullptr && item_opt->state == ItemState::Downloaded &&
        !item_opt->pinned_file_id.empty()) {
        if (disk_cache_.isStreamComplete(item_opt->pinned_file_id, kBlockSize) &&
            playplay_client_.tryGetCachedPayload(item_opt->pinned_file_id).has_value()) {
            const auto info = track_info_provider_.getCached(track_uri);
            if (info.has_value() && info->hasPlayableSource() && info->pass_through_url.empty()) {
                return TrackPlayability::Downloaded;
            }
        }
    }
    const int32_t raw = file_streamer_.getTrackPlayability(track_info_provider_, track_uri);
    switch (raw) {
        case 2: return TrackPlayability::Downloaded;
        case 1: return TrackPlayability::CachedComplete;
        default: return TrackPlayability::Unavailable;
    }
}

OfflineItemSnapshot OfflineDownloadManager::buildItemSnapshotLocked(const ItemRecord& item) const {
    OfflineItemSnapshot snap;
    snap.track_uri = item.track_uri;
    snap.state = item.state;
    snap.progress = item.progress;
    snap.size_bytes = item.size_bytes;
    snap.downloaded_bytes = item.downloaded_bytes;
    snap.tier = item.tier;
    snap.error_code = item.error_code;
    snap.playability = computePlayabilityForUriLocked(item.track_uri, &item);
    return snap;
}

OfflineContextSnapshot OfflineDownloadManager::buildContextSnapshotLocked(
    const ContextRecord& ctx,
    WaitingReason blocking_reason) const {
    OfflineContextSnapshot out;
    out.context_uri = ctx.context_uri;
    out.total_tracks = static_cast<int32_t>(ctx.track_uris.size());

    if (ctx.track_uris.empty()) {
        out.state = ContextState::Downloaded;
        out.percent = 100.0;
        return out;
    }

    int32_t downloaded_count = 0;
    int32_t downloading_count = 0;
    int32_t waiting_count = 0;
    int32_t waiting_redownload_count = 0;
    int32_t error_count = 0;
    ErrorCode first_error = ErrorCode::None;
    uint64_t known_total_bytes = 0;
    uint64_t done_bytes = 0;
    bool all_sizes_known = true;
    double progress_sum = 0.0;

    for (const auto& uri : ctx.track_uris) {
        auto it = items_.find(uri);
        if (it == items_.end()) {
            all_sizes_known = false;
            continue;
        }
        const auto& item = it->second;
        if (item.size_bytes > 0) {
            known_total_bytes += item.size_bytes;
            if (item.state == ItemState::Downloaded) {
                done_bytes += item.size_bytes;
            } else {
                done_bytes += std::min(item.downloaded_bytes, item.size_bytes);
            }
        } else {
            all_sizes_known = false;
        }

        switch (item.state) {
            case ItemState::Downloaded:
                ++downloaded_count;
                progress_sum += 100.0;
                break;
            case ItemState::Downloading:
                ++downloading_count;
                progress_sum += static_cast<double>(std::clamp(item.progress, 0, 99));
                break;
            case ItemState::Waiting:
                ++waiting_count;
                progress_sum += static_cast<double>(std::clamp(item.progress, 0, 99));
                break;
            case ItemState::WaitingForRedownload:
                ++waiting_redownload_count;
                progress_sum += static_cast<double>(std::clamp(item.progress, 0, 99));
                break;
            case ItemState::Error:
            case ItemState::Expired:
            case ItemState::WaitingLimitExceeded:
                ++error_count;
                if (first_error == ErrorCode::None) {
                    first_error = (item.error_code != ErrorCode::None)
                        ? item.error_code
                        : ErrorCode::Generic;
                }
                break;
            case ItemState::NotDownloaded:
                break;
        }
    }

    out.downloaded_tracks = downloaded_count;
    out.downloaded_bytes = done_bytes;
    out.total_bytes = known_total_bytes;

    if (downloaded_count == out.total_tracks) {
        out.state = ContextState::Downloaded;
        out.percent = 100.0;
        return out;
    }

    if (all_sizes_known && known_total_bytes > 0) {
        out.percent = (static_cast<double>(done_bytes) * 100.0) / static_cast<double>(known_total_bytes);
    } else {
        out.percent = progress_sum / static_cast<double>(out.total_tracks);
    }
    if (out.percent >= 100.0 && downloaded_count < out.total_tracks) {
        out.percent = 99.99;
    }

    const int32_t pending_count = downloading_count + waiting_count + waiting_redownload_count;
    if (pending_count > 0 && blocking_reason != WaitingReason::None) {
        out.state = ContextState::Waiting;
        out.waiting_reason = blocking_reason;
        return out;
    }
    if (downloading_count > 0) {
        out.state = ContextState::Downloading;
        out.waiting_reason = WaitingReason::None;
        return out;
    }
    if (pending_count > 0) {
        bool has_active_track_in_ctx = false;
        if (!active_track_uri_.empty()) {
            has_active_track_in_ctx =
                std::find(ctx.track_uris.begin(), ctx.track_uris.end(), active_track_uri_) !=
                ctx.track_uris.end();
        }
        if (has_active_track_in_ctx) {
            out.state = ContextState::Downloading;
            out.waiting_reason = WaitingReason::None;
        } else if (ctx.newly_requested) {
            out.state = ContextState::Requested;
            out.waiting_reason = WaitingReason::InQueue;
        } else {
            out.state = ContextState::Waiting;
            out.waiting_reason = WaitingReason::InQueue;
        }
        return out;
    }
    if (error_count > 0) {
        out.state = ContextState::Error;
        out.error_code = first_error;
        return out;
    }

    out.state = ContextState::NotDownloaded;
    return out;
}

OfflineTotalProgress OfflineDownloadManager::buildTotalProgressLocked(
    WaitingReason blocking_reason) const {
    OfflineTotalProgress total;
    total.total_tracks = static_cast<int32_t>(items_.size());
    if (items_.empty()) {
        return total;
    }

    bool all_sizes_known = true;
    double progress_sum = 0.0;
    bool any_active_or_pending = false;
    for (const auto& [uri, item] : items_) {
        (void)uri;
        if (item.size_bytes > 0) {
            total.total_bytes += item.size_bytes;
            if (item.state == ItemState::Downloaded) {
                total.downloaded_bytes += item.size_bytes;
            } else {
                total.downloaded_bytes += std::min(item.downloaded_bytes, item.size_bytes);
            }
        } else {
            all_sizes_known = false;
        }

        if (item.state == ItemState::Downloaded) {
            ++total.downloaded_tracks;
            progress_sum += 100.0;
        } else if (item.state == ItemState::Downloading) {
            any_active_or_pending = true;
            progress_sum += static_cast<double>(std::clamp(item.progress, 0, 99));
        } else if (item.state == ItemState::Waiting ||
                   item.state == ItemState::WaitingForRedownload) {
            any_active_or_pending = true;
            progress_sum += static_cast<double>(std::clamp(item.progress, 0, 99));
        }
    }

    total.downloading = any_active_or_pending && (blocking_reason == WaitingReason::None);
    if (total.downloaded_tracks == total.total_tracks) {
        total.percent = 100.0;
    } else if (all_sizes_known && total.total_bytes > 0) {
        total.percent = (static_cast<double>(total.downloaded_bytes) * 100.0) /
                        static_cast<double>(total.total_bytes);
    } else {
        total.percent = progress_sum / static_cast<double>(total.total_tracks);
    }
    if (total.percent >= 100.0 && total.downloaded_tracks < total.total_tracks) {
        total.percent = 99.99;
    }
    return total;
}

cache::StorageStats OfflineDownloadManager::computeEffectiveStorageStats() const {
    cache::StorageStats st = disk_cache_.getStorageStats();
    std::lock_guard<std::mutex> lock(mutex_);
    if (free_bytes_override_.has_value()) {
        st.free_bytes = *free_bytes_override_;
    }
    return st;
}

std::string OfflineDownloadManager::buildSnapshotJsonString(
    const std::string& user_id,
    const std::vector<OfflineContextSnapshot>& contexts,
    const std::vector<OfflineItemSnapshot>& items,
    const OfflineTotalProgress& total,
    const cache::StorageStats& storage) const {
    std::string json;
    json.reserve(256 + contexts.size() * 140 + items.size() * 120);
    json.append("{\"type\":\"snapshot\",\"userId\":");
    appendJsonEscaped(json, user_id);
    json.append(",\"contexts\":[");
    for (size_t i = 0; i < contexts.size(); ++i) {
        if (i > 0) json.push_back(',');
        json.push_back('{');
        appendContextJsonFields(json, contexts[i]);
        json.push_back('}');
    }
    json.append("],\"items\":[");
    for (size_t i = 0; i < items.size(); ++i) {
        if (i > 0) json.push_back(',');
        json.push_back('{');
        appendItemJsonFields(json, items[i]);
        json.push_back('}');
    }
    json.append("],\"total\":{");
    appendTotalJsonFields(json, total);
    json.append("},\"storage\":{");
    appendStorageJsonFields(json, storage);
    json.append("}}");
    return json;
}

void OfflineDownloadManager::emitString(const std::string& json_payload) const {
    if (json_payload.empty()) return;
    std::lock_guard<std::mutex> emit_lk(emit_mutex_);
    if (event_callback_) {
        event_callback_(json_payload);
    }
}

void OfflineDownloadManager::emitItemSnapshot(const OfflineItemSnapshot& item) const {
    std::string json = "{\"type\":\"item\",";
    appendItemJsonFields(json, item);
    json.push_back('}');
    emitString(json);
}

void OfflineDownloadManager::emitContextSnapshot(const OfflineContextSnapshot& ctx) const {
    std::string json = "{\"type\":\"context\",";
    appendContextJsonFields(json, ctx);
    json.push_back('}');
    emitString(json);
}

void OfflineDownloadManager::emitTotalProgress(const OfflineTotalProgress& total) const {
    std::string json = "{\"type\":\"total\",";
    appendTotalJsonFields(json, total);
    json.push_back('}');
    emitString(json);
}

void OfflineDownloadManager::emitStorageStats(const cache::StorageStats& storage) const {
    std::string json = "{\"type\":\"storage\",";
    appendStorageJsonFields(json, storage);
    json.push_back('}');
    emitString(json);
}

void OfflineDownloadManager::emitFullSnapshot() {
    emitString(getSnapshotJson());
}

void OfflineDownloadManager::enqueueTrackLocked(const std::string& track_uri) {
    if (std::find(pending_queue_.begin(), pending_queue_.end(), track_uri) == pending_queue_.end()) {
        pending_queue_.push_back(track_uri);
    }
}

void OfflineDownloadManager::removeTrackFromQueueLocked(const std::string& track_uri) {
    pending_queue_.erase(
        std::remove(pending_queue_.begin(), pending_queue_.end(), track_uri),
        pending_queue_.end());
}

void OfflineDownloadManager::persistActiveUserQueueLocked() const {
    if (active_user_id_.empty()) return;
    const std::string user_dir = disk_cache_.userOfflineDir(active_user_id_);
    if (user_dir.empty()) return;

    std::vector<uint8_t> bytes;
    bytes.reserve(256);
    bytes.insert(bytes.end(), std::begin(kQueueMagic), std::end(kQueueMagic));
    appendU32(bytes, kQueueVersion);
    appendU32(bytes, static_cast<uint32_t>(context_order_.size()));
    for (const auto& ctx_uri : context_order_) {
        auto it = contexts_.find(ctx_uri);
        if (it == contexts_.end()) continue;
        appendStr(bytes, ctx_uri);
        appendU32(bytes, static_cast<uint32_t>(it->second.track_uris.size()));
        for (const auto& t_uri : it->second.track_uris) {
            appendStr(bytes, t_uri);
        }
    }
    (void)writeAllAtomic(user_dir + "/queue.bin", bytes.data(), bytes.size());
}

void OfflineDownloadManager::loadUserQueueLocked(const std::string& user_id) {
    if (user_id.empty()) return;
    const std::string user_dir = disk_cache_.userOfflineDir(user_id);
    if (!user_dir.empty()) {
        const std::string queue_path = user_dir + "/queue.bin";
        const int fd = ::open(queue_path.c_str(), O_RDONLY | O_CLOEXEC);
        if (fd >= 0) {
            struct stat st {};
            if (::fstat(fd, &st) == 0 && st.st_size > 0 &&
                st.st_size <= static_cast<off_t>(64ULL * 1024ULL * 1024ULL)) {
                std::vector<uint8_t> buf(static_cast<size_t>(st.st_size));
                size_t total = 0;
                bool read_ok = true;
                while (total < buf.size()) {
                    const ssize_t n = ::read(fd, buf.data() + total, buf.size() - total);
                    if (n < 0) {
                        if (errno == EINTR) continue;
                        read_ok = false;
                        break;
                    }
                    if (n == 0) {
                        read_ok = false;
                        break;
                    }
                    total += static_cast<size_t>(n);
                }
                if (read_ok && buf.size() >= 12 &&
                    std::memcmp(buf.data(), kQueueMagic, 4) == 0) {
                    const uint8_t* p = buf.data() + 4;
                    const uint8_t* end = buf.data() + buf.size();
                    uint32_t version = 0;
                    uint32_t ctx_count = 0;
                    if (readU32(p, end, version) && version == kQueueVersion &&
                        readU32(p, end, ctx_count) && ctx_count <= kMaxQueueContexts) {
                        for (uint32_t c = 0; c < ctx_count; ++c) {
                            std::string ctx_uri;
                            uint32_t t_count = 0;
                            if (!readStr(p, end, ctx_uri) ||
                                !readU32(p, end, t_count) ||
                                t_count > kMaxQueueTracksPerContext) {
                                break;
                            }
                            ContextRecord rec;
                            rec.context_uri = ctx_uri;
                            rec.newly_requested = false;
                            rec.track_uris.reserve(t_count);
                            for (uint32_t t = 0; t < t_count; ++t) {
                                std::string t_uri;
                                if (!readStr(p, end, t_uri)) {
                                    rec.track_uris.clear();
                                    break;
                                }
                                if (!t_uri.empty()) {
                                    rec.track_uris.push_back(std::move(t_uri));
                                }
                            }
                            if (!ctx_uri.empty()) {
                                context_order_.push_back(ctx_uri);
                                contexts_.emplace(ctx_uri, std::move(rec));
                            }
                        }
                    }
                }
            }
            ::close(fd);
        }
    }

    const auto pins = disk_cache_.getPinnedEntriesForActiveUser();
    std::unordered_map<std::string, cache::PinnedTrackEntry> pin_by_track;
    for (const auto& pin : pins) {
        if (contexts_.find(pin.context_uri) == contexts_.end()) {
            context_order_.push_back(pin.context_uri);
            contexts_[pin.context_uri] = ContextRecord{pin.context_uri, {}, false};
        }
        auto& ctx = contexts_[pin.context_uri];
        if (std::find(ctx.track_uris.begin(), ctx.track_uris.end(), pin.track_uri) ==
            ctx.track_uris.end()) {
            ctx.track_uris.push_back(pin.track_uri);
        }
        pin_by_track[pin.track_uri] = pin;
    }

    for (const auto& ctx_uri : context_order_) {
        const auto& ctx = contexts_[ctx_uri];
        for (const auto& t_uri : ctx.track_uris) {
            auto& item = items_[t_uri];
            item.track_uri = t_uri;
            if (std::find(item.context_uris.begin(), item.context_uris.end(), ctx_uri) ==
                item.context_uris.end()) {
                item.context_uris.push_back(ctx_uri);
            }
        }
    }

    for (auto& [t_uri, item] : items_) {
        auto pit = pin_by_track.find(t_uri);
        if (pit != pin_by_track.end()) {
            const auto& pin = pit->second;
            const bool complete =
                disk_cache_.isStreamComplete(pin.file_id_hex, kBlockSize) &&
                playplay_client_.tryGetCachedPayload(pin.file_id_hex).has_value();
            if (complete) {
                const int64_t sz = disk_cache_.readStreamTotalSize(pin.file_id_hex);
                item.state = ItemState::Downloaded;
                item.progress = 100;
                item.size_bytes = sz > 0 ? static_cast<uint64_t>(sz) : 0ULL;
                item.downloaded_bytes = item.size_bytes;
                item.tier = static_cast<int32_t>(pin.tier);
                item.pinned_file_id = pin.file_id_hex;
                item.error_code = ErrorCode::None;
                continue;
            }
        }
        item.state = ItemState::Waiting;
        item.progress = 0;
        item.error_code = ErrorCode::None;
        enqueueTrackLocked(t_uri);
    }
}

void OfflineDownloadManager::setUser(const std::string& user_id) {
    bool changed = false;
    {
        std::lock_guard<std::mutex> lock(mutex_);
        if (active_user_id_ == user_id) {
            return;
        }
        changed = true;
        if (!active_user_id_.empty()) {
            persistActiveUserQueueLocked();
        }
        ++user_generation_;
        cancel_active_track_.store(true, std::memory_order_release);
        network::NativeTrafficController::instance().cancelByTagPrefix("offline:");

        contexts_.clear();
        context_order_.clear();
        items_.clear();
        pending_queue_.clear();
        active_track_uri_.clear();
        metadata_settled_transient_.clear();
        bulk_redownload_active_ = false;

        active_user_id_ = user_id;
        disk_cache_.setActiveUser(user_id);
        if (!user_id.empty()) {
            loadUserQueueLocked(user_id);
        }
    }
    if (changed) {
        worker_cv_.notify_all();
        emitFullSnapshot();
    }
}

void OfflineDownloadManager::purgeUser(const std::string& user_id) {
    if (user_id.empty()) return;
    bool was_active = false;
    {
        std::lock_guard<std::mutex> lock(mutex_);
        if (active_user_id_ == user_id) {
            was_active = true;
            ++user_generation_;
            cancel_active_track_.store(true, std::memory_order_release);
            network::NativeTrafficController::instance().cancelByTagPrefix("offline:");
            contexts_.clear();
            context_order_.clear();
            items_.clear();
            pending_queue_.clear();
            active_track_uri_.clear();
            metadata_settled_transient_.clear();
            bulk_redownload_active_ = false;
            active_user_id_.clear();
        }
    }
    if (was_active) {
        disk_cache_.setActiveUser("");
    }
    disk_cache_.purgeUserDownloads(user_id);
    worker_cv_.notify_all();
    emitFullSnapshot();
}

void OfflineDownloadManager::setPolicy(streamer::StreamQualityTier download_tier,
                                       bool allow_cellular) {
    if (quality_policy_) {
        auto settings = quality_policy_->settingsSnapshot();
        settings.download_quality = download_tier;
        settings.download_over_cellular = allow_cellular;
        quality_policy_->updateSettings(settings);
    }
    onEnvironmentChanged();
}

void OfflineDownloadManager::onSessionReset() {
    {
        std::lock_guard<std::mutex> lock(mutex_);
        if (!active_user_id_.empty()) {
            persistActiveUserQueueLocked();
        }
        ++user_generation_;
        cancel_active_track_.store(true, std::memory_order_release);
        network::NativeTrafficController::instance().cancelByTagPrefix("offline:");
        contexts_.clear();
        context_order_.clear();
        items_.clear();
        pending_queue_.clear();
        active_track_uri_.clear();
        metadata_settled_transient_.clear();
        bulk_redownload_active_ = false;
        active_user_id_.clear();
    }
    disk_cache_.setActiveUser("");
    worker_cv_.notify_all();
}

void OfflineDownloadManager::onEnvironmentChanged() {
    std::vector<OfflineContextSnapshot> ctx_snaps;
    std::vector<OfflineItemSnapshot> item_snaps;
    std::optional<OfflineTotalProgress> total_snap;
    {
        std::lock_guard<std::mutex> lock(mutex_);
        const WaitingReason reason = evaluateBlockingReason();
        if (reason != WaitingReason::None) {
            cancel_active_track_.store(true, std::memory_order_release);
            for (auto& [uri, item] : items_) {
                if (item.state == ItemState::Downloading) {
                    item.state = item.is_redownload
                        ? ItemState::WaitingForRedownload
                        : ItemState::Waiting;
                    enqueueTrackLocked(uri);
                    item_snaps.push_back(buildItemSnapshotLocked(item));
                }
            }
        } else {
            for (const auto& ctx_uri : context_order_) {
                auto cit = contexts_.find(ctx_uri);
                if (cit == contexts_.end()) continue;
                for (const auto& uri : cit->second.track_uris) {
                    auto iit = items_.find(uri);
                    if (iit != items_.end() &&
                        (iit->second.state == ItemState::Waiting ||
                         iit->second.state == ItemState::WaitingForRedownload)) {
                        enqueueTrackLocked(uri);
                    }
                }
            }
        }

        if (!items_.empty() || !contexts_.empty()) {
            ctx_snaps.reserve(context_order_.size());
            for (const auto& ctx_uri : context_order_) {
                auto cit = contexts_.find(ctx_uri);
                if (cit != contexts_.end()) {
                    ctx_snaps.push_back(buildContextSnapshotLocked(cit->second, reason));
                }
            }
            total_snap = buildTotalProgressLocked(reason);
        }
    }

    worker_cv_.notify_all();
    for (const auto& item : item_snaps) {
        emitItemSnapshot(item);
    }
    for (const auto& ctx : ctx_snaps) {
        emitContextSnapshot(ctx);
    }
    if (total_snap.has_value()) {
        emitTotalProgress(*total_snap);
    }
}

int32_t OfflineDownloadManager::addContext(const std::string& context_uri,
                                           const std::vector<std::string>& track_uris) {
    if (context_uri.empty()) return -1;

    std::vector<std::string> deduped;
    deduped.reserve(track_uris.size());
    std::unordered_set<std::string> seen;
    for (const auto& raw : track_uris) {
        if (!raw.empty() && seen.insert(raw).second) {
            deduped.push_back(raw);
        }
    }

    std::vector<OfflineItemSnapshot> item_deltas;
    std::vector<OfflineContextSnapshot> ctx_deltas;
    OfflineTotalProgress total_snap;
    bool pins_changed = false;
    std::vector<metadata::TrackInfoProvider::ResolutionRequest> to_resolve;
    std::string active_user_copy;

    {
        std::lock_guard<std::mutex> lock(mutex_);
        if (active_user_id_.empty()) {
            return -1;
        }
        active_user_copy = active_user_id_;
        const auto creds = auth_store_.snapshot();
        const WaitingReason blocking_reason = evaluateBlockingReason();

        std::vector<std::string> old_tracks;
        auto existing_ctx = contexts_.find(context_uri);
        if (existing_ctx != contexts_.end()) {
            old_tracks = existing_ctx->second.track_uris;
            existing_ctx->second.track_uris = deduped;
            existing_ctx->second.newly_requested = true;
        } else {
            context_order_.push_back(context_uri);
            contexts_.emplace(context_uri, ContextRecord{context_uri, deduped, true});
        }

        const std::unordered_set<std::string> new_set(deduped.begin(), deduped.end());
        for (const auto& removed_uri : old_tracks) {
            if (new_set.count(removed_uri) > 0) continue;
            if (disk_cache_.unpinTrackInContext(active_user_id_, context_uri, removed_uri)) {
                pins_changed = true;
            }
            auto iit = items_.find(removed_uri);
            if (iit != items_.end()) {
                auto& ctxs = iit->second.context_uris;
                ctxs.erase(std::remove(ctxs.begin(), ctxs.end(), context_uri), ctxs.end());
                if (ctxs.empty()) {
                    if (active_track_uri_ == removed_uri) {
                        cancel_active_track_.store(true, std::memory_order_release);
                    }
                    removeTrackFromQueueLocked(removed_uri);
                    OfflineItemSnapshot removed_snap;
                    removed_snap.track_uri = removed_uri;
                    removed_snap.state = ItemState::NotDownloaded;
                    removed_snap.progress = 0;
                    removed_snap.size_bytes = 0;
                    removed_snap.tier = iit->second.tier;
                    removed_snap.error_code = ErrorCode::None;
                    removed_snap.playability = computePlayabilityForUriLocked(removed_uri, nullptr);
                    item_deltas.push_back(std::move(removed_snap));
                    items_.erase(iit);
                }
            }
        }

        for (const auto& uri : deduped) {
            auto iit = items_.find(uri);
            if (iit != items_.end()) {
                auto& item = iit->second;
                if (std::find(item.context_uris.begin(), item.context_uris.end(), context_uri) ==
                    item.context_uris.end()) {
                    item.context_uris.push_back(context_uri);
                }
                if (item.state == ItemState::Downloaded && !item.pinned_file_id.empty()) {
                    if (disk_cache_.pinTrackForContext(
                            active_user_id_,
                            cache::PinnedTrackEntry{
                                context_uri,
                                uri,
                                item.pinned_file_id,
                                extractTrackId(uri),
                                static_cast<uint8_t>(item.tier),
                            })) {
                        pins_changed = true;
                    }
                } else if (item.state == ItemState::Error) {
                    item.state = ItemState::Waiting;
                    item.error_code = ErrorCode::None;
                    item.progress = 0;
                    enqueueTrackLocked(uri);
                    item_deltas.push_back(buildItemSnapshotLocked(item));
                }
                continue;
            }

            ItemRecord rec;
            rec.track_uri = uri;
            rec.context_uris.push_back(context_uri);
            const auto target_tier = quality_policy_
                ? quality_policy_->settingsSnapshot().download_quality
                : streamer::StreamQualityTier::High;
            rec.tier = static_cast<int32_t>(target_tier);

            // Check if complete audio + .ppk + TrackInfo are already passively cached (zero-copy pin!).
            const auto info = track_info_provider_.getCached(uri);
            bool zero_copy_pinned = false;
            if (info.has_value() && info->hasPlayableSource() && info->pass_through_url.empty()) {
                const auto plan = quality_policy_
                    ? quality_policy_->selectDownloadCandidates(info->files, creds.catalogue)
                    : streamer::ResolvedQualityPlan{};
                const auto& cands = !plan.ordered_candidates.empty()
                    ? plan.ordered_candidates
                    : streamer::FileStreamerImpl::orderOggCandidates(info->files);
                for (const auto& cand : cands) {
                    if (disk_cache_.isStreamComplete(cand.file_id_hex, kBlockSize) &&
                        playplay_client_.tryGetCachedPayload(cand.file_id_hex).has_value()) {
                        const int64_t total_sz = disk_cache_.readStreamTotalSize(cand.file_id_hex);
                        const auto chosen_tier =
                            streamer::UserAudioQualityPolicy::formatCodeToQualityTier(cand.format);
                        if (disk_cache_.pinTrackForContext(
                                active_user_id_,
                                cache::PinnedTrackEntry{
                                    context_uri,
                                    uri,
                                    cand.file_id_hex,
                                    extractTrackId(uri),
                                    static_cast<uint8_t>(chosen_tier),
                                })) {
                            (void)track_info_provider_.persistCachedTrackInfo(uri);
                            rec.state = ItemState::Downloaded;
                            rec.progress = 100;
                            rec.size_bytes = total_sz > 0 ? static_cast<uint64_t>(total_sz) : 0ULL;
                            rec.downloaded_bytes = rec.size_bytes;
                            rec.tier = static_cast<int32_t>(chosen_tier);
                            rec.pinned_file_id = cand.file_id_hex;
                            zero_copy_pinned = true;
                            pins_changed = true;
                        }
                        break;
                    }
                }
            } else if (blocking_reason == WaitingReason::None) {
                to_resolve.push_back({uri, network::AcquisitionIntent::BackgroundPrefetch});
            }

            if (!zero_copy_pinned) {
                rec.state = ItemState::Waiting;
                enqueueTrackLocked(uri);
            }
            item_deltas.push_back(buildItemSnapshotLocked(rec));
            items_.emplace(uri, std::move(rec));
        }

        ctx_deltas.push_back(buildContextSnapshotLocked(contexts_.at(context_uri), blocking_reason));
        total_snap = buildTotalProgressLocked(blocking_reason);
        persistActiveUserQueueLocked();
    }

    if (!to_resolve.empty()) {
        track_info_provider_.requestResolutionBatch(to_resolve);
    }

    worker_cv_.notify_all();
    for (const auto& item : item_deltas) {
        emitItemSnapshot(item);
    }
    for (const auto& ctx : ctx_deltas) {
        emitContextSnapshot(ctx);
    }
    emitTotalProgress(total_snap);
    if (pins_changed) {
        emitStorageStats(computeEffectiveStorageStats());
    }
    (void)active_user_copy;
    return 0;
}

int32_t OfflineDownloadManager::removeContext(const std::string& context_uri) {
    if (context_uri.empty()) return -1;

    std::vector<OfflineItemSnapshot> item_deltas;
    OfflineContextSnapshot ctx_delta;
    OfflineTotalProgress total_snap;
    bool unpinned_any = false;
    std::string user_id_copy;

    {
        std::lock_guard<std::mutex> lock(mutex_);
        if (active_user_id_.empty()) return -1;
        user_id_copy = active_user_id_;

        auto cit = contexts_.find(context_uri);
        if (cit == contexts_.end()) {
            unpinned_any = disk_cache_.unpinContext(active_user_id_, context_uri);
            ctx_delta.context_uri = context_uri;
            ctx_delta.state = ContextState::NotDownloaded;
            total_snap = buildTotalProgressLocked(evaluateBlockingReason());
        } else {
            const std::vector<std::string> track_uris = cit->second.track_uris;
            unpinned_any = disk_cache_.unpinContext(active_user_id_, context_uri);

            contexts_.erase(cit);
            context_order_.erase(
                std::remove(context_order_.begin(), context_order_.end(), context_uri),
                context_order_.end());

            for (const auto& uri : track_uris) {
                auto iit = items_.find(uri);
                if (iit == items_.end()) continue;
                auto& ctxs = iit->second.context_uris;
                ctxs.erase(std::remove(ctxs.begin(), ctxs.end(), context_uri), ctxs.end());
                if (ctxs.empty()) {
                    if (active_track_uri_ == uri) {
                        cancel_active_track_.store(true, std::memory_order_release);
                    }
                    removeTrackFromQueueLocked(uri);
                    OfflineItemSnapshot removed_snap;
                    removed_snap.track_uri = uri;
                    removed_snap.state = ItemState::NotDownloaded;
                    removed_snap.progress = 0;
                    removed_snap.size_bytes = 0;
                    removed_snap.tier = iit->second.tier;
                    removed_snap.error_code = ErrorCode::None;
                    removed_snap.playability = computePlayabilityForUriLocked(uri, nullptr);
                    item_deltas.push_back(std::move(removed_snap));
                    items_.erase(iit);
                }
            }

            ctx_delta.context_uri = context_uri;
            ctx_delta.state = ContextState::NotDownloaded;
            total_snap = buildTotalProgressLocked(evaluateBlockingReason());
            persistActiveUserQueueLocked();
        }
    }

    worker_cv_.notify_all();
    for (const auto& item : item_deltas) {
        emitItemSnapshot(item);
    }
    emitContextSnapshot(ctx_delta);
    emitTotalProgress(total_snap);
    if (unpinned_any) {
        emitStorageStats(computeEffectiveStorageStats());
    }
    (void)user_id_copy;
    return 0;
}

void OfflineDownloadManager::removeAll() {
    std::string user_copy;
    {
        std::lock_guard<std::mutex> lock(mutex_);
        if (active_user_id_.empty()) return;
        user_copy = active_user_id_;
        ++user_generation_;
        cancel_active_track_.store(true, std::memory_order_release);
        network::NativeTrafficController::instance().cancelByTagPrefix("offline:");
        contexts_.clear();
        context_order_.clear();
        items_.clear();
        pending_queue_.clear();
        active_track_uri_.clear();
        metadata_settled_transient_.clear();
        bulk_redownload_active_ = false;
        persistActiveUserQueueLocked();
    }
    disk_cache_.unpinAllForUser(user_copy);
    worker_cv_.notify_all();
    emitFullSnapshot();
}

int32_t OfflineDownloadManager::getTrackPlayability(const std::string& track_uri) const {
    if (track_uri.empty()) return 0;
    std::lock_guard<std::mutex> lock(mutex_);
    auto it = items_.find(track_uri);
    const ItemRecord* rec = (it != items_.end()) ? &it->second : nullptr;
    return static_cast<int32_t>(computePlayabilityForUriLocked(track_uri, rec));
}

cache::StorageStats OfflineDownloadManager::getStorageStats() const {
    return computeEffectiveStorageStats();
}

std::string OfflineDownloadManager::getSnapshotJson() const {
    std::string user_id;
    std::vector<OfflineContextSnapshot> ctxs;
    std::vector<OfflineItemSnapshot> items;
    OfflineTotalProgress total;
    {
        std::lock_guard<std::mutex> lock(mutex_);
        user_id = active_user_id_;
        const WaitingReason blocking_reason = evaluateBlockingReason();
        ctxs.reserve(context_order_.size());
        for (const auto& ctx_uri : context_order_) {
            auto cit = contexts_.find(ctx_uri);
            if (cit != contexts_.end()) {
                ctxs.push_back(buildContextSnapshotLocked(cit->second, blocking_reason));
            }
        }
        items.reserve(items_.size());
        for (const auto& [uri, item] : items_) {
            (void)uri;
            items.push_back(buildItemSnapshotLocked(item));
        }
        total = buildTotalProgressLocked(blocking_reason);
    }
    const auto storage = computeEffectiveStorageStats();
    return buildSnapshotJsonString(user_id, ctxs, items, total, storage);
}

BulkRedownloadPreflight OfflineDownloadManager::preflightBulkRedownload(int32_t target_tier) const {
    const auto parsed_tier =
        streamer::parseStreamQualityTier(target_tier).value_or(streamer::StreamQualityTier::High);
    const auto creds = auth_store_.snapshot();

    BulkRedownloadPreflight out;
    {
        std::lock_guard<std::mutex> lock(mutex_);
        for (const auto& [uri, item] : items_) {
            if (item.state == ItemState::Downloading ||
                item.state == ItemState::Waiting ||
                item.state == ItemState::WaitingForRedownload) {
                out.downloads_in_progress = true;
            }

            const auto info = track_info_provider_.getCached(uri);
            std::string target_fid;
            int32_t target_fmt = streamer::kOggVorbis160;
            if (info.has_value() && info->hasPlayableSource() && info->pass_through_url.empty()) {
                const auto plan = quality_policy_
                    ? quality_policy_->selectDownloadCandidates(
                          info->files, creds.catalogue, parsed_tier)
                    : streamer::ResolvedQualityPlan{};
                if (!plan.ordered_candidates.empty()) {
                    target_fid = plan.ordered_candidates.front().file_id_hex;
                    target_fmt = plan.ordered_candidates.front().format;
                }
            }

            const bool matches_existing =
                item.state == ItemState::Downloaded &&
                !item.pinned_file_id.empty() &&
                !target_fid.empty() &&
                item.pinned_file_id == target_fid;
            if (!matches_existing) {
                ++out.total_tracks;
                int64_t disk_sz = !target_fid.empty()
                    ? disk_cache_.readStreamTotalSize(target_fid)
                    : -1;
                if (disk_sz > 0) {
                    out.total_download_bytes += static_cast<uint64_t>(disk_sz);
                } else {
                    out.total_download_bytes += estimateTrackBytes(info, target_fmt);
                }
            }
        }
    }

    const auto storage = computeEffectiveStorageStats();
    out.has_sufficient_storage =
        (out.total_download_bytes == 0) ||
        (storage.free_bytes >= out.total_download_bytes &&
         (storage.free_bytes - out.total_download_bytes) >= min_free_bytes_reserve_);
    return out;
}

std::string OfflineDownloadManager::getBulkRedownloadPreflightJson(int32_t target_tier) const {
    const auto pf = preflightBulkRedownload(target_tier);
    std::string json = "{\"hasSufficientStorage\":";
    json.append(pf.has_sufficient_storage ? "true" : "false");
    json.append(",\"totalDownloadBytes\":");
    json.append(std::to_string(pf.total_download_bytes));
    json.append(",\"totalTracks\":");
    json.append(std::to_string(pf.total_tracks));
    json.append(",\"downloadsInProgress\":");
    json.append(pf.downloads_in_progress ? "true" : "false");
    json.push_back('}');
    return json;
}

int32_t OfflineDownloadManager::startBulkRedownload(int32_t target_tier) {
    const auto parsed_tier = streamer::parseStreamQualityTier(target_tier);
    if (!parsed_tier.has_value()) {
        return -1;
    }

    if (quality_policy_) {
        auto cfg = quality_policy_->settingsSnapshot();
        cfg.download_quality = *parsed_tier;
        quality_policy_->updateSettings(cfg);
    }

    const auto creds = auth_store_.snapshot();
    std::vector<OfflineItemSnapshot> item_deltas;
    std::vector<OfflineContextSnapshot> ctx_deltas;
    OfflineTotalProgress total_snap;

    {
        std::lock_guard<std::mutex> lock(mutex_);
        if (active_user_id_.empty()) return -1;
        bulk_redownload_active_ = true;
        bulk_target_tier_ = *parsed_tier;

        for (auto& [uri, item] : items_) {
            const auto info = track_info_provider_.getCached(uri);
            std::string target_fid;
            if (info.has_value() && info->hasPlayableSource() && info->pass_through_url.empty()) {
                const auto plan = quality_policy_
                    ? quality_policy_->selectDownloadCandidates(
                          info->files, creds.catalogue, *parsed_tier)
                    : streamer::ResolvedQualityPlan{};
                if (!plan.ordered_candidates.empty()) {
                    target_fid = plan.ordered_candidates.front().file_id_hex;
                }
            }

            if (item.state == ItemState::Downloaded &&
                !item.pinned_file_id.empty() &&
                !target_fid.empty() &&
                item.pinned_file_id == target_fid) {
                continue;
            }

            item.state = ItemState::WaitingForRedownload;
            item.is_redownload = true;
            item.progress = 0;
            item.downloaded_bytes = 0;
            item.error_code = ErrorCode::None;
            enqueueTrackLocked(uri);
            item_deltas.push_back(buildItemSnapshotLocked(item));
        }

        const WaitingReason reason = evaluateBlockingReason();
        for (const auto& ctx_uri : context_order_) {
            auto cit = contexts_.find(ctx_uri);
            if (cit != contexts_.end()) {
                ctx_deltas.push_back(buildContextSnapshotLocked(cit->second, reason));
            }
        }
        total_snap = buildTotalProgressLocked(reason);
    }

    worker_cv_.notify_all();
    for (const auto& item : item_deltas) {
        emitItemSnapshot(item);
    }
    for (const auto& ctx : ctx_deltas) {
        emitContextSnapshot(ctx);
    }
    emitTotalProgress(total_snap);
    return 0;
}

void OfflineDownloadManager::cancelBulkRedownload() {
    std::vector<OfflineItemSnapshot> item_deltas;
    std::vector<OfflineContextSnapshot> ctx_deltas;
    OfflineTotalProgress total_snap;
    bool changed = false;

    {
        std::lock_guard<std::mutex> lock(mutex_);
        if (!bulk_redownload_active_) {
            return;
        }
        bulk_redownload_active_ = false;
        changed = true;
        cancel_active_track_.store(true, std::memory_order_release);

        for (auto& [uri, item] : items_) {
            if (!item.is_redownload) continue;
            item.is_redownload = false;
            if (!item.pinned_file_id.empty() &&
                disk_cache_.isStreamComplete(item.pinned_file_id, kBlockSize)) {
                const int64_t sz = disk_cache_.readStreamTotalSize(item.pinned_file_id);
                item.state = ItemState::Downloaded;
                item.progress = 100;
                item.size_bytes = sz > 0 ? static_cast<uint64_t>(sz) : item.size_bytes;
                item.downloaded_bytes = item.size_bytes;
                item.error_code = ErrorCode::None;
                removeTrackFromQueueLocked(uri);
            } else {
                item.state = ItemState::Waiting;
                item.progress = 0;
                item.downloaded_bytes = 0;
            }
            item_deltas.push_back(buildItemSnapshotLocked(item));
        }

        const WaitingReason reason = evaluateBlockingReason();
        for (const auto& ctx_uri : context_order_) {
            auto cit = contexts_.find(ctx_uri);
            if (cit != contexts_.end()) {
                ctx_deltas.push_back(buildContextSnapshotLocked(cit->second, reason));
            }
        }
        total_snap = buildTotalProgressLocked(reason);
    }

    if (changed) {
        worker_cv_.notify_all();
        for (const auto& item : item_deltas) {
            emitItemSnapshot(item);
        }
        for (const auto& ctx : ctx_deltas) {
            emitContextSnapshot(ctx);
        }
        emitTotalProgress(total_snap);
    }
}

void OfflineDownloadManager::notifyStorageChanged() {
    emitStorageStats(computeEffectiveStorageStats());
}

void OfflineDownloadManager::setMinFreeBytesReserveForTest(uint64_t reserve_bytes) {
    std::lock_guard<std::mutex> lock(mutex_);
    min_free_bytes_reserve_ = reserve_bytes;
}

void OfflineDownloadManager::setFreeBytesOverrideForTest(std::optional<uint64_t> free_bytes_override) {
    std::lock_guard<std::mutex> lock(mutex_);
    free_bytes_override_ = free_bytes_override;
}

std::optional<OfflineItemSnapshot> OfflineDownloadManager::getItemSnapshotForTest(
    const std::string& track_uri) const {
    std::lock_guard<std::mutex> lock(mutex_);
    auto it = items_.find(track_uri);
    if (it == items_.end()) return std::nullopt;
    return buildItemSnapshotLocked(it->second);
}

std::optional<OfflineContextSnapshot> OfflineDownloadManager::getContextSnapshotForTest(
    const std::string& context_uri) const {
    std::lock_guard<std::mutex> lock(mutex_);
    auto it = contexts_.find(context_uri);
    if (it == contexts_.end()) return std::nullopt;
    return buildContextSnapshotLocked(it->second, evaluateBlockingReason());
}

void OfflineDownloadManager::workerLoop() {
    while (!stop_worker_.load(std::memory_order_acquire)) {
        std::string next_uri;
        uint64_t gen = 0;

        {
            std::unique_lock<std::mutex> lock(mutex_);
            worker_cv_.wait(lock, [this]() {
                if (stop_worker_.load(std::memory_order_acquire)) return true;
                if (pending_queue_.empty() || active_user_id_.empty()) return false;
                return evaluateBlockingReason() == WaitingReason::None;
            });
            if (stop_worker_.load(std::memory_order_acquire)) break;

            while (!pending_queue_.empty()) {
                std::string cand = std::move(pending_queue_.front());
                pending_queue_.pop_front();
                auto it = items_.find(cand);
                if (it != items_.end() &&
                    (it->second.state == ItemState::Waiting ||
                     it->second.state == ItemState::WaitingForRedownload)) {
                    next_uri = std::move(cand);
                    active_track_uri_ = next_uri;
                    cancel_active_track_.store(false, std::memory_order_release);
                    gen = user_generation_;
                    for (const auto& ctx_uri : it->second.context_uris) {
                        auto cit = contexts_.find(ctx_uri);
                        if (cit != contexts_.end()) {
                            cit->second.newly_requested = false;
                        }
                    }
                    break;
                }
            }
            if (next_uri.empty()) {
                continue;
            }
        }

        processSingleTrack(next_uri, gen);

        {
            std::lock_guard<std::mutex> lock(mutex_);
            if (active_track_uri_ == next_uri) {
                active_track_uri_.clear();
            }
            if (bulk_redownload_active_ && pending_queue_.empty()) {
                bulk_redownload_active_ = false;
            }
        }
    }
}

void OfflineDownloadManager::processSingleTrack(const std::string& track_uri,
                                                uint64_t expected_user_gen) {
    auto is_aborted = [this, expected_user_gen, &track_uri]() -> bool {
        if (stop_worker_.load(std::memory_order_acquire) ||
            cancel_active_track_.load(std::memory_order_acquire)) {
            return true;
        }
        std::lock_guard<std::mutex> lock(mutex_);
        if (user_generation_ != expected_user_gen ||
            active_user_id_.empty() ||
            items_.find(track_uri) == items_.end() ||
            evaluateBlockingReason() != WaitingReason::None) {
            return true;
        }
        return false;
    };

    auto emit_track_and_contexts = [this, expected_user_gen, &track_uri](bool include_storage) {
        std::optional<OfflineItemSnapshot> item_snap;
        std::vector<OfflineContextSnapshot> ctx_snaps;
        OfflineTotalProgress total_snap;
        {
            std::lock_guard<std::mutex> lock(mutex_);
            if (user_generation_ != expected_user_gen) return;
            auto it = items_.find(track_uri);
            const WaitingReason reason = evaluateBlockingReason();
            if (it != items_.end()) {
                item_snap = buildItemSnapshotLocked(it->second);
                for (const auto& ctx_uri : it->second.context_uris) {
                    auto cit = contexts_.find(ctx_uri);
                    if (cit != contexts_.end()) {
                        ctx_snaps.push_back(buildContextSnapshotLocked(cit->second, reason));
                    }
                }
            }
            total_snap = buildTotalProgressLocked(reason);
        }
        if (item_snap.has_value()) {
            emitItemSnapshot(*item_snap);
        }
        for (const auto& ctx : ctx_snaps) {
            emitContextSnapshot(ctx);
        }
        emitTotalProgress(total_snap);
        if (include_storage) {
            emitStorageStats(computeEffectiveStorageStats());
        }
    };

    auto pause_to_waiting = [this, expected_user_gen, &track_uri, &emit_track_and_contexts](
                                int32_t progress, uint64_t done_bytes) {
        {
            std::lock_guard<std::mutex> lock(mutex_);
            if (user_generation_ != expected_user_gen) return;
            auto it = items_.find(track_uri);
            if (it == items_.end()) return;
            it->second.state = it->second.is_redownload
                ? ItemState::WaitingForRedownload
                : ItemState::Waiting;
            if (progress > 0 || done_bytes > 0) {
                it->second.progress = std::clamp(progress, 0, 99);
                it->second.downloaded_bytes = done_bytes;
            }
            it->second.error_code = ErrorCode::None;
            enqueueTrackLocked(track_uri);
        }
        emit_track_and_contexts(/*include_storage=*/false);
    };

    auto fail_track = [this, expected_user_gen, &track_uri, &emit_track_and_contexts](ErrorCode err) {
        {
            std::lock_guard<std::mutex> lock(mutex_);
            if (user_generation_ != expected_user_gen) return;
            auto it = items_.find(track_uri);
            if (it == items_.end()) return;
            it->second.state = ItemState::Error;
            it->second.error_code = err;
            it->second.is_redownload = false;
        }
        emit_track_and_contexts(/*include_storage=*/false);
    };

    // Transition Waiting -> Downloading
    {
        std::lock_guard<std::mutex> lock(mutex_);
        if (user_generation_ != expected_user_gen) return;
        if (evaluateBlockingReason() != WaitingReason::None) {
            enqueueTrackLocked(track_uri);
            return;
        }
        auto it = items_.find(track_uri);
        if (it == items_.end()) return;
        it->second.state = ItemState::Downloading;
        it->second.error_code = ErrorCode::None;
    }
    emit_track_and_contexts(/*include_storage=*/false);

    // Step 1: Resolve TrackInfo
    std::optional<metadata::TrackInfo> info = track_info_provider_.getCached(track_uri);
    if (!info.has_value() || !info->hasPlayableSource()) {
        {
            std::lock_guard<std::mutex> lock(mutex_);
            metadata_settled_transient_.erase(track_uri);
        }
        track_info_provider_.requestResolution(
            track_uri, network::AcquisitionIntent::BackgroundPrefetch);

        bool settled = false;
        bool transient_failure = false;
        {
            std::unique_lock<std::mutex> lock(mutex_);
            worker_cv_.wait(lock, [&]() {
                if (stop_worker_.load(std::memory_order_acquire) ||
                    cancel_active_track_.load(std::memory_order_acquire) ||
                    user_generation_ != expected_user_gen ||
                    items_.find(track_uri) == items_.end() ||
                    evaluateBlockingReason() != WaitingReason::None) {
                    return true;
                }
                if (const auto cached = track_info_provider_.getCached(track_uri);
                    cached.has_value() && cached->hasPlayableSource()) {
                    return true;
                }
                auto sit = metadata_settled_transient_.find(track_uri);
                if (sit != metadata_settled_transient_.end()) {
                    settled = true;
                    transient_failure = sit->second;
                    return true;
                }
                return false;
            });
        }
        if (is_aborted()) {
            pause_to_waiting(0, 0);
            return;
        }
        info = track_info_provider_.getCached(track_uri);
        if (!info.has_value() || !info->hasPlayableSource()) {
            if (settled && !transient_failure) {
                fail_track(ErrorCode::NotAllowed);
            } else {
                fail_track(ErrorCode::Generic);
            }
            return;
        }
    }

    if (!info->pass_through_url.empty() || info->files.empty()) {
        fail_track(ErrorCode::NotAllowed);
        return;
    }

    // Step 2: Select Ogg candidates <= download_quality (or bulk redownload tier)
    const auto creds = auth_store_.snapshot();
    std::optional<streamer::StreamQualityTier> tier_override;
    {
        std::lock_guard<std::mutex> lock(mutex_);
        if (bulk_redownload_active_) {
            tier_override = bulk_target_tier_;
        }
    }
    const auto plan = quality_policy_
        ? quality_policy_->selectDownloadCandidates(info->files, creds.catalogue, tier_override)
        : streamer::ResolvedQualityPlan{};
    const auto& candidates = !plan.ordered_candidates.empty()
        ? plan.ordered_candidates
        : streamer::FileStreamerImpl::orderOggCandidates(info->files);
    if (candidates.empty()) {
        fail_track(ErrorCode::NotAllowed);
        return;
    }

    const network::CancelPredicate cancel_pred = is_aborted;
    bool tried_any_candidate = false;
    bool saw_restricted_only = true;
    bool saw_disk_full = false;

    for (const auto& candidate : candidates) {
        if (is_aborted()) {
            pause_to_waiting(0, 0);
            return;
        }
        tried_any_candidate = true;
        const std::string& fid = candidate.file_id_hex;
        const int32_t fmt = candidate.format;
        const auto chosen_tier = streamer::UserAudioQualityPolicy::formatCodeToQualityTier(fmt);

        {
            std::lock_guard<std::mutex> lock(mutex_);
            if (user_generation_ != expected_user_gen) return;
            auto it = items_.find(track_uri);
            if (it == items_.end()) return;
            it->second.active_file_id = fid;
            it->second.tier = static_cast<int32_t>(chosen_tier);
        }

        // Fast-path: already 100% cached stream + key -> verify & commit pin immediately.
        if (disk_cache_.isStreamComplete(fid, kBlockSize) &&
            playplay_client_.tryGetCachedPayload(fid).has_value()) {
            const int64_t total_sz = disk_cache_.readStreamTotalSize(fid);
            const auto storage = computeEffectiveStorageStats();
            (void)storage;
            (void)track_info_provider_.persistCachedTrackInfo(track_uri);

            std::vector<std::string> ctx_uris_to_pin;
            std::string user_copy;
            {
                std::lock_guard<std::mutex> lock(mutex_);
                if (user_generation_ != expected_user_gen) return;
                user_copy = active_user_id_;
                auto it = items_.find(track_uri);
                if (it == items_.end()) return;
                ctx_uris_to_pin = it->second.context_uris;
            }
            bool pin_ok = !user_copy.empty();
            for (const auto& ctx_uri : ctx_uris_to_pin) {
                if (!disk_cache_.pinTrackForContext(
                        user_copy,
                        cache::PinnedTrackEntry{
                            ctx_uri,
                            track_uri,
                            fid,
                            extractTrackId(track_uri),
                            static_cast<uint8_t>(chosen_tier),
                        })) {
                    pin_ok = false;
                    break;
                }
            }
            if (!pin_ok) {
                fail_track(ErrorCode::DiskFull);
                return;
            }
            {
                std::lock_guard<std::mutex> lock(mutex_);
                if (user_generation_ != expected_user_gen) return;
                auto it = items_.find(track_uri);
                if (it == items_.end()) return;
                const std::string old_fid = it->second.pinned_file_id;
                it->second.state = ItemState::Downloaded;
                it->second.progress = 100;
                it->second.size_bytes = total_sz > 0 ? static_cast<uint64_t>(total_sz) : 0ULL;
                it->second.downloaded_bytes = it->second.size_bytes;
                it->second.tier = static_cast<int32_t>(chosen_tier);
                it->second.pinned_file_id = fid;
                it->second.active_file_id.clear();
                it->second.error_code = ErrorCode::None;
                it->second.is_redownload = false;
                (void)old_fid;
            }
            emit_track_and_contexts(/*include_storage=*/true);
            return;
        }

        // Step 3: Disk space preflight
        {
            const int64_t known_sz = disk_cache_.readStreamTotalSize(fid);
            const uint64_t est_bytes = (known_sz > 0)
                ? static_cast<uint64_t>(known_sz)
                : estimateTrackBytes(info, fmt);
            const auto storage = computeEffectiveStorageStats();
            if (storage.free_bytes < est_bytes ||
                (storage.free_bytes - est_bytes) < min_free_bytes_reserve_) {
                saw_disk_full = true;
                break;
            }
        }

        // Step 4: Acquire PlayPlay key (.ppk) via BackgroundPrefetch (P3 + FailFastOffline)
        if (!playplay_client_.tryGetCachedPayload(fid).has_value()) {
            const auto pp = playplay_client_.acquireObfuscatedKey(
                fid, network::AcquisitionIntent::BackgroundPrefetch, cancel_pred);
            if (is_aborted()) {
                pause_to_waiting(0, 0);
                return;
            }
            if (!pp.isResolved()) {
                if (pp.isRestricted()) {
                    continue;  // Try next candidate bitrate
                }
                saw_restricted_only = false;
                if (evaluateBlockingReason() != WaitingReason::None) {
                    pause_to_waiting(0, 0);
                    return;
                }
                break;
            }
        }

        // Step 5: Best-effort Chunk 0 head download (non-fatal unless aborted/offline)
        if (head_manager_.lookupCachedHeadFile(fid).empty()) {
            const std::string head_path = disk_cache_.resolveHeadPath(fid);
            (void)head_fetch_fn_(fid, head_path, cancel_pred);
            if (is_aborted()) {
                pause_to_waiting(0, 0);
                return;
            }
        }

        // Step 6: Resolve CDN URLs via StorageResolveClient
        auto sr = storage_resolve_.resolveAudioFile(
            fmt, fid, network::AcquisitionIntent::BackgroundPrefetch, cancel_pred);
        if (is_aborted()) {
            pause_to_waiting(0, 0);
            return;
        }
        if (!sr.isResolved()) {
            if (sr.isRestricted() || sr.isNotFound()) {
                continue;  // Try next candidate bitrate
            }
            saw_restricted_only = false;
            if (sr.isOffline() || evaluateBlockingReason() != WaitingReason::None) {
                pause_to_waiting(0, 0);
                return;
            }
            break;
        }

        saw_restricted_only = false;
        std::vector<std::string> cdn_urls = sr.cdn_urls;
        bool url_refreshed = false;

        auto fetch_block = [&](size_t block_idx,
                               size_t req_len,
                               network::HttpRangeResult& out_res) -> bool {
            const int64_t offset = static_cast<int64_t>(static_cast<uint64_t>(block_idx) * kBlockSize);
            for (int attempt = 0; attempt < 2; ++attempt) {
                for (const auto& url : cdn_urls) {
                    if (is_aborted()) return false;
                    out_res = range_fetch_fn_(url, offset, req_len, cancel_pred);
                    if (out_res.isSuccess() && !out_res.data.empty()) {
                        return true;
                    }
                    if (out_res.status == network::RangeFetchStatus::Canceled || is_aborted()) {
                        return false;
                    }
                    if (out_res.status == network::RangeFetchStatus::Offline) {
                        return false;
                    }
                }
                if (out_res.status == network::RangeFetchStatus::ExpiredOrForbidden && !url_refreshed) {
                    url_refreshed = true;
                    const auto refreshed = storage_resolve_.resolveAudioFile(
                        fmt, fid, network::AcquisitionIntent::BackgroundPrefetch, cancel_pred,
                        /*force_refresh=*/true);
                    if (refreshed.isResolved()) {
                        cdn_urls = refreshed.cdn_urls;
                        continue;
                    }
                }
                break;
            }
            return false;
        };

        // Step 7: Sequential 64 KiB block download
        int64_t total_size = disk_cache_.readStreamTotalSize(fid);
        uint64_t done_bytes = 0;
        int32_t last_pct = 0;

        if (total_size <= 0) {
            network::HttpRangeResult blk0;
            if (!fetch_block(0, kBlockSize, blk0)) {
                if (is_aborted() || blk0.status == network::RangeFetchStatus::Offline) {
                    pause_to_waiting(0, 0);
                    return;
                }
                if (blk0.status == network::RangeFetchStatus::ExpiredOrForbidden) {
                    continue;
                }
                fail_track(ErrorCode::Generic);
                return;
            }
            total_size = (blk0.total_size > 0)
                ? blk0.total_size
                : static_cast<int64_t>(blk0.data.size());
            if (total_size <= 0) {
                fail_track(ErrorCode::Generic);
                return;
            }
            const auto storage = computeEffectiveStorageStats();
            const uint64_t total_u64 = static_cast<uint64_t>(total_size);
            if (storage.free_bytes < total_u64 ||
                (storage.free_bytes - total_u64) < min_free_bytes_reserve_) {
                fail_track(ErrorCode::DiskFull);
                return;
            }
            disk_cache_.writeStreamTotalSize(fid, total_size, kBlockSize);
            disk_cache_.writeStreamBlock(fid, 0, blk0.data.data(), blk0.data.size());
            if (!disk_cache_.hasStreamBlock(fid, 0, blk0.data.size())) {
                fail_track(ErrorCode::DiskFull);
                return;
            }
        }

        const size_t total_blocks = static_cast<size_t>(
            (static_cast<uint64_t>(total_size) + kBlockSize - 1U) / kBlockSize);
        {
            std::lock_guard<std::mutex> lock(mutex_);
            if (user_generation_ != expected_user_gen) return;
            auto it = items_.find(track_uri);
            if (it == items_.end()) return;
            it->second.size_bytes = static_cast<uint64_t>(total_size);
        }

        bool blocks_ok = true;
        for (size_t b = 0; b < total_blocks; ++b) {
            if (is_aborted()) {
                pause_to_waiting(last_pct, done_bytes);
                return;
            }
            const int64_t b_start = static_cast<int64_t>(static_cast<uint64_t>(b) * kBlockSize);
            const size_t exp_len = static_cast<size_t>(
                std::min<int64_t>(static_cast<int64_t>(kBlockSize), total_size - b_start));

            if (!disk_cache_.hasStreamBlock(fid, b, exp_len)) {
                const auto storage = computeEffectiveStorageStats();
                if (storage.free_bytes < exp_len) {
                    fail_track(ErrorCode::DiskFull);
                    return;
                }
                network::HttpRangeResult res;
                if (!fetch_block(b, exp_len, res) || res.data.size() != exp_len) {
                    if (is_aborted() || res.status == network::RangeFetchStatus::Offline) {
                        pause_to_waiting(last_pct, done_bytes);
                        return;
                    }
                    blocks_ok = false;
                    break;
                }
                disk_cache_.writeStreamBlock(fid, b, res.data.data(), res.data.size());
                if (!disk_cache_.hasStreamBlock(fid, b, exp_len)) {
                    fail_track(ErrorCode::DiskFull);
                    return;
                }
            }

            done_bytes += static_cast<uint64_t>(exp_len);
            const int32_t pct = std::min<int32_t>(
                99,
                static_cast<int32_t>((done_bytes * 100ULL) / static_cast<uint64_t>(total_size)));
            if (pct != last_pct) {
                last_pct = pct;
                {
                    std::lock_guard<std::mutex> lock(mutex_);
                    if (user_generation_ != expected_user_gen) return;
                    auto it = items_.find(track_uri);
                    if (it == items_.end()) return;
                    it->second.progress = pct;
                    it->second.downloaded_bytes = done_bytes;
                    it->second.size_bytes = static_cast<uint64_t>(total_size);
                }
                emit_track_and_contexts(/*include_storage=*/false);
            }
        }

        if (!blocks_ok) {
            if (evaluateBlockingReason() != WaitingReason::None) {
                pause_to_waiting(last_pct, done_bytes);
                return;
            }
            fail_track(ErrorCode::Generic);
            return;
        }

        // Step 8: Strict completeness check BEFORE atomic pin commit
        if (!disk_cache_.isStreamComplete(fid, kBlockSize) ||
            !playplay_client_.tryGetCachedPayload(fid).has_value()) {
            fail_track(ErrorCode::Generic);
            return;
        }

        (void)track_info_provider_.persistCachedTrackInfo(track_uri);

        std::vector<std::string> ctx_uris_to_pin;
        std::string user_copy;
        std::string old_pinned_fid;
        {
            std::lock_guard<std::mutex> lock(mutex_);
            if (user_generation_ != expected_user_gen) return;
            user_copy = active_user_id_;
            auto it = items_.find(track_uri);
            if (it == items_.end()) return;
            ctx_uris_to_pin = it->second.context_uris;
            old_pinned_fid = it->second.pinned_file_id;
        }

        bool pin_ok = !user_copy.empty();
        for (const auto& ctx_uri : ctx_uris_to_pin) {
            if (!disk_cache_.pinTrackForContext(
                    user_copy,
                    cache::PinnedTrackEntry{
                        ctx_uri,
                        track_uri,
                        fid,
                        extractTrackId(track_uri),
                        static_cast<uint8_t>(chosen_tier),
                    })) {
                pin_ok = false;
                break;
            }
        }
        if (!pin_ok) {
            fail_track(ErrorCode::DiskFull);
            return;
        }

        {
            std::lock_guard<std::mutex> lock(mutex_);
            if (user_generation_ != expected_user_gen) return;
            auto it = items_.find(track_uri);
            if (it == items_.end()) return;
            it->second.state = ItemState::Downloaded;
            it->second.progress = 100;
            it->second.size_bytes = static_cast<uint64_t>(total_size);
            it->second.downloaded_bytes = static_cast<uint64_t>(total_size);
            it->second.tier = static_cast<int32_t>(chosen_tier);
            it->second.pinned_file_id = fid;
            it->second.active_file_id.clear();
            it->second.error_code = ErrorCode::None;
            it->second.is_redownload = false;
        }

        if (!old_pinned_fid.empty() && old_pinned_fid != fid) {
            disk_cache_.pruneVolatileCache();
        }
        emit_track_and_contexts(/*include_storage=*/true);
        return;
    }

    if (saw_disk_full) {
        fail_track(ErrorCode::DiskFull);
    } else if (tried_any_candidate && saw_restricted_only) {
        fail_track(ErrorCode::NotAllowed);
    } else {
        fail_track(ErrorCode::Generic);
    }
}

}  // namespace spotify::offline
