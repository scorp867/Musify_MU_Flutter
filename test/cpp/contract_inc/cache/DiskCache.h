#pragma once

#include <array>
#include <atomic>
#include <cstddef>
#include <cstdint>
#include <memory>
#include <mutex>
#include <optional>
#include <string>
#include <unordered_map>
#include <unordered_set>
#include <vector>

namespace spotify::cache {

/// Summary of contiguous cached bytes starting at offset 0 for an encrypted stream.
struct StreamCachePrefixInfo {
    int64_t total_size{-1};
    int64_t contiguous_bytes{0};
    uint32_t contiguous_blocks{0};
    uint32_t total_blocks{0};
    bool is_complete{false};
};

/// Explicit offline download pin binding a track inside a context (`context_uri`)
/// for a specific user (`offline/<user_hash>/pins.bin`).
struct PinnedTrackEntry {
    std::string context_uri;
    std::string track_uri;
    std::string file_id_hex;
    std::string track_id;
    uint8_t tier{0};
};

/// Native storage breakdown separating volatile LRU cache from permanently locked
/// offline downloads plus available device filesystem space via `statvfs`.
struct StorageStats {
    uint64_t volatile_bytes{0};
    uint64_t locked_bytes{0};
    uint64_t free_bytes{0};
};

class DiskCache {
public:
    static constexpr uint64_t kDefaultMaxBytes = 64ULL * 1024ULL * 1024ULL;
    static constexpr uint64_t kDefaultMaxStreamBytes = 512ULL * 1024ULL * 1024ULL;
    static constexpr uint64_t kDefaultMaxKeyBytes = 4ULL * 1024ULL * 1024ULL;
    static constexpr uint64_t kDefaultMaxTrackBytes = 16ULL * 1024ULL * 1024ULL;
    static constexpr int64_t kMinValidHeadBytes = 512;
    static constexpr size_t kPlayPlayKeySize = 16;
    static constexpr size_t kDefaultStreamBlockSize = 64 * 1024;

    explicit DiskCache(uint64_t max_head_bytes = kDefaultMaxBytes,
                       uint64_t max_stream_bytes = kDefaultMaxStreamBytes,
                       uint64_t max_key_bytes = kDefaultMaxKeyBytes,
                       uint64_t max_track_bytes = kDefaultMaxTrackBytes);
    ~DiskCache() = default;

    DiskCache(const DiskCache&) = delete;
    DiskCache& operator=(const DiskCache&) = delete;

    [[nodiscard]] static DiskCache& defaultInstance();

    void setBaseCacheDir(const std::string& cache_dir);

    [[nodiscard]] std::string resolveHeadPath(const std::string& file_id_hex) const;
    [[nodiscard]] std::string lookupValidHead(const std::string& file_id_hex);
    void onHeadStored(const std::string& file_id_hex);

    [[nodiscard]] static std::string extractStreamCacheKey(const std::string& url);
    [[nodiscard]] int64_t readStreamTotalSize(const std::string& stream_key);
    void writeStreamTotalSize(const std::string& stream_key,
                              int64_t total_size,
                              size_t block_size = kDefaultStreamBlockSize);
    [[nodiscard]] bool hasStreamBlock(
        const std::string& stream_key,
        size_t block_index,
        size_t expected_size = 0);
    [[nodiscard]] bool isStreamComplete(
        const std::string& stream_key,
        size_t block_size = kDefaultStreamBlockSize);
    [[nodiscard]] StreamCachePrefixInfo measureContiguousCachedPrefix(
        const std::string& stream_key,
        size_t block_size = kDefaultStreamBlockSize);
    [[nodiscard]] size_t countCachedStreamBlocks(const std::string& stream_key);
    void invalidateStream(const std::string& stream_key);
    [[nodiscard]] std::shared_ptr<const std::vector<uint8_t>> readStreamBlock(
        const std::string& stream_key,
        size_t block_index,
        size_t expected_size = 0);
    void writeStreamBlock(
        const std::string& stream_key,
        size_t block_index,
        const uint8_t* data,
        size_t len);

    [[nodiscard]] bool readPlayPlayKey(
        const std::string& file_id_hex,
        std::array<uint8_t, kPlayPlayKeySize>& out_f1);
    void writePlayPlayKey(
        const std::string& file_id_hex,
        const std::array<uint8_t, kPlayPlayKeySize>& f1);

    [[nodiscard]] bool readTrackInfoBlob(
        const std::string& entity_uri,
        std::vector<uint8_t>& out_bytes);
    void writeTrackInfoBlob(
        const std::string& entity_uri,
        const uint8_t* data,
        size_t len);

    [[nodiscard]] static std::string hashUserIdHex(const std::string& user_id);
    [[nodiscard]] static std::string hashTrackUriHex(const std::string& entity_uri);

    void setActiveUser(const std::string& user_id);
    [[nodiscard]] std::string activeUser() const;
    [[nodiscard]] std::string offlineDir() const;
    [[nodiscard]] std::string userOfflineDir(const std::string& user_id) const;

    bool pinTrackForContext(const std::string& user_id, const PinnedTrackEntry& entry);
    bool unpinTrackInContext(const std::string& user_id,
                             const std::string& context_uri,
                             const std::string& track_uri);
    bool unpinContext(const std::string& user_id,
                      const std::string& context_uri,
                      std::vector<PinnedTrackEntry>* out_removed = nullptr);
    void unpinAllForUser(const std::string& user_id);
    void purgeUserDownloads(const std::string& user_id);

    [[nodiscard]] bool isLockedStream(const std::string& file_id_hex) const;
    [[nodiscard]] bool isLockedKey(const std::string& file_id_hex) const;
    [[nodiscard]] bool isLockedTrackInfo(const std::string& track_id) const;

    [[nodiscard]] bool isTrackPinnedForActiveUser(const std::string& track_uri) const;
    [[nodiscard]] std::optional<PinnedTrackEntry> findActiveUserPinForTrack(
        const std::string& track_uri) const;
    [[nodiscard]] std::vector<PinnedTrackEntry> getPinnedEntriesForUser(
        const std::string& user_id) const;
    [[nodiscard]] std::vector<PinnedTrackEntry> getPinnedEntriesForActiveUser() const;

    [[nodiscard]] StorageStats getStorageStats() const;
    [[nodiscard]] uint64_t computeTotalCacheBytes() const;
    void clearUnlockedCache();
    void pruneVolatileCache();
    void clearSessionCache();

private:
    enum class CacheTier {
        Heads,
        Streams,
        Keys,
        Tracks,
    };

    struct StreamMetaEntry {
        std::mutex entry_mutex;
        bool loaded{false};
        int64_t total_size{-1};
        uint32_t block_size{static_cast<uint32_t>(kDefaultStreamBlockSize)};
        uint32_t total_blocks{0};
        std::vector<uint8_t> bitmap;
        std::vector<size_t> pending_blocks;
    };

    struct UserPinManifest {
        std::string user_hash;
        std::vector<PinnedTrackEntry> entries;
    };

    [[nodiscard]] std::shared_ptr<StreamMetaEntry> getOrCreateMetaEntry(
        const std::string& stream_key);
    bool loadStreamMetaEntryLocked(
        StreamMetaEntry& entry,
        const std::string& streams_dir,
        const std::string& stream_key);
    bool persistStreamMetaEntryLocked(
        const StreamMetaEntry& entry,
        const std::string& streams_dir,
        const std::string& stream_key);
    void markStreamBlockBit(
        const std::string& streams_dir,
        const std::string& stream_key,
        size_t block_index,
        bool present,
        uint64_t expected_gen);

    void ensureDirsLocked() const;
    void reloadAllManifestsLocked();
    void loadManifestForHashLocked(const std::string& user_hash);
    bool persistManifestLocked(const std::string& user_hash,
                               const std::vector<PinnedTrackEntry>& entries) const;
    void adjustPinRefcountsLocked(const PinnedTrackEntry& entry, int delta);
    void clearPinStateLocked();

    [[nodiscard]] std::unordered_set<std::string> snapshotLockedStreams() const;
    [[nodiscard]] std::unordered_set<std::string> snapshotLockedKeys() const;
    [[nodiscard]] std::unordered_set<std::string> snapshotLockedTrackHashes() const;

    void evictSimpleDirectoryUnlocked(const std::string& dir_path,
                                      uint64_t max_bytes,
                                      CacheTier tier,
                                      uint64_t expected_gen);
    void evictStreamsUnlocked(const std::string& streams_dir,
                              uint64_t max_bytes,
                              uint64_t expected_gen);
    void clearUnlockedDirectory(const std::string& dir_path, CacheTier tier) const;
    static uint64_t sumDirectoryBytesUnlocked(const std::string& dir_path);

    mutable std::mutex mutex_;
    std::string base_dir_;
    std::string heads_dir_;
    std::string streams_dir_;
    std::string keys_dir_;
    std::string tracks_dir_;
    std::string offline_dir_;
    uint64_t max_head_bytes_;
    uint64_t max_stream_bytes_;
    uint64_t max_key_bytes_;
    uint64_t max_track_bytes_;
    uint32_t head_writes_since_prune_{0};
    uint32_t stream_writes_since_prune_{0};
    uint32_t key_writes_since_prune_{0};
    uint32_t track_writes_since_prune_{0};
    bool head_pruning_{false};
    bool stream_pruning_{false};
    bool key_pruning_{false};
    bool track_pruning_{false};
    std::atomic<uint64_t> session_generation_{1};

    std::string active_user_id_;
    std::string active_user_hash_;
    std::unordered_map<std::string, UserPinManifest> user_manifests_;
    std::unordered_map<std::string, uint32_t> locked_stream_refs_;
    std::unordered_map<std::string, uint32_t> locked_key_refs_;
    std::unordered_map<std::string, uint32_t> locked_track_hash_refs_;
    std::unordered_map<std::string, uint32_t> locked_track_uri_refs_;
    std::unordered_map<std::string, uint32_t> locked_track_id_refs_;

    std::mutex meta_mutex_;
    std::unordered_map<std::string, std::shared_ptr<StreamMetaEntry>> stream_meta_entries_;
};

} // namespace spotify::cache
