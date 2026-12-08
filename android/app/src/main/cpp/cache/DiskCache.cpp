#include "DiskCache.h"

#include <algorithm>
#include <atomic>
#include <cctype>
#include <cerrno>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <ctime>
#include <dirent.h>
#include <fcntl.h>
#include <sys/stat.h>
#include <sys/statvfs.h>
#include <unistd.h>
#include <unordered_map>
#include <vector>

namespace spotify::cache {

namespace {

constexpr const char* kFallbackBaseDir = "/data/data/um.musify.mu.musify_mu/cache";
constexpr const char* kFallbackHeadsDir = "/data/data/um.musify.mu.musify_mu/cache/heads";
constexpr const char* kFallbackStreamsDir = "/data/data/um.musify.mu.musify_mu/cache/streams";
constexpr const char* kFallbackKeysDir = "/data/data/um.musify.mu.musify_mu/cache/keys";
constexpr const char* kFallbackTracksDir = "/data/data/um.musify.mu.musify_mu/cache/tracks";
constexpr const char* kFallbackOfflineDir = "/data/data/um.musify.mu.musify_mu/cache/offline";

std::string hashEntityUriHex(const std::string& uri) {
    uint64_t h1 = 14695981039346656037ULL;
    uint64_t h2 = 0x9e3779b97f4a7c15ULL;
    for (const char c : uri) {
        h1 ^= static_cast<uint8_t>(c);
        h1 *= 1099511628211ULL;
        h2 = (h2 ^ static_cast<uint8_t>(c)) * 0xff51afd7ed558ccdULL;
    }
    char buf[36];
    std::snprintf(buf, sizeof(buf), "%016llx%016llx",
                  static_cast<unsigned long long>(h1),
                  static_cast<unsigned long long>(h2));
    return std::string(buf);
}

constexpr uint32_t kStreamMetaMagic = 0x4D53464DU;  // 'MSFM'
constexpr uint32_t kStreamMetaVersion = 1U;
constexpr size_t kMaxInMemoryMetaEntries = 512;

constexpr uint8_t kPinManifestMagic[4] = {'M', 'P', 'I', 'N'};
constexpr uint32_t kPinManifestVersion = 1U;
constexpr uint32_t kMaxPinEntries = 500000U;
constexpr uint32_t kMaxPinStringLen = 4096U;

#pragma pack(push, 1)
struct StreamMetaHeader {
    uint32_t magic;
    uint32_t version;
    int64_t total_size;
    uint32_t block_size;
    uint32_t total_blocks;
};
#pragma pack(pop)
static_assert(sizeof(StreamMetaHeader) == 24, "StreamMetaHeader must be 24 bytes");

void touchFileMtime(const std::string& path) {
    struct timespec times[2];
    times[0].tv_sec = 0;
    times[0].tv_nsec = UTIME_NOW;
    times[1].tv_sec = 0;
    times[1].tv_nsec = UTIME_NOW;
    ::utimensat(AT_FDCWD, path.c_str(), times, 0);
}

bool endsWith(const char* name, const char* suffix) {
    const size_t nlen = std::strlen(name);
    const size_t slen = std::strlen(suffix);
    if (nlen < slen) return false;
    return std::memcmp(name + (nlen - slen), suffix, slen) == 0;
}

bool containsSubstring(const char* name, const char* sub) {
    return std::strstr(name, sub) != nullptr;
}

bool isHexChar(char c) noexcept {
    return (c >= '0' && c <= '9') ||
           (c >= 'a' && c <= 'f') ||
           (c >= 'A' && c <= 'F');
}

bool normalizeHexFileId(const std::string& raw, std::string& out_lower) {
    if (raw.empty() || (raw.size() % 2 != 0)) {
        return false;
    }
    out_lower.clear();
    out_lower.reserve(raw.size());
    for (const char c : raw) {
        if (!isHexChar(c)) {
            return false;
        }
        out_lower.push_back(static_cast<char>(std::tolower(static_cast<unsigned char>(c))));
    }
    return true;
}

std::string canonicalStreamKey(const std::string& raw) {
    std::string lower;
    if (normalizeHexFileId(raw, lower)) {
        return lower;
    }
    return raw;
}

uint64_t nextTempSuffix() noexcept {
    static std::atomic<uint64_t> s_counter{1};
    return s_counter.fetch_add(1, std::memory_order_relaxed);
}

bool writeFully(int fd, const void* data, size_t len) noexcept {
    const auto* bytes = static_cast<const uint8_t*>(data);
    size_t written = 0;
    while (written < len) {
        const ssize_t n = ::write(fd, bytes + written, len - written);
        if (n < 0) {
            if (errno == EINTR) {
                continue;
            }
            return false;
        }
        if (n == 0) {
            return false;
        }
        written += static_cast<size_t>(n);
    }
    return true;
}

bool readFully(int fd, void* data, size_t len) noexcept {
    auto* bytes = static_cast<uint8_t*>(data);
    size_t total_read = 0;
    while (total_read < len) {
        const ssize_t n = ::read(fd, bytes + total_read, len - total_read);
        if (n < 0) {
            if (errno == EINTR) {
                continue;
            }
            return false;
        }
        if (n == 0) {
            return false;
        }
        total_read += static_cast<size_t>(n);
    }
    return true;
}

bool preadFully(int fd, void* data, size_t len, off_t offset) noexcept {
    auto* bytes = static_cast<uint8_t*>(data);
    size_t total_read = 0;
    while (total_read < len) {
        const ssize_t n = ::pread(
            fd,
            bytes + total_read,
            len - total_read,
            offset + static_cast<off_t>(total_read));
        if (n < 0) {
            if (errno == EINTR) {
                continue;
            }
            return false;
        }
        if (n == 0) {
            return false;
        }
        total_read += static_cast<size_t>(n);
    }
    return true;
}

bool fsyncFd(int fd) noexcept {
    while (::fsync(fd) != 0) {
        if (errno == EINTR) {
            continue;
        }
        return false;
    }
    return true;
}

void fsyncParentDirectoryBestEffort(const std::string& file_path) noexcept {
    const size_t slash = file_path.find_last_of('/');
    if (slash == std::string::npos) return;
    const std::string dir_path = (slash == 0) ? "/" : file_path.substr(0, slash);
    const int dir_fd = ::open(dir_path.c_str(), O_RDONLY | O_CLOEXEC);
    if (dir_fd >= 0) {
        (void)fsyncFd(dir_fd);
        (void)::close(dir_fd);
    }
}

bool writeAllBytesAtomic(const std::string& final_path, const void* data, size_t len) {
    if (final_path.empty() || (!data && len > 0)) return false;

    const std::string tmp_path =
        final_path + ".tmp." + std::to_string(nextTempSuffix());

    const int fd = ::open(tmp_path.c_str(), O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, 0600);
    if (fd < 0) {
        return false;
    }

    const bool write_ok = (len == 0) || writeFully(fd, data, len);
    const bool sync_ok = write_ok && fsyncFd(fd);
    const int close_rc = ::close(fd);
    if (!write_ok || !sync_ok || close_rc != 0) {
        ::unlink(tmp_path.c_str());
        return false;
    }

    if (::rename(tmp_path.c_str(), final_path.c_str()) != 0) {
        ::unlink(tmp_path.c_str());
        return false;
    }
    fsyncParentDirectoryBestEffort(final_path);
    return true;
}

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
    if (len > kMaxPinStringLen || len > static_cast<size_t>(end - p)) return false;
    out.assign(reinterpret_cast<const char*>(p), len);
    p += len;
    return true;
}

std::vector<uint8_t> serializePinManifest(const std::vector<PinnedTrackEntry>& entries) {
    std::vector<uint8_t> out;
    out.reserve(32 + entries.size() * 128);
    out.insert(out.end(), std::begin(kPinManifestMagic), std::end(kPinManifestMagic));
    appendU32(out, kPinManifestVersion);
    appendU32(out, static_cast<uint32_t>(entries.size()));
    for (const auto& e : entries) {
        appendStr(out, e.context_uri);
        appendStr(out, e.track_uri);
        appendStr(out, e.file_id_hex);
        appendStr(out, e.track_id);
        out.push_back(e.tier);
    }
    return out;
}

bool deserializePinManifest(const std::vector<uint8_t>& bytes,
                            std::vector<PinnedTrackEntry>& out_entries) {
    out_entries.clear();
    if (bytes.size() < 12 || std::memcmp(bytes.data(), kPinManifestMagic, 4) != 0) {
        return false;
    }
    const uint8_t* p = bytes.data() + 4;
    const uint8_t* end = bytes.data() + bytes.size();
    uint32_t version = 0;
    uint32_t count = 0;
    if (!readU32(p, end, version) || version != kPinManifestVersion ||
        !readU32(p, end, count) || count > kMaxPinEntries) {
        return false;
    }
    out_entries.reserve(count);
    for (uint32_t i = 0; i < count; ++i) {
        PinnedTrackEntry entry;
        if (!readStr(p, end, entry.context_uri) ||
            !readStr(p, end, entry.track_uri) ||
            !readStr(p, end, entry.file_id_hex) ||
            !readStr(p, end, entry.track_id)) {
            return false;
        }
        if (static_cast<size_t>(end - p) < 1) {
            return false;
        }
        entry.tier = *p++;
        std::string canonical_fid;
        if (normalizeHexFileId(entry.file_id_hex, canonical_fid)) {
            entry.file_id_hex = std::move(canonical_fid);
        }
        if (!entry.context_uri.empty() && !entry.track_uri.empty() && !entry.file_id_hex.empty()) {
            out_entries.push_back(std::move(entry));
        }
    }
    return true;
}

void decrementRefMap(std::unordered_map<std::string, uint32_t>& map, const std::string& key) {
    if (key.empty()) return;
    auto it = map.find(key);
    if (it == map.end()) return;
    if (it->second <= 1U) {
        map.erase(it);
    } else {
        it->second -= 1U;
    }
}

void incrementRefMap(std::unordered_map<std::string, uint32_t>& map, const std::string& key) {
    if (key.empty()) return;
    map[key] += 1U;
}

size_t computeExpectedBlockLen(int64_t total_size, size_t block_size, size_t block_index) noexcept {
    const int64_t block_start = static_cast<int64_t>(static_cast<uint64_t>(block_index) * block_size);
    if (total_size <= 0 || block_start >= total_size) {
        return 0;
    }
    return static_cast<size_t>(std::min<int64_t>(static_cast<int64_t>(block_size), total_size - block_start));
}

bool hasBlockFileMatchingSize(const std::string& blk_path, size_t expected_size) noexcept {
    struct stat st {};
    if (::stat(blk_path.c_str(), &st) != 0 || st.st_size <= 0) {
        return false;
    }
    if (expected_size > 0 && static_cast<size_t>(st.st_size) != expected_size) {
        return false;
    }
    return true;
}

void setBitmapBit(std::vector<uint8_t>& bitmap, uint32_t block_index, bool present) noexcept {
    const size_t byte_idx = static_cast<size_t>(block_index) / 8U;
    if (byte_idx >= bitmap.size()) return;
    const uint8_t mask = static_cast<uint8_t>(1U << (block_index % 8U));
    if (present) {
        bitmap[byte_idx] |= mask;
    } else {
        bitmap[byte_idx] &= static_cast<uint8_t>(~mask);
    }
}

bool getBitmapBit(const std::vector<uint8_t>& bitmap, uint32_t block_index) noexcept {
    const size_t byte_idx = static_cast<size_t>(block_index) / 8U;
    if (byte_idx >= bitmap.size()) return false;
    const uint8_t mask = static_cast<uint8_t>(1U << (block_index % 8U));
    return (bitmap[byte_idx] & mask) != 0;
}

size_t countBitmapBits(const std::vector<uint8_t>& bitmap, uint32_t total_blocks) noexcept {
    size_t count = 0;
    for (uint32_t b = 0; b < total_blocks; ++b) {
        if (getBitmapBit(bitmap, b)) {
            ++count;
        }
    }
    return count;
}

bool parseBlockFilename(const char* name, std::string& out_key, size_t& out_block_index) {
    if (!name || !endsWith(name, ".blk")) {
        return false;
    }
    const size_t total_len = std::strlen(name);
    if (total_len <= 5) {
        return false;
    }
    const size_t stem_len = total_len - 4;
    size_t underscore_pos = stem_len;
    while (underscore_pos > 0 && name[underscore_pos - 1] != '_') {
        --underscore_pos;
    }
    if (underscore_pos <= 1 || underscore_pos >= stem_len) {
        return false;
    }
    const size_t key_len = underscore_pos - 1;
    if (key_len == 0) {
        return false;
    }

    size_t idx = 0;
    for (size_t i = underscore_pos; i < stem_len; ++i) {
        const unsigned char c = static_cast<unsigned char>(name[i]);
        if (!std::isdigit(c)) {
            return false;
        }
        const size_t digit = static_cast<size_t>(c - '0');
        if (idx > (SIZE_MAX - digit) / 10U) {
            return false;
        }
        idx = idx * 10U + digit;
    }

    out_key.assign(name, key_len);
    out_block_index = idx;
    return true;
}

class PruneFlagGuard {
public:
    PruneFlagGuard(std::mutex& mu, bool& flag) : mu_(mu), flag_(flag) {}
    ~PruneFlagGuard() {
        std::lock_guard<std::mutex> lock(mu_);
        flag_ = false;
    }
    PruneFlagGuard(const PruneFlagGuard&) = delete;
    PruneFlagGuard& operator=(const PruneFlagGuard&) = delete;

private:
    std::mutex& mu_;
    bool& flag_;
};

} // namespace

DiskCache::DiskCache(uint64_t max_head_bytes,
                     uint64_t max_stream_bytes,
                     uint64_t max_key_bytes,
                     uint64_t max_track_bytes)
    : base_dir_(kFallbackBaseDir),
      heads_dir_(kFallbackHeadsDir),
      streams_dir_(kFallbackStreamsDir),
      keys_dir_(kFallbackKeysDir),
      tracks_dir_(kFallbackTracksDir),
      offline_dir_(kFallbackOfflineDir),
      max_head_bytes_(max_head_bytes),
      max_stream_bytes_(max_stream_bytes),
      max_key_bytes_(max_key_bytes),
      max_track_bytes_(max_track_bytes) {
    ::mkdir(kFallbackBaseDir, 0700);
    ensureDirsLocked();
    reloadAllManifestsLocked();
}

DiskCache& DiskCache::defaultInstance() {
    static DiskCache s_instance;
    return s_instance;
}

std::string DiskCache::hashUserIdHex(const std::string& user_id) {
    if (user_id.empty()) return {};
    return hashEntityUriHex("user:" + user_id);
}

std::string DiskCache::hashTrackUriHex(const std::string& entity_uri) {
    if (entity_uri.empty()) return {};
    return hashEntityUriHex(entity_uri);
}

void DiskCache::setBaseCacheDir(const std::string& cache_dir) {
    if (cache_dir.empty()) return;
    std::string base = cache_dir;
    while (!base.empty() && base.back() == '/') {
        base.pop_back();
    }
    if (base.empty()) return;

    ::mkdir(base.c_str(), 0700);
    std::string next_heads = base + "/heads";
    std::string next_streams = base + "/streams";
    std::string next_keys = base + "/keys";
    std::string next_tracks = base + "/tracks";
    std::string next_offline = base + "/offline";

    bool changed = false;
    {
        std::lock_guard<std::mutex> lock(mutex_);
        if (base_dir_ != base || heads_dir_ != next_heads || streams_dir_ != next_streams ||
            keys_dir_ != next_keys || tracks_dir_ != next_tracks || offline_dir_ != next_offline) {
            base_dir_ = std::move(base);
            heads_dir_ = std::move(next_heads);
            streams_dir_ = std::move(next_streams);
            keys_dir_ = std::move(next_keys);
            tracks_dir_ = std::move(next_tracks);
            offline_dir_ = std::move(next_offline);
            ensureDirsLocked();
            reloadAllManifestsLocked();
            changed = true;
        }
    }
    if (changed) {
        std::lock_guard<std::mutex> mlock(meta_mutex_);
        stream_meta_entries_.clear();
    }
}

void DiskCache::ensureDirsLocked() const {
    if (!base_dir_.empty()) {
        (void)::mkdir(base_dir_.c_str(), 0700);
    }
    if (!heads_dir_.empty()) {
        (void)::mkdir(heads_dir_.c_str(), 0700);
    }
    if (!streams_dir_.empty()) {
        (void)::mkdir(streams_dir_.c_str(), 0700);
    }
    if (!keys_dir_.empty()) {
        (void)::mkdir(keys_dir_.c_str(), 0700);
    }
    if (!tracks_dir_.empty()) {
        (void)::mkdir(tracks_dir_.c_str(), 0700);
    }
    if (!offline_dir_.empty()) {
        (void)::mkdir(offline_dir_.c_str(), 0700);
    }
}

void DiskCache::clearPinStateLocked() {
    user_manifests_.clear();
    locked_stream_refs_.clear();
    locked_key_refs_.clear();
    locked_track_hash_refs_.clear();
    locked_track_uri_refs_.clear();
    locked_track_id_refs_.clear();
}

void DiskCache::adjustPinRefcountsLocked(const PinnedTrackEntry& entry, int delta) {
    const std::string stream_key = canonicalStreamKey(entry.file_id_hex);
    const std::string track_hash = hashEntityUriHex(entry.track_uri);
    if (delta > 0) {
        incrementRefMap(locked_stream_refs_, stream_key);
        incrementRefMap(locked_key_refs_, stream_key);
        incrementRefMap(locked_track_hash_refs_, track_hash);
        incrementRefMap(locked_track_uri_refs_, entry.track_uri);
        if (!entry.track_id.empty()) {
            incrementRefMap(locked_track_id_refs_, entry.track_id);
        }
    } else if (delta < 0) {
        decrementRefMap(locked_stream_refs_, stream_key);
        decrementRefMap(locked_key_refs_, stream_key);
        decrementRefMap(locked_track_hash_refs_, track_hash);
        decrementRefMap(locked_track_uri_refs_, entry.track_uri);
        if (!entry.track_id.empty()) {
            decrementRefMap(locked_track_id_refs_, entry.track_id);
        }
    }
}

void DiskCache::loadManifestForHashLocked(const std::string& user_hash) {
    if (offline_dir_.empty() || user_hash.empty()) return;
    if (user_manifests_.find(user_hash) != user_manifests_.end()) {
        return;
    }

    const std::string pins_path = offline_dir_ + "/" + user_hash + "/pins.bin";
    const int fd = ::open(pins_path.c_str(), O_RDONLY | O_CLOEXEC);
    if (fd < 0) {
        return;
    }

    struct stat st {};
    if (::fstat(fd, &st) != 0 || st.st_size <= 0 ||
        st.st_size > static_cast<off_t>(64ULL * 1024ULL * 1024ULL)) {
        ::close(fd);
        return;
    }

    std::vector<uint8_t> bytes(static_cast<size_t>(st.st_size));
    const bool read_ok = readFully(fd, bytes.data(), bytes.size());
    ::close(fd);
    if (!read_ok) {
        return;
    }

    UserPinManifest manifest;
    manifest.user_hash = user_hash;
    if (!deserializePinManifest(bytes, manifest.entries)) {
        return;
    }
    for (const auto& entry : manifest.entries) {
        adjustPinRefcountsLocked(entry, +1);
    }
    user_manifests_.emplace(user_hash, std::move(manifest));
}

void DiskCache::reloadAllManifestsLocked() {
    clearPinStateLocked();
    if (offline_dir_.empty()) return;

    DIR* dir = ::opendir(offline_dir_.c_str());
    if (!dir) return;
    while (struct dirent* ent = ::readdir(dir)) {
        if (ent->d_name[0] == '.') continue;
        const std::string subdir = offline_dir_ + "/" + ent->d_name;
        struct stat st {};
        if (::stat(subdir.c_str(), &st) == 0 && S_ISDIR(st.st_mode)) {
            loadManifestForHashLocked(ent->d_name);
        }
    }
    ::closedir(dir);
}

bool DiskCache::persistManifestLocked(const std::string& user_hash,
                                      const std::vector<PinnedTrackEntry>& entries) const {
    if (offline_dir_.empty() || user_hash.empty()) return false;
    ensureDirsLocked();
    const std::string user_dir = offline_dir_ + "/" + user_hash;
    (void)::mkdir(user_dir.c_str(), 0700);
    const std::string pins_path = user_dir + "/pins.bin";
    const std::vector<uint8_t> bytes = serializePinManifest(entries);
    return writeAllBytesAtomic(pins_path, bytes.data(), bytes.size());
}

void DiskCache::setActiveUser(const std::string& user_id) {
    std::lock_guard<std::mutex> lock(mutex_);
    active_user_id_ = user_id;
    active_user_hash_ = hashUserIdHex(user_id);
    if (!active_user_hash_.empty()) {
        loadManifestForHashLocked(active_user_hash_);
    }
}

std::string DiskCache::activeUser() const {
    std::lock_guard<std::mutex> lock(mutex_);
    return active_user_id_;
}

std::string DiskCache::offlineDir() const {
    std::lock_guard<std::mutex> lock(mutex_);
    ensureDirsLocked();
    return offline_dir_;
}

std::string DiskCache::userOfflineDir(const std::string& user_id) const {
    const std::string user_hash = hashUserIdHex(user_id);
    if (user_hash.empty()) return {};
    std::lock_guard<std::mutex> lock(mutex_);
    ensureDirsLocked();
    const std::string user_dir = offline_dir_ + "/" + user_hash;
    (void)::mkdir(user_dir.c_str(), 0700);
    return user_dir;
}

bool DiskCache::pinTrackForContext(const std::string& user_id, const PinnedTrackEntry& entry) {
    if (user_id.empty() || entry.context_uri.empty() || entry.track_uri.empty() ||
        entry.file_id_hex.empty()) {
        return false;
    }
    PinnedTrackEntry normalized = entry;
    std::string lower_fid;
    if (!normalizeHexFileId(entry.file_id_hex, lower_fid)) {
        return false;
    }
    normalized.file_id_hex = std::move(lower_fid);
    if (normalized.track_id.empty()) {
        const size_t last_colon = normalized.track_uri.find_last_of(':');
        normalized.track_id = (last_colon != std::string::npos && last_colon + 1 < normalized.track_uri.size())
            ? normalized.track_uri.substr(last_colon + 1)
            : normalized.track_uri;
    }

    const std::string user_hash = hashUserIdHex(user_id);
    std::lock_guard<std::mutex> lock(mutex_);
    loadManifestForHashLocked(user_hash);

    auto& manifest = user_manifests_[user_hash];
    manifest.user_hash = user_hash;

    for (size_t i = 0; i < manifest.entries.size(); ++i) {
        auto& existing = manifest.entries[i];
        if (existing.context_uri == normalized.context_uri &&
            existing.track_uri == normalized.track_uri) {
            if (existing.file_id_hex == normalized.file_id_hex &&
                existing.track_id == normalized.track_id &&
                existing.tier == normalized.tier) {
                return true;
            }
            const PinnedTrackEntry previous = existing;
            adjustPinRefcountsLocked(previous, -1);
            existing = normalized;
            adjustPinRefcountsLocked(existing, +1);
            if (!persistManifestLocked(user_hash, manifest.entries)) {
                adjustPinRefcountsLocked(existing, -1);
                existing = previous;
                adjustPinRefcountsLocked(existing, +1);
                return false;
            }
            return true;
        }
    }

    manifest.entries.push_back(normalized);
    adjustPinRefcountsLocked(normalized, +1);
    if (!persistManifestLocked(user_hash, manifest.entries)) {
        adjustPinRefcountsLocked(normalized, -1);
        manifest.entries.pop_back();
        return false;
    }
    return true;
}

bool DiskCache::unpinTrackInContext(const std::string& user_id,
                                    const std::string& context_uri,
                                    const std::string& track_uri) {
    if (user_id.empty() || context_uri.empty() || track_uri.empty()) return false;
    const std::string user_hash = hashUserIdHex(user_id);

    std::lock_guard<std::mutex> lock(mutex_);
    loadManifestForHashLocked(user_hash);
    auto it = user_manifests_.find(user_hash);
    if (it == user_manifests_.end()) return false;

    auto& entries = it->second.entries;
    bool removed = false;
    for (auto eit = entries.begin(); eit != entries.end();) {
        if (eit->context_uri == context_uri && eit->track_uri == track_uri) {
            adjustPinRefcountsLocked(*eit, -1);
            eit = entries.erase(eit);
            removed = true;
        } else {
            ++eit;
        }
    }
    if (removed) {
        (void)persistManifestLocked(user_hash, entries);
    }
    return removed;
}

bool DiskCache::unpinContext(const std::string& user_id,
                             const std::string& context_uri,
                             std::vector<PinnedTrackEntry>* out_removed) {
    if (out_removed) out_removed->clear();
    if (user_id.empty() || context_uri.empty()) return false;
    const std::string user_hash = hashUserIdHex(user_id);

    bool removed = false;
    {
        std::lock_guard<std::mutex> lock(mutex_);
        loadManifestForHashLocked(user_hash);
        auto it = user_manifests_.find(user_hash);
        if (it == user_manifests_.end()) return false;

        auto& entries = it->second.entries;
        for (auto eit = entries.begin(); eit != entries.end();) {
            if (eit->context_uri == context_uri) {
                adjustPinRefcountsLocked(*eit, -1);
                if (out_removed) {
                    out_removed->push_back(*eit);
                }
                eit = entries.erase(eit);
                removed = true;
            } else {
                ++eit;
            }
        }
        if (removed) {
            (void)persistManifestLocked(user_hash, entries);
        }
    }
    if (removed) {
        pruneVolatileCache();
    }
    return removed;
}

void DiskCache::unpinAllForUser(const std::string& user_id) {
    if (user_id.empty()) return;
    const std::string user_hash = hashUserIdHex(user_id);
    bool removed = false;
    {
        std::lock_guard<std::mutex> lock(mutex_);
        loadManifestForHashLocked(user_hash);
        auto it = user_manifests_.find(user_hash);
        if (it != user_manifests_.end()) {
            for (const auto& entry : it->second.entries) {
                adjustPinRefcountsLocked(entry, -1);
                removed = true;
            }
            it->second.entries.clear();
            (void)persistManifestLocked(user_hash, it->second.entries);
        }
    }
    if (removed) {
        pruneVolatileCache();
    }
}

void DiskCache::purgeUserDownloads(const std::string& user_id) {
    if (user_id.empty()) return;
    const std::string user_hash = hashUserIdHex(user_id);

    std::string offline_dir;
    std::string keys_dir;
    std::string tracks_dir;
    std::vector<PinnedTrackEntry> purged_entries;
    {
        std::lock_guard<std::mutex> lock(mutex_);
        ensureDirsLocked();
        loadManifestForHashLocked(user_hash);
        offline_dir = offline_dir_;
        keys_dir = keys_dir_;
        tracks_dir = tracks_dir_;

        auto it = user_manifests_.find(user_hash);
        if (it != user_manifests_.end()) {
            purged_entries = std::move(it->second.entries);
            for (const auto& entry : purged_entries) {
                adjustPinRefcountsLocked(entry, -1);
            }
            user_manifests_.erase(it);
        }
    }

    if (!offline_dir.empty()) {
        const std::string user_dir = offline_dir + "/" + user_hash;
        (void)std::remove((user_dir + "/pins.bin").c_str());
        (void)std::remove((user_dir + "/queue.bin").c_str());
        (void)::rmdir(user_dir.c_str());
    }

    std::unordered_set<std::string> seen_fids;
    std::unordered_set<std::string> seen_uris;
    for (const auto& entry : purged_entries) {
        if (seen_fids.insert(entry.file_id_hex).second) {
            if (!isLockedStream(entry.file_id_hex)) {
                invalidateStream(entry.file_id_hex);
            }
            if (!isLockedKey(entry.file_id_hex) && !keys_dir.empty()) {
                (void)std::remove((keys_dir + "/" + entry.file_id_hex + ".ppk").c_str());
            }
        }
        if (seen_uris.insert(entry.track_uri).second) {
            if (!isLockedTrackInfo(entry.track_uri) && !tracks_dir.empty()) {
                (void)std::remove(
                    (tracks_dir + "/" + hashEntityUriHex(entry.track_uri) + ".tinfo").c_str());
            }
        }
    }
}

bool DiskCache::isLockedStream(const std::string& file_id_hex) const {
    if (file_id_hex.empty()) return false;
    const std::string key = canonicalStreamKey(file_id_hex);
    std::lock_guard<std::mutex> lock(mutex_);
    return locked_stream_refs_.count(key) > 0;
}

bool DiskCache::isLockedKey(const std::string& file_id_hex) const {
    std::string canonical;
    if (!normalizeHexFileId(file_id_hex, canonical)) return false;
    std::lock_guard<std::mutex> lock(mutex_);
    return locked_key_refs_.count(canonical) > 0;
}

bool DiskCache::isLockedTrackInfo(const std::string& track_id) const {
    if (track_id.empty()) return false;
    std::lock_guard<std::mutex> lock(mutex_);
    if (locked_track_hash_refs_.count(track_id) > 0 ||
        locked_track_uri_refs_.count(track_id) > 0 ||
        locked_track_id_refs_.count(track_id) > 0) {
        return true;
    }
    const std::string hashed = hashEntityUriHex(track_id);
    return locked_track_hash_refs_.count(hashed) > 0;
}

bool DiskCache::isTrackPinnedForActiveUser(const std::string& track_uri) const {
    return findActiveUserPinForTrack(track_uri).has_value();
}

std::optional<PinnedTrackEntry> DiskCache::findActiveUserPinForTrack(
    const std::string& track_uri) const {
    if (track_uri.empty()) return std::nullopt;
    std::lock_guard<std::mutex> lock(mutex_);
    if (active_user_hash_.empty()) return std::nullopt;
    auto it = user_manifests_.find(active_user_hash_);
    if (it == user_manifests_.end()) return std::nullopt;
    for (const auto& entry : it->second.entries) {
        if (entry.track_uri == track_uri) {
            return entry;
        }
    }
    return std::nullopt;
}

std::vector<PinnedTrackEntry> DiskCache::getPinnedEntriesForUser(
    const std::string& user_id) const {
    if (user_id.empty()) return {};
    const std::string user_hash = hashUserIdHex(user_id);
    std::lock_guard<std::mutex> lock(mutex_);
    auto it = user_manifests_.find(user_hash);
    if (it == user_manifests_.end()) return {};
    return it->second.entries;
}

std::vector<PinnedTrackEntry> DiskCache::getPinnedEntriesForActiveUser() const {
    std::lock_guard<std::mutex> lock(mutex_);
    if (active_user_hash_.empty()) return {};
    auto it = user_manifests_.find(active_user_hash_);
    if (it == user_manifests_.end()) return {};
    return it->second.entries;
}

std::unordered_set<std::string> DiskCache::snapshotLockedStreams() const {
    std::lock_guard<std::mutex> lock(mutex_);
    std::unordered_set<std::string> out;
    out.reserve(locked_stream_refs_.size());
    for (const auto& [k, count] : locked_stream_refs_) {
        if (count > 0) out.insert(k);
    }
    return out;
}

std::unordered_set<std::string> DiskCache::snapshotLockedKeys() const {
    std::lock_guard<std::mutex> lock(mutex_);
    std::unordered_set<std::string> out;
    out.reserve(locked_key_refs_.size());
    for (const auto& [k, count] : locked_key_refs_) {
        if (count > 0) out.insert(k);
    }
    return out;
}

std::unordered_set<std::string> DiskCache::snapshotLockedTrackHashes() const {
    std::lock_guard<std::mutex> lock(mutex_);
    std::unordered_set<std::string> out;
    out.reserve(locked_track_hash_refs_.size());
    for (const auto& [k, count] : locked_track_hash_refs_) {
        if (count > 0) out.insert(k);
    }
    return out;
}

std::string DiskCache::resolveHeadPath(const std::string& file_id_hex) const {
    std::lock_guard<std::mutex> lock(mutex_);
    ensureDirsLocked();
    return heads_dir_ + "/" + file_id_hex + ".ogg";
}

std::string DiskCache::lookupValidHead(const std::string& file_id_hex) {
    if (file_id_hex.empty()) return {};

    std::string path;
    {
        std::lock_guard<std::mutex> lock(mutex_);
        ensureDirsLocked();
        path = heads_dir_ + "/" + file_id_hex + ".ogg";
    }

    struct stat st {};
    if (::stat(path.c_str(), &st) == 0) {
        if (st.st_size >= kMinValidHeadBytes) {
            touchFileMtime(path);
            return path;
        }
        (void)std::remove(path.c_str());
    }
    return {};
}

void DiskCache::onHeadStored(const std::string& file_id_hex) {
    if (file_id_hex.empty()) return;

    std::string heads_dir_copy;
    uint64_t max_bytes = 0;
    uint64_t expected_gen = 0;
    bool should_prune = false;
    {
        std::lock_guard<std::mutex> lock(mutex_);
        ensureDirsLocked();
        heads_dir_copy = heads_dir_;
        max_bytes = max_head_bytes_;
        expected_gen = session_generation_.load(std::memory_order_acquire);
        head_writes_since_prune_ += 1;
        if (head_writes_since_prune_ >= 8 && !head_pruning_) {
            head_writes_since_prune_ = 0;
            head_pruning_ = true;
            should_prune = true;
        }
    }

    touchFileMtime(heads_dir_copy + "/" + file_id_hex + ".ogg");

    if (should_prune) {
        PruneFlagGuard guard(mutex_, head_pruning_);
        evictSimpleDirectoryUnlocked(heads_dir_copy, max_bytes, CacheTier::Heads, expected_gen);
    }
}

std::string DiskCache::extractStreamCacheKey(const std::string& url) {
    if (url.empty()) return {};

    const char* patterns[2] = {"/audio/", "/head/"};
    for (const char* pat : patterns) {
        const size_t pos = url.find(pat);
        if (pos != std::string::npos) {
            const size_t start = pos + std::strlen(pat);
            if (start + 40 <= url.size()) {
                bool valid_hex = true;
                std::string hex_id;
                hex_id.reserve(40);
                for (size_t i = 0; i < 40; ++i) {
                    const char c = url[start + i];
                    if (!isHexChar(c)) {
                        valid_hex = false;
                        break;
                    }
                    hex_id.push_back(static_cast<char>(std::tolower(static_cast<unsigned char>(c))));
                }
                if (valid_hex) {
                    return hex_id;
                }
            }
        }
    }

    const size_t qpos = url.find('?');
    const size_t len = (qpos != std::string::npos) ? qpos : url.size();
    uint64_t hash = 14695981039346656037ULL;
    for (size_t i = 0; i < len; ++i) {
        hash ^= static_cast<uint8_t>(url[i]);
        hash *= 1099511628211ULL;
    }
    char buf[32];
    std::snprintf(buf, sizeof(buf), "url_%016llx", static_cast<unsigned long long>(hash));
    return std::string(buf);
}

std::shared_ptr<DiskCache::StreamMetaEntry> DiskCache::getOrCreateMetaEntry(
    const std::string& stream_key) {
    std::lock_guard<std::mutex> mlock(meta_mutex_);
    auto it = stream_meta_entries_.find(stream_key);
    if (it != stream_meta_entries_.end()) {
        return it->second;
    }
    if (stream_meta_entries_.size() >= kMaxInMemoryMetaEntries) {
        for (auto map_it = stream_meta_entries_.begin(); map_it != stream_meta_entries_.end();) {
            if (map_it->second.use_count() == 1) {
                map_it = stream_meta_entries_.erase(map_it);
            } else {
                ++map_it;
            }
        }
    }
    auto entry = std::make_shared<StreamMetaEntry>();
    stream_meta_entries_.emplace(stream_key, entry);
    return entry;
}

bool DiskCache::loadStreamMetaEntryLocked(
    StreamMetaEntry& entry,
    const std::string& streams_dir,
    const std::string& stream_key) {
    const std::string meta_path = streams_dir + "/" + stream_key + ".meta";
    const int fd = ::open(meta_path.c_str(), O_RDONLY | O_CLOEXEC);
    if (fd < 0) {
        entry.loaded = false;
        entry.total_size = -1;
        entry.total_blocks = 0;
        entry.bitmap.clear();
        return false;
    }

    struct stat st {};
    if (::fstat(fd, &st) != 0 || st.st_size <= 0) {
        ::close(fd);
        ::unlink(meta_path.c_str());
        entry.loaded = false;
        entry.total_size = -1;
        entry.total_blocks = 0;
        entry.bitmap.clear();
        return false;
    }

    if (st.st_size == static_cast<off_t>(sizeof(int64_t))) {
        int64_t legacy_total = -1;
        const bool ok = readFully(fd, &legacy_total, sizeof(legacy_total));
        ::close(fd);
        if (!ok || legacy_total <= 0) {
            ::unlink(meta_path.c_str());
            entry.loaded = false;
            entry.total_size = -1;
            entry.total_blocks = 0;
            entry.bitmap.clear();
            return false;
        }
        const uint32_t blk_sz = static_cast<uint32_t>(kDefaultStreamBlockSize);
        const uint64_t total_blks_u64 =
            (static_cast<uint64_t>(legacy_total) + blk_sz - 1U) / blk_sz;
        if (total_blks_u64 == 0 || total_blks_u64 > UINT32_MAX) {
            ::unlink(meta_path.c_str());
            return false;
        }
        entry.total_size = legacy_total;
        entry.block_size = blk_sz;
        entry.total_blocks = static_cast<uint32_t>(total_blks_u64);
        entry.bitmap.assign((entry.total_blocks + 7U) / 8U, 0);
        for (uint32_t b = 0; b < entry.total_blocks; ++b) {
            const size_t exp_len = computeExpectedBlockLen(legacy_total, blk_sz, b);
            const std::string blk_path =
                streams_dir + "/" + stream_key + "_" + std::to_string(b) + ".blk";
            if (hasBlockFileMatchingSize(blk_path, exp_len)) {
                setBitmapBit(entry.bitmap, b, true);
            }
        }
        for (const size_t pending_b : entry.pending_blocks) {
            if (pending_b < entry.total_blocks) {
                setBitmapBit(entry.bitmap, static_cast<uint32_t>(pending_b), true);
            }
        }
        entry.pending_blocks.clear();
        entry.loaded = true;
        (void)persistStreamMetaEntryLocked(entry, streams_dir, stream_key);
        return true;
    }

    if (static_cast<size_t>(st.st_size) < sizeof(StreamMetaHeader)) {
        ::close(fd);
        ::unlink(meta_path.c_str());
        entry.loaded = false;
        entry.total_size = -1;
        entry.total_blocks = 0;
        entry.bitmap.clear();
        return false;
    }

    StreamMetaHeader hdr{};
    if (!readFully(fd, &hdr, sizeof(hdr))) {
        ::close(fd);
        ::unlink(meta_path.c_str());
        return false;
    }

    const bool valid_hdr =
        hdr.magic == kStreamMetaMagic &&
        hdr.version == kStreamMetaVersion &&
        hdr.total_size > 0 &&
        hdr.block_size >= 1024U &&
        hdr.block_size <= (4U * 1024U * 1024U);
    if (!valid_hdr) {
        ::close(fd);
        ::unlink(meta_path.c_str());
        return false;
    }

    const uint64_t expected_blocks_u64 =
        (static_cast<uint64_t>(hdr.total_size) + hdr.block_size - 1U) / hdr.block_size;
    if (expected_blocks_u64 == 0 || expected_blocks_u64 > UINT32_MAX ||
        hdr.total_blocks != static_cast<uint32_t>(expected_blocks_u64)) {
        ::close(fd);
        ::unlink(meta_path.c_str());
        return false;
    }

    const size_t bitmap_len = (hdr.total_blocks + 7U) / 8U;
    if (static_cast<uint64_t>(st.st_size) !=
        static_cast<uint64_t>(sizeof(StreamMetaHeader)) + bitmap_len) {
        ::close(fd);
        ::unlink(meta_path.c_str());
        return false;
    }

    std::vector<uint8_t> bitmap(bitmap_len, 0);
    if (bitmap_len > 0 && !readFully(fd, bitmap.data(), bitmap_len)) {
        ::close(fd);
        return false;
    }
    ::close(fd);

    entry.total_size = hdr.total_size;
    entry.block_size = hdr.block_size;
    entry.total_blocks = hdr.total_blocks;
    entry.bitmap = std::move(bitmap);
    if (!entry.pending_blocks.empty()) {
        for (const size_t pending_b : entry.pending_blocks) {
            if (pending_b < entry.total_blocks) {
                setBitmapBit(entry.bitmap, static_cast<uint32_t>(pending_b), true);
            }
        }
        entry.pending_blocks.clear();
        (void)persistStreamMetaEntryLocked(entry, streams_dir, stream_key);
    }
    entry.loaded = true;
    return true;
}

bool DiskCache::persistStreamMetaEntryLocked(
    const StreamMetaEntry& entry,
    const std::string& streams_dir,
    const std::string& stream_key) {
    if (entry.total_size <= 0 || entry.total_blocks == 0) {
        return false;
    }
    StreamMetaHeader hdr{};
    hdr.magic = kStreamMetaMagic;
    hdr.version = kStreamMetaVersion;
    hdr.total_size = entry.total_size;
    hdr.block_size = entry.block_size;
    hdr.total_blocks = entry.total_blocks;

    std::vector<uint8_t> serialized(sizeof(StreamMetaHeader) + entry.bitmap.size());
    std::memcpy(serialized.data(), &hdr, sizeof(hdr));
    if (!entry.bitmap.empty()) {
        std::memcpy(serialized.data() + sizeof(hdr), entry.bitmap.data(), entry.bitmap.size());
    }

    const std::string meta_path = streams_dir + "/" + stream_key + ".meta";
    return writeAllBytesAtomic(meta_path, serialized.data(), serialized.size());
}

void DiskCache::markStreamBlockBit(
    const std::string& streams_dir,
    const std::string& stream_key,
    size_t block_index,
    bool present,
    uint64_t expected_gen) {
    auto entry = getOrCreateMetaEntry(stream_key);
    std::lock_guard<std::mutex> elk(entry->entry_mutex);
    if (session_generation_.load(std::memory_order_acquire) != expected_gen) {
        return;
    }

    if (!entry->loaded) {
        (void)loadStreamMetaEntryLocked(*entry, streams_dir, stream_key);
    }

    if (!entry->loaded) {
        if (present) {
            if (std::find(entry->pending_blocks.begin(), entry->pending_blocks.end(), block_index) ==
                entry->pending_blocks.end()) {
                entry->pending_blocks.push_back(block_index);
            }
        } else {
            entry->pending_blocks.erase(
                std::remove(entry->pending_blocks.begin(), entry->pending_blocks.end(), block_index),
                entry->pending_blocks.end());
        }
        return;
    }

    if (block_index >= entry->total_blocks) {
        return;
    }

    const uint32_t blk_idx_u32 = static_cast<uint32_t>(block_index);
    if (getBitmapBit(entry->bitmap, blk_idx_u32) == present) {
        return;
    }
    setBitmapBit(entry->bitmap, blk_idx_u32, present);
    (void)persistStreamMetaEntryLocked(*entry, streams_dir, stream_key);
}

int64_t DiskCache::readStreamTotalSize(const std::string& stream_key) {
    if (stream_key.empty()) return -1;

    std::string streams_dir;
    {
        std::lock_guard<std::mutex> lock(mutex_);
        ensureDirsLocked();
        streams_dir = streams_dir_;
    }

    auto entry = getOrCreateMetaEntry(stream_key);
    int64_t total_size = -1;
    {
        std::lock_guard<std::mutex> elk(entry->entry_mutex);
        if (!entry->loaded) {
            (void)loadStreamMetaEntryLocked(*entry, streams_dir, stream_key);
        } else {
            struct stat st {};
            const std::string meta_path = streams_dir + "/" + stream_key + ".meta";
            if (::stat(meta_path.c_str(), &st) != 0) {
                entry->loaded = false;
                entry->total_size = -1;
                entry->total_blocks = 0;
                entry->bitmap.clear();
            }
        }
        if (entry->loaded && entry->total_size > 0) {
            total_size = entry->total_size;
        }
    }

    if (total_size > 0) {
        touchFileMtime(streams_dir + "/" + stream_key + ".meta");
    }
    return total_size;
}

void DiskCache::writeStreamTotalSize(
    const std::string& stream_key,
    int64_t total_size,
    size_t block_size) {
    if (stream_key.empty() || total_size <= 0 || block_size < 1024U) return;

    std::string streams_dir;
    uint64_t expected_gen = 0;
    {
        std::lock_guard<std::mutex> lock(mutex_);
        ensureDirsLocked();
        streams_dir = streams_dir_;
        expected_gen = session_generation_.load(std::memory_order_acquire);
    }

    const uint32_t blk_sz_u32 = static_cast<uint32_t>(block_size);
    const uint64_t total_blks_u64 =
        (static_cast<uint64_t>(total_size) + blk_sz_u32 - 1U) / blk_sz_u32;
    if (total_blks_u64 == 0 || total_blks_u64 > UINT32_MAX) {
        return;
    }
    const uint32_t total_blks_u32 = static_cast<uint32_t>(total_blks_u64);

    auto entry = getOrCreateMetaEntry(stream_key);
    std::lock_guard<std::mutex> elk(entry->entry_mutex);
    if (session_generation_.load(std::memory_order_acquire) != expected_gen) {
        return;
    }

    if (!entry->loaded) {
        (void)loadStreamMetaEntryLocked(*entry, streams_dir, stream_key);
    }

    if (entry->loaded &&
        entry->total_size == total_size &&
        entry->block_size == blk_sz_u32 &&
        entry->total_blocks == total_blks_u32) {
        return;
    }

    entry->total_size = total_size;
    entry->block_size = blk_sz_u32;
    entry->total_blocks = total_blks_u32;
    entry->bitmap.assign((total_blks_u32 + 7U) / 8U, 0);
    for (const size_t pending_b : entry->pending_blocks) {
        if (pending_b < total_blks_u32) {
            setBitmapBit(entry->bitmap, static_cast<uint32_t>(pending_b), true);
        }
    }
    entry->pending_blocks.clear();
    entry->loaded = true;
    (void)persistStreamMetaEntryLocked(*entry, streams_dir, stream_key);
}

bool DiskCache::hasStreamBlock(
    const std::string& stream_key,
    size_t block_index,
    size_t expected_size) {
    if (stream_key.empty()) return false;

    std::string blk_path;
    {
        std::lock_guard<std::mutex> lock(mutex_);
        ensureDirsLocked();
        blk_path = streams_dir_ + "/" + stream_key + "_" + std::to_string(block_index) + ".blk";
    }

    return hasBlockFileMatchingSize(blk_path, expected_size);
}

bool DiskCache::isStreamComplete(
    const std::string& stream_key,
    size_t block_size) {
    if (stream_key.empty() || block_size == 0) return false;

    std::string streams_dir;
    {
        std::lock_guard<std::mutex> lock(mutex_);
        ensureDirsLocked();
        streams_dir = streams_dir_;
    }

    auto entry = getOrCreateMetaEntry(stream_key);
    int64_t total_size = -1;
    uint32_t total_blocks = 0;
    uint32_t entry_block_size = 0;
    {
        std::lock_guard<std::mutex> elk(entry->entry_mutex);
        if (!entry->loaded) {
            (void)loadStreamMetaEntryLocked(*entry, streams_dir, stream_key);
        } else {
            struct stat st {};
            const std::string meta_path = streams_dir + "/" + stream_key + ".meta";
            if (::stat(meta_path.c_str(), &st) != 0) {
                entry->loaded = false;
                entry->total_size = -1;
                entry->total_blocks = 0;
                entry->bitmap.clear();
            }
        }
        if (!entry->loaded || entry->total_size <= 0 || entry->total_blocks == 0 ||
            entry->block_size != block_size) {
            return false;
        }
        for (uint32_t b = 0; b < entry->total_blocks; ++b) {
            if (!getBitmapBit(entry->bitmap, b)) {
                return false;
            }
        }
        total_size = entry->total_size;
        total_blocks = entry->total_blocks;
        entry_block_size = entry->block_size;
    }

    for (uint32_t b = 0; b < total_blocks; ++b) {
        const size_t exp_len = computeExpectedBlockLen(total_size, entry_block_size, b);
        const std::string blk_path =
            streams_dir + "/" + stream_key + "_" + std::to_string(b) + ".blk";
        if (!hasBlockFileMatchingSize(blk_path, exp_len)) {
            std::lock_guard<std::mutex> elk(entry->entry_mutex);
            if (entry->loaded && b < entry->total_blocks) {
                setBitmapBit(entry->bitmap, b, false);
                (void)persistStreamMetaEntryLocked(*entry, streams_dir, stream_key);
            }
            return false;
        }
    }
    return true;
}

StreamCachePrefixInfo DiskCache::measureContiguousCachedPrefix(
    const std::string& stream_key,
    size_t block_size) {
    StreamCachePrefixInfo info;
    if (stream_key.empty() || block_size == 0) {
        return info;
    }

    std::string streams_dir;
    {
        std::lock_guard<std::mutex> lock(mutex_);
        ensureDirsLocked();
        streams_dir = streams_dir_;
    }

    auto entry = getOrCreateMetaEntry(stream_key);
    int64_t total_size = -1;
    uint32_t total_blocks = 0;
    uint32_t entry_block_size = 0;
    std::vector<uint8_t> bitmap_copy;
    {
        std::lock_guard<std::mutex> elk(entry->entry_mutex);
        if (!entry->loaded) {
            (void)loadStreamMetaEntryLocked(*entry, streams_dir, stream_key);
        } else {
            struct stat st {};
            const std::string meta_path = streams_dir + "/" + stream_key + ".meta";
            if (::stat(meta_path.c_str(), &st) != 0) {
                entry->loaded = false;
                entry->total_size = -1;
                entry->total_blocks = 0;
                entry->bitmap.clear();
            }
        }
        if (!entry->loaded || entry->total_size <= 0 || entry->total_blocks == 0 ||
            entry->block_size != block_size) {
            return info;
        }
        total_size = entry->total_size;
        total_blocks = entry->total_blocks;
        entry_block_size = entry->block_size;
        bitmap_copy = entry->bitmap;
    }

    info.total_size = total_size;
    info.total_blocks = total_blocks;

    for (uint32_t b = 0; b < total_blocks; ++b) {
        const size_t exp_len = computeExpectedBlockLen(total_size, entry_block_size, b);
        const std::string blk_path =
            streams_dir + "/" + stream_key + "_" + std::to_string(b) + ".blk";
        if (!getBitmapBit(bitmap_copy, b)) {
            break;
        }
        if (!hasBlockFileMatchingSize(blk_path, exp_len)) {
            std::lock_guard<std::mutex> elk(entry->entry_mutex);
            if (entry->loaded && b < entry->total_blocks) {
                setBitmapBit(entry->bitmap, b, false);
                (void)persistStreamMetaEntryLocked(*entry, streams_dir, stream_key);
            }
            break;
        }
        info.contiguous_bytes += static_cast<int64_t>(exp_len);
        info.contiguous_blocks += 1U;
    }

    info.is_complete = (info.contiguous_blocks == total_blocks && total_blocks > 0);
    return info;
}

size_t DiskCache::countCachedStreamBlocks(const std::string& stream_key) {
    if (stream_key.empty()) return 0;

    std::string streams_dir;
    {
        std::lock_guard<std::mutex> lock(mutex_);
        ensureDirsLocked();
        streams_dir = streams_dir_;
    }

    auto entry = getOrCreateMetaEntry(stream_key);
    std::lock_guard<std::mutex> elk(entry->entry_mutex);
    if (!entry->loaded) {
        (void)loadStreamMetaEntryLocked(*entry, streams_dir, stream_key);
    }
    if (!entry->loaded) {
        return entry->pending_blocks.size();
    }
    return countBitmapBits(entry->bitmap, entry->total_blocks);
}

void DiskCache::invalidateStream(const std::string& stream_key) {
    if (stream_key.empty()) return;

    std::string streams_dir;
    {
        std::lock_guard<std::mutex> lock(mutex_);
        streams_dir = streams_dir_;
    }
    if (streams_dir.empty()) return;

    auto entry = getOrCreateMetaEntry(stream_key);
    std::lock_guard<std::mutex> elk(entry->entry_mutex);
    entry->loaded = false;
    entry->total_size = -1;
    entry->total_blocks = 0;
    entry->bitmap.clear();
    entry->pending_blocks.clear();

    const std::string meta_path = streams_dir + "/" + stream_key + ".meta";
    (void)std::remove(meta_path.c_str());

    DIR* dir = ::opendir(streams_dir.c_str());
    if (!dir) return;
    std::vector<std::string> to_remove;
    while (struct dirent* ent = ::readdir(dir)) {
        if (ent->d_name[0] == '.') continue;
        std::string parsed_key;
        size_t parsed_idx = 0;
        if (parseBlockFilename(ent->d_name, parsed_key, parsed_idx) && parsed_key == stream_key) {
            to_remove.push_back(streams_dir + "/" + ent->d_name);
        }
    }
    ::closedir(dir);
    for (const auto& p : to_remove) {
        (void)std::remove(p.c_str());
    }
}

std::shared_ptr<const std::vector<uint8_t>> DiskCache::readStreamBlock(
    const std::string& stream_key,
    size_t block_index,
    size_t expected_size) {
    if (stream_key.empty()) return nullptr;

    std::string streams_dir;
    uint64_t expected_gen = 0;
    {
        std::lock_guard<std::mutex> lock(mutex_);
        ensureDirsLocked();
        streams_dir = streams_dir_;
        expected_gen = session_generation_.load(std::memory_order_acquire);
    }

    const std::string blk_path =
        streams_dir + "/" + stream_key + "_" + std::to_string(block_index) + ".blk";

    const int fd = ::open(blk_path.c_str(), O_RDONLY | O_CLOEXEC);
    if (fd < 0) return nullptr;

    struct stat st {};
    if (::fstat(fd, &st) != 0 || st.st_size <= 0) {
        ::close(fd);
        ::unlink(blk_path.c_str());
        markStreamBlockBit(streams_dir, stream_key, block_index, false, expected_gen);
        return nullptr;
    }

    const size_t file_size = static_cast<size_t>(st.st_size);
    if (expected_size > 0 && file_size != expected_size) {
        ::close(fd);
        ::unlink(blk_path.c_str());
        markStreamBlockBit(streams_dir, stream_key, block_index, false, expected_gen);
        return nullptr;
    }

    auto buffer = std::make_shared<std::vector<uint8_t>>(file_size);
    if (!preadFully(fd, buffer->data(), file_size, 0)) {
        ::close(fd);
        return nullptr;
    }
    ::close(fd);

    touchFileMtime(blk_path);
    return buffer;
}

void DiskCache::writeStreamBlock(
    const std::string& stream_key,
    size_t block_index,
    const uint8_t* data,
    size_t len) {
    if (stream_key.empty() || !data || len == 0) return;

    std::string streams_dir;
    uint64_t expected_gen = 0;
    {
        std::lock_guard<std::mutex> lock(mutex_);
        ensureDirsLocked();
        streams_dir = streams_dir_;
        expected_gen = session_generation_.load(std::memory_order_acquire);
    }

    const std::string blk_path =
        streams_dir + "/" + stream_key + "_" + std::to_string(block_index) + ".blk";
    if (!writeAllBytesAtomic(blk_path, data, len)) {
        return;
    }

    if (session_generation_.load(std::memory_order_acquire) != expected_gen) {
        if (!isLockedStream(stream_key)) {
            ::unlink(blk_path.c_str());
        }
        return;
    }

    markStreamBlockBit(streams_dir, stream_key, block_index, true, expected_gen);

    uint64_t max_bytes = 0;
    bool should_prune = false;
    {
        std::lock_guard<std::mutex> lock(mutex_);
        if (session_generation_.load(std::memory_order_acquire) != expected_gen) {
            return;
        }
        max_bytes = max_stream_bytes_;
        stream_writes_since_prune_ += 1;
        if (stream_writes_since_prune_ >= 32 && !stream_pruning_) {
            stream_writes_since_prune_ = 0;
            stream_pruning_ = true;
            should_prune = true;
        }
    }

    if (should_prune) {
        PruneFlagGuard guard(mutex_, stream_pruning_);
        evictStreamsUnlocked(streams_dir, max_bytes, expected_gen);
    }
}

bool DiskCache::readPlayPlayKey(
    const std::string& file_id_hex,
    std::array<uint8_t, kPlayPlayKeySize>& out_f1) {
    std::string canonical_id;
    if (!normalizeHexFileId(file_id_hex, canonical_id)) {
        return false;
    }

    std::string key_path;
    {
        std::lock_guard<std::mutex> lock(mutex_);
        if (keys_dir_.empty()) return false;
        key_path = keys_dir_ + "/" + canonical_id + ".ppk";
    }

    const int fd = ::open(key_path.c_str(), O_RDONLY | O_CLOEXEC);
    if (fd < 0) return false;

    struct stat st {};
    if (::fstat(fd, &st) != 0 || st.st_size != static_cast<off_t>(kPlayPlayKeySize)) {
        ::close(fd);
        return false;
    }

    if (!readFully(fd, out_f1.data(), kPlayPlayKeySize)) {
        ::close(fd);
        return false;
    }
    ::close(fd);

    touchFileMtime(key_path);
    return true;
}

void DiskCache::writePlayPlayKey(
    const std::string& file_id_hex,
    const std::array<uint8_t, kPlayPlayKeySize>& f1) {
    std::string canonical_id;
    if (!normalizeHexFileId(file_id_hex, canonical_id)) {
        return;
    }

    std::string keys_dir;
    uint64_t expected_gen = 0;
    {
        std::lock_guard<std::mutex> lock(mutex_);
        if (keys_dir_.empty()) return;
        ensureDirsLocked();
        keys_dir = keys_dir_;
        expected_gen = session_generation_.load(std::memory_order_acquire);
    }

    const std::string key_path = keys_dir + "/" + canonical_id + ".ppk";
    if (!writeAllBytesAtomic(key_path, f1.data(), kPlayPlayKeySize)) {
        return;
    }

    if (session_generation_.load(std::memory_order_acquire) != expected_gen) {
        if (!isLockedKey(canonical_id)) {
            ::unlink(key_path.c_str());
        }
        return;
    }

    uint64_t max_bytes = 0;
    bool should_prune = false;
    {
        std::lock_guard<std::mutex> lock(mutex_);
        if (session_generation_.load(std::memory_order_acquire) != expected_gen) {
            return;
        }
        max_bytes = max_key_bytes_;
        key_writes_since_prune_ += 1;
        if (key_writes_since_prune_ >= 32 && !key_pruning_) {
            key_writes_since_prune_ = 0;
            key_pruning_ = true;
            should_prune = true;
        }
    }

    if (should_prune) {
        PruneFlagGuard guard(mutex_, key_pruning_);
        evictSimpleDirectoryUnlocked(keys_dir, max_bytes, CacheTier::Keys, expected_gen);
    }
}

bool DiskCache::readTrackInfoBlob(
    const std::string& entity_uri,
    std::vector<uint8_t>& out_bytes) {
    out_bytes.clear();
    if (entity_uri.empty()) return false;

    std::string track_path;
    {
        std::lock_guard<std::mutex> lock(mutex_);
        if (tracks_dir_.empty()) return false;
        track_path = tracks_dir_ + "/" + hashEntityUriHex(entity_uri) + ".tinfo";
    }

    const int fd = ::open(track_path.c_str(), O_RDONLY | O_CLOEXEC);
    if (fd < 0) return false;

    struct stat st {};
    if (::fstat(fd, &st) != 0 || st.st_size <= 0 ||
        st.st_size > static_cast<off_t>(4 * 1024 * 1024)) {
        ::close(fd);
        return false;
    }

    std::vector<uint8_t> buf(static_cast<size_t>(st.st_size));
    if (!readFully(fd, buf.data(), buf.size())) {
        ::close(fd);
        return false;
    }
    ::close(fd);

    touchFileMtime(track_path);
    out_bytes = std::move(buf);
    return true;
}

void DiskCache::writeTrackInfoBlob(
    const std::string& entity_uri,
    const uint8_t* data,
    size_t len) {
    if (entity_uri.empty() || !data || len == 0 || len > 4U * 1024U * 1024U) return;

    std::string tracks_dir;
    uint64_t expected_gen = 0;
    {
        std::lock_guard<std::mutex> lock(mutex_);
        if (tracks_dir_.empty()) return;
        ensureDirsLocked();
        tracks_dir = tracks_dir_;
        expected_gen = session_generation_.load(std::memory_order_acquire);
    }

    const std::string track_hash = hashEntityUriHex(entity_uri);
    const std::string track_path = tracks_dir + "/" + track_hash + ".tinfo";
    if (!writeAllBytesAtomic(track_path, data, len)) {
        return;
    }

    if (session_generation_.load(std::memory_order_acquire) != expected_gen) {
        if (!isLockedTrackInfo(track_hash)) {
            ::unlink(track_path.c_str());
        }
        return;
    }

    uint64_t max_bytes = 0;
    bool should_prune = false;
    {
        std::lock_guard<std::mutex> lock(mutex_);
        if (session_generation_.load(std::memory_order_acquire) != expected_gen) {
            return;
        }
        max_bytes = max_track_bytes_;
        track_writes_since_prune_ += 1;
        if (track_writes_since_prune_ >= 32 && !track_pruning_) {
            track_writes_since_prune_ = 0;
            track_pruning_ = true;
            should_prune = true;
        }
    }

    if (should_prune) {
        PruneFlagGuard guard(mutex_, track_pruning_);
        evictSimpleDirectoryUnlocked(tracks_dir, max_bytes, CacheTier::Tracks, expected_gen);
    }
}

uint64_t DiskCache::sumDirectoryBytesUnlocked(const std::string& dir_path) {
    if (dir_path.empty()) return 0;
    DIR* dir = ::opendir(dir_path.c_str());
    if (!dir) return 0;
    uint64_t total = 0;
    while (struct dirent* ent = ::readdir(dir)) {
        if (ent->d_name[0] == '.') continue;
        const std::string full_path = dir_path + "/" + ent->d_name;
        struct stat st {};
        if (::stat(full_path.c_str(), &st) == 0 && S_ISREG(st.st_mode) && st.st_size > 0) {
            total += static_cast<uint64_t>(st.st_size);
        }
    }
    ::closedir(dir);
    return total;
}

uint64_t DiskCache::computeTotalCacheBytes() const {
    std::string heads_dir;
    std::string streams_dir;
    std::string keys_dir;
    std::string tracks_dir;
    {
        std::lock_guard<std::mutex> lock(mutex_);
        heads_dir = heads_dir_;
        streams_dir = streams_dir_;
        keys_dir = keys_dir_;
        tracks_dir = tracks_dir_;
    }
    return sumDirectoryBytesUnlocked(heads_dir) +
           sumDirectoryBytesUnlocked(streams_dir) +
           sumDirectoryBytesUnlocked(keys_dir) +
           sumDirectoryBytesUnlocked(tracks_dir);
}

StorageStats DiskCache::getStorageStats() const {
    StorageStats stats;
    std::string base_dir;
    std::string heads_dir;
    std::string streams_dir;
    std::string keys_dir;
    std::string tracks_dir;
    {
        std::lock_guard<std::mutex> lock(mutex_);
        ensureDirsLocked();
        base_dir = base_dir_;
        heads_dir = heads_dir_;
        streams_dir = streams_dir_;
        keys_dir = keys_dir_;
        tracks_dir = tracks_dir_;
    }

    const auto locked_streams = snapshotLockedStreams();
    const auto locked_keys = snapshotLockedKeys();
    const auto locked_track_hashes = snapshotLockedTrackHashes();

    stats.volatile_bytes += sumDirectoryBytesUnlocked(heads_dir);

    if (!streams_dir.empty()) {
        if (DIR* dir = ::opendir(streams_dir.c_str())) {
            while (struct dirent* ent = ::readdir(dir)) {
                if (ent->d_name[0] == '.') continue;
                const std::string full_path = streams_dir + "/" + ent->d_name;
                struct stat st {};
                if (::stat(full_path.c_str(), &st) != 0 || !S_ISREG(st.st_mode) || st.st_size <= 0) {
                    continue;
                }
                const uint64_t sz = static_cast<uint64_t>(st.st_size);
                bool locked = false;
                if (endsWith(ent->d_name, ".meta")) {
                    const size_t nlen = std::strlen(ent->d_name);
                    if (nlen > 5) {
                        const std::string key = canonicalStreamKey(std::string(ent->d_name, nlen - 5));
                        locked = locked_streams.count(key) > 0;
                    }
                } else {
                    std::string key;
                    size_t idx = 0;
                    if (parseBlockFilename(ent->d_name, key, idx)) {
                        locked = locked_streams.count(canonicalStreamKey(key)) > 0;
                    }
                }
                if (locked) {
                    stats.locked_bytes += sz;
                } else {
                    stats.volatile_bytes += sz;
                }
            }
            ::closedir(dir);
        }
    }

    if (!keys_dir.empty()) {
        if (DIR* dir = ::opendir(keys_dir.c_str())) {
            while (struct dirent* ent = ::readdir(dir)) {
                if (ent->d_name[0] == '.') continue;
                const std::string full_path = keys_dir + "/" + ent->d_name;
                struct stat st {};
                if (::stat(full_path.c_str(), &st) != 0 || !S_ISREG(st.st_mode) || st.st_size <= 0) {
                    continue;
                }
                const uint64_t sz = static_cast<uint64_t>(st.st_size);
                bool locked = false;
                if (endsWith(ent->d_name, ".ppk")) {
                    const size_t nlen = std::strlen(ent->d_name);
                    if (nlen > 4) {
                        std::string stem;
                        if (normalizeHexFileId(std::string(ent->d_name, nlen - 4), stem)) {
                            locked = locked_keys.count(stem) > 0;
                        }
                    }
                }
                if (locked) {
                    stats.locked_bytes += sz;
                } else {
                    stats.volatile_bytes += sz;
                }
            }
            ::closedir(dir);
        }
    }

    if (!tracks_dir.empty()) {
        if (DIR* dir = ::opendir(tracks_dir.c_str())) {
            while (struct dirent* ent = ::readdir(dir)) {
                if (ent->d_name[0] == '.') continue;
                const std::string full_path = tracks_dir + "/" + ent->d_name;
                struct stat st {};
                if (::stat(full_path.c_str(), &st) != 0 || !S_ISREG(st.st_mode) || st.st_size <= 0) {
                    continue;
                }
                const uint64_t sz = static_cast<uint64_t>(st.st_size);
                bool locked = false;
                if (endsWith(ent->d_name, ".tinfo")) {
                    const size_t nlen = std::strlen(ent->d_name);
                    if (nlen > 6) {
                        const std::string stem(ent->d_name, nlen - 6);
                        locked = locked_track_hashes.count(stem) > 0;
                    }
                }
                if (locked) {
                    stats.locked_bytes += sz;
                } else {
                    stats.volatile_bytes += sz;
                }
            }
            ::closedir(dir);
        }
    }

    const std::string& stat_target = !base_dir.empty() ? base_dir : streams_dir;
    if (!stat_target.empty()) {
        struct statvfs svfs {};
        if (::statvfs(stat_target.c_str(), &svfs) == 0) {
            const uint64_t unit = (svfs.f_frsize > 0)
                ? static_cast<uint64_t>(svfs.f_frsize)
                : static_cast<uint64_t>(svfs.f_bsize);
            stats.free_bytes = static_cast<uint64_t>(svfs.f_bavail) * unit;
        }
    }
    return stats;
}

void DiskCache::clearUnlockedCache() {
    std::string heads_dir;
    std::string streams_dir;
    std::string keys_dir;
    std::string tracks_dir;
    {
        std::lock_guard<std::mutex> lock(mutex_);
        session_generation_.fetch_add(1, std::memory_order_acq_rel);
        head_writes_since_prune_ = 0;
        stream_writes_since_prune_ = 0;
        key_writes_since_prune_ = 0;
        track_writes_since_prune_ = 0;
        ensureDirsLocked();
        heads_dir = heads_dir_;
        streams_dir = streams_dir_;
        keys_dir = keys_dir_;
        tracks_dir = tracks_dir_;
    }

    const auto locked_streams = snapshotLockedStreams();
    {
        std::lock_guard<std::mutex> mlock(meta_mutex_);
        for (auto it = stream_meta_entries_.begin(); it != stream_meta_entries_.end();) {
            if (locked_streams.count(canonicalStreamKey(it->first)) == 0) {
                it = stream_meta_entries_.erase(it);
            } else {
                ++it;
            }
        }
    }

    clearUnlockedDirectory(heads_dir, CacheTier::Heads);
    clearUnlockedDirectory(streams_dir, CacheTier::Streams);
    clearUnlockedDirectory(keys_dir, CacheTier::Keys);
    clearUnlockedDirectory(tracks_dir, CacheTier::Tracks);
}

void DiskCache::pruneVolatileCache() {
    std::string heads_dir;
    std::string streams_dir;
    std::string keys_dir;
    std::string tracks_dir;
    uint64_t max_head = 0;
    uint64_t max_stream = 0;
    uint64_t max_key = 0;
    uint64_t max_track = 0;
    uint64_t expected_gen = 0;
    {
        std::lock_guard<std::mutex> lock(mutex_);
        ensureDirsLocked();
        heads_dir = heads_dir_;
        streams_dir = streams_dir_;
        keys_dir = keys_dir_;
        tracks_dir = tracks_dir_;
        max_head = max_head_bytes_;
        max_stream = max_stream_bytes_;
        max_key = max_key_bytes_;
        max_track = max_track_bytes_;
        expected_gen = session_generation_.load(std::memory_order_acquire);
    }

    evictSimpleDirectoryUnlocked(heads_dir, max_head, CacheTier::Heads, expected_gen);
    evictStreamsUnlocked(streams_dir, max_stream, expected_gen);
    evictSimpleDirectoryUnlocked(keys_dir, max_key, CacheTier::Keys, expected_gen);
    evictSimpleDirectoryUnlocked(tracks_dir, max_track, CacheTier::Tracks, expected_gen);
}

void DiskCache::clearSessionCache() {
    clearUnlockedCache();
}

void DiskCache::clearUnlockedDirectory(const std::string& dir_path, CacheTier tier) const {
    if (dir_path.empty()) return;

    DIR* dir = ::opendir(dir_path.c_str());
    if (!dir) return;

    std::vector<std::string> to_remove;
    while (struct dirent* ent = ::readdir(dir)) {
        if (ent->d_name[0] == '.') continue;
        const bool is_temp =
            endsWith(ent->d_name, ".part") || containsSubstring(ent->d_name, ".tmp.");
        if (is_temp) {
            to_remove.push_back(dir_path + "/" + ent->d_name);
            continue;
        }

        const size_t nlen = std::strlen(ent->d_name);
        switch (tier) {
            case CacheTier::Heads:
                if (endsWith(ent->d_name, ".ogg")) {
                    to_remove.push_back(dir_path + "/" + ent->d_name);
                }
                break;
            case CacheTier::Streams: {
                if (endsWith(ent->d_name, ".meta") && nlen > 5) {
                    const std::string key(ent->d_name, nlen - 5);
                    if (!isLockedStream(key)) {
                        to_remove.push_back(dir_path + "/" + ent->d_name);
                    }
                } else {
                    std::string key;
                    size_t blk_idx = 0;
                    if (parseBlockFilename(ent->d_name, key, blk_idx) && !isLockedStream(key)) {
                        to_remove.push_back(dir_path + "/" + ent->d_name);
                    }
                }
                break;
            }
            case CacheTier::Keys:
                if (endsWith(ent->d_name, ".ppk") && nlen > 4) {
                    const std::string key(ent->d_name, nlen - 4);
                    if (!isLockedKey(key)) {
                        to_remove.push_back(dir_path + "/" + ent->d_name);
                    }
                }
                break;
            case CacheTier::Tracks:
                if (endsWith(ent->d_name, ".tinfo") && nlen > 6) {
                    const std::string key(ent->d_name, nlen - 6);
                    if (!isLockedTrackInfo(key)) {
                        to_remove.push_back(dir_path + "/" + ent->d_name);
                    }
                }
                break;
        }
    }
    ::closedir(dir);

    for (const auto& full_path : to_remove) {
        (void)std::remove(full_path.c_str());
    }
}

void DiskCache::evictSimpleDirectoryUnlocked(const std::string& dir_path,
                                             uint64_t max_bytes,
                                             CacheTier tier,
                                             uint64_t expected_gen) {
    if (dir_path.empty()) return;
    if (session_generation_.load(std::memory_order_acquire) != expected_gen) return;

    std::unordered_set<std::string> locked_set;
    if (tier == CacheTier::Keys) {
        locked_set = snapshotLockedKeys();
    } else if (tier == CacheTier::Tracks) {
        locked_set = snapshotLockedTrackHashes();
    }

    DIR* dir = ::opendir(dir_path.c_str());
    if (!dir) return;

    struct FileEntry {
        std::string key;
        std::string path;
        uint64_t size{0};
        int64_t mtime_sec{0};
        int64_t mtime_nsec{0};
    };

    std::vector<FileEntry> files;
    uint64_t total_bytes = 0;
    const time_t now_s = std::time(nullptr);

    while (struct dirent* ent = ::readdir(dir)) {
        if (ent->d_name[0] == '.') continue;
        const std::string full_path = dir_path + "/" + ent->d_name;

        if (endsWith(ent->d_name, ".part") || containsSubstring(ent->d_name, ".tmp.")) {
            struct stat pst {};
            if (::stat(full_path.c_str(), &pst) == 0 && (now_s - pst.st_mtime > 120)) {
                (void)std::remove(full_path.c_str());
            }
            continue;
        }

        const size_t nlen = std::strlen(ent->d_name);
        std::string key;
        bool matches_tier = false;
        switch (tier) {
            case CacheTier::Heads:
                if (endsWith(ent->d_name, ".ogg") && nlen > 4) {
                    key.assign(ent->d_name, nlen - 4);
                    matches_tier = true;
                }
                break;
            case CacheTier::Keys:
                if (endsWith(ent->d_name, ".ppk") && nlen > 4) {
                    const std::string raw_key(ent->d_name, nlen - 4);
                    (void)normalizeHexFileId(raw_key, key);
                    if (key.empty()) key = raw_key;
                    matches_tier = true;
                }
                break;
            case CacheTier::Tracks:
                if (endsWith(ent->d_name, ".tinfo") && nlen > 6) {
                    key.assign(ent->d_name, nlen - 6);
                    matches_tier = true;
                }
                break;
            case CacheTier::Streams:
                break;
        }
        if (!matches_tier) continue;

        if (!locked_set.empty() && locked_set.count(key) > 0) {
            continue;
        }

        struct stat st {};
        if (::stat(full_path.c_str(), &st) != 0) continue;

        if (tier == CacheTier::Heads && st.st_size < kMinValidHeadBytes) {
            (void)std::remove(full_path.c_str());
            continue;
        }
        if (tier == CacheTier::Keys && st.st_size != static_cast<off_t>(kPlayPlayKeySize)) {
            (void)std::remove(full_path.c_str());
            continue;
        }

        const auto fsize = static_cast<uint64_t>(st.st_size);
        total_bytes += fsize;
        files.push_back(FileEntry{
            std::move(key),
            full_path,
            fsize,
            static_cast<int64_t>(st.st_mtim.tv_sec),
            static_cast<int64_t>(st.st_mtim.tv_nsec),
        });
    }
    ::closedir(dir);

    if (session_generation_.load(std::memory_order_acquire) != expected_gen) return;
    if (total_bytes <= max_bytes) return;

    std::sort(files.begin(), files.end(), [](const FileEntry& a, const FileEntry& b) {
        if (a.mtime_sec != b.mtime_sec) return a.mtime_sec < b.mtime_sec;
        return a.mtime_nsec < b.mtime_nsec;
    });

    const uint64_t target_bytes = (max_bytes * 9ULL) / 10ULL;
    for (const auto& f : files) {
        if (total_bytes <= target_bytes) break;
        if (session_generation_.load(std::memory_order_acquire) != expected_gen) break;
        if (tier == CacheTier::Keys && isLockedKey(f.key)) continue;
        if (tier == CacheTier::Tracks && isLockedTrackInfo(f.key)) continue;
        if (std::remove(f.path.c_str()) == 0) {
            total_bytes = (total_bytes > f.size) ? (total_bytes - f.size) : 0;
        }
    }
}

void DiskCache::evictStreamsUnlocked(const std::string& streams_dir,
                                     uint64_t max_bytes,
                                     uint64_t expected_gen) {
    if (streams_dir.empty()) return;
    if (session_generation_.load(std::memory_order_acquire) != expected_gen) return;

    const auto locked_streams = snapshotLockedStreams();

    DIR* dir = ::opendir(streams_dir.c_str());
    if (!dir) return;

    struct StreamBlockFile {
        size_t block_index{0};
        std::string path;
        uint64_t size{0};
        int64_t mtime_sec{0};
        int64_t mtime_nsec{0};
    };

    struct StreamGroup {
        std::string key;
        bool has_meta{false};
        std::string meta_path;
        uint64_t meta_size{0};
        int64_t last_mtime_sec{0};
        int64_t last_mtime_nsec{0};
        uint64_t total_group_bytes{0};
        std::vector<StreamBlockFile> blocks;

        void recordMtime(int64_t sec, int64_t nsec) noexcept {
            if (sec > last_mtime_sec || (sec == last_mtime_sec && nsec > last_mtime_nsec)) {
                last_mtime_sec = sec;
                last_mtime_nsec = nsec;
            }
        }
    };

    std::unordered_map<std::string, StreamGroup> groups;
    const time_t now_s = std::time(nullptr);

    while (struct dirent* ent = ::readdir(dir)) {
        if (ent->d_name[0] == '.') continue;
        const std::string full_path = streams_dir + "/" + ent->d_name;

        if (endsWith(ent->d_name, ".part") || containsSubstring(ent->d_name, ".tmp.")) {
            struct stat pst {};
            if (::stat(full_path.c_str(), &pst) == 0 && (now_s - pst.st_mtime > 120)) {
                (void)std::remove(full_path.c_str());
            }
            continue;
        }

        if (endsWith(ent->d_name, ".meta")) {
            const size_t slen = std::strlen(ent->d_name);
            if (slen <= 5) continue;
            const std::string key(ent->d_name, slen - 5);
            if (locked_streams.count(canonicalStreamKey(key)) > 0) {
                continue;
            }
            struct stat st {};
            if (::stat(full_path.c_str(), &st) != 0 || st.st_size <= 0) {
                (void)std::remove(full_path.c_str());
                continue;
            }
            auto& grp = groups[key];
            grp.key = key;
            grp.has_meta = true;
            grp.meta_path = full_path;
            grp.meta_size = static_cast<uint64_t>(st.st_size);
            grp.total_group_bytes += grp.meta_size;
            grp.recordMtime(static_cast<int64_t>(st.st_mtim.tv_sec),
                            static_cast<int64_t>(st.st_mtim.tv_nsec));
            continue;
        }

        std::string key;
        size_t block_idx = 0;
        if (parseBlockFilename(ent->d_name, key, block_idx)) {
            if (locked_streams.count(canonicalStreamKey(key)) > 0) {
                continue;
            }
            struct stat st {};
            if (::stat(full_path.c_str(), &st) != 0 || st.st_size <= 0) {
                (void)std::remove(full_path.c_str());
                continue;
            }
            auto& grp = groups[key];
            grp.key = key;
            const auto bsize = static_cast<uint64_t>(st.st_size);
            grp.total_group_bytes += bsize;
            grp.recordMtime(static_cast<int64_t>(st.st_mtim.tv_sec),
                            static_cast<int64_t>(st.st_mtim.tv_nsec));
            grp.blocks.push_back(StreamBlockFile{
                block_idx,
                full_path,
                bsize,
                static_cast<int64_t>(st.st_mtim.tv_sec),
                static_cast<int64_t>(st.st_mtim.tv_nsec),
            });
        }
    }
    ::closedir(dir);

    if (session_generation_.load(std::memory_order_acquire) != expected_gen) return;

    std::vector<StreamGroup> valid_groups;
    valid_groups.reserve(groups.size());
    uint64_t total_bytes = 0;

    for (auto& [key, grp] : groups) {
        if (isLockedStream(key)) {
            continue;
        }
        if (!grp.has_meta) {
            const bool is_recent = (now_s >= grp.last_mtime_sec) && (now_s - grp.last_mtime_sec <= 10);
            if (!is_recent) {
                for (const auto& blk : grp.blocks) {
                    (void)std::remove(blk.path.c_str());
                }
            } else {
                total_bytes += grp.total_group_bytes;
            }
            continue;
        }
        if (grp.blocks.empty()) {
            const bool is_recent = (now_s >= grp.last_mtime_sec) && (now_s - grp.last_mtime_sec <= 10);
            if (!is_recent) {
                (void)std::remove(grp.meta_path.c_str());
                auto entry = getOrCreateMetaEntry(key);
                std::lock_guard<std::mutex> elk(entry->entry_mutex);
                entry->loaded = false;
                entry->total_size = -1;
                entry->total_blocks = 0;
                entry->bitmap.clear();
            } else {
                total_bytes += grp.total_group_bytes;
            }
            continue;
        }
        total_bytes += grp.total_group_bytes;
        valid_groups.push_back(std::move(grp));
    }

    if (total_bytes <= max_bytes) return;

    std::sort(valid_groups.begin(), valid_groups.end(), [](const StreamGroup& a, const StreamGroup& b) {
        if (a.last_mtime_sec != b.last_mtime_sec) return a.last_mtime_sec < b.last_mtime_sec;
        return a.last_mtime_nsec < b.last_mtime_nsec;
    });

    const uint64_t target_bytes = (max_bytes * 9ULL) / 10ULL;
    size_t group_idx = 0;
    while (group_idx < valid_groups.size() && total_bytes > target_bytes) {
        if (session_generation_.load(std::memory_order_acquire) != expected_gen) return;
        const auto& grp = valid_groups[group_idx];
        if (isLockedStream(grp.key)) {
            ++group_idx;
            continue;
        }

        const bool is_last_stream = (group_idx + 1 == valid_groups.size());
        if (is_last_stream && total_bytes <= max_bytes) {
            break;
        }

        if (is_last_stream && grp.blocks.size() > 1) {
            auto blocks = grp.blocks;
            std::sort(blocks.begin(), blocks.end(), [](const StreamBlockFile& a, const StreamBlockFile& b) {
                const bool a_pin = a.block_index < 4;
                const bool b_pin = b.block_index < 4;
                if (a_pin != b_pin) return !a_pin;
                if (a.mtime_sec != b.mtime_sec) return a.mtime_sec < b.mtime_sec;
                return a.mtime_nsec < b.mtime_nsec;
            });
            auto entry = getOrCreateMetaEntry(grp.key);
            std::lock_guard<std::mutex> elk(entry->entry_mutex);
            if (isLockedStream(grp.key)) {
                break;
            }
            if (!entry->loaded) {
                (void)loadStreamMetaEntryLocked(*entry, streams_dir, grp.key);
            }
            bool bitmap_dirty = false;
            for (const auto& blk : blocks) {
                if (total_bytes <= target_bytes) break;
                if (std::remove(blk.path.c_str()) == 0) {
                    total_bytes = (total_bytes > blk.size) ? (total_bytes - blk.size) : 0;
                    if (entry->loaded && blk.block_index < entry->total_blocks) {
                        setBitmapBit(entry->bitmap, static_cast<uint32_t>(blk.block_index), false);
                        bitmap_dirty = true;
                    }
                }
            }
            if (bitmap_dirty && entry->loaded) {
                if (countBitmapBits(entry->bitmap, entry->total_blocks) == 0) {
                    (void)std::remove(grp.meta_path.c_str());
                    entry->loaded = false;
                    entry->total_size = -1;
                    entry->total_blocks = 0;
                    entry->bitmap.clear();
                } else {
                    (void)persistStreamMetaEntryLocked(*entry, streams_dir, grp.key);
                }
            }
            break;
        }

        auto entry = getOrCreateMetaEntry(grp.key);
        std::lock_guard<std::mutex> elk(entry->entry_mutex);
        if (isLockedStream(grp.key)) {
            ++group_idx;
            continue;
        }
        if (std::remove(grp.meta_path.c_str()) == 0) {
            total_bytes = (total_bytes > grp.meta_size) ? (total_bytes - grp.meta_size) : 0;
        }
        for (const auto& blk : grp.blocks) {
            if (std::remove(blk.path.c_str()) == 0) {
                total_bytes = (total_bytes > blk.size) ? (total_bytes - blk.size) : 0;
            }
        }
        entry->loaded = false;
        entry->total_size = -1;
        entry->total_blocks = 0;
        entry->bitmap.clear();
        entry->pending_blocks.clear();

        ++group_idx;
    }
}

} // namespace spotify::cache
