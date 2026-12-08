#pragma once

#include "../content_delivery/HeadFileManager.h"
#include "../content_delivery/StorageResolveClient.h"
#include "../crypto/keymachine/Types.h"
#include "../drm/PlayPlayLicenseClient.h"
#include "../metadata/TrackInfoProvider.h"
#include "../network/AuthSessionStore.h"
#include "../network/NativeTrafficController.h"
#include "IAudioQualityPolicy.h"

#include <atomic>
#include <condition_variable>
#include <cstdint>
#include <memory>
#include <mutex>
#include <optional>
#include <set>
#include <string>
#include <unordered_map>
#include <unordered_set>
#include <vector>

namespace spotify::streamer {

/// Encryption scheme of a resolved audio stream.
enum class StreamEncryptionScheme : uint8_t {
    Unencrypted = 0,
    PlayPlayAesCtr = 1,
};

enum class StreamResolutionStatus : uint8_t {
    Ok = 0,
    Canceled = 1,
    Offline = 2,
    Restricted = 3,
    NotFound = 4,
    RateLimited = 5,
    Timeout = 6,
    TlsError = 7,
    NetworkError = 8,
    AuthError = 9,
    Failed = 10,
};

struct ResolvedFullStream {
    std::string cdn_url;
    std::vector<std::string> cdn_urls;
    std::string head_file_path;
    int32_t format_code{0};
    std::string file_id_hex;
    crypto::keymachine::Payload16 obfuscated_key{};
    StreamEncryptionScheme encryption_scheme{StreamEncryptionScheme::Unencrypted};
    bool restricted{false};
    bool rate_limited{false};
    bool is_complete_offline{false};
    bool is_partial_offline{false};
    int64_t cached_prefix_bytes{0};
    StreamResolutionStatus status{StreamResolutionStatus::Failed};
    int32_t http_status{0};
    std::string error_message;

    [[nodiscard]] bool usesPlayPlay() const noexcept {
        return encryption_scheme == StreamEncryptionScheme::PlayPlayAesCtr;
    }

    [[nodiscard]] bool hasPlayableUrls() const noexcept {
        return !cdn_urls.empty();
    }

    [[nodiscard]] bool isCanceled() const noexcept {
        return status == StreamResolutionStatus::Canceled;
    }

    [[nodiscard]] bool isOffline() const noexcept {
        return status == StreamResolutionStatus::Offline;
    }

    [[nodiscard]] bool isAuthOrRestricted() const noexcept {
        return restricted ||
               status == StreamResolutionStatus::Restricted ||
               status == StreamResolutionStatus::AuthError;
    }

    [[nodiscard]] bool isTimeout() const noexcept {
        return status == StreamResolutionStatus::Timeout;
    }
};

/// Active playback stream quality snapshot reported to StateEmitter / ConnectSubsystem.
struct ActiveQualityTelemetry {
    int32_t active_format_code{-1};
    StreamQualityTier requested_tier{StreamQualityTier::Auto};
    StreamQualityTier effective_target_tier{StreamQualityTier::High};
    bool target_available{true};
    bool from_disk_cache{false};
    bool is_local_file{false};
};

/// Coordinates Ogg Vorbis track selection via an injected `IAudioQualityPolicy`, Chunk 0 head
/// streaming, `/storage-resolve`, PlayPlay key resolution, and offline DiskCache recovery:
/// - Delegates bitrate prioritization strictly to `IAudioQualityPolicy` (no player-side hardcoding).
/// - Scopes 404/410 and single-track 403 restrictions per `file_id_hex`.
/// - Aborts PlayPlay immediately without blocking if `/storage-resolve` fails with 429/restricted.
/// - Supports both 100%-complete offline playback and contiguous cached prefix + Chunk 0 offline fallback,
///   even when local network interfaces exist without valid internet reachability.
class FileStreamerImpl {
public:
    FileStreamerImpl(content_delivery::HeadFileManager& head_manager,
                     content_delivery::StorageResolveClient& storage_resolve,
                     drm::PlayPlayLicenseClient& playplay_client,
                     network::AuthSessionStore& auth_store,
                     std::shared_ptr<IAudioQualityPolicy> quality_policy = nullptr);
    ~FileStreamerImpl();

    FileStreamerImpl(const FileStreamerImpl&) = delete;
    FileStreamerImpl& operator=(const FileStreamerImpl&) = delete;

    void setQualityPolicy(std::shared_ptr<IAudioQualityPolicy> policy);
    [[nodiscard]] std::shared_ptr<IAudioQualityPolicy> qualityPolicy() const;

    [[nodiscard]] ActiveQualityTelemetry activeQualityTelemetry() const;
    void recordActiveStreamQuality(int32_t format_code,
                                   bool from_disk_cache,
                                   bool is_local_file = false) const;

    /// Returns candidate ordering under default priority (`320 -> 160 -> 96`).
    [[nodiscard]] static std::vector<metadata::AudioFileDescriptor> orderOggCandidates(
        const std::vector<metadata::AudioFileDescriptor>& files);

    /// Evaluates the full `ResolvedQualityPlan` via `IAudioQualityPolicy` for the active session.
    [[nodiscard]] ResolvedQualityPlan planOggCandidatesForSession(
        const std::vector<metadata::AudioFileDescriptor>& files) const;

    /// Returns Ogg candidates ordered by the active `IAudioQualityPolicy` and session restrictions.
    [[nodiscard]] std::vector<metadata::AudioFileDescriptor> orderOggCandidatesForSession(
        const std::vector<metadata::AudioFileDescriptor>& files) const;

    /// Records that `format_code` was rejected at account/tier level for the active session.
    void markFormatRestrictedForSession(int32_t format_code);

    /// Records that a specific `file_id_hex` failed with `http_status` (404/410/403) without
    /// poisoning `format_code` session-wide from a single track failure.
    void markFileUnavailableForSession(int32_t format_code,
                                       const std::string& file_id_hex,
                                       int32_t http_status);

    /// Picks the highest-priority Ogg Vorbis descriptor (`320 -> 160 -> 96`), or `std::nullopt`.
    [[nodiscard]] static std::optional<metadata::AudioFileDescriptor> selectPrimaryOggFile(
        const std::vector<metadata::AudioFileDescriptor>& files);

    /// Picks the highest-priority Ogg Vorbis file ID (`320 -> 160 -> 96`), or empty string.
    [[nodiscard]] static std::string selectOggHeadFileId(
        const std::vector<metadata::AudioFileDescriptor>& files);

    /// Returns cached Chunk 0 head path if valid on disk, or empty string.
    [[nodiscard]] std::string lookupCachedHeadFile(const std::string& ogg_file_id_hex) const;

    /// Acquires (or streams first 4 KiB of) the Chunk 0 head file for `ogg_file_id_hex`.
    [[nodiscard]] std::string acquireHeadFile(
        const std::string& ogg_file_id_hex,
        const network::CancelPredicate& cancel_pred = nullptr);

    /// Asynchronously prefetches the policy-selected Ogg Vorbis head file for an upcoming track.
    void prefetchTrackHead(const metadata::TrackInfo& info);

    /// Returns true if an Ogg candidate has ALL stream blocks complete on disk
    /// (`DiskCache::isStreamComplete`) and its obfuscated PlayPlay key cached.
    [[nodiscard]] bool hasCachedFullTrackStream(const metadata::TrackInfo& info) const;

    /// Returns true ONLY if an Ogg candidate has ALL stream blocks complete on disk
    /// (`allow_partial=false`: complete `isStreamComplete` + valid `.ppk` + `TrackInfo`).
    /// Partial-prefix and head-only tracks strictly return false.
    [[nodiscard]] bool hasCachedOfflinePlayableStream(const metadata::TrackInfo& info) const;

    /// Returns offline playability status for `track_uri`:
    /// `0` = Unavailable (uncached, head-only, partial, or missing key/TrackInfo)
    /// `1` = CachedComplete (volatile complete stream + `.ppk` + `TrackInfo`, unpinned)
    /// `2` = Downloaded (explicitly pinned in active user manifest + complete + `.ppk` + `TrackInfo`)
    [[nodiscard]] int32_t getTrackPlayability(
        const metadata::TrackInfoProvider& track_info_provider,
        const std::string& track_uri) const;

    /// Resolves signed CDN URLs and obfuscated PlayPlay `f1` payload concurrently for
    /// `(format_code, file_id_hex)` without blocking on PlayPlay when storage-resolve fails.
    [[nodiscard]] ResolvedFullStream resolveOggStreamForFile(
        int32_t format_code,
        const std::string& file_id_hex,
        const network::CancelPredicate& cancel_pred = nullptr,
        network::AcquisitionIntent intent = network::AcquisitionIntent::InteractivePlayback);

    /// Invalidates cached `/storage-resolve` CDN URLs for `(format_code, file_id_hex)` and
    /// resolves fresh URLs (for 403/410 CDN refresh).
    [[nodiscard]] ResolvedFullStream refreshOggStreamUrls(
        int32_t format_code,
        const std::string& file_id_hex,
        const network::CancelPredicate& cancel_pred = nullptr);

    /// Resolves CDN URLs and PlayPlay key according to `IAudioQualityPolicy` and offline cache.
    [[nodiscard]] std::optional<ResolvedFullStream> resolveFullTrackStream(
        const metadata::TrackInfo& info,
        const network::CancelPredicate& cancel_pred = nullptr,
        network::AcquisitionIntent intent = network::AcquisitionIntent::InteractivePlayback);

    [[nodiscard]] std::string currentCacheDir() const;

private:
    [[nodiscard]] QualityPolicyContext buildQualityContextLocked() const;

    [[nodiscard]] ResolvedFullStream resolveOggStreamInternal(
        int32_t format_code,
        const std::string& file_id_hex,
        const network::CancelPredicate& cancel_pred,
        network::AcquisitionIntent intent,
        bool force_refresh);

    [[nodiscard]] std::optional<ResolvedFullStream> tryOfflineDiskCacheHit(
        int32_t format_code,
        const std::string& file_id_hex,
        bool allow_partial) const;

    void resetRestrictedStateIfSessionChangedLocked(uint64_t session_gen) const;

    content_delivery::HeadFileManager& head_manager_;
    content_delivery::StorageResolveClient& storage_resolve_;
    drm::PlayPlayLicenseClient& playplay_client_;
    network::AuthSessionStore& auth_store_;
    mutable std::mutex policy_mutex_;
    std::shared_ptr<IAudioQualityPolicy> quality_policy_;

    mutable std::mutex telemetry_mutex_;
    mutable ActiveQualityTelemetry telemetry_{};

    mutable std::mutex restricted_mutex_;
    mutable uint64_t restricted_session_gen_{0};
    mutable std::set<int32_t> restricted_formats_;
    mutable std::unordered_set<std::string> unavailable_file_ids_;
    mutable std::unordered_map<int32_t, std::unordered_set<std::string>> format_403_files_;

    struct TaskTracker;
    std::shared_ptr<TaskTracker> task_tracker_;
};

} // namespace spotify::streamer
