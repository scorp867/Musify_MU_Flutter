#pragma once

#include <array>
#include <cstddef>
#include <cstdint>
#include <memory>
#include <mutex>
#include <string>
#include <vector>

namespace spotify::cache {

/// Thread-safe POSIX three-tier LRU disk cache for:
/// 1. Chunk 0 Ogg Vorbis head files (`<cache_dir>/heads/<fileId>.ogg`)
/// 2. Fixed-size 64 KiB random-access encrypted stream blocks
///    (`<cache_dir>/streams/<streamKey>_<blockIdx>.blk`) and stream length
///    metadata (`<cache_dir>/streams/<streamKey>.meta`).
/// 3. Obfuscated 16-byte PlayPlay `f1` payloads (`<cache_dir>/keys/<fileId>.ppk`).
///    Note: Raw derived AES keys are NEVER persisted to disk.
class DiskCache {
public:
    static constexpr uint64_t kDefaultMaxBytes = 64ULL * 1024ULL * 1024ULL;         // 64 MiB for heads
    static constexpr uint64_t kDefaultMaxStreamBytes = 256ULL * 1024ULL * 1024ULL;  // 256 MiB for stream blocks
    static constexpr uint64_t kDefaultMaxKeyBytes = 4ULL * 1024ULL * 1024ULL;       // 4 MiB for PlayPlay keys
    static constexpr int64_t kMinValidHeadBytes = 512;
    static constexpr size_t kPlayPlayKeySize = 16;

    explicit DiskCache(uint64_t max_head_bytes = kDefaultMaxBytes,
                       uint64_t max_stream_bytes = kDefaultMaxStreamBytes,
                       uint64_t max_key_bytes = kDefaultMaxKeyBytes);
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

    /// Atomically persists total stream byte length for `stream_key`.
    void writeStreamTotalSize(const std::string& stream_key, int64_t total_size);

    /// Checks whether a cached stream block exists on disk with matching `expected_size` (when > 0).
    [[nodiscard]] bool hasStreamBlock(
        const std::string& stream_key,
        size_t block_index,
        size_t expected_size = 0);

    /// Reads a cached stream block from disk if present and matching `expected_size` (when > 0).
    /// Updates file mtime on hit for LRU tracking.
    [[nodiscard]] std::shared_ptr<const std::vector<uint8_t>> readStreamBlock(
        const std::string& stream_key,
        size_t block_index,
        size_t expected_size = 0);

    /// Atomically writes a stream block to disk and triggers periodic LRU eviction.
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

    /// Thread-safely clears cached head/stream/key files and resets per-session prune
    /// counters on logout or account switch while keeping cache directories intact.
    void clearSessionCache();

private:
    enum class CacheTier {
        Heads,
        Streams,
        Keys,
    };

    void ensureDirsLocked() const;
    void evictHeadsIfNeededLocked();
    void evictStreamsIfNeededLocked();
    void evictKeysIfNeededLocked();
    static void clearDirectoryLocked(const std::string& dir_path, CacheTier tier);
    static void evictDirectoryLocked(const std::string& dir_path,
                                     uint64_t max_bytes,
                                     CacheTier tier);

    mutable std::mutex mutex_;
    std::string heads_dir_;
    std::string streams_dir_;
    std::string keys_dir_;
    uint64_t max_head_bytes_;
    uint64_t max_stream_bytes_;
    uint64_t max_key_bytes_;
    uint32_t head_writes_since_prune_{0};
    uint32_t stream_writes_since_prune_{0};
    uint32_t key_writes_since_prune_{0};
};

} // namespace spotify::cache
