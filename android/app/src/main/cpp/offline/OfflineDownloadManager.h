#pragma once

#include "../cache/DiskCache.h"
#include "../content_delivery/HeadFileManager.h"
#include "../content_delivery/StorageResolveClient.h"
#include "../drm/PlayPlayLicenseClient.h"
#include "../metadata/TrackInfoProvider.h"
#include "../network/AuthSessionStore.h"
#include "../network/NativeHttpClient.h"
#include "../network/NativeTrafficController.h"
#include "../streamer/FileStreamerImpl.h"
#include "../streamer/IAudioQualityPolicy.h"

#include <atomic>
#include <condition_variable>
#include <cstdint>
#include <deque>
#include <functional>
#include <memory>
#include <mutex>
#include <optional>
#include <string>
#include <thread>
#include <unordered_map>
#include <unordered_set>
#include <vector>

namespace spotify::offline {

enum class ItemState : int32_t {
    NotDownloaded = 0,
    Error = 1,
    Expired = 2,
    Downloaded = 3,
    WaitingForRedownload = 4,
    Downloading = 5,
    Waiting = 6,
    WaitingLimitExceeded = 7,
};

enum class ContextState : int32_t {
    NotDownloaded = 0,
    Error = 1,
    Requested = 2,
    Downloaded = 3,
    Downloading = 4,
    Waiting = 5,
};

enum class WaitingReason : int32_t {
    None = 0,
    InQueue = 1,
    OfflineMode = 2,
    NoConnection = 3,
    SyncNotAllowed = 4,
};

enum class ErrorCode : int32_t {
    None = 0,
    DiskFull = 8,
    Expired = 14,
    TooManyTracks = 19,
    NotAllowed = 23,
    ConnectionDisabled = 36,
    DeviceLimitReached = 7028,
    Generic = -1,
};

enum class TrackPlayability : int32_t {
    Unavailable = 0,
    CachedComplete = 1,
    Downloaded = 2,
};

struct OfflineItemSnapshot {
    std::string track_uri;
    ItemState state{ItemState::NotDownloaded};
    int32_t progress{0};
    uint64_t size_bytes{0};
    uint64_t downloaded_bytes{0};
    int32_t tier{0};
    TrackPlayability playability{TrackPlayability::Unavailable};
    ErrorCode error_code{ErrorCode::None};
};

struct OfflineContextSnapshot {
    std::string context_uri;
    ContextState state{ContextState::NotDownloaded};
    double percent{0.0};
    int32_t downloaded_tracks{0};
    int32_t total_tracks{0};
    uint64_t downloaded_bytes{0};
    uint64_t total_bytes{0};
    WaitingReason waiting_reason{WaitingReason::None};
    ErrorCode error_code{ErrorCode::None};
};

struct OfflineTotalProgress {
    bool downloading{false};
    double percent{0.0};
    int32_t downloaded_tracks{0};
    int32_t total_tracks{0};
    uint64_t downloaded_bytes{0};
    uint64_t total_bytes{0};
};

struct BulkRedownloadPreflight {
    bool has_sufficient_storage{true};
    uint64_t total_download_bytes{0};
    int32_t total_tracks{0};
    bool downloads_in_progress{false};
};

/// Single-source-of-truth native C++ offline download queue & state machine.
/// Coordinates `UserAudioQualityPolicy`, `NativeTrafficController`, `TrackInfoProvider`,
/// `PlayPlayLicenseClient`, `StorageResolveClient`, `HeadFileManager`, `NativeHttpClient`,
/// and `DiskCache` user-scoped pin manifests, emitting JSON state deltas to Dart via `NativePort`.
class OfflineDownloadManager {
public:
    using EventCallback = std::function<void(const std::string& json_payload)>;
    using RangeFetchFn = std::function<network::HttpRangeResult(
        const std::string& url,
        int64_t offset,
        size_t length,
        const network::CancelPredicate& cancel_pred)>;
    using HeadFetchFn = std::function<bool(
        const std::string& file_id_hex,
        const std::string& target_path,
        const network::CancelPredicate& cancel_pred)>;

    OfflineDownloadManager(cache::DiskCache& disk_cache,
                           metadata::TrackInfoProvider& track_info_provider,
                           content_delivery::HeadFileManager& head_manager,
                           content_delivery::StorageResolveClient& storage_resolve,
                           drm::PlayPlayLicenseClient& playplay_client,
                           network::AuthSessionStore& auth_store,
                           network::NativeHttpClient& http_client,
                           std::shared_ptr<streamer::IAudioQualityPolicy> quality_policy,
                           streamer::FileStreamerImpl& file_streamer,
                           RangeFetchFn range_fetch_fn = nullptr,
                           HeadFetchFn head_fetch_fn = nullptr);
    ~OfflineDownloadManager();

    OfflineDownloadManager(const OfflineDownloadManager&) = delete;
    OfflineDownloadManager& operator=(const OfflineDownloadManager&) = delete;

    void setEventCallback(EventCallback cb);

    void setUser(const std::string& user_id);
    void purgeUser(const std::string& user_id);
    void setPolicy(streamer::StreamQualityTier download_tier, bool allow_cellular);
    void onEnvironmentChanged();
    void onSessionReset();

    int32_t addContext(const std::string& context_uri,
                       const std::vector<std::string>& track_uris);
    int32_t removeContext(const std::string& context_uri);
    void removeAll();

    [[nodiscard]] int32_t getTrackPlayability(const std::string& track_uri) const;
    [[nodiscard]] cache::StorageStats getStorageStats() const;
    [[nodiscard]] std::string getSnapshotJson() const;

    [[nodiscard]] BulkRedownloadPreflight preflightBulkRedownload(int32_t target_tier) const;
    [[nodiscard]] std::string getBulkRedownloadPreflightJson(int32_t target_tier) const;
    int32_t startBulkRedownload(int32_t target_tier);
    void cancelBulkRedownload();

    void notifyStorageChanged();

    // Test hooks for deterministic host testing (disk-full reserve / transport overrides).
    void setMinFreeBytesReserveForTest(uint64_t reserve_bytes);
    void setFreeBytesOverrideForTest(std::optional<uint64_t> free_bytes_override);

    [[nodiscard]] std::optional<OfflineItemSnapshot> getItemSnapshotForTest(
        const std::string& track_uri) const;
    [[nodiscard]] std::optional<OfflineContextSnapshot> getContextSnapshotForTest(
        const std::string& context_uri) const;

private:
    struct ItemRecord {
        std::string track_uri;
        ItemState state{ItemState::Waiting};
        int32_t progress{0};
        uint64_t size_bytes{0};
        uint64_t downloaded_bytes{0};
        int32_t tier{static_cast<int32_t>(streamer::StreamQualityTier::High)};
        ErrorCode error_code{ErrorCode::None};
        std::string pinned_file_id;
        std::string active_file_id;
        std::vector<std::string> context_uris;
        bool is_redownload{false};
    };

    struct ContextRecord {
        std::string context_uri;
        std::vector<std::string> track_uris;
        bool newly_requested{true};
    };

    void workerLoop();
    void processSingleTrack(const std::string& track_uri, uint64_t expected_user_gen);

    [[nodiscard]] WaitingReason evaluateBlockingReason() const;
    [[nodiscard]] TrackPlayability computePlayabilityForUriLocked(
        const std::string& track_uri,
        const ItemRecord* item_opt) const;

    [[nodiscard]] OfflineItemSnapshot buildItemSnapshotLocked(const ItemRecord& item) const;
    [[nodiscard]] OfflineContextSnapshot buildContextSnapshotLocked(
        const ContextRecord& ctx,
        WaitingReason blocking_reason) const;
    [[nodiscard]] OfflineTotalProgress buildTotalProgressLocked(
        WaitingReason blocking_reason) const;
    [[nodiscard]] cache::StorageStats computeEffectiveStorageStats() const;

    [[nodiscard]] std::string buildSnapshotJsonString(
        const std::string& user_id,
        const std::vector<OfflineContextSnapshot>& contexts,
        const std::vector<OfflineItemSnapshot>& items,
        const OfflineTotalProgress& total,
        const cache::StorageStats& storage) const;

    void emitString(const std::string& json_payload) const;
    void emitItemSnapshot(const OfflineItemSnapshot& item) const;
    void emitContextSnapshot(const OfflineContextSnapshot& ctx) const;
    void emitTotalProgress(const OfflineTotalProgress& total) const;
    void emitStorageStats(const cache::StorageStats& storage) const;
    void emitFullSnapshot();

    void enqueueTrackLocked(const std::string& track_uri);
    void removeTrackFromQueueLocked(const std::string& track_uri);
    void persistActiveUserQueueLocked() const;
    void loadUserQueueLocked(const std::string& user_id);

    static std::string extractTrackId(const std::string& track_uri);
    static uint64_t estimateTrackBytes(const std::optional<metadata::TrackInfo>& info,
                                       int32_t format_code);

    cache::DiskCache& disk_cache_;
    metadata::TrackInfoProvider& track_info_provider_;
    content_delivery::HeadFileManager& head_manager_;
    content_delivery::StorageResolveClient& storage_resolve_;
    drm::PlayPlayLicenseClient& playplay_client_;
    network::AuthSessionStore& auth_store_;
    network::NativeHttpClient& http_client_;
    std::shared_ptr<streamer::IAudioQualityPolicy> quality_policy_;
    streamer::FileStreamerImpl& file_streamer_;
    RangeFetchFn range_fetch_fn_;
    HeadFetchFn head_fetch_fn_;

    mutable std::mutex mutex_;
    std::condition_variable worker_cv_;
    mutable std::mutex emit_mutex_;
    EventCallback event_callback_;

    std::string active_user_id_;
    uint64_t user_generation_{1};

    std::unordered_map<std::string, ContextRecord> contexts_;
    std::vector<std::string> context_order_;
    std::unordered_map<std::string, ItemRecord> items_;
    std::deque<std::string> pending_queue_;
    std::string active_track_uri_;
    std::atomic<bool> cancel_active_track_{false};
    bool bulk_redownload_active_{false};
    streamer::StreamQualityTier bulk_target_tier_{streamer::StreamQualityTier::High};

    uint64_t min_free_bytes_reserve_{16ULL * 1024ULL * 1024ULL};
    std::optional<uint64_t> free_bytes_override_;

    // Tracks URIs whose TrackInfo resolution just settled (transient failure vs completed).
    std::unordered_map<std::string, bool> metadata_settled_transient_;

    std::atomic<bool> stop_worker_{false};
    int32_t tip_batch_listener_id_{0};
    int32_t tip_settled_listener_id_{0};
    int32_t traffic_listener_id_{0};
    std::thread worker_thread_;
};

}  // namespace spotify::offline
