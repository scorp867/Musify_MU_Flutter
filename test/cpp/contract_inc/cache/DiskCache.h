#pragma once

#include <array>
#include <atomic>
#include <cstddef>
#include <cstdint>
#include <memory>
#include <mutex>
#include <string>
#include <unordered_map>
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

/// Thread-safe POSIX four-tier LRU disk cache for:
/// 1. Chunk 0 Ogg Vorbis head files (`<cache_dir>/heads/<fileId>.ogg`)
/// 2. Fixed-size 64 KiB random-access encrypted stream blocks
///    (`<cache_dir>/streams/<streamKey>_<blockIdx>.blk`) and stream metadata +
///    downloaded-block completeness bitmap (`<cache_dir>/streams/<streamKey>.meta`).
/// 3. Obfuscated 16-byte PlayPlay `f1` payloads (`<cache_dir>/keys/<fileId>.ppk`).
///    Note: Raw derived AES keys are NEVER persisted to disk.
/// 4. Serialized `TrackInfo` records (`<cache_dir>/tracks/<hash>.tinfo`) for durable offline starts.
class DiskCache {
public:
    static constexpr uint64_t kDefaultMaxBytes = 64ULL * 1024ULL * 1024ULL;           // 64 MiB for heads
    static constexpr uint64_t kDefaultMaxStreamBytes = 512ULL * 1024ULL * 1024ULL;    // 512 MiB for stream blocks
    static constexpr uint64_t kDefaultMaxKeyBytes = 4ULL * 1024ULL * 1024ULL;         // 4 MiB for PlayPlay keys
    static constexpr uint64_t kDefaultMaxTrackBytes = 16ULL * 1024ULL * 1024ULL;      // 16 MiB for TrackInfo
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

    // --- Tier 1: Chunk 0 Head Files ---

    [[nodiscard]] std::string resolveHeadPath(const std::string& file_id_hex) const;

    /// Returns non-empty path and updates mtime if a valid head file (`>= 512` bytes) exists on disk.
    [[nodiscard]] std::string lookupValidHead(const std::string& file_id_hex);

    /// Touches a newly downloaded head file and evicts oldest files if total size exceeds budget.
    void onHeadStored(const std::string& file_id_hex);

    // --- Tier 2: Full-Track Stream Blocks (64 KiB sparse encrypted blocks) ---

    /// Extracts a canonical cache key from a CDN URL (40-char hex Spotify fileId when present,
    /// or deterministic FNV-1a hash of the URL path without volatile query tokens).
    [[nodiscard]] static std::string extractStreamCacheKey(const std::string& url);

    /// Reads persisted total stream byte length for `stream_key`, or -1 if not cached.
    [[nodiscard]] int64_t readStreamTotalSize(const std::string& stream_key);

    /// Atomically persists total stream byte length and initializes the completeness bitmap.
    void writeStreamTotalSize(const std::string& stream_key,
                              int64_t total_size,
                              size_t block_size = kDefaultStreamBlockSize);

    /// Checks whether a cached stream block exists on disk with matching `expected_size` (when > 0).
    [[nodiscard]] bool hasStreamBlock(
        const std::string& stream_key,
        size_t block_index,
        size_t expected_size = 0);

    /// Returns true ONLY when `.meta` records `total_size > 0`, every block `[0..total_blocks-1]`
    /// is marked present in the completeness bitmap, and the blocks exist on disk with valid sizes.
    [[nodiscard]] bool isStreamComplete(
        const std::string& stream_key,
        size_t block_size = kDefaultStreamBlockSize);

    /// Measures contiguous cached prefix bytes from block 0 upward (`is_complete == true` iff 100%).
    [[nodiscard]] StreamCachePrefixInfo measureContiguousCachedPrefix(
        const std::string& stream_key,
        size_t block_size = kDefaultStreamBlockSize);

    /// Returns how many blocks are currently marked present for `stream_key` (0 if uncached).
    [[nodiscard]] size_t countCachedStreamBlocks(const std::string& stream_key);

    /// Removes `.meta` and all `.blk` files for `stream_key` coherently.
    void invalidateStream(const std::string& stream_key);

    /// Reads a cached stream block from disk if present and matching `expected_size` (when > 0).
    /// Updates file mtime on hit for LRU tracking.
    [[nodiscard]] std::shared_ptr<const std::vector<uint8_t>> readStreamBlock(
        const std::string& stream_key,
        size_t block_index,
        size_t expected_size = 0);

    /// Atomically writes a stream block to disk (EINTR-safe + fsync + rename), updates the
    /// persisted completeness bitmap, and triggers unlocked periodic LRU eviction.
    void writeStreamBlock(
        const std::string& stream_key,
        size_t block_index,
        const uint8_t* data,
        size_t len);

    // --- Tier 3: Obfuscated PlayPlay Key Payloads (16-byte f1 response) ---

    /// Reads cached 16-byte obfuscated PlayPlay `f1` payload for `file_id_hex`.
    /// Updates file mtime on hit for LRU tracking.
    [[nodiscard]] bool readPlayPlayKey(
        const std::string& file_id_hex,
        std::array<uint8_t, kPlayPlayKeySize>& out_f1);

    /// Atomically persists 16-byte obfuscated PlayPlay `f1` payload for `file_id_hex`.
    void writePlayPlayKey(
        const std::string& file_id_hex,
        const std::array<uint8_t, kPlayPlayKeySize>& f1);

    // --- Tier 4: Serialized TrackInfo Persistence ---

    /// Reads a persisted TrackInfo binary blob for `entity_uri`.
    [[nodiscard]] bool readTrackInfoBlob(
        const std::string& entity_uri,
        std::vector<uint8_t>& out_bytes);

    /// Atomically persists a serialized TrackInfo binary blob for `entity_uri`.
    void writeTrackInfoBlob(
        const std::string& entity_uri,
        const uint8_t* data,
        size_t len);

    /// Computes total on-disk bytes across all native cache tiers (`heads`, `streams`, `keys`, `tracks`).
    [[nodiscard]] uint64_t computeTotalCacheBytes() const;

    /// Thread-safely clears cached head/stream/key/track files (without holding `mutex_` across I/O)
    /// and resets per-session prune counters on logout or account switch while keeping directories.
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
    void evictSimpleDirectoryUnlocked(const std::string& dir_path,
                                      uint64_t max_bytes,
                                      CacheTier tier,
                                      uint64_t expected_gen);
    void evictStreamsUnlocked(const std::string& streams_dir,
                              uint64_t max_bytes,
                              uint64_t expected_gen);
    static void clearDirectoryUnlocked(const std::string& dir_path, CacheTier tier);
    static uint64_t sumDirectoryBytesUnlocked(const std::string& dir_path);

    mutable std::mutex mutex_;
    std::string heads_dir_;
    std::string streams_dir_;
    std::string keys_dir_;
    std::string tracks_dir_;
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

    std::mutex meta_mutex_;
    std::unordered_map<std::string, std::shared_ptr<StreamMetaEntry>> stream_meta_entries_;
};

} // namespace spotify::cache
