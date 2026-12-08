#include "FileStreamerImpl.h"

#include "../cache/DiskCache.h"
#include "../network/HttpRangeStreamCache.h"

#include <android/log.h>
#include <future>

#define FS_LOG_TAG "MusifyFileStreamer"
#define FS_LOGI(...) __android_log_print(ANDROID_LOG_INFO, FS_LOG_TAG, __VA_ARGS__)
#define FS_LOGW(...) __android_log_print(ANDROID_LOG_WARN, FS_LOG_TAG, __VA_ARGS__)

namespace spotify::streamer {

namespace {
// spotify.metadata.AudioFile.Format enum values for Ogg Vorbis
constexpr int32_t kOggVorbis96 = 0;
constexpr int32_t kOggVorbis160 = 1;
constexpr int32_t kOggVorbis320 = 2;
constexpr int32_t kOggPriorityOrder[3] = {
    kOggVorbis320,
    kOggVorbis160,
    kOggVorbis96,
};
} // namespace

FileStreamerImpl::FileStreamerImpl(
    content_delivery::HeadFileManager& head_manager,
    content_delivery::StorageResolveClient& storage_resolve,
    drm::PlayPlayLicenseClient& playplay_client,
    network::AuthSessionStore& auth_store)
    : head_manager_(head_manager),
      storage_resolve_(storage_resolve),
      playplay_client_(playplay_client),
      auth_store_(auth_store) {}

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

std::vector<metadata::AudioFileDescriptor> FileStreamerImpl::orderOggCandidatesForSession(
    const std::vector<metadata::AudioFileDescriptor>& files) const {
    std::vector<metadata::AudioFileDescriptor> base = orderOggCandidates(files);
    if (base.size() <= 1) {
        return base;
    }

    const uint64_t session_gen = auth_store_.snapshot().generation;
    std::set<int32_t> restricted_copy;
    {
        std::lock_guard<std::mutex> lock(restricted_mutex_);
        if (restricted_session_gen_ == session_gen) {
            restricted_copy = restricted_formats_;
        }
    }

    if (restricted_copy.empty()) {
        return base;
    }

    std::vector<metadata::AudioFileDescriptor> reordered;
    reordered.reserve(base.size());
    for (const auto& cand : base) {
        if (restricted_copy.count(cand.format) == 0) {
            reordered.push_back(cand);
        }
    }
    for (const auto& cand : base) {
        if (restricted_copy.count(cand.format) != 0) {
            reordered.push_back(cand);
        }
    }
    return reordered;
}

void FileStreamerImpl::markFormatRestrictedForSession(int32_t format_code) {
    const uint64_t session_gen = auth_store_.snapshot().generation;
    std::lock_guard<std::mutex> lock(restricted_mutex_);
    if (restricted_session_gen_ != session_gen) {
        restricted_formats_.clear();
        restricted_session_gen_ = session_gen;
    }
    if (restricted_formats_.insert(format_code).second) {
        FS_LOGI("Marked Ogg format=%d restricted for session generation=%llu",
                static_cast<int>(format_code),
                static_cast<unsigned long long>(session_gen));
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

std::string FileStreamerImpl::acquireHeadFile(const std::string& ogg_file_id_hex) {
    return head_manager_.acquireHeadFile(ogg_file_id_hex);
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
    auto& disk_cache = cache::DiskCache::defaultInstance();
    for (const auto& candidate : candidates) {
        if (disk_cache.readStreamTotalSize(candidate.file_id_hex) <= 0) {
            continue;
        }
        const auto block0 = disk_cache.readStreamBlock(candidate.file_id_hex, 0);
        if (!block0 || block0->empty()) {
            continue;
        }
        if (playplay_client_.tryGetCachedPayload(candidate.file_id_hex).has_value()) {
            return true;
        }
    }
    return false;
}

std::optional<ResolvedFullStream> FileStreamerImpl::tryOfflineDiskCacheHit(
    int32_t format_code,
    const std::string& file_id_hex) const {
    if (file_id_hex.empty()) {
        return std::nullopt;
    }

    auto& disk_cache = cache::DiskCache::defaultInstance();
    if (disk_cache.readStreamTotalSize(file_id_hex) <= 0) {
        return std::nullopt;
    }
    const auto block0 = disk_cache.readStreamBlock(file_id_hex, 0);
    if (!block0 || block0->empty()) {
        return std::nullopt;
    }
    const auto cached_f1 = playplay_client_.tryGetCachedPayload(file_id_hex);
    if (!cached_f1.has_value()) {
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
    out.format_code = format_code;
    out.file_id_hex = file_id_hex;
    out.obfuscated_key = *cached_f1;
    out.encryption_scheme = StreamEncryptionScheme::PlayPlayAesCtr;
    return out;
}

ResolvedFullStream FileStreamerImpl::resolveOggStreamForFile(
    int32_t format_code,
    const std::string& file_id_hex,
    const network::CancelPredicate& cancel_pred,
    network::AcquisitionIntent intent) {
    ResolvedFullStream out;
    out.format_code = format_code;
    out.file_id_hex = file_id_hex;
    out.encryption_scheme = StreamEncryptionScheme::PlayPlayAesCtr;

    if (file_id_hex.empty() || format_code < 0) {
        return out;
    }

    if (!network::NativeTrafficController::instance().isOnline()) {
        if (auto offline_hit = tryOfflineDiskCacheHit(format_code, file_id_hex)) {
            FS_LOGI("Offline DiskCache+PlayPlay hit (fileId=%s, format=%d)",
                    file_id_hex.c_str(),
                    static_cast<int>(format_code));
            return *offline_hit;
        }
        if (intent == network::AcquisitionIntent::BackgroundPrefetch) {
            return out;
        }
    }

    // Launch PlayPlay key acquisition concurrently with /storage-resolve unless already cached.
    std::optional<crypto::keymachine::Payload16> cached_f1 =
        playplay_client_.tryGetCachedPayload(file_id_hex);
    std::future<drm::PlayPlayResult> pp_future;
    if (!cached_f1.has_value()) {
        pp_future = std::async(
            std::launch::async,
            [this, file_id_hex, intent, cancel_pred]() {
                return playplay_client_.acquireObfuscatedKey(file_id_hex, intent, cancel_pred);
            });
    }

    const auto sr = storage_resolve_.resolveAudioFile(
        format_code,
        file_id_hex,
        intent,
        cancel_pred);

    drm::PlayPlayResult pp_result;
    if (cached_f1.has_value()) {
        pp_result.status = drm::PlayPlayStatus::Resolved;
        pp_result.obfuscated_key = *cached_f1;
    } else if (pp_future.valid()) {
        pp_result = pp_future.get();
    }

    if (sr.isRateLimited() || pp_result.isRateLimited()) {
        out.rate_limited = true;
        return out;
    }
    if (sr.isRestricted() || pp_result.isRestricted()) {
        out.restricted = true;
        if (pp_result.isRestricted()) {
            markFormatRestrictedForSession(format_code);
        }
        return out;
    }
    if (!sr.isResolved() || !pp_result.isResolved()) {
        return out;
    }

    out.cdn_url = sr.cdn_urls.front();
    out.cdn_urls = sr.cdn_urls;
    out.obfuscated_key = pp_result.obfuscated_key;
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
            return out;
        }
        FS_LOGW("No Ogg Vorbis file candidates for %s", info.uri.c_str());
        return std::nullopt;
    }

    // Check offline DiskCache fast-path across all candidates in 320 -> 160 -> 96 order.
    if (!network::NativeTrafficController::instance().isOnline()) {
        for (const auto& candidate : candidates) {
            if (auto hit = tryOfflineDiskCacheHit(candidate.format, candidate.file_id_hex)) {
                FS_LOGI("Offline DiskCache+PlayPlay hit for %s (fileId=%s, format=%d)",
                        info.uri.c_str(),
                        candidate.file_id_hex.c_str(),
                        static_cast<int>(candidate.format));
                return hit;
            }
        }
        if (intent == network::AcquisitionIntent::BackgroundPrefetch) {
            return std::nullopt;
        }
    }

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
            return std::nullopt;
        }
        if (resolved.hasPlayableUrls()) {
            return resolved;
        }
        if (resolved.restricted) {
            FS_LOGW("Candidate format=%d fileId=%s restricted for %s; trying fallback bitrate",
                    static_cast<int>(candidate.format),
                    candidate.file_id_hex.c_str(),
                    info.uri.c_str());
        }
    }

    FS_LOGW("All Ogg PlayPlay candidates failed for %s", info.uri.c_str());
    return std::nullopt;
}

} // namespace spotify::streamer
