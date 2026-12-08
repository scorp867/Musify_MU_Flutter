#include "FileStreamerImpl.h"

#include "UserAudioQualityPolicy.h"
#include "../cache/DiskCache.h"
#include "../network/CurlMultiReactor.h"
#include "../network/HttpRangeStreamCache.h"
#include "../network/NativeLog.h"

#include <algorithm>
#include <atomic>
#include <condition_variable>

#define FS_LOG_TAG "MusifyFileStreamer"
#define FS_LOGI(...) \
    ::spotify::network::native_log_print(ANDROID_LOG_INFO, FS_LOG_TAG, "[FILE-STREAMER] ", __VA_ARGS__)
#define FS_LOGW(...) \
    ::spotify::network::native_log_print(ANDROID_LOG_WARN, FS_LOG_TAG, "[FILE-STREAMER] ", __VA_ARGS__)

namespace spotify::streamer {

namespace {

constexpr int32_t kOggPriorityOrder[3] = {
    kOggVorbis320,
    kOggVorbis160,
    kOggVorbis96,
};
constexpr size_t kDistinct403ThresholdForTierRestriction = 3;
constexpr size_t kMaxUnavailableFileEntries = 512;

struct PlayPlayAsyncState {
    std::mutex mutex;
    std::condition_variable cv;
    bool done{false};
    drm::PlayPlayResult result;
    std::atomic<bool> abort_pp{false};
};

struct CancelPredicateGate {
    std::mutex mu;
    bool closed{false};
    network::CancelPredicate pred;

    [[nodiscard]] bool isCanceled() {
        std::lock_guard<std::mutex> lk(mu);
        if (closed || !pred) {
            return false;
        }
        return pred();
    }

    void close() {
        std::lock_guard<std::mutex> lk(mu);
        closed = true;
        pred = nullptr;
    }
};

struct CancelGateGuard {
    std::shared_ptr<CancelPredicateGate> gate;
    ~CancelGateGuard() {
        if (gate) gate->close();
    }
};

StreamResolutionStatus mapStorageErrorStatus(const content_delivery::StorageResolveResult& sr) noexcept {
    switch (sr.status) {
        case content_delivery::StorageResolveStatus::Resolved:
            return StreamResolutionStatus::Ok;
        case content_delivery::StorageResolveStatus::Canceled:
            return StreamResolutionStatus::Canceled;
        case content_delivery::StorageResolveStatus::Offline:
            return StreamResolutionStatus::Offline;
        case content_delivery::StorageResolveStatus::Restricted:
            return StreamResolutionStatus::Restricted;
        case content_delivery::StorageResolveStatus::NotFound:
            return StreamResolutionStatus::NotFound;
        case content_delivery::StorageResolveStatus::RateLimited:
            return StreamResolutionStatus::RateLimited;
        case content_delivery::StorageResolveStatus::Timeout:
            return StreamResolutionStatus::Timeout;
        case content_delivery::StorageResolveStatus::TlsError:
            return StreamResolutionStatus::TlsError;
        case content_delivery::StorageResolveStatus::NetworkError:
            return StreamResolutionStatus::NetworkError;
        case content_delivery::StorageResolveStatus::AuthError:
            return StreamResolutionStatus::AuthError;
        case content_delivery::StorageResolveStatus::Unresolved:
            return StreamResolutionStatus::Failed;
    }
    return StreamResolutionStatus::Failed;
}

bool isNetworkUnreachableError(StreamResolutionStatus status) noexcept {
    switch (status) {
        case StreamResolutionStatus::Offline:
        case StreamResolutionStatus::Timeout:
        case StreamResolutionStatus::NetworkError:
        case StreamResolutionStatus::Failed:
            return true;
        case StreamResolutionStatus::Ok:
        case StreamResolutionStatus::Canceled:
        case StreamResolutionStatus::Restricted:
        case StreamResolutionStatus::NotFound:
        case StreamResolutionStatus::RateLimited:
        case StreamResolutionStatus::TlsError:
        case StreamResolutionStatus::AuthError:
            return false;
    }
    return false;
}

} // namespace

struct FileStreamerImpl::TaskTracker {
    std::mutex mutex;
    std::condition_variable cv;
    std::atomic<bool> shutting_down{false};
    std::atomic<uint32_t> pending_tasks{0};
    std::vector<std::shared_ptr<PlayPlayAsyncState>> active_states;
};

FileStreamerImpl::FileStreamerImpl(
    content_delivery::HeadFileManager& head_manager,
    content_delivery::StorageResolveClient& storage_resolve,
    drm::PlayPlayLicenseClient& playplay_client,
    network::AuthSessionStore& auth_store,
    std::shared_ptr<IAudioQualityPolicy> quality_policy)
    : head_manager_(head_manager),
      storage_resolve_(storage_resolve),
      playplay_client_(playplay_client),
      auth_store_(auth_store),
      quality_policy_(quality_policy ? std::move(quality_policy)
                                     : std::make_shared<UserAudioQualityPolicy>()),
      task_tracker_(std::make_shared<TaskTracker>()) {}

FileStreamerImpl::~FileStreamerImpl() {
    if (!task_tracker_) return;
    task_tracker_->shutting_down.store(true, std::memory_order_release);
    std::vector<std::shared_ptr<PlayPlayAsyncState>> snapshot;
    {
        std::lock_guard<std::mutex> lk(task_tracker_->mutex);
        snapshot = task_tracker_->active_states;
    }
    for (const auto& st : snapshot) {
        if (st) {
            st->abort_pp.store(true, std::memory_order_release);
        }
    }
    network::NativeTrafficController::instance().cancelByTagPrefix("playplay:");

    std::unique_lock<std::mutex> lk(task_tracker_->mutex);
    task_tracker_->cv.wait(lk, [this]() {
        return task_tracker_->pending_tasks.load(std::memory_order_acquire) == 0;
    });
}

void FileStreamerImpl::setQualityPolicy(std::shared_ptr<IAudioQualityPolicy> policy) {
    if (!policy) return;
    std::lock_guard<std::mutex> lock(policy_mutex_);
    quality_policy_ = std::move(policy);
}

std::shared_ptr<IAudioQualityPolicy> FileStreamerImpl::qualityPolicy() const {
    std::lock_guard<std::mutex> lock(policy_mutex_);
    return quality_policy_;
}

ActiveQualityTelemetry FileStreamerImpl::activeQualityTelemetry() const {
    std::lock_guard<std::mutex> lock(telemetry_mutex_);
    return telemetry_;
}

void FileStreamerImpl::recordActiveStreamQuality(int32_t format_code,
                                                 bool from_disk_cache,
                                                 bool is_local_file) const {
    const auto policy = qualityPolicy();
    const auto ctx = buildQualityContextLocked();
    ResolvedQualityPlan plan;
    if (policy) {
        plan = policy->selectCandidates({}, ctx);
    }
    std::lock_guard<std::mutex> lock(telemetry_mutex_);
    telemetry_.active_format_code = format_code;
    telemetry_.requested_tier = plan.requested_tier;
    telemetry_.effective_target_tier = plan.effective_target_tier;
    telemetry_.target_available = plan.target_available;
    telemetry_.from_disk_cache = from_disk_cache;
    telemetry_.is_local_file = is_local_file;
}

void FileStreamerImpl::resetRestrictedStateIfSessionChangedLocked(uint64_t session_gen) const {
    if (restricted_session_gen_ != session_gen) {
        restricted_formats_.clear();
        unavailable_file_ids_.clear();
        format_403_files_.clear();
        restricted_session_gen_ = session_gen;
    }
}

QualityPolicyContext FileStreamerImpl::buildQualityContextLocked() const {
    const auto creds = auth_store_.snapshot();
    const auto& traffic = network::NativeTrafficController::instance();
    const auto policy = qualityPolicy();

    QualityPolicyContext ctx;
    ctx.catalogue = creds.catalogue;
    ctx.network_quality = traffic.networkQuality();
    ctx.has_active_route = traffic.isOnline();
    if (policy) {
        ctx.transport = policy->transportSnapshot();
    }
    ctx.offline_mode_active = false;
    if (!ctx.has_active_route) {
        ctx.transport = NetworkTransportKind::Offline;
    }

    {
        std::lock_guard<std::mutex> lock(restricted_mutex_);
        if (restricted_session_gen_ == creds.generation) {
            ctx.restricted_formats = restricted_formats_;
            ctx.unavailable_file_ids = unavailable_file_ids_;
        }
    }
    return ctx;
}

std::vector<metadata::AudioFileDescriptor> FileStreamerImpl::orderOggCandidates(
    const std::vector<metadata::AudioFileDescriptor>& files) {
    std::vector<metadata::AudioFileDescriptor> ordered;
    ordered.reserve(3);
    for (const int32_t fmt : kOggPriorityOrder) {
        for (const auto& f : files) {
            if (f.format == fmt && !f.file_id_hex.empty()) {
                ordered.push_back(f);
            }
        }
    }
    return ordered;
}

ResolvedQualityPlan FileStreamerImpl::planOggCandidatesForSession(
    const std::vector<metadata::AudioFileDescriptor>& files) const {
    const auto policy = qualityPolicy();
    if (!policy) {
        ResolvedQualityPlan fallback;
        fallback.ordered_candidates = orderOggCandidates(files);
        return fallback;
    }
    const auto ctx = buildQualityContextLocked();
    return policy->selectCandidates(files, ctx);
}

std::vector<metadata::AudioFileDescriptor> FileStreamerImpl::orderOggCandidatesForSession(
    const std::vector<metadata::AudioFileDescriptor>& files) const {
    return planOggCandidatesForSession(files).ordered_candidates;
}

void FileStreamerImpl::markFormatRestrictedForSession(int32_t format_code) {
    const uint64_t session_gen = auth_store_.snapshot().generation;
    std::lock_guard<std::mutex> lock(restricted_mutex_);
    resetRestrictedStateIfSessionChangedLocked(session_gen);
    if (restricted_formats_.insert(format_code).second) {
        FS_LOGI("Marked Ogg format=%d tier-restricted for session generation=%llu",
                static_cast<int>(format_code),
                static_cast<unsigned long long>(session_gen));
    }
}

void FileStreamerImpl::markFileUnavailableForSession(
    int32_t format_code,
    const std::string& file_id_hex,
    int32_t http_status) {
    if (file_id_hex.empty()) return;
    const uint64_t session_gen = auth_store_.snapshot().generation;
    std::lock_guard<std::mutex> lock(restricted_mutex_);
    resetRestrictedStateIfSessionChangedLocked(session_gen);
    if (unavailable_file_ids_.size() >= kMaxUnavailableFileEntries) {
        unavailable_file_ids_.clear();
    }
    unavailable_file_ids_.insert(file_id_hex);

    if (http_status == 403) {
        auto& files_403 = format_403_files_[format_code];
        files_403.insert(file_id_hex);
        if (files_403.size() >= kDistinct403ThresholdForTierRestriction &&
            restricted_formats_.insert(format_code).second) {
            FS_LOGW("Elevated Ogg format=%d to session tier-restricted after %zu distinct 403 tracks (gen=%llu)",
                    static_cast<int>(format_code),
                    files_403.size(),
                    static_cast<unsigned long long>(session_gen));
        }
    }
}

std::optional<metadata::AudioFileDescriptor> FileStreamerImpl::selectPrimaryOggFile(
    const std::vector<metadata::AudioFileDescriptor>& files) {
    for (const int32_t fmt : kOggPriorityOrder) {
        for (const auto& f : files) {
            if (f.format == fmt && !f.file_id_hex.empty()) {
                return f;
            }
        }
    }
    return std::nullopt;
}

std::string FileStreamerImpl::selectOggHeadFileId(
    const std::vector<metadata::AudioFileDescriptor>& files) {
    const auto primary = selectPrimaryOggFile(files);
    return primary ? primary->file_id_hex : std::string{};
}

std::string FileStreamerImpl::lookupCachedHeadFile(const std::string& ogg_file_id_hex) const {
    return head_manager_.lookupCachedHeadFile(ogg_file_id_hex);
}

std::string FileStreamerImpl::acquireHeadFile(
    const std::string& ogg_file_id_hex,
    const network::CancelPredicate& cancel_pred) {
    return head_manager_.acquireHeadFile(ogg_file_id_hex, cancel_pred);
}

void FileStreamerImpl::prefetchTrackHead(const metadata::TrackInfo& info) {
    const auto ordered = orderOggCandidatesForSession(info.files);
    if (!ordered.empty() && !ordered.front().file_id_hex.empty()) {
        head_manager_.prefetchHeadAsync(ordered.front().file_id_hex);
    }
}

std::string FileStreamerImpl::currentCacheDir() const {
    return head_manager_.currentCacheDir();
}

bool FileStreamerImpl::hasCachedFullTrackStream(const metadata::TrackInfo& info) const {
    if (!info.pass_through_url.empty()) return false;
    const auto candidates = orderOggCandidatesForSession(info.files);
    if (candidates.empty()) return false;

    auto& disk_cache = head_manager_.diskCache();
    // Only consider complete disk hit fast-path sufficient when the top preferred candidate is
    // complete (or when offline/app-offline, any candidate or active-user pinned download suffices).
    const auto& top = candidates.front();
    if (disk_cache.isStreamComplete(
            top.file_id_hex, network::HttpRangeStreamCache::kBlockSize) &&
        playplay_client_.tryGetCachedPayload(top.file_id_hex).has_value()) {
        return true;
    }

    const auto policy = qualityPolicy();
    const bool offline = !network::NativeTrafficController::instance().isOnline() ||
                         (policy && policy->offlineModeSnapshot());
    if (!offline) {
        return false;
    }
    for (const auto& candidate : candidates) {
        if (disk_cache.isStreamComplete(
                candidate.file_id_hex, network::HttpRangeStreamCache::kBlockSize) &&
            playplay_client_.tryGetCachedPayload(candidate.file_id_hex).has_value()) {
            return true;
        }
    }
    if (const auto pin = disk_cache.findActiveUserPinForTrack(info.uri)) {
        if (disk_cache.isStreamComplete(
                pin->file_id_hex, network::HttpRangeStreamCache::kBlockSize) &&
            playplay_client_.tryGetCachedPayload(pin->file_id_hex).has_value()) {
            return true;
        }
    }
    return false;
}

bool FileStreamerImpl::hasCachedOfflinePlayableStream(const metadata::TrackInfo& info) const {
    if (!info.pass_through_url.empty() || !info.hasPlayableSource()) return false;
    const auto candidates = orderOggCandidatesForSession(info.files);
    for (const auto& candidate : candidates) {
        if (tryOfflineDiskCacheHit(candidate.format, candidate.file_id_hex, /*allow_partial=*/false)
                .has_value()) {
            return true;
        }
    }
    auto& disk_cache = head_manager_.diskCache();
    if (const auto pin = disk_cache.findActiveUserPinForTrack(info.uri)) {
        for (const auto& file : info.files) {
            if (file.file_id_hex == pin->file_id_hex &&
                tryOfflineDiskCacheHit(file.format, file.file_id_hex, /*allow_partial=*/false)
                    .has_value()) {
                return true;
            }
        }
    }
    return false;
}

int32_t FileStreamerImpl::getTrackPlayability(
    const metadata::TrackInfoProvider& track_info_provider,
    const std::string& track_uri) const {
    if (track_uri.empty()) return 0;
    const auto info = track_info_provider.getCached(track_uri);
    if (!info.has_value() || !info->pass_through_url.empty() || !info->hasPlayableSource()) {
        return 0;
    }
    auto& disk_cache = head_manager_.diskCache();
    if (const auto pin = disk_cache.findActiveUserPinForTrack(track_uri)) {
        if (disk_cache.isStreamComplete(
                pin->file_id_hex, network::HttpRangeStreamCache::kBlockSize) &&
            playplay_client_.tryGetCachedPayload(pin->file_id_hex).has_value()) {
            return 2;  // Downloaded (explicitly pinned + complete + key + TrackInfo)
        }
    }
    if (hasCachedOfflinePlayableStream(*info)) {
        return 1;  // CachedComplete (volatile complete cache + key + TrackInfo)
    }
    return 0;  // Unavailable
}

std::optional<ResolvedFullStream> FileStreamerImpl::tryOfflineDiskCacheHit(
    int32_t format_code,
    const std::string& file_id_hex,
    bool allow_partial) const {
    if (file_id_hex.empty()) {
        return std::nullopt;
    }

    const auto cached_f1 = playplay_client_.tryGetCachedPayload(file_id_hex);
    if (!cached_f1.has_value()) {
        return std::nullopt;
    }

    auto& disk_cache = head_manager_.diskCache();
    const auto prefix_info = disk_cache.measureContiguousCachedPrefix(
        file_id_hex, network::HttpRangeStreamCache::kBlockSize);
    const std::string head_path = head_manager_.lookupCachedHeadFile(file_id_hex);

    const bool has_prefix_blocks =
        (prefix_info.total_size > 0 && prefix_info.contiguous_bytes > 0);
    const bool has_head_only = allow_partial && !head_path.empty();

    if (!prefix_info.is_complete && !allow_partial) {
        return std::nullopt;
    }
    if (!prefix_info.is_complete && !has_prefix_blocks && !has_head_only) {
        return std::nullopt;
    }

    ResolvedFullStream out;
    const auto cached_sr = storage_resolve_.tryGetCached(format_code, file_id_hex);
    if (cached_sr.isResolved()) {
        out.cdn_url = cached_sr.cdn_urls.front();
        out.cdn_urls = cached_sr.cdn_urls;
    } else {
        out.cdn_url = std::string(network::HttpRangeStreamCache::kOfflineSyntheticUrlPrefix) +
                      file_id_hex;
        out.cdn_urls.push_back(out.cdn_url);
    }
    out.head_file_path = head_path;
    out.format_code = format_code;
    out.file_id_hex = file_id_hex;
    out.obfuscated_key = *cached_f1;
    out.encryption_scheme = StreamEncryptionScheme::PlayPlayAesCtr;
    out.is_complete_offline = prefix_info.is_complete;
    out.is_partial_offline = !prefix_info.is_complete;
    out.cached_prefix_bytes = prefix_info.contiguous_bytes;
    out.status = StreamResolutionStatus::Ok;
    return out;
}

ResolvedFullStream FileStreamerImpl::resolveOggStreamForFile(
    int32_t format_code,
    const std::string& file_id_hex,
    const network::CancelPredicate& cancel_pred,
    network::AcquisitionIntent intent) {
    return resolveOggStreamInternal(
        format_code, file_id_hex, cancel_pred, intent, /*force_refresh=*/false);
}

ResolvedFullStream FileStreamerImpl::refreshOggStreamUrls(
    int32_t format_code,
    const std::string& file_id_hex,
    const network::CancelPredicate& cancel_pred) {
    storage_resolve_.invalidate(format_code, file_id_hex);
    return resolveOggStreamInternal(
        format_code,
        file_id_hex,
        cancel_pred,
        network::AcquisitionIntent::InteractivePlayback,
        /*force_refresh=*/true);
}

ResolvedFullStream FileStreamerImpl::resolveOggStreamInternal(
    int32_t format_code,
    const std::string& file_id_hex,
    const network::CancelPredicate& cancel_pred,
    network::AcquisitionIntent intent,
    bool force_refresh) {
    ResolvedFullStream out;
    out.format_code = format_code;
    out.file_id_hex = file_id_hex;
    out.encryption_scheme = StreamEncryptionScheme::PlayPlayAesCtr;

    if (file_id_hex.empty() || format_code < 0) {
        out.status = StreamResolutionStatus::Failed;
        out.error_message = "Invalid fileId or format code";
        return out;
    }
    if (cancel_pred && cancel_pred()) {
        out.status = StreamResolutionStatus::Canceled;
        out.error_message = "Canceled";
        return out;
    }

    const bool route_online = network::NativeTrafficController::instance().isOnline();

    if (!force_refresh) {
        if (!route_online) {
            if (auto offline_hit = tryOfflineDiskCacheHit(
                    format_code, file_id_hex, /*allow_partial=*/false)) {
                FS_LOGI("Offline DiskCache+PlayPlay hit (fileId=%s, format=%d, complete=%d, prefixBytes=%lld)",
                        file_id_hex.c_str(),
                        static_cast<int>(format_code),
                        offline_hit->is_complete_offline ? 1 : 0,
                        static_cast<long long>(offline_hit->cached_prefix_bytes));
                return *offline_hit;
            }
            if (intent == network::AcquisitionIntent::BackgroundPrefetch) {
                out.status = StreamResolutionStatus::Offline;
                out.error_message = "Device is offline and stream is not cached";
                return out;
            }
            FS_LOGI("Offline uncached stream for interactive playback (fileId=%s, format=%d); using WaitForOnline",
                    file_id_hex.c_str(),
                    static_cast<int>(format_code));
        } else {
            // Complete stream + PlayPlay key already cached on disk for this policy-selected format:
            // avoid blocking on /storage-resolve even if Wi-Fi has degraded/no WAN internet.
            if (auto complete_hit = tryOfflineDiskCacheHit(
                    format_code, file_id_hex, /*allow_partial=*/false)) {
                FS_LOGI("Instant complete DiskCache+PlayPlay hit (fileId=%s, format=%d)",
                        file_id_hex.c_str(),
                        static_cast<int>(format_code));
                return *complete_hit;
            }
        }
    } else if (!route_online && intent == network::AcquisitionIntent::BackgroundPrefetch) {
        out.status = StreamResolutionStatus::Offline;
        out.error_message = "Cannot refresh CDN URLs for prefetch while offline";
        return out;
    }

    std::optional<crypto::keymachine::Payload16> cached_f1 =
        playplay_client_.tryGetCachedPayload(file_id_hex);

    auto sr_abort = std::make_shared<std::atomic<bool>>(false);
    auto cancel_gate = std::make_shared<CancelPredicateGate>();
    cancel_gate->pred = cancel_pred;
    CancelGateGuard cancel_gate_guard{cancel_gate};
    std::shared_ptr<PlayPlayAsyncState> pp_state;

    if (!cached_f1.has_value() &&
        task_tracker_ &&
        !task_tracker_->shutting_down.load(std::memory_order_acquire)) {
        pp_state = std::make_shared<PlayPlayAsyncState>();
        {
            std::lock_guard<std::mutex> tlk(task_tracker_->mutex);
            task_tracker_->active_states.erase(
                std::remove_if(task_tracker_->active_states.begin(),
                               task_tracker_->active_states.end(),
                               [](const std::shared_ptr<PlayPlayAsyncState>& s) {
                                   if (!s) return true;
                                   std::lock_guard<std::mutex> slk(s->mutex);
                                   return s->done;
                               }),
                task_tracker_->active_states.end());
            task_tracker_->active_states.push_back(pp_state);
        }
        task_tracker_->pending_tasks.fetch_add(1, std::memory_order_acq_rel);

        const auto pool_prio = (intent == network::AcquisitionIntent::BackgroundPrefetch)
            ? network::CurlTransferPriority::BackgroundPrefetch
            : network::CurlTransferPriority::ActiveStream;
        drm::PlayPlayLicenseClient& pp_client = playplay_client_;
        std::shared_ptr<TaskTracker> tracker = task_tracker_;
        const bool submitted = head_manager_.httpClient().priorityPool().submit(
            pool_prio,
            [&pp_client, pp_state, sr_abort, file_id_hex, intent, cancel_gate, tracker]() {
                const network::CancelPredicate pp_cancel =
                    [pp_state, cancel_gate, tracker]() -> bool {
                        return pp_state->abort_pp.load(std::memory_order_acquire) ||
                               tracker->shutting_down.load(std::memory_order_acquire) ||
                               cancel_gate->isCanceled();
                    };
                drm::PlayPlayResult res =
                    pp_client.acquireObfuscatedKey(file_id_hex, intent, pp_cancel);
                if (res.isRateLimited() || res.isRestricted()) {
                    sr_abort->store(true, std::memory_order_release);
                    network::NativeTrafficController::instance().cancelByTagPrefix(
                        "storage:" + file_id_hex);
                }
                {
                    std::lock_guard<std::mutex> lk(pp_state->mutex);
                    pp_state->result = std::move(res);
                    pp_state->done = true;
                }
                pp_state->cv.notify_all();
                if (tracker->pending_tasks.fetch_sub(1, std::memory_order_acq_rel) == 1) {
                    std::lock_guard<std::mutex> tlk(tracker->mutex);
                    tracker->cv.notify_all();
                }
            });
        if (!submitted) {
            if (task_tracker_->pending_tasks.fetch_sub(1, std::memory_order_acq_rel) == 1) {
                std::lock_guard<std::mutex> tlk(task_tracker_->mutex);
                task_tracker_->cv.notify_all();
            }
            pp_state.reset();
            cached_f1 = playplay_client_.tryGetCachedPayload(file_id_hex);
        }
    }

    const network::CancelPredicate sr_cancel = [sr_abort, cancel_pred]() -> bool {
        return sr_abort->load(std::memory_order_acquire) || (cancel_pred && cancel_pred());
    };
    const auto sr = storage_resolve_.resolveAudioFile(
        format_code,
        file_id_hex,
        intent,
        sr_cancel,
        force_refresh);

    if (cancel_pred && cancel_pred()) {
        if (pp_state) {
            pp_state->abort_pp.store(true, std::memory_order_release);
            network::NativeTrafficController::instance().cancelByTagPrefix("playplay:" + file_id_hex);
        }
        out.status = StreamResolutionStatus::Canceled;
        out.error_message = "Canceled";
        return out;
    }

    if (!sr.isResolved()) {
        if (pp_state) {
            pp_state->abort_pp.store(true, std::memory_order_release);
            network::NativeTrafficController::instance().cancelByTagPrefix("playplay:" + file_id_hex);

            std::lock_guard<std::mutex> lk(pp_state->mutex);
            if (pp_state->done) {
                if (pp_state->result.isRateLimited()) {
                    out.rate_limited = true;
                    out.status = StreamResolutionStatus::RateLimited;
                    out.http_status = 429;
                    out.error_message = "PlayPlay rate limited (HTTP 429)";
                    return out;
                }
                if (pp_state->result.isRestricted()) {
                    out.http_status = pp_state->result.http_status;
                    if (out.http_status == 404 || out.http_status == 410) {
                        out.status = StreamResolutionStatus::NotFound;
                        out.error_message = "PlayPlay key unavailable (HTTP " +
                                            std::to_string(out.http_status) + ")";
                    } else {
                        out.restricted = true;
                        out.status = StreamResolutionStatus::Restricted;
                        out.error_message = "PlayPlay key restricted (HTTP " +
                                            std::to_string(out.http_status) + ")";
                    }
                    markFileUnavailableForSession(format_code, file_id_hex, out.http_status);
                    return out;
                }
            }
        }

        out.http_status = sr.http_status;
        out.error_message = sr.error_message;
        out.status = mapStorageErrorStatus(sr);
        if (sr.isRateLimited()) {
            out.rate_limited = true;
        } else if (sr.isRestricted()) {
            out.restricted = true;
            markFileUnavailableForSession(format_code, file_id_hex, sr.http_status);
        } else if (sr.isNotFound()) {
            markFileUnavailableForSession(format_code, file_id_hex, sr.http_status);
        }

        // Network/DNS/timeout failure (e.g. Wi-Fi connected with no valid internet):
        // fall back cleanly to any complete cached disk hit before giving up.
        if (!force_refresh && isNetworkUnreachableError(out.status)) {
            if (auto fallback_hit = tryOfflineDiskCacheHit(
                    format_code, file_id_hex, /*allow_partial=*/false)) {
                FS_LOGI("Network failure fallback -> DiskCache+PlayPlay hit (fileId=%s, fmt=%d, complete=%d)",
                        file_id_hex.c_str(),
                        static_cast<int>(format_code),
                        fallback_hit->is_complete_offline ? 1 : 0);
                return *fallback_hit;
            }
        }
        return out;
    }

    drm::PlayPlayResult pp_result;
    if (cached_f1.has_value()) {
        pp_result.status = drm::PlayPlayStatus::Resolved;
        pp_result.obfuscated_key = *cached_f1;
    } else if (pp_state) {
        std::unique_lock<std::mutex> lk(pp_state->mutex);
        pp_state->cv.wait(lk, [&]() {
            return pp_state->done || (cancel_pred && cancel_pred());
        });
        if (!pp_state->done && cancel_pred && cancel_pred()) {
            lk.unlock();
            pp_state->abort_pp.store(true, std::memory_order_release);
            network::NativeTrafficController::instance().cancelByTagPrefix("playplay:" + file_id_hex);
            out.status = StreamResolutionStatus::Canceled;
            out.error_message = "Canceled";
            return out;
        }
        pp_result = std::move(pp_state->result);
    } else {
        pp_result = playplay_client_.acquireObfuscatedKey(file_id_hex, intent, cancel_pred);
    }

    if (pp_result.status == drm::PlayPlayStatus::Canceled || (cancel_pred && cancel_pred())) {
        out.status = StreamResolutionStatus::Canceled;
        out.error_message = "Canceled";
        return out;
    }
    if (pp_result.isRateLimited()) {
        out.rate_limited = true;
        out.status = StreamResolutionStatus::RateLimited;
        out.http_status = pp_result.http_status > 0 ? pp_result.http_status : 429;
        out.error_message = "PlayPlay rate limited (HTTP 429)";
        return out;
    }
    if (pp_result.isRestricted()) {
        out.http_status = pp_result.http_status;
        if (pp_result.http_status == 404 || pp_result.http_status == 410) {
            out.status = StreamResolutionStatus::NotFound;
            out.error_message = "PlayPlay key not found (HTTP " +
                                std::to_string(pp_result.http_status) + ")";
        } else {
            out.restricted = true;
            out.status = StreamResolutionStatus::Restricted;
            out.error_message = "PlayPlay key restricted (HTTP " +
                                std::to_string(pp_result.http_status) + ")";
        }
        markFileUnavailableForSession(format_code, file_id_hex, pp_result.http_status);
        return out;
    }
    if (!pp_result.isResolved()) {
        out.http_status = pp_result.http_status;
        out.status = (pp_result.http_status == 401)
            ? StreamResolutionStatus::AuthError
            : (!network::NativeHttpClient::hasActiveNetworkRoute()
                   ? StreamResolutionStatus::Offline
                   : StreamResolutionStatus::NetworkError);
        out.error_message = "Failed to acquire PlayPlay key";
        return out;
    }

    out.cdn_url = sr.cdn_urls.front();
    out.cdn_urls = sr.cdn_urls;
    out.obfuscated_key = pp_result.obfuscated_key;
    out.status = StreamResolutionStatus::Ok;
    out.http_status = sr.http_status > 0 ? sr.http_status : 200;
    FS_LOGI("Resolved Ogg+PlayPlay stream (format=%d, fileId=%s, urls=%zu)",
            static_cast<int>(format_code),
            file_id_hex.c_str(),
            out.cdn_urls.size());
    return out;
}

std::optional<ResolvedFullStream> FileStreamerImpl::resolveFullTrackStream(
    const metadata::TrackInfo& info,
    const network::CancelPredicate& cancel_pred,
    network::AcquisitionIntent intent) {
    if (info.files.empty() && !info.pass_through_url.empty()) {
        ResolvedFullStream out;
        out.cdn_url = info.pass_through_url;
        out.cdn_urls.push_back(info.pass_through_url);
        out.format_code = -1;
        out.encryption_scheme = StreamEncryptionScheme::Unencrypted;
        out.status = StreamResolutionStatus::Ok;
        return out;
    }

    const auto candidates = orderOggCandidatesForSession(info.files);
    if (candidates.empty()) {
        if (!info.pass_through_url.empty()) {
            ResolvedFullStream out;
            out.cdn_url = info.pass_through_url;
            out.cdn_urls.push_back(info.pass_through_url);
            out.format_code = -1;
            out.encryption_scheme = StreamEncryptionScheme::Unencrypted;
            out.status = StreamResolutionStatus::Ok;
            return out;
        }
        FS_LOGW("No Ogg Vorbis file candidates for %s", info.uri.c_str());
        return std::nullopt;
    }

    const bool route_online = network::NativeTrafficController::instance().isOnline();

    // Explicit offline path: ONLY 100%-complete cached track + PlayPlay key is playable offline.
    // Uncached / partial-prefix / head-only BackgroundPrefetch fails fast; InteractivePlayback
    // falls through to StorageResolve + PlayPlay WaitForOnline so playback holds in Buffering and resumes.
    if (!route_online) {
        for (const auto& candidate : candidates) {
            if (auto hit = tryOfflineDiskCacheHit(
                    candidate.format, candidate.file_id_hex, /*allow_partial=*/false)) {
                FS_LOGI("Offline DiskCache+PlayPlay hit for %s (fileId=%s, format=%d, complete=%d)",
                        info.uri.c_str(),
                        candidate.file_id_hex.c_str(),
                        static_cast<int>(candidate.format),
                        hit->is_complete_offline ? 1 : 0);
                return hit;
            }
        }
        auto& disk_cache = head_manager_.diskCache();
        if (const auto pin = disk_cache.findActiveUserPinForTrack(info.uri)) {
            for (const auto& file : info.files) {
                if (file.file_id_hex == pin->file_id_hex) {
                    if (auto hit = tryOfflineDiskCacheHit(
                            file.format, file.file_id_hex, /*allow_partial=*/false)) {
                        return hit;
                    }
                }
            }
        }
        if (intent == network::AcquisitionIntent::BackgroundPrefetch) {
            ResolvedFullStream offline_err;
            offline_err.status = StreamResolutionStatus::Offline;
            offline_err.error_message = "Track not cached for offline playback";
            return offline_err;
        }
    }

    std::optional<ResolvedFullStream> last_error;
    for (const auto& candidate : candidates) {
        if (cancel_pred && cancel_pred()) {
            return std::nullopt;
        }
        ResolvedFullStream resolved = resolveOggStreamForFile(
            candidate.format,
            candidate.file_id_hex,
            cancel_pred,
            intent);
        if (resolved.rate_limited) {
            FS_LOGW("Aborting remaining candidates for %s after HTTP 429", info.uri.c_str());
            return resolved;
        }
        if (resolved.hasPlayableUrls()) {
            return resolved;
        }
        if (resolved.restricted || resolved.status == StreamResolutionStatus::NotFound) {
            FS_LOGW("Candidate format=%d fileId=%s unavailable (status=%d http=%d) for %s; trying fallback bitrate",
                    static_cast<int>(candidate.format),
                    candidate.file_id_hex.c_str(),
                    static_cast<int>(resolved.status),
                    static_cast<int>(resolved.http_status),
                    info.uri.c_str());
        }
        last_error = std::move(resolved);
    }

    // Even when route_online == true (e.g. Wi-Fi connected without valid WAN internet), if all
    // online resolution attempts failed with transport/timeout errors, search ALL candidates for
    // a complete cached stream on disk before returning an explicit error.
    if (last_error.has_value() && isNetworkUnreachableError(last_error->status)) {
        for (const auto& candidate : candidates) {
            if (auto hit = tryOfflineDiskCacheHit(
                    candidate.format, candidate.file_id_hex, /*allow_partial=*/false)) {
                FS_LOGI("Online-timeout DiskCache fallback hit for %s (fileId=%s, fmt=%d, complete=%d)",
                        info.uri.c_str(),
                        candidate.file_id_hex.c_str(),
                        static_cast<int>(candidate.format),
                        hit->is_complete_offline ? 1 : 0);
                return hit;
            }
        }
    }

    FS_LOGW("All Ogg PlayPlay candidates failed for %s", info.uri.c_str());
    return last_error;
}

} // namespace spotify::streamer
