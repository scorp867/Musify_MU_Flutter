// ============================================================================
// 1:1 Replicated Spotify Native TrackInfoProvider & Extended-Metadata Client
// Sources:
// - `liborbit-jni-spotify.so` `TrackInfoProviderSetupImpl` (`0x383a92`, xref `0xf455d8`)
// - `liborbit-jni-spotify.so` `extended-metadata/v0/extended-metadata` (`0x36a5ea`, xref `0xc8c0ac`)
// - `liborbit-jni-spotify.so` `core-context-track-exts` `max_fetch_batch_size = 100` (`0x3e3851`, `0xf3d6c0..0xf3d6e4`)
// - `liborbit-jni-spotify.so` `core-mdata` `metadata_max_uri_extensions_per_batch = 0` (`0x3dbcb7`, `0x15d0744`, `0xc8b658`)
// - `com/spotify/extendedmetadata/proto/BatchedExtensionResponse.java`
// - `com/spotify/metadata/proto/Metadata$Track.java`, `com/spotify/metadata/proto/Metadata$Episode.java`
// ============================================================================

#pragma once

#include "../network/AuthSessionStore.h"
#include "../network/NativeHttpClient.h"
#include "../network/NativeTrafficController.h"

#include <atomic>
#include <condition_variable>
#include <cstddef>
#include <cstdint>
#include <deque>
#include <functional>
#include <mutex>
#include <optional>
#include <string>
#include <thread>
#include <unordered_map>
#include <unordered_set>
#include <utility>
#include <vector>

namespace spotify::cache {
class DiskCache;
}

namespace spotify::metadata {

struct AudioFileDescriptor {
    std::string file_id_hex;
    int32_t format{0};
};

struct TrackInfo {
    std::string uri;
    std::string title;
    std::string artist_name;
    std::string artist_uri;
    std::string album_title;
    std::string album_uri;
    std::string image_small_url;
    std::string image_url;
    std::string image_large_url;
    std::string image_xlarge_url;
    int64_t duration_ms{0};
    bool is_explicit{false};
    std::vector<AudioFileDescriptor> files;
    std::vector<std::string> alternative_uris;
    std::string pass_through_url;
    std::string video_manifest_id;
    std::string associated_video_id;
    std::string video_association_uri;
    std::string audio_association_uri;
    std::string media_type;
    std::string canvas_url;
    std::string canvas_type;
    std::string canvas_file_id;
    std::string canvas_id;
    std::string canvas_artist_name;
    std::string canvas_artist_uri;
    std::string canvas_artist_avatar;
    bool canvas_explicit{false};
    bool allow_background_playback{true};
    bool has_allow_background_playback{false};
    bool track_v4_resolved{false};
    bool episode_v4_resolved{false};
    bool playback_trait_resolved{false};

    [[nodiscard]] bool hasPlayableSource() const noexcept {
        return !files.empty() || !pass_through_url.empty();
    }

    [[nodiscard]] bool hasVideoSource() const noexcept {
        return !video_manifest_id.empty() || !associated_video_id.empty();
    }

    [[nodiscard]] bool hasDisplayMetadata() const noexcept {
        return (track_v4_resolved || episode_v4_resolved) && !title.empty();
    }
};

/// 1:1 equivalent of liborbit's `TrackInfoProvider`:
/// - Receives raw binary Kodiak extension payloads (`10`, `12`, `212`) from Dart via FFI
/// - Fetches `/extended-metadata/v0/extended-metadata` natively on cache misses (including relinking)
///   with zero total-song cap, chunked into API-safe sequential HTTP batches (`kMaxEntitiesPerHttpRequest` = 100,
///   matching `liborbit-jni-spotify.so` `core-context-track-exts` `max_fetch_batch_size` @ `0xf3d6c0..0xf3d6e4`)
/// - Notifies `AudioTrackPlayer` and `ContextPlayerImpl` subscribers when metadata or audio file IDs arrive.
class TrackInfoProvider {
public:
    static constexpr const char* kDefaultSpclientBaseUrl = "https://spclient.wg.spotify.com";
    /// Maximum entities sent in a single `/extended-metadata/v0/extended-metadata` HTTP POST.
    /// Matches `liborbit-jni-spotify.so` `core-context-track-exts` `max_fetch_batch_size = 100` (`0xf3d6c0..0xf3d6e4`).
    /// This bounds ONLY per-HTTP-request payload size; all queued URIs are drained across sequential chunks.
    static constexpr size_t kMaxEntitiesPerHttpRequest = 100;

    struct ResolutionRequest {
        std::string uri;
        network::AcquisitionIntent intent{network::AcquisitionIntent::BackgroundPrefetch};
    };

    using MetadataChangedCallback = std::function<void(const std::string& uri, const TrackInfo& info)>;
    using MetadataBatchChangedCallback =
        std::function<void(const std::vector<std::pair<std::string, TrackInfo>>& updates)>;
    using BatchSettledCallback =
        std::function<void(const std::vector<std::string>& uris, bool transient_network_failure)>;
    using ResolutionFailedCallback =
        std::function<void(const std::string& uri, int32_t error_code, const std::string& message)>;
    using PostTransportFn = std::function<network::HttpResponse(
        const std::string& url,
        const std::vector<uint8_t>& body,
        const std::string& content_type,
        const std::vector<std::pair<std::string, std::string>>& extra_headers)>;

    TrackInfoProvider(network::AuthSessionStore& auth_store,
                      network::NativeHttpClient& http_client,
                      cache::DiskCache* disk_cache = nullptr);
    TrackInfoProvider(network::AuthSessionStore& auth_store,
                      PostTransportFn post_transport_fn,
                      cache::DiskCache* disk_cache = nullptr);
    ~TrackInfoProvider();

    TrackInfoProvider(const TrackInfoProvider&) = delete;
    TrackInfoProvider& operator=(const TrackInfoProvider&) = delete;

    void set_spclient_base_url(const std::string& base_url);
    [[nodiscard]] std::string spclient_base_url() const;

    void seedExtensionPayload(int32_t extension_kind,
                              const std::string& entity_uri,
                              const uint8_t* payload,
                              size_t payload_len);

    [[nodiscard]] std::optional<TrackInfo> getCached(const std::string& entity_uri) const;

    /// Requests asynchronous native resolution if `entity_uri` lacks playable audio or display metadata.
    /// InteractivePlayback requests are prioritized in `interactive_queue_` (`P2_InteractiveMetadata`);
    /// BackgroundPrefetch requests are skipped while offline and drained in `prefetch_queue_` (`P3_BackgroundBatch`).
    void requestResolution(
        const std::string& entity_uri,
        network::AcquisitionIntent intent = network::AcquisitionIntent::InteractivePlayback);

    /// Atomically enqueues a batch of resolution requests under one lock acquisition so large
    /// queue/context hydrations pack cleanly into full `kMaxEntitiesPerHttpRequest` HTTP chunks.
    void requestResolutionBatch(const std::vector<ResolutionRequest>& requests);

    /// Cancels a queued (not yet in-flight) metadata resolution request when superseded by a track switch.
    void cancelResolution(const std::string& entity_uri);

    /// Ensures any in-memory `TrackInfo` for `entity_uri` is persisted into `DiskCache`.
    bool persistCachedTrackInfo(const std::string& entity_uri) const;

    /// Thread-safely clears all cached track metadata, cancels queued/in-flight
    /// metadata resolutions, and invalidates stale responses on logout or user switch
    /// while preserving the worker thread and registered listeners.
    void clearCache();

    int32_t addListener(MetadataChangedCallback callback);
    void removeListener(int32_t listener_id);

    int32_t addBatchListener(MetadataBatchChangedCallback callback);
    void removeBatchListener(int32_t listener_id);

    int32_t addBatchSettledListener(BatchSettledCallback callback);
    void removeBatchSettledListener(int32_t listener_id);

    int32_t addFailureListener(ResolutionFailedCallback callback);
    void removeFailureListener(int32_t listener_id);

private:
    enum class BatchFetchResult : uint8_t {
        Completed = 0,
        TransientNetworkFailure = 1,
    };

    bool enqueueLocked(const std::string& entity_uri,
                       network::AcquisitionIntent intent,
                       bool is_online,
                       bool& out_interactive_added);
    void workerLoop();
    [[nodiscard]] network::HttpResponse executePost(
        const std::string& url,
        const std::vector<uint8_t>& body,
        uint64_t expected_generation) const;
    BatchFetchResult fetchBatch(const std::vector<std::string>& uris,
                                network::TrafficPermit& permit,
                                uint64_t expected_generation);
    bool applyExtensionLocked(int32_t extension_kind,
                              const std::string& entity_uri,
                              const uint8_t* payload,
                              size_t payload_len,
                              TrackInfo& out_snapshot);
    void notifyBatch(const std::vector<std::pair<std::string, TrackInfo>>& updates);
    void notifyBatchSettled(const std::vector<std::string>& uris, bool transient_network_failure);
    void notifyFailure(const std::string& uri, int32_t error_code, const std::string& message);
    void persistTrackInfo(const TrackInfo& info) const;

    static bool parseTrackV4Wire(const uint8_t* data, size_t len, TrackInfo& target);
    static bool parseEpisodeV4Wire(const uint8_t* data, size_t len, TrackInfo& target);
    static bool parsePlaybackTraitWire(const uint8_t* data, size_t len, TrackInfo& target);
    static bool parseCanvasV1Wire(const uint8_t* data, size_t len, TrackInfo& target);
    static bool parseOriginalVideoWire(const uint8_t* data, size_t len, TrackInfo& target);
    static bool parseAudioAssociationsWire(const uint8_t* data, size_t len, TrackInfo& target);
    static bool parseVideoAssociationsWire(const uint8_t* data, size_t len, TrackInfo& target);

    network::AuthSessionStore& auth_store_;
    network::NativeHttpClient* http_client_{nullptr};
    PostTransportFn post_transport_fn_;
    cache::DiskCache* disk_cache_{nullptr};

    mutable std::mutex mutex_;
    std::string spclient_base_url_{kDefaultSpclientBaseUrl};
    mutable std::unordered_map<std::string, TrackInfo> store_;
    std::deque<std::string> interactive_queue_;
    std::deque<std::string> prefetch_queue_;
    std::unordered_set<std::string> queued_or_inflight_;
    std::unordered_set<std::string> promoted_while_inflight_;
    std::unordered_map<std::string, int> interactive_retry_counts_;
    std::condition_variable worker_cv_;
    std::atomic<uint64_t> cache_generation_{0};
    std::atomic<bool> stop_worker_{false};
    std::thread worker_thread_;

    std::mutex listener_mutex_;
    int32_t next_listener_id_{1};
    std::unordered_map<int32_t, MetadataChangedCallback> listeners_;
    std::unordered_map<int32_t, MetadataBatchChangedCallback> batch_listeners_;
    std::unordered_map<int32_t, BatchSettledCallback> batch_settled_listeners_;
    std::unordered_map<int32_t, ResolutionFailedCallback> failure_listeners_;
};

} // namespace spotify::metadata
