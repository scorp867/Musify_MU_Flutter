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

struct ActiveQualityTelemetry {
    int32_t active_format_code{-1};
    StreamQualityTier requested_tier{StreamQualityTier::Auto};
    StreamQualityTier effective_target_tier{StreamQualityTier::High};
    bool target_available{true};
    bool from_disk_cache{false};
    bool is_local_file{false};
};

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

    [[nodiscard]] static std::vector<metadata::AudioFileDescriptor> orderOggCandidates(
        const std::vector<metadata::AudioFileDescriptor>& files);

    [[nodiscard]] ResolvedQualityPlan planOggCandidatesForSession(
        const std::vector<metadata::AudioFileDescriptor>& files) const;

    [[nodiscard]] std::vector<metadata::AudioFileDescriptor> orderOggCandidatesForSession(
        const std::vector<metadata::AudioFileDescriptor>& files) const;

    void markFormatRestrictedForSession(int32_t format_code);
    void markFileUnavailableForSession(int32_t format_code,
                                       const std::string& file_id_hex,
                                       int32_t http_status);

    [[nodiscard]] static std::optional<metadata::AudioFileDescriptor> selectPrimaryOggFile(
        const std::vector<metadata::AudioFileDescriptor>& files);

    [[nodiscard]] static std::string selectOggHeadFileId(
        const std::vector<metadata::AudioFileDescriptor>& files);

    [[nodiscard]] std::string lookupCachedHeadFile(const std::string& ogg_file_id_hex) const;

    [[nodiscard]] std::string acquireHeadFile(
        const std::string& ogg_file_id_hex,
        const network::CancelPredicate& cancel_pred = nullptr);

    void prefetchTrackHead(const metadata::TrackInfo& info);

    [[nodiscard]] bool hasCachedFullTrackStream(const metadata::TrackInfo& info) const;

    [[nodiscard]] bool hasCachedOfflinePlayableStream(const metadata::TrackInfo& info) const;

    [[nodiscard]] int32_t getTrackPlayability(
        const metadata::TrackInfoProvider& track_info_provider,
        const std::string& track_uri) const;

    [[nodiscard]] ResolvedFullStream resolveOggStreamForFile(
        int32_t format_code,
        const std::string& file_id_hex,
        const network::CancelPredicate& cancel_pred = nullptr,
        network::AcquisitionIntent intent = network::AcquisitionIntent::InteractivePlayback);

    [[nodiscard]] ResolvedFullStream refreshOggStreamUrls(
        int32_t format_code,
        const std::string& file_id_hex,
        const network::CancelPredicate& cancel_pred = nullptr);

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
