// ============================================================================
// 1:1 Replicated Spotify Native HTTP Client (libcurl + mbedTLS + Android CA)
// + Shared App-Wide Async curl_multi Reactor & Priority Worker Pool
// Sources:
// - `liborbit-jni-spotify.so` offsets 0x35a175, 0x378272 ("connect-state/v1/devices/")
// - `liborbit-jni-spotify.so` offsets 0x44b598 ("POST"), 0x44b5b0 ("DELETE"), 0x44b5c8 ("PUT")
// - `liborbit-jni-spotify.so` offsets 0x3e1028 ("grpc-status"), 0x38bcd4 ("Retry-After")
// - `liborbit-jni-spotify.so` offset 0x39c1c3 ("X-Spotify-Connection-Id")
// - `liborbit-jni-spotify.so` offset 0x446bed @ 0x12f31ac ("client-token-error")
// ============================================================================

#include "NativeHttpClient.h"

#include "CurlMultiReactor.h"
#include "NativeLog.h"
#include "NativeTrafficController.h"

#include <arpa/inet.h>
#include <curl/curl.h>
#include <dirent.h>
#include <fcntl.h>
#include <netinet/in.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <unistd.h>

#include <algorithm>
#include <array>
#include <cctype>
#include <chrono>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <memory>
#include <mutex>
#include <string>
#include <unordered_map>
#include <unordered_set>

namespace spotify::network {

namespace {

constexpr const char* kWebPlayerAppVersion = "1.2.87.215.g6e7e7fc2";
constexpr const char* kWebPlayerUserAgent =
    "Mozilla/5.0 (Linux; Android 14; Pixel 8) AppleWebKit/537.36 "
    "(KHTML, like Gecko) Chrome/131.0.0.0 Mobile Safari/537.36";
constexpr const char* kAndroidAppPlatform = "Android";
constexpr const char* kAndroidAppVersion = "9.1.92.3058";
constexpr const char* kAndroidUserAgent =
    "Spotify/9.1.92.3058 Android/29 (Pixel 4 XL)";

constexpr const char* kApexCaDir = "/apex/com.android.conscrypt/cacerts";
constexpr const char* kSystemCaDir = "/system/etc/security/cacerts";
constexpr const char* kUserAddedCaDir = "/data/misc/user/0/cacerts-added";

void extractPemCertificatesFromFile(const std::string& path,
                                    std::string& out_bundle,
                                    std::unordered_set<std::string>& seen_blocks,
                                    size_t& out_cert_count) {
    const int fd = ::open(path.c_str(), O_RDONLY | O_CLOEXEC);
    if (fd < 0) return;

    struct stat st{};
    if (::fstat(fd, &st) != 0 || !S_ISREG(st.st_mode) || st.st_size <= 0 || st.st_size > 262144) {
        ::close(fd);
        return;
    }

    std::string raw(static_cast<size_t>(st.st_size), '\0');
    size_t total_read = 0;
    while (total_read < raw.size()) {
        const ssize_t n = ::read(fd, raw.data() + total_read, raw.size() - total_read);
        if (n <= 0) break;
        total_read += static_cast<size_t>(n);
    }
    ::close(fd);
    raw.resize(total_read);

    static constexpr const char kBeginMarker[] = "-----BEGIN CERTIFICATE-----";
    static constexpr const char kEndMarker[] = "-----END CERTIFICATE-----";
    size_t search_pos = 0;
    while (true) {
        const size_t begin = raw.find(kBeginMarker, search_pos);
        if (begin == std::string::npos) break;
        const size_t end = raw.find(kEndMarker, begin);
        if (end == std::string::npos) break;
        const size_t block_end = end + sizeof(kEndMarker) - 1;
        std::string pem_block(raw, begin, block_end - begin);
        if (seen_blocks.insert(pem_block).second) {
            out_bundle.append(pem_block);
            out_bundle.push_back('\n');
            out_cert_count++;
        }
        search_pos = block_end;
    }
}

size_t loadCertificatesFromDirectory(const char* dir_path,
                                     std::string& out_bundle,
                                     std::unordered_set<std::string>& seen_blocks) {
    DIR* dir = ::opendir(dir_path);
    if (!dir) return 0;

    size_t loaded = 0;
    while (struct dirent* entry = ::readdir(dir)) {
        if (entry->d_name[0] == '\0' || entry->d_name[0] == '.') continue;
        std::string full_path(dir_path);
        full_path.push_back('/');
        full_path.append(entry->d_name);
        extractPemCertificatesFromFile(full_path, out_bundle, seen_blocks, loaded);
    }
    ::closedir(dir);
    return loaded;
}

bool isCurlTlsError(CURLcode rc) noexcept {
    switch (rc) {
        case CURLE_SSL_CONNECT_ERROR:
        case CURLE_PEER_FAILED_VERIFICATION:
        case CURLE_SSL_CERTPROBLEM:
        case CURLE_SSL_CIPHER:
        case CURLE_SSL_CACERT_BADFILE:
        case CURLE_SSL_PINNEDPUBKEYNOTMATCH:
        case CURLE_SSL_INVALIDCERTSTATUS:
        case CURLE_SSL_ISSUER_ERROR:
            return true;
        default:
            return false;
    }
}

class CurlEnvironment {
public:
    static CurlEnvironment& instance() {
        static CurlEnvironment env;
        return env;
    }

    CurlEnvironment(const CurlEnvironment&) = delete;
    CurlEnvironment& operator=(const CurlEnvironment&) = delete;

    [[nodiscard]] CURLSH* shareHandle() const noexcept { return share_handle_; }
    [[nodiscard]] const std::string& caPemBundle() const noexcept { return ca_pem_bundle_; }
    [[nodiscard]] const char* fallbackCaDir() const noexcept { return fallback_ca_dir_; }

    CURL* acquireHandle() {
        {
            std::lock_guard<std::mutex> lock(pool_mutex_);
            if (!free_handles_.empty()) {
                CURL* handle = free_handles_.back();
                free_handles_.pop_back();
                applyDefaults(handle);
                return handle;
            }
        }
        CURL* handle = curl_easy_init();
        if (handle) {
            applyDefaults(handle);
        }
        return handle;
    }

    void releaseHandle(CURL* handle, bool reusable) {
        if (!handle) return;
        if (!reusable) {
            curl_easy_cleanup(handle);
            return;
        }
        curl_easy_reset(handle);
        std::lock_guard<std::mutex> lock(pool_mutex_);
        if (shutting_down_ || free_handles_.size() >= kMaxPooledHandles) {
            curl_easy_cleanup(handle);
            return;
        }
        free_handles_.push_back(handle);
    }

    void applyDefaults(CURL* easy) const noexcept {
        curl_easy_setopt(easy, CURLOPT_NOSIGNAL, 1L);
        curl_easy_setopt(easy, CURLOPT_HTTP_VERSION, CURL_HTTP_VERSION_2TLS);
        curl_easy_setopt(easy, CURLOPT_TCP_KEEPALIVE, 1L);
        curl_easy_setopt(easy, CURLOPT_TCP_NODELAY, 1L);
        curl_easy_setopt(easy, CURLOPT_PIPEWAIT, 1L);
        curl_easy_setopt(easy, CURLOPT_MAXCONNECTS, 12L);
        curl_easy_setopt(easy, CURLOPT_SSL_VERIFYPEER, 1L);
        curl_easy_setopt(easy, CURLOPT_SSL_VERIFYHOST, 2L);
        curl_easy_setopt(easy, CURLOPT_SHARE, share_handle_);

        if (!ca_pem_bundle_.empty()) {
            curl_blob blob{};
            blob.data = const_cast<char*>(ca_pem_bundle_.data());
            blob.len = ca_pem_bundle_.size();
            blob.flags = CURL_BLOB_NOCOPY;
            const CURLcode rc = curl_easy_setopt(easy, CURLOPT_CAINFO_BLOB, &blob);
            if (rc == CURLE_OK) {
                return;
            }
        }
        curl_easy_setopt(easy, CURLOPT_CAPATH, fallback_ca_dir_);
    }

    CurlMultiReactor& asyncReactor() {
        std::call_once(reactor_once_, [this]() {
            async_reactor_ = std::make_unique<CurlMultiReactor>(NativeTrafficController::instance());
        });
        return *async_reactor_;
    }

    SharedPriorityPool& priorityPool() {
        std::call_once(pool_once_, [this]() {
            priority_pool_ = std::make_unique<SharedPriorityPool>(SharedPriorityPool::kDefaultWorkers);
        });
        return *priority_pool_;
    }

private:
    static constexpr size_t kMaxPooledHandles = 16;

    static void shareLockCallback(CURL* /*handle*/,
                                  curl_lock_data data,
                                  curl_lock_access /*access*/,
                                  void* userptr) {
        auto* self = static_cast<CurlEnvironment*>(userptr);
        const size_t idx = static_cast<size_t>(data) % self->share_mutexes_.size();
        self->share_mutexes_[idx].lock();
    }

    static void shareUnlockCallback(CURL* /*handle*/,
                                    curl_lock_data data,
                                    void* userptr) {
        auto* self = static_cast<CurlEnvironment*>(userptr);
        const size_t idx = static_cast<size_t>(data) % self->share_mutexes_.size();
        self->share_mutexes_[idx].unlock();
    }

    CurlEnvironment() {
        // Construct NativeTrafficController BEFORE CurlEnvironment finishes so static teardown
        // destroys CurlMultiReactor before NativeTrafficController.
        (void)NativeTrafficController::instance();
        curl_global_init(CURL_GLOBAL_DEFAULT);

        share_handle_ = curl_share_init();
        if (share_handle_) {
            curl_share_setopt(share_handle_, CURLSHOPT_USERDATA, this);
            curl_share_setopt(share_handle_, CURLSHOPT_LOCKFUNC, &CurlEnvironment::shareLockCallback);
            curl_share_setopt(share_handle_, CURLSHOPT_UNLOCKFUNC, &CurlEnvironment::shareUnlockCallback);
            curl_share_setopt(share_handle_, CURLSHOPT_SHARE, CURL_LOCK_DATA_DNS);
            curl_share_setopt(share_handle_, CURLSHOPT_SHARE, CURL_LOCK_DATA_SSL_SESSION);
            curl_share_setopt(share_handle_, CURLSHOPT_SHARE, CURL_LOCK_DATA_CONNECT);
        }

        ca_pem_bundle_.reserve(320 * 1024);
        std::unordered_set<std::string> seen_blocks;
        seen_blocks.reserve(256);

        size_t system_count = loadCertificatesFromDirectory(kApexCaDir, ca_pem_bundle_, seen_blocks);
        if (system_count > 0) {
            fallback_ca_dir_ = kApexCaDir;
        } else {
            system_count = loadCertificatesFromDirectory(kSystemCaDir, ca_pem_bundle_, seen_blocks);
            fallback_ca_dir_ = kSystemCaDir;
        }
        const size_t user_count =
            loadCertificatesFromDirectory(kUserAddedCaDir, ca_pem_bundle_, seen_blocks);
        NET_LOGI("NativeHttpClient initialized: ca_certs=%zu (user=%zu, bundle_bytes=%zu, fallback_dir=%s)",
                 system_count, user_count, ca_pem_bundle_.size(), fallback_ca_dir_);
    }

    ~CurlEnvironment() {
        if (async_reactor_) {
            async_reactor_->shutdown();
        }
        if (priority_pool_) {
            priority_pool_->shutdown();
        }
        async_reactor_.reset();
        priority_pool_.reset();

        {
            std::lock_guard<std::mutex> lock(pool_mutex_);
            shutting_down_ = true;
            for (CURL* h : free_handles_) {
                if (h) curl_easy_cleanup(h);
            }
            free_handles_.clear();
        }
        if (share_handle_) {
            curl_share_cleanup(share_handle_);
            share_handle_ = nullptr;
        }
        curl_global_cleanup();
    }

    CURLSH* share_handle_{nullptr};
    std::array<std::mutex, 16> share_mutexes_{};
    std::mutex pool_mutex_;
    std::vector<CURL*> free_handles_;
    bool shutting_down_{false};
    std::string ca_pem_bundle_;
    const char* fallback_ca_dir_{kSystemCaDir};

    std::once_flag reactor_once_;
    std::once_flag pool_once_;
    std::unique_ptr<CurlMultiReactor> async_reactor_;
    std::unique_ptr<SharedPriorityPool> priority_pool_;
};

struct CurlEasyGuard {
    CURL* handle{nullptr};
    bool reusable{false};

    CurlEasyGuard() : handle(CurlEnvironment::instance().acquireHandle()) {}
    ~CurlEasyGuard() {
        CurlEnvironment::instance().releaseHandle(handle, reusable);
    }

    CurlEasyGuard(const CurlEasyGuard&) = delete;
    CurlEasyGuard& operator=(const CurlEasyGuard&) = delete;
};

struct CurlSlistGuard {
    struct curl_slist* list{nullptr};

    ~CurlSlistGuard() {
        if (list) {
            curl_slist_free_all(list);
        }
    }

    void append(const std::string& header_line) {
        list = curl_slist_append(list, header_line.c_str());
    }

    CurlSlistGuard(const CurlSlistGuard&) = delete;
    CurlSlistGuard& operator=(const CurlSlistGuard&) = delete;
    CurlSlistGuard() = default;
};

bool equalsIgnoreCasePrefix(const char* str, size_t len, const char* prefix) noexcept {
    const size_t prefix_len = std::strlen(prefix);
    if (len < prefix_len) return false;
    for (size_t i = 0; i < prefix_len; ++i) {
        if (std::tolower(static_cast<unsigned char>(str[i])) !=
            std::tolower(static_cast<unsigned char>(prefix[i]))) {
            return false;
        }
    }
    return true;
}

bool containsIgnoreCaseAscii(std::string_view haystack, std::string_view needle) noexcept {
    if (needle.empty() || haystack.size() < needle.size()) {
        return false;
    }
    const size_t limit = haystack.size() - needle.size();
    for (size_t i = 0; i <= limit; ++i) {
        if (ascii_iequals(haystack.substr(i, needle.size()), needle)) {
            return true;
        }
    }
    return false;
}

std::string trimAsciiWhitespace(const char* data, size_t len) {
    size_t start = 0;
    while (start < len && std::isspace(static_cast<unsigned char>(data[start]))) {
        start++;
    }
    size_t end = len;
    while (end > start && std::isspace(static_cast<unsigned char>(data[end - 1]))) {
        end--;
    }
    return std::string(data + start, end - start);
}

std::string_view trimAsciiWhitespaceView(std::string_view sv) noexcept {
    size_t start = 0;
    while (start < sv.size() && std::isspace(static_cast<unsigned char>(sv[start]))) {
        start++;
    }
    size_t end = sv.size();
    while (end > start && std::isspace(static_cast<unsigned char>(sv[end - 1]))) {
        end--;
    }
    return sv.substr(start, end - start);
}

int64_t parseRetryAfterMs(const std::string& header_value) noexcept {
    if (header_value.empty()) return 0;
    char* end_ptr = nullptr;
    const long long seconds = std::strtoll(header_value.c_str(), &end_ptr, 10);
    if (end_ptr != header_value.c_str() && seconds > 0) {
        return std::min<int64_t>(seconds * 1000LL, 60000LL);
    }
    return 0;
}

struct ParsedHeaders {
    int64_t content_range_total{-1};
    int64_t content_length{-1};
    int64_t retry_after_ms{0};
    bool accepts_ranges{false};
    std::vector<std::pair<std::string, std::string>> headers;
};

size_t headerCollectorCallback(char* buffer, size_t size, size_t nitems, void* userdata) {
    const size_t total = size * nitems;
    auto* parsed = static_cast<ParsedHeaders*>(userdata);
    if (!parsed || total == 0) return total;

    if (equalsIgnoreCasePrefix(buffer, total, "HTTP/")) {
        parsed->content_range_total = -1;
        parsed->content_length = -1;
        parsed->retry_after_ms = 0;
        parsed->accepts_ranges = false;
        parsed->headers.clear();
        return total;
    }

    const void* colon_ptr = std::memchr(buffer, ':', total);
    if (colon_ptr != nullptr) {
        const size_t colon_idx = static_cast<const char*>(colon_ptr) - buffer;
        std::string name = trimAsciiWhitespace(buffer, colon_idx);
        std::string val = trimAsciiWhitespace(buffer + colon_idx + 1, total - colon_idx - 1);
        if (!name.empty()) {
            parsed->headers.emplace_back(std::move(name), std::move(val));
        }
    }

    if (equalsIgnoreCasePrefix(buffer, total, "content-range:")) {
        const std::string value = trimAsciiWhitespace(buffer + 14, total - 14);
        const size_t slash = value.rfind('/');
        if (slash != std::string::npos && slash + 1 < value.size()) {
            const char* total_str = value.c_str() + slash + 1;
            if (total_str[0] != '*') {
                char* end_ptr = nullptr;
                const long long val = std::strtoll(total_str, &end_ptr, 10);
                if (end_ptr != total_str && val >= 0) {
                    parsed->content_range_total = static_cast<int64_t>(val);
                }
            }
        }
    } else if (equalsIgnoreCasePrefix(buffer, total, "content-length:")) {
        const std::string value = trimAsciiWhitespace(buffer + 15, total - 15);
        char* end_ptr = nullptr;
        const long long val = std::strtoll(value.c_str(), &end_ptr, 10);
        if (end_ptr != value.c_str() && val >= 0) {
            parsed->content_length = static_cast<int64_t>(val);
        }
    } else if (equalsIgnoreCasePrefix(buffer, total, "accept-ranges:")) {
        const std::string value = trimAsciiWhitespace(buffer + 14, total - 14);
        if (equalsIgnoreCasePrefix(value.c_str(), value.size(), "bytes")) {
            parsed->accepts_ranges = true;
        }
    } else if (equalsIgnoreCasePrefix(buffer, total, "retry-after:")) {
        const std::string value = trimAsciiWhitespace(buffer + 12, total - 12);
        parsed->retry_after_ms = parseRetryAfterMs(value);
    }

    return total;
}

struct CancelContext {
    const std::atomic<bool>* cancel_flag{nullptr};
    const CancelPredicate* cancel_pred{nullptr};

    [[nodiscard]] bool isCanceled() const {
        if (cancel_flag && cancel_flag->load(std::memory_order_acquire)) {
            return true;
        }
        if (cancel_pred && *cancel_pred && (*cancel_pred)()) {
            return true;
        }
        return false;
    }
};

int cancelProgressCallback(void* clientp,
                           curl_off_t /*dltotal*/,
                           curl_off_t /*dlnow*/,
                           curl_off_t /*ultotal*/,
                           curl_off_t /*ulnow*/) {
    const auto* ctx = static_cast<const CancelContext*>(clientp);
    if (ctx && ctx->isCanceled()) {
        return 1;
    }
    return 0;
}

struct VectorWriteContext {
    std::vector<uint8_t>* buffer{nullptr};
    const CancelContext* cancel_ctx{nullptr};
    size_t max_bytes{0};  // 0 means unlimited
};

size_t vectorWriteCallback(char* ptr, size_t size, size_t nmemb, void* userdata) {
    const size_t total = size * nmemb;
    auto* ctx = static_cast<VectorWriteContext*>(userdata);
    if (!ctx) return total;
    if (ctx->cancel_ctx && ctx->cancel_ctx->isCanceled()) {
        return 0;
    }
    if (!ctx->buffer || total == 0) return total;

    if (ctx->max_bytes > 0 && ctx->buffer->size() >= ctx->max_bytes) {
        return total;
    }
    size_t to_copy = total;
    if (ctx->max_bytes > 0 && ctx->buffer->size() + to_copy > ctx->max_bytes) {
        to_copy = ctx->max_bytes - ctx->buffer->size();
    }
    const auto* u8 = reinterpret_cast<const uint8_t*>(ptr);
    ctx->buffer->insert(ctx->buffer->end(), u8, u8 + to_copy);
    return total;
}

struct RangeStreamWriteContext {
    CURL* easy{nullptr};
    const ParsedHeaders* parsed_headers{nullptr};
    std::vector<uint8_t>* buffer{nullptr};
    const RangeChunkCallback* on_chunk{nullptr};
    const CancelContext* cancel_ctx{nullptr};
    int64_t requested_offset{0};
    size_t requested_length{0};
    int64_t raw_stream_pos{0};
    bool aborted_by_caller{false};
    bool completed_full_200_slice{false};
};

size_t rangeStreamWriteCallback(char* ptr, size_t size, size_t nmemb, void* userdata) {
    const size_t total = size * nmemb;
    auto* ctx = static_cast<RangeStreamWriteContext*>(userdata);
    if (!ctx) return total;

    if (ctx->cancel_ctx && ctx->cancel_ctx->isCanceled()) {
        ctx->aborted_by_caller = true;
        return 0;
    }
    if (total == 0) return 0;

    long http_code = 0;
    curl_easy_getinfo(ctx->easy, CURLINFO_RESPONSE_CODE, &http_code);

    const auto* u8 = reinterpret_cast<const uint8_t*>(ptr);

    if (http_code == 206) {
        const int64_t total_size =
            ctx->parsed_headers ? ctx->parsed_headers->content_range_total : -1;
        if (ctx->buffer) {
            ctx->buffer->insert(ctx->buffer->end(), u8, u8 + total);
        }
        if (ctx->on_chunk && *ctx->on_chunk) {
            if (!(*ctx->on_chunk)(u8, total, total_size)) {
                ctx->aborted_by_caller = true;
                return 0;
            }
        }
        return total;
    }

    if (http_code == 200) {
        // Server ignored Range and returned the full entity from byte 0.
        const int64_t total_size =
            ctx->parsed_headers ? ctx->parsed_headers->content_length : -1;
        const int64_t chunk_start = ctx->raw_stream_pos;
        const int64_t chunk_end = chunk_start + static_cast<int64_t>(total);
        ctx->raw_stream_pos = chunk_end;

        const int64_t req_start = ctx->requested_offset;
        const int64_t req_end = req_start + static_cast<int64_t>(ctx->requested_length);

        const int64_t overlap_start = std::max(chunk_start, req_start);
        const int64_t overlap_end = std::min(chunk_end, req_end);

        if (overlap_end > overlap_start) {
            const size_t slice_off = static_cast<size_t>(overlap_start - chunk_start);
            const size_t slice_len = static_cast<size_t>(overlap_end - overlap_start);
            if (ctx->buffer) {
                ctx->buffer->insert(ctx->buffer->end(), u8 + slice_off, u8 + slice_off + slice_len);
            }
            if (ctx->on_chunk && *ctx->on_chunk) {
                if (!(*ctx->on_chunk)(u8 + slice_off, slice_len, total_size)) {
                    ctx->aborted_by_caller = true;
                    return 0;
                }
            }
        }
        if (chunk_end >= req_end) {
            ctx->completed_full_200_slice = true;
            return 0;
        }
        return total;
    }

    return total;
}

struct StreamWriteContext {
    CURL* easy{nullptr};
    const StreamChunkCallback* on_chunk{nullptr};
    const CancelContext* cancel_ctx{nullptr};
    int64_t bytes_received{0};
    bool aborted_by_callback{false};
};

size_t streamWriteCallback(char* ptr, size_t size, size_t nmemb, void* userdata) {
    const size_t total = size * nmemb;
    auto* ctx = static_cast<StreamWriteContext*>(userdata);
    if (!ctx) return total;

    if (ctx->cancel_ctx && ctx->cancel_ctx->isCanceled()) {
        ctx->aborted_by_callback = true;
        return 0;
    }

    long http_code = 0;
    curl_easy_getinfo(ctx->easy, CURLINFO_RESPONSE_CODE, &http_code);
    if (http_code < 200 || http_code >= 300) {
        return total;
    }

    if (total > 0 && ctx->on_chunk && *ctx->on_chunk) {
        curl_off_t cl = -1;
        curl_easy_getinfo(ctx->easy, CURLINFO_CONTENT_LENGTH_DOWNLOAD_T, &cl);
        const int64_t expected_total = (cl >= 0) ? static_cast<int64_t>(cl) : -1;
        if (!(*ctx->on_chunk)(reinterpret_cast<const uint8_t*>(ptr), total, expected_total)) {
            ctx->aborted_by_callback = true;
            return 0;
        }
        ctx->bytes_received += static_cast<int64_t>(total);
    }

    return total;
}

bool hasHeaderCaseInsensitive(const std::vector<std::pair<std::string, std::string>>& headers,
                              const char* key) {
    const size_t key_len = std::strlen(key);
    for (const auto& kv : headers) {
        if (kv.first.size() == key_len &&
            equalsIgnoreCasePrefix(kv.first.c_str(), kv.first.size(), key)) {
            return true;
        }
    }
    return false;
}

}  // namespace

// ===========================================================================
// SharedPriorityPool implementation
// ===========================================================================

SharedPriorityPool::SharedPriorityPool(size_t worker_count) {
    const size_t count = std::max<size_t>(1, worker_count);
    workers_.reserve(count);
    for (size_t i = 0; i < count; ++i) {
        workers_.emplace_back(&SharedPriorityPool::workerLoop, this);
    }
}

SharedPriorityPool::~SharedPriorityPool() {
    shutdown();
}

bool SharedPriorityPool::submit(CurlTransferPriority priority, std::function<void()> task) {
    if (!task) return false;
    {
        std::lock_guard<std::mutex> lock(mutex_);
        if (stopping_) {
            return false;
        }
        queue_.push_back(TaskItem{priority, next_seq_++, std::move(task)});
    }
    cv_.notify_one();
    return true;
}

void SharedPriorityPool::shutdown() noexcept {
    std::vector<std::thread> to_join;
    {
        std::lock_guard<std::mutex> lock(mutex_);
        if (stopping_) {
            return;
        }
        stopping_ = true;
        to_join.swap(workers_);
    }
    cv_.notify_all();
    for (auto& t : to_join) {
        if (t.joinable()) {
            t.join();
        }
    }
}

void SharedPriorityPool::workerLoop() {
    for (;;) {
        std::function<void()> task;
        {
            std::unique_lock<std::mutex> lock(mutex_);
            cv_.wait(lock, [this]() {
                return stopping_ || !queue_.empty();
            });
            if (stopping_ && queue_.empty()) {
                return;
            }
            auto best_it = queue_.begin();
            for (auto it = queue_.begin() + 1; it != queue_.end(); ++it) {
                if (static_cast<uint8_t>(it->priority) < static_cast<uint8_t>(best_it->priority) ||
                    (it->priority == best_it->priority && it->sequence < best_it->sequence)) {
                    best_it = it;
                }
            }
            task = std::move(best_it->fn);
            queue_.erase(best_it);
        }
        if (task) {
            task();
        }
    }
}

// ===========================================================================
// CurlMultiReactor implementation
// ===========================================================================

struct CurlMultiReactor::Impl {
    struct WakeupGate {
        std::mutex mu;
        CURLM* multi{nullptr};
    };

    struct TransferEntry {
        uint64_t id{0};
        uint64_t sequence{0};
        AsyncTransferRequest req;
        std::atomic<bool> canceled{false};
        std::atomic<bool> completed{false};

        // Reactor-thread-only active state:
        CURL* easy{nullptr};
        struct curl_slist* header_list{nullptr};
        TrafficPermit permit;
        ParsedHeaders parsed_headers;
        int64_t raw_stream_pos{0};
        int64_t bytes_delivered{0};
        bool aborted_by_caller{false};
        bool completed_full_200_slice{false};
        std::string url_copy;
        std::string range_header;

        [[nodiscard]] bool isCanceledNow() const {
            if (canceled.load(std::memory_order_acquire)) {
                return true;
            }
            if (req.cancel_pred && req.cancel_pred()) {
                return true;
            }
            return false;
        }
    };

    struct PendingCompletion {
        std::shared_ptr<TransferEntry> entry;
        AsyncTransferResult result;
    };

    explicit Impl(NativeTrafficController& traffic_ctrl)
        : traffic_ctrl_(traffic_ctrl),
          wakeup_gate_(std::make_shared<WakeupGate>()) {
        multi_ = curl_multi_init();
        if (multi_) {
            curl_multi_setopt(multi_, CURLMOPT_MAX_TOTAL_CONNECTIONS, 8L);
            curl_multi_setopt(multi_, CURLMOPT_MAX_HOST_CONNECTIONS, 4L);
            curl_multi_setopt(multi_, CURLMOPT_MAXCONNECTS, 16L);
            curl_multi_setopt(multi_, CURLMOPT_PIPELINING, CURLPIPE_MULTIPLEX);
        }
        {
            std::lock_guard<std::mutex> glk(wakeup_gate_->mu);
            wakeup_gate_->multi = multi_;
        }

        std::weak_ptr<WakeupGate> weak_gate = wakeup_gate_;
        traffic_listener_id_ = traffic_ctrl_.addEventListener([weak_gate]() {
            if (auto g = weak_gate.lock()) {
                std::lock_guard<std::mutex> glk(g->mu);
                if (g->multi) {
                    curl_multi_wakeup(g->multi);
                }
            }
        });

        reactor_thread_ = std::thread(&Impl::reactorLoop, this);
    }

    ~Impl() {
        shutdown();
    }

    void wakeReactor() noexcept {
        std::lock_guard<std::mutex> glk(wakeup_gate_->mu);
        if (wakeup_gate_->multi) {
            curl_multi_wakeup(wakeup_gate_->multi);
        }
    }

    uint64_t submit(AsyncTransferRequest request) {
        if (request.url.empty() ||
            (request.range_offset >= 0 && request.range_length == 0)) {
            return 0;
        }

        auto entry = std::make_shared<TransferEntry>();
        entry->req = std::move(request);
        entry->url_copy = entry->req.url;
        if (entry->req.range_offset >= 0 && entry->req.range_length > 0) {
            const int64_t end_byte =
                entry->req.range_offset + static_cast<int64_t>(entry->req.range_length) - 1;
            char range_buf[64];
            std::snprintf(range_buf, sizeof(range_buf), "%lld-%lld",
                          static_cast<long long>(entry->req.range_offset),
                          static_cast<long long>(end_byte));
            entry->range_header = range_buf;
        }

        uint64_t assigned_id = 0;
        {
            std::lock_guard<std::mutex> lock(mutex_);
            if (stopping_ || !multi_) {
                return 0;
            }
            assigned_id = next_transfer_id_++;
            entry->id = assigned_id;
            entry->sequence = next_seq_++;
            by_id_[assigned_id] = entry;
            pending_.push_back(entry);
        }
        wakeReactor();
        return assigned_id;
    }

    void cancel(uint64_t transfer_id) noexcept {
        if (transfer_id == 0) return;
        bool found = false;
        {
            std::lock_guard<std::mutex> lock(mutex_);
            auto it = by_id_.find(transfer_id);
            if (it != by_id_.end() && it->second) {
                it->second->canceled.store(true, std::memory_order_release);
                found = true;
            }
        }
        if (found) {
            wakeReactor();
        }
    }

    void shutdown() noexcept {
        std::thread to_join;
        {
            std::lock_guard<std::mutex> lock(mutex_);
            if (joined_) {
                return;
            }
            stopping_ = true;
            for (auto& [id, entry] : by_id_) {
                (void)id;
                if (entry) {
                    entry->canceled.store(true, std::memory_order_release);
                }
            }
            to_join = std::move(reactor_thread_);
        }
        wakeReactor();
        if (to_join.joinable()) {
            to_join.join();
        }
        if (traffic_listener_id_ > 0) {
            traffic_ctrl_.removeEventListener(traffic_listener_id_);
            traffic_listener_id_ = 0;
        }
        {
            std::lock_guard<std::mutex> glk(wakeup_gate_->mu);
            wakeup_gate_->multi = nullptr;
        }
        if (multi_) {
            curl_multi_cleanup(multi_);
            multi_ = nullptr;
        }
        {
            std::lock_guard<std::mutex> lock(mutex_);
            joined_ = true;
        }
    }

    [[nodiscard]] size_t pendingCount() const noexcept {
        std::lock_guard<std::mutex> lock(mutex_);
        return pending_.size();
    }

    [[nodiscard]] size_t activeCount() const noexcept {
        std::lock_guard<std::mutex> lock(mutex_);
        return active_count_;
    }

private:
    static int multiXferInfoCallback(void* clientp,
                                     curl_off_t /*dltotal*/,
                                     curl_off_t /*dlnow*/,
                                     curl_off_t /*ultotal*/,
                                     curl_off_t /*ulnow*/) {
        const auto* entry = static_cast<const TransferEntry*>(clientp);
        if (entry && entry->isCanceledNow()) {
            return 1;
        }
        return 0;
    }

    static size_t multiWriteCallback(char* ptr, size_t size, size_t nmemb, void* userdata) {
        const size_t total = size * nmemb;
        auto* entry = static_cast<TransferEntry*>(userdata);
        if (!entry) return total;

        if (entry->isCanceledNow()) {
            entry->aborted_by_caller = true;
            return 0;
        }
        if (total == 0) return 0;

        long http_code = 0;
        curl_easy_getinfo(entry->easy, CURLINFO_RESPONSE_CODE, &http_code);
        const auto* u8 = reinterpret_cast<const uint8_t*>(ptr);

        // Full-stream download mode (e.g., HeadFileManager)
        if (entry->req.range_offset < 0) {
            if (http_code < 200 || http_code >= 300) {
                return total;
            }
            const int64_t expected_total = entry->parsed_headers.content_length;
            if (entry->req.on_chunk) {
                if (!entry->req.on_chunk(u8, total, expected_total)) {
                    entry->aborted_by_caller = true;
                    return 0;
                }
            }
            entry->bytes_delivered += static_cast<int64_t>(total);
            return total;
        }

        // Byte-range stream mode (e.g., HttpRangeStreamCache)
        if (http_code == 206) {
            const int64_t total_size = entry->parsed_headers.content_range_total;
            if (entry->req.on_chunk) {
                if (!entry->req.on_chunk(u8, total, total_size)) {
                    entry->aborted_by_caller = true;
                    return 0;
                }
            }
            entry->bytes_delivered += static_cast<int64_t>(total);
            return total;
        }

        if (http_code == 200) {
            const int64_t total_size = entry->parsed_headers.content_length;
            const int64_t chunk_start = entry->raw_stream_pos;
            const int64_t chunk_end = chunk_start + static_cast<int64_t>(total);
            entry->raw_stream_pos = chunk_end;

            const int64_t req_start = entry->req.range_offset;
            const int64_t req_end = req_start + static_cast<int64_t>(entry->req.range_length);
            const int64_t overlap_start = std::max(chunk_start, req_start);
            const int64_t overlap_end = std::min(chunk_end, req_end);

            if (overlap_end > overlap_start) {
                const size_t slice_off = static_cast<size_t>(overlap_start - chunk_start);
                const size_t slice_len = static_cast<size_t>(overlap_end - overlap_start);
                if (entry->req.on_chunk) {
                    if (!entry->req.on_chunk(u8 + slice_off, slice_len, total_size)) {
                        entry->aborted_by_caller = true;
                        return 0;
                    }
                }
                entry->bytes_delivered += static_cast<int64_t>(slice_len);
            }
            if (chunk_end >= req_end) {
                entry->completed_full_200_slice = true;
                return 0;
            }
            return total;
        }

        return total;
    }

    static AsyncTransferResult makeSimpleResult(
        uint64_t id,
        AsyncTransferErrorKind kind,
        std::string msg = {}) {
        AsyncTransferResult res;
        res.transfer_id = id;
        res.error_kind = kind;
        res.error_message = std::move(msg);
        return res;
    }

    static void fireCompletions(std::vector<PendingCompletion>& completions) noexcept {
        for (auto& item : completions) {
            if (item.entry && !item.entry->completed.exchange(true, std::memory_order_acq_rel)) {
                if (item.entry->req.on_complete) {
                    item.entry->req.on_complete(item.result);
                }
            }
        }
        completions.clear();
    }

    void teardownEasyHandle(TransferEntry& entry, bool reusable) noexcept {
        if (entry.easy) {
            if (multi_) {
                curl_multi_remove_handle(multi_, entry.easy);
            }
            CurlEnvironment::instance().releaseHandle(entry.easy, reusable);
            entry.easy = nullptr;
        }
        if (entry.header_list) {
            curl_slist_free_all(entry.header_list);
            entry.header_list = nullptr;
        }
    }

    bool attachAndStartEasy(const std::shared_ptr<TransferEntry>& entry,
                            TrafficPermit permit,
                            std::vector<PendingCompletion>& completions) {
        CURL* easy = CurlEnvironment::instance().acquireHandle();
        if (!easy) {
            permit.complete(TransferOutcome::TransportFailure);
            {
                std::lock_guard<std::mutex> lock(mutex_);
                by_id_.erase(entry->id);
            }
            completions.push_back(PendingCompletion{
                entry,
                makeSimpleResult(entry->id, AsyncTransferErrorKind::NetworkError, "curl_easy_init failed"),
            });
            return false;
        }

        entry->easy = easy;
        entry->permit = std::move(permit);
        entry->parsed_headers = ParsedHeaders{};
        entry->raw_stream_pos = 0;
        entry->bytes_delivered = 0;
        entry->aborted_by_caller = false;
        entry->completed_full_200_slice = false;

        curl_easy_setopt(easy, CURLOPT_URL, entry->url_copy.c_str());
        curl_easy_setopt(easy, CURLOPT_PIPEWAIT,
                         entry->req.priority == CurlTransferPriority::BackgroundPrefetch ? 1L : 0L);
        curl_easy_setopt(easy, CURLOPT_FOLLOWLOCATION, entry->req.follow_redirects ? 1L : 0L);
        curl_easy_setopt(easy, CURLOPT_MAXREDIRS, entry->req.follow_redirects ? 8L : 0L);
        curl_easy_setopt(easy, CURLOPT_CONNECTTIMEOUT_MS,
                         static_cast<long>(std::max(1000, entry->req.connect_timeout_ms)));
        curl_easy_setopt(easy, CURLOPT_TIMEOUT_MS,
                         static_cast<long>(std::max(2000, entry->req.connect_timeout_ms + entry->req.read_timeout_ms)));
        if (entry->req.low_speed_limit_bytes > 0 && entry->req.low_speed_time_sec > 0) {
            curl_easy_setopt(easy, CURLOPT_LOW_SPEED_LIMIT, entry->req.low_speed_limit_bytes);
            curl_easy_setopt(easy, CURLOPT_LOW_SPEED_TIME, entry->req.low_speed_time_sec);
        }
        if (!entry->range_header.empty()) {
            curl_easy_setopt(easy, CURLOPT_RANGE, entry->range_header.c_str());
        }

        struct curl_slist* hlist = nullptr;
        hlist = curl_slist_append(hlist, "Accept-Encoding: identity");
        for (const auto& kv : entry->req.headers) {
            if (!equalsIgnoreCasePrefix(kv.first.c_str(), kv.first.size(), "accept-encoding") &&
                (entry->range_header.empty() ||
                 !equalsIgnoreCasePrefix(kv.first.c_str(), kv.first.size(), "range"))) {
                const std::string line = kv.first + ": " + kv.second;
                hlist = curl_slist_append(hlist, line.c_str());
            }
        }
        entry->header_list = hlist;
        if (hlist) {
            curl_easy_setopt(easy, CURLOPT_HTTPHEADER, hlist);
        }

        curl_easy_setopt(easy, CURLOPT_HEADERFUNCTION, &headerCollectorCallback);
        curl_easy_setopt(easy, CURLOPT_HEADERDATA, &entry->parsed_headers);
        curl_easy_setopt(easy, CURLOPT_WRITEFUNCTION, &Impl::multiWriteCallback);
        curl_easy_setopt(easy, CURLOPT_WRITEDATA, entry.get());
        curl_easy_setopt(easy, CURLOPT_NOPROGRESS, 0L);
        curl_easy_setopt(easy, CURLOPT_XFERINFOFUNCTION, &Impl::multiXferInfoCallback);
        curl_easy_setopt(easy, CURLOPT_XFERINFODATA, entry.get());

        const CURLMcode mc = curl_multi_add_handle(multi_, easy);
        if (mc != CURLM_OK) {
            entry->easy = nullptr;
            CurlEnvironment::instance().releaseHandle(easy, false);
            if (entry->header_list) {
                curl_slist_free_all(entry->header_list);
                entry->header_list = nullptr;
            }
            entry->permit.complete(TransferOutcome::TransportFailure);
            {
                std::lock_guard<std::mutex> lock(mutex_);
                by_id_.erase(entry->id);
            }
            completions.push_back(PendingCompletion{
                entry,
                makeSimpleResult(entry->id, AsyncTransferErrorKind::NetworkError, curl_multi_strerror(mc)),
            });
            return false;
        }

        active_by_easy_[easy] = entry;
        {
            std::lock_guard<std::mutex> lock(mutex_);
            active_count_ = active_by_easy_.size();
        }
        return true;
    }

    void classifyCompletedTransfer(const std::shared_ptr<TransferEntry>& entry,
                                   CURLcode rc,
                                   AsyncTransferResult& out_res,
                                   TransferOutcome& out_outcome) const {
        out_res.transfer_id = entry->id;
        out_res.curl_code = static_cast<int32_t>(rc);
        out_res.bytes_delivered = entry->bytes_delivered;
        out_res.retry_after_ms = entry->parsed_headers.retry_after_ms;

        long status_code = 0;
        if (entry->easy) {
            curl_easy_getinfo(entry->easy, CURLINFO_RESPONSE_CODE, &status_code);
            char* eff_url = nullptr;
            if (curl_easy_getinfo(entry->easy, CURLINFO_EFFECTIVE_URL, &eff_url) == CURLE_OK &&
                eff_url) {
                out_res.effective_url = eff_url;
            }
        }
        out_res.http_status = static_cast<int32_t>(status_code);

        if (entry->req.range_offset >= 0) {
            out_res.total_resource_size = (status_code == 200 && entry->parsed_headers.content_length >= 0)
                ? entry->parsed_headers.content_length
                : entry->parsed_headers.content_range_total;
        } else {
            out_res.total_resource_size = entry->parsed_headers.content_length;
        }

        if (entry->aborted_by_caller || entry->isCanceledNow()) {
            out_res.error_kind = AsyncTransferErrorKind::Canceled;
            out_res.error_message = "Transfer canceled";
            out_outcome = TransferOutcome::Canceled;
            return;
        }

        if (entry->req.range_offset >= 0 && status_code == 200 && entry->completed_full_200_slice) {
            out_res.error_kind = AsyncTransferErrorKind::None;
            out_outcome = TransferOutcome::Success;
            return;
        }

        if (rc != CURLE_OK) {
            if (rc == CURLE_ABORTED_BY_CALLBACK) {
                out_res.error_kind = AsyncTransferErrorKind::Canceled;
                out_res.error_message = "Transfer aborted";
                out_outcome = TransferOutcome::Canceled;
                return;
            }
            if (isCurlTlsError(rc)) {
                out_res.error_kind = AsyncTransferErrorKind::TlsError;
                out_res.error_message = curl_easy_strerror(rc);
                out_outcome = TransferOutcome::TransportFailure;
                return;
            }
            if (rc == CURLE_OPERATION_TIMEDOUT) {
                out_res.error_kind = AsyncTransferErrorKind::Timeout;
                out_res.error_message = curl_easy_strerror(rc);
                out_outcome = TransferOutcome::TimedOut;
                return;
            }
            if (!NativeHttpClient::hasActiveNetworkRoute()) {
                out_res.error_kind = AsyncTransferErrorKind::Offline;
                out_res.error_message = "No active network route";
                out_outcome = TransferOutcome::TransportFailure;
                return;
            }
            out_res.error_kind = AsyncTransferErrorKind::NetworkError;
            out_res.error_message = curl_easy_strerror(rc);
            out_outcome = TransferOutcome::TransportFailure;
            return;
        }

        if (entry->req.range_offset >= 0) {
            if (status_code == 206 || status_code == 200) {
                out_res.error_kind = AsyncTransferErrorKind::None;
                out_outcome = TransferOutcome::Success;
                return;
            }
            if (status_code == 416) {
                if (entry->parsed_headers.content_range_total >= 0 &&
                    entry->req.range_offset >= entry->parsed_headers.content_range_total) {
                    out_res.error_kind = AsyncTransferErrorKind::None;
                    out_outcome = TransferOutcome::Success;
                    return;
                }
                out_res.error_kind = AsyncTransferErrorKind::HttpError;
                out_res.error_message = "HTTP 416 Range Not Satisfiable";
                out_outcome = TransferOutcome::Success;
                return;
            }
        } else {
            if (status_code >= 200 && status_code < 300) {
                out_res.error_kind = AsyncTransferErrorKind::None;
                out_outcome = TransferOutcome::Success;
                return;
            }
        }

        if (status_code == 401 || status_code == 403 || status_code == 404 || status_code == 410) {
            out_res.error_kind = AsyncTransferErrorKind::ExpiredOrForbidden;
            out_res.error_message = "HTTP " + std::to_string(status_code);
            out_outcome = TransferOutcome::Success;
            return;
        }
        if (status_code == 429) {
            out_res.error_kind = AsyncTransferErrorKind::RateLimited;
            out_res.error_message = "HTTP 429 Too Many Requests";
            out_outcome = TransferOutcome::Success;
            return;
        }
        out_res.error_kind = AsyncTransferErrorKind::HttpError;
        out_res.error_message = "HTTP " + std::to_string(status_code);
        out_outcome = TransferOutcome::Success;
    }

    void reactorLoop() {
        while (true) {
            std::vector<PendingCompletion> completions;
            bool stopping_now = false;

            // 1. Abort any active transfers that have been canceled or whose predicate fired.
            {
                std::lock_guard<std::mutex> lock(mutex_);
                stopping_now = stopping_;
            }

            std::vector<CURL*> canceled_easies;
            for (const auto& [easy, entry] : active_by_easy_) {
                if (stopping_now || !entry || entry->isCanceledNow()) {
                    canceled_easies.push_back(easy);
                }
            }
            if (!canceled_easies.empty()) {
                for (CURL* easy : canceled_easies) {
                    auto it = active_by_easy_.find(easy);
                    if (it == active_by_easy_.end()) continue;
                    auto entry = std::move(it->second);
                    active_by_easy_.erase(it);
                    teardownEasyHandle(*entry, /*reusable=*/true);
                    entry->permit.complete(TransferOutcome::Canceled);
                    {
                        std::lock_guard<std::mutex> lock(mutex_);
                        by_id_.erase(entry->id);
                        active_count_ = active_by_easy_.size();
                    }
                    completions.push_back(PendingCompletion{
                        entry,
                        makeSimpleResult(entry->id, AsyncTransferErrorKind::Canceled, "Canceled"),
                    });
                }
            }

            // 2. If shutting down, cancel all pending transfers and exit cleanly.
            if (stopping_now) {
                {
                    std::lock_guard<std::mutex> lock(mutex_);
                    for (auto& entry : pending_) {
                        if (entry) {
                            by_id_.erase(entry->id);
                            completions.push_back(PendingCompletion{
                                entry,
                                makeSimpleResult(entry->id, AsyncTransferErrorKind::Canceled, "Reactor shutdown"),
                            });
                        }
                    }
                    pending_.clear();
                }
                fireCompletions(completions);
                return;
            }

            // 3. Evaluate cancel predicates unlocked, then extract canceled and ready entries under lock.
            std::vector<std::shared_ptr<TransferEntry>> pending_snapshot;
            {
                std::lock_guard<std::mutex> lock(mutex_);
                pending_snapshot = pending_;
            }
            for (const auto& entry : pending_snapshot) {
                if (entry && entry->req.cancel_pred && entry->req.cancel_pred()) {
                    entry->canceled.store(true, std::memory_order_release);
                }
            }

            const auto now = std::chrono::steady_clock::now();
            std::vector<std::shared_ptr<TransferEntry>> ready_candidates;
            {
                std::lock_guard<std::mutex> lock(mutex_);
                std::sort(pending_.begin(), pending_.end(),
                          [](const std::shared_ptr<TransferEntry>& a,
                             const std::shared_ptr<TransferEntry>& b) {
                              if (static_cast<uint8_t>(a->req.priority) !=
                                  static_cast<uint8_t>(b->req.priority)) {
                                  return static_cast<uint8_t>(a->req.priority) <
                                         static_cast<uint8_t>(b->req.priority);
                              }
                              return a->sequence < b->sequence;
                          });

                std::vector<std::shared_ptr<TransferEntry>> still_pending;
                still_pending.reserve(pending_.size());
                for (auto& entry : pending_) {
                    if (!entry || entry->canceled.load(std::memory_order_acquire)) {
                        if (entry) {
                            by_id_.erase(entry->id);
                            completions.push_back(PendingCompletion{
                                entry,
                                makeSimpleResult(entry->id, AsyncTransferErrorKind::Canceled, "Canceled"),
                            });
                        }
                        continue;
                    }
                    if (entry->req.ready_at <= now && ready_candidates.size() < 8U) {
                        ready_candidates.push_back(std::move(entry));
                    } else {
                        still_pending.push_back(std::move(entry));
                    }
                }
                pending_ = std::move(still_pending);
            }

            bool promotion_blocked = false;
            std::vector<std::shared_ptr<TransferEntry>> requeue;
            for (size_t i = 0; i < ready_candidates.size(); ++i) {
                auto& entry = ready_candidates[i];
                if (entry->isCanceledNow()) {
                    {
                        std::lock_guard<std::mutex> lock(mutex_);
                        by_id_.erase(entry->id);
                    }
                    completions.push_back(PendingCompletion{
                        entry,
                        makeSimpleResult(entry->id, AsyncTransferErrorKind::Canceled, "Canceled"),
                    });
                    continue;
                }

                TrafficPermit permit = traffic_ctrl_.tryAcquirePermit(
                    entry->req.traffic_priority,
                    entry->req.offline_policy,
                    entry->req.traffic_tag);

                if (!permit) {
                    if (!traffic_ctrl_.isOnline() &&
                        entry->req.offline_policy == OfflinePolicy::FailFastOffline) {
                        {
                            std::lock_guard<std::mutex> lock(mutex_);
                            by_id_.erase(entry->id);
                        }
                        completions.push_back(PendingCompletion{
                            entry,
                            makeSimpleResult(entry->id, AsyncTransferErrorKind::Offline, "Offline"),
                        });
                        continue;
                    }
                    promotion_blocked = true;
                    requeue.push_back(std::move(entry));
                    continue;
                }

                (void)attachAndStartEasy(entry, std::move(permit), completions);
            }

            if (!requeue.empty()) {
                std::lock_guard<std::mutex> lock(mutex_);
                for (auto& entry : requeue) {
                    pending_.push_back(std::move(entry));
                }
            }

            fireCompletions(completions);

            // 4. Drive libcurl multi state machine and harvest completed transfers.
            if (!multi_) {
                return;
            }
            int still_running = 0;
            curl_multi_perform(multi_, &still_running);

            int msgs_left = 0;
            while (CURLMsg* msg = curl_multi_info_read(multi_, &msgs_left)) {
                if (msg->msg != CURLMSG_DONE) continue;
                CURL* easy = msg->easy_handle;
                const CURLcode rc = msg->data.result;
                auto it = active_by_easy_.find(easy);
                if (it == active_by_easy_.end()) {
                    curl_multi_remove_handle(multi_, easy);
                    continue;
                }

                auto entry = std::move(it->second);
                active_by_easy_.erase(it);

                AsyncTransferResult res;
                TransferOutcome outcome = TransferOutcome::TransportFailure;
                classifyCompletedTransfer(entry, rc, res, outcome);

                teardownEasyHandle(*entry, /*reusable=*/true);
                entry->permit.complete(outcome);
                {
                    std::lock_guard<std::mutex> lock(mutex_);
                    by_id_.erase(entry->id);
                    active_count_ = active_by_easy_.size();
                }
                completions.push_back(PendingCompletion{std::move(entry), std::move(res)});
            }

            const bool freed_slots = !completions.empty();
            fireCompletions(completions);

            // Re-loop immediately if a slot just freed and unblocked pending transfers are waiting.
            bool has_immediate_work = false;
            int64_t next_delay_ms = -1;
            {
                std::lock_guard<std::mutex> lock(mutex_);
                if (stopping_) {
                    continue;
                }
                const auto check_now = std::chrono::steady_clock::now();
                for (const auto& entry : pending_) {
                    if (!entry) continue;
                    if (entry->isCanceledNow()) {
                        has_immediate_work = true;
                        break;
                    }
                    if (entry->req.ready_at <= check_now) {
                        if (!promotion_blocked || freed_slots) {
                            has_immediate_work = true;
                            break;
                        }
                    } else {
                        const int64_t delta_ms = std::chrono::duration_cast<std::chrono::milliseconds>(
                            entry->req.ready_at - check_now).count();
                        if (next_delay_ms < 0 || delta_ms < next_delay_ms) {
                            next_delay_ms = std::max<int64_t>(1, delta_ms);
                        }
                    }
                }
            }
            if (has_immediate_work) {
                continue;
            }

            long curl_timeout_ms = -1;
            curl_multi_timeout(multi_, &curl_timeout_ms);

            int poll_timeout_ms = active_by_easy_.empty() ? 60000 : 1000;
            if (curl_timeout_ms >= 0) {
                poll_timeout_ms = static_cast<int>(std::min<long>(curl_timeout_ms, 5000));
            }
            if (next_delay_ms >= 0 && next_delay_ms < poll_timeout_ms) {
                poll_timeout_ms = static_cast<int>(next_delay_ms);
            }

            int numfds = 0;
            (void)curl_multi_poll(multi_, nullptr, 0, poll_timeout_ms, &numfds);
        }
    }

    NativeTrafficController& traffic_ctrl_;
    int32_t traffic_listener_id_{0};
    std::shared_ptr<WakeupGate> wakeup_gate_;
    CURLM* multi_{nullptr};

    mutable std::mutex mutex_;
    bool stopping_{false};
    bool joined_{false};
    uint64_t next_transfer_id_{1};
    uint64_t next_seq_{1};
    std::vector<std::shared_ptr<TransferEntry>> pending_;
    std::unordered_map<uint64_t, std::shared_ptr<TransferEntry>> by_id_;
    size_t active_count_{0};

    // Reactor-thread-only map
    std::unordered_map<CURL*, std::shared_ptr<TransferEntry>> active_by_easy_;
    std::thread reactor_thread_;
};

CurlMultiReactor::CurlMultiReactor(NativeTrafficController& traffic_ctrl)
    : impl_(std::make_unique<Impl>(traffic_ctrl)) {}

CurlMultiReactor::~CurlMultiReactor() {
    shutdown();
}

uint64_t CurlMultiReactor::submit(AsyncTransferRequest request) {
    return impl_ ? impl_->submit(std::move(request)) : 0;
}

void CurlMultiReactor::cancel(uint64_t transfer_id) noexcept {
    if (impl_) {
        impl_->cancel(transfer_id);
    }
}

void CurlMultiReactor::shutdown() noexcept {
    if (impl_) {
        impl_->shutdown();
    }
}

size_t CurlMultiReactor::pendingCount() const noexcept {
    return impl_ ? impl_->pendingCount() : 0;
}

size_t CurlMultiReactor::activeCount() const noexcept {
    return impl_ ? impl_->activeCount() : 0;
}

// ===========================================================================
// NativeHttpClient implementation
// ===========================================================================

NativeHttpClient::NativeHttpClient(AuthSessionStore& auth_store)
    : auth_store_(auth_store) {
    (void)CurlEnvironment::instance();
}

NativeHttpClient& NativeHttpClient::defaultInstance() {
    static NativeHttpClient instance(AuthSessionStore::instance());
    return instance;
}

CurlMultiReactor& NativeHttpClient::asyncReactor() const {
    return CurlEnvironment::instance().asyncReactor();
}

SharedPriorityPool& NativeHttpClient::priorityPool() const {
    return CurlEnvironment::instance().priorityPool();
}

void NativeHttpClient::warmUpConnections() const {
    if (!hasActiveNetworkRoute()) {
        return;
    }
    static constexpr const char* kWarmupHosts[] = {
        "https://heads-fa.spotify.com/",
        "https://spclient.wg.spotify.com/",
        "https://gae2-spclient.spotify.com/",
    };
    auto& pool = priorityPool();
    for (const char* url : kWarmupHosts) {
        std::string target(url);
        pool.submit(CurlTransferPriority::BackgroundPrefetch, [target = std::move(target)]() {
            if (!hasActiveNetworkRoute()) {
                return;
            }
            CurlEasyGuard easy;
            if (!easy.handle) {
                return;
            }
            curl_easy_setopt(easy.handle, CURLOPT_URL, target.c_str());
            curl_easy_setopt(easy.handle, CURLOPT_NOBODY, 1L);
            curl_easy_setopt(easy.handle, CURLOPT_CONNECTTIMEOUT_MS, 2000L);
            curl_easy_setopt(easy.handle, CURLOPT_TIMEOUT_MS, 2500L);
            curl_easy_setopt(easy.handle, CURLOPT_FOLLOWLOCATION, 0L);
            const CURLcode rc = curl_easy_perform(easy.handle);
            easy.reusable = (rc == CURLE_OK);
        });
    }
}

std::string NativeHttpClient::defaultUserAgent(PlatformHeaderPolicy policy) const {
    const ClientHeaderProfile profile = auth_store_.client_profile();
    if (policy == PlatformHeaderPolicy::AndroidApp) {
        return (profile.send_origin_headers || profile.user_agent.empty())
            ? std::string(kAndroidUserAgent)
            : profile.user_agent;
    }
    return profile.user_agent.empty() ? std::string(kWebPlayerUserAgent) : profile.user_agent;
}

const std::string& NativeHttpClient::caPemBundle() noexcept {
    return CurlEnvironment::instance().caPemBundle();
}

const char* NativeHttpClient::fallbackCaDir() noexcept {
    return CurlEnvironment::instance().fallbackCaDir();
}

std::string NativeHttpClient::normalizeSpDcValue(std::string_view raw_sp_dc) {
    std::string_view sv = trimAsciiWhitespaceView(raw_sp_dc);
    while (ascii_istarts_with(sv, "cookie:")) {
        sv = trimAsciiWhitespaceView(sv.substr(7));
    }
    while (ascii_istarts_with(sv, "sp_dc=")) {
        sv = trimAsciiWhitespaceView(sv.substr(6));
    }
    const size_t semi = sv.find(';');
    if (semi != std::string_view::npos) {
        sv = trimAsciiWhitespaceView(sv.substr(0, semi));
    }
    while (ascii_istarts_with(sv, "sp_dc=")) {
        sv = trimAsciiWhitespaceView(sv.substr(6));
    }
    return std::string(sv);
}

bool NativeHttpClient::isClientTokenErrorHeader(std::string_view header_value) noexcept {
    const std::string_view trimmed = trimAsciiWhitespaceView(header_value);
    if (trimmed.empty()) {
        return false;
    }
    return containsIgnoreCaseAscii(trimmed, "EXPIRED_CLIENTTOKEN") ||
           containsIgnoreCaseAscii(trimmed, "INVALID_CLIENTTOKEN") ||
           containsIgnoreCaseAscii(trimmed, "MISSING_CLIENTTOKEN") ||
           containsIgnoreCaseAscii(trimmed, "UNSUPPORTED_CLIENT");
}

bool NativeHttpClient::hasActiveNetworkRoute() noexcept {
    // Synchronous in-kernel FIB routing table lookup via UDP connect().
    // Calling connect() on a SOCK_DGRAM socket performs zero network I/O and sends zero packets;
    // the kernel immediately checks whether a non-loopback outgoing route exists (~3 microseconds).
    const int fd4 = ::socket(AF_INET, SOCK_DGRAM | SOCK_CLOEXEC, 0);
    if (fd4 >= 0) {
        struct sockaddr_in addr4{};
        addr4.sin_family = AF_INET;
        addr4.sin_port = htons(53);
        addr4.sin_addr.s_addr = htonl(0x08080808U);  // 8.8.8.8
        const int rc = ::connect(fd4, reinterpret_cast<const struct sockaddr*>(&addr4), sizeof(addr4));
        ::close(fd4);
        if (rc == 0) {
            return true;
        }
    }

    const int fd6 = ::socket(AF_INET6, SOCK_DGRAM | SOCK_CLOEXEC, 0);
    if (fd6 >= 0) {
        struct sockaddr_in6 addr6{};
        addr6.sin6_family = AF_INET6;
        addr6.sin6_port = htons(53);
        // 2001:4860:4860::8888 (IPv6 route check for IPv6-only cellular networks)
        static constexpr uint8_t kDns6[16] = {
            0x20, 0x01, 0x48, 0x60, 0x48, 0x60, 0x00, 0x00,
            0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x88, 0x88
        };
        std::memcpy(addr6.sin6_addr.s6_addr, kDns6, sizeof(kDns6));
        const int rc = ::connect(fd6, reinterpret_cast<const struct sockaddr*>(&addr6), sizeof(addr6));
        ::close(fd6);
        if (rc == 0) {
            return true;
        }
    }

    return false;
}

HttpResponse NativeHttpClient::get(
    const std::string& url,
    const std::vector<std::pair<std::string, std::string>>& extra_headers,
    int connect_timeout_ms,
    int read_timeout_ms,
    bool include_spotify_auth,
    const CancelPredicate& cancel_pred,
    bool include_cookie) const {
    HttpRequestOptions opts;
    opts.connect_timeout_ms = connect_timeout_ms;
    opts.read_timeout_ms = read_timeout_ms;
    opts.include_spotify_auth = include_spotify_auth;
    opts.include_cookie = include_cookie;
    opts.cancel_pred = cancel_pred;
    return get(url, extra_headers, opts);
}

HttpResponse NativeHttpClient::get(
    const std::string& url,
    const std::vector<std::pair<std::string, std::string>>& extra_headers,
    const HttpRequestOptions& options) const {
    return executeWithAuthRetry("GET", url, extra_headers, nullptr, options);
}

HttpResponse NativeHttpClient::post(
    const std::string& url,
    const std::vector<uint8_t>& body,
    const std::string& content_type,
    const std::vector<std::pair<std::string, std::string>>& extra_headers,
    int connect_timeout_ms,
    int read_timeout_ms,
    bool include_spotify_auth,
    const CancelPredicate& cancel_pred,
    bool include_cookie) const {
    HttpRequestOptions opts;
    opts.connect_timeout_ms = connect_timeout_ms;
    opts.read_timeout_ms = read_timeout_ms;
    opts.include_spotify_auth = include_spotify_auth;
    opts.include_cookie = include_cookie;
    opts.cancel_pred = cancel_pred;
    return post(url, body, content_type, extra_headers, opts);
}

HttpResponse NativeHttpClient::post(
    const std::string& url,
    const std::vector<uint8_t>& body,
    const std::string& content_type,
    const std::vector<std::pair<std::string, std::string>>& extra_headers,
    const HttpRequestOptions& options) const {
    std::vector<std::pair<std::string, std::string>> merged = extra_headers;
    if (!content_type.empty() && !hasHeaderCaseInsensitive(merged, "Content-Type")) {
        merged.emplace_back("Content-Type", content_type);
    }
    return executeWithAuthRetry("POST", url, merged, &body, options);
}

HttpResponse NativeHttpClient::put(
    const std::string& url,
    const std::vector<uint8_t>& body,
    const std::string& content_type,
    const std::vector<std::pair<std::string, std::string>>& extra_headers,
    int connect_timeout_ms,
    int read_timeout_ms,
    bool include_spotify_auth,
    const CancelPredicate& cancel_pred,
    bool include_cookie) const {
    HttpRequestOptions opts;
    opts.connect_timeout_ms = connect_timeout_ms;
    opts.read_timeout_ms = read_timeout_ms;
    opts.include_spotify_auth = include_spotify_auth;
    opts.include_cookie = include_cookie;
    opts.cancel_pred = cancel_pred;
    return put(url, body, content_type, extra_headers, opts);
}

HttpResponse NativeHttpClient::put(
    const std::string& url,
    const std::vector<uint8_t>& body,
    const std::string& content_type,
    const std::vector<std::pair<std::string, std::string>>& extra_headers,
    const HttpRequestOptions& options) const {
    std::vector<std::pair<std::string, std::string>> merged = extra_headers;
    if (!content_type.empty() && !hasHeaderCaseInsensitive(merged, "Content-Type")) {
        merged.emplace_back("Content-Type", content_type);
    }
    return executeWithAuthRetry("PUT", url, merged, &body, options);
}

HttpResponse NativeHttpClient::del(
    const std::string& url,
    const std::vector<std::pair<std::string, std::string>>& extra_headers,
    int connect_timeout_ms,
    int read_timeout_ms,
    bool include_spotify_auth,
    const CancelPredicate& cancel_pred,
    bool include_cookie) const {
    HttpRequestOptions opts;
    opts.connect_timeout_ms = connect_timeout_ms;
    opts.read_timeout_ms = read_timeout_ms;
    opts.include_spotify_auth = include_spotify_auth;
    opts.include_cookie = include_cookie;
    opts.cancel_pred = cancel_pred;
    return del(url, extra_headers, opts);
}

HttpResponse NativeHttpClient::del(
    const std::string& url,
    const std::vector<std::pair<std::string, std::string>>& extra_headers,
    const HttpRequestOptions& options) const {
    return executeWithAuthRetry("DELETE", url, extra_headers, nullptr, options);
}

HttpResponse NativeHttpClient::executeWithAuthRetry(
    const std::string& method,
    const std::string& url,
    const std::vector<std::pair<std::string, std::string>>& extra_headers,
    const std::vector<uint8_t>* body,
    const HttpRequestOptions& options) const {
    for (int attempt = 0; attempt < 2; ++attempt) {
        if (options.cancel_pred && options.cancel_pred()) {
            return HttpResponse{};
        }
        if (!hasActiveNetworkRoute()) {
            const std::string safe_url = sanitize_url_for_log(url);
            NET_LOGW("%s %s aborted: no active network route", method.c_str(), safe_url.c_str());
            HttpResponse offline;
            offline.error_message = "No active network route";
            return offline;
        }

        const AuthCredentials creds = auth_store_.snapshot();
        const ClientHeaderProfile profile = auth_store_.client_profile();
        std::vector<std::pair<std::string, std::string>> headers;
        headers.reserve(extra_headers.size() + 9);

        if (options.include_spotify_auth) {
            if (!creds.access_token.empty() &&
                !hasHeaderCaseInsensitive(extra_headers, "authorization")) {
                headers.emplace_back("Authorization", "Bearer " + creds.access_token);
            }
            if (!creds.client_token.empty() &&
                !hasHeaderCaseInsensitive(extra_headers, "client-token")) {
                headers.emplace_back("client-token", creds.client_token);
            }
            if (options.include_cookie && !creds.sp_dc.empty() &&
                !hasHeaderCaseInsensitive(extra_headers, "cookie")) {
                const std::string normalized_sp_dc = normalizeSpDcValue(creds.sp_dc);
                if (!normalized_sp_dc.empty()) {
                    headers.emplace_back("Cookie", "sp_dc=" + normalized_sp_dc);
                }
            }

            const bool force_android_headers =
                (options.platform_headers == PlatformHeaderPolicy::AndroidApp);
            if (!force_android_headers && profile.send_origin_headers) {
                if (!hasHeaderCaseInsensitive(extra_headers, "app-platform")) {
                    headers.emplace_back(
                        "app-platform",
                        profile.app_platform.empty() ? "WebPlayer" : profile.app_platform);
                }
                if (!hasHeaderCaseInsensitive(extra_headers, "spotify-app-version")) {
                    headers.emplace_back(
                        "spotify-app-version",
                        profile.app_version.empty() ? kWebPlayerAppVersion : profile.app_version);
                }
                if (!hasHeaderCaseInsensitive(extra_headers, "user-agent")) {
                    headers.emplace_back(
                        "User-Agent",
                        profile.user_agent.empty() ? kWebPlayerUserAgent : profile.user_agent);
                }
                if (!hasHeaderCaseInsensitive(extra_headers, "origin")) {
                    headers.emplace_back("Origin", "https://open.spotify.com");
                }
                if (!hasHeaderCaseInsensitive(extra_headers, "referer")) {
                    headers.emplace_back("Referer", "https://open.spotify.com/");
                }
            } else {
                const bool use_android_defaults =
                    force_android_headers && profile.send_origin_headers;
                if (!hasHeaderCaseInsensitive(extra_headers, "app-platform")) {
                    headers.emplace_back(
                        "App-Platform",
                        (use_android_defaults || profile.app_platform.empty())
                            ? kAndroidAppPlatform
                            : profile.app_platform);
                }
                if (!hasHeaderCaseInsensitive(extra_headers, "spotify-app-version")) {
                    headers.emplace_back(
                        "Spotify-App-Version",
                        (use_android_defaults || profile.app_version.empty())
                            ? kAndroidAppVersion
                            : profile.app_version);
                }
                if (!hasHeaderCaseInsensitive(extra_headers, "user-agent")) {
                    headers.emplace_back(
                        "User-Agent",
                        (use_android_defaults || profile.user_agent.empty())
                            ? kAndroidUserAgent
                            : profile.user_agent);
                }
            }

            if (!creds.accept_language.empty() &&
                !hasHeaderCaseInsensitive(extra_headers, "accept-language")) {
                headers.emplace_back("accept-language", creds.accept_language);
            }
        }

        for (const auto& kv : extra_headers) {
            headers.push_back(kv);
        }

        HttpResponse resp = executeOnce(
            method,
            url,
            headers,
            body,
            options.connect_timeout_ms,
            options.read_timeout_ms,
            options.cancel_pred,
            options.follow_redirects);

        if (options.cancel_pred && options.cancel_pred()) {
            return HttpResponse{};
        }

        if (options.include_spotify_auth && resp.transport_ok && attempt == 0) {
            const std::string client_token_err = resp.getHeader("client-token-error");
            if (isClientTokenErrorHeader(client_token_err)) {
                const std::string safe_url = sanitize_url_for_log(url);
                NET_LOGW("client-token-error (%s) on %s %s (status=%d); requesting kClientTokenError refresh",
                         client_token_err.c_str(),
                         method.c_str(),
                         safe_url.c_str(),
                         static_cast<int>(resp.status_code));
                if (auth_store_.requestTokenRefreshAndWait(
                        creds.generation,
                        AuthRefreshReason::kClientTokenError,
                        8000)) {
                    continue;
                }
            } else if (resp.status_code == 401) {
                const std::string safe_url = sanitize_url_for_log(url);
                NET_LOGW("HTTP 401 on %s %s; requesting kAccessToken401 refresh",
                         method.c_str(),
                         safe_url.c_str());
                if (auth_store_.requestTokenRefreshAndWait(
                        creds.generation,
                        AuthRefreshReason::kAccessToken401,
                        8000)) {
                    continue;
                }
            }
        }
        return resp;
    }

    return HttpResponse{};
}

HttpResponse NativeHttpClient::executeOnce(
    const std::string& method,
    const std::string& url,
    const std::vector<std::pair<std::string, std::string>>& headers,
    const std::vector<uint8_t>* body,
    int connect_timeout_ms,
    int read_timeout_ms,
    const CancelPredicate& cancel_pred,
    bool follow_redirects) const {
    HttpResponse out;
    if (url.empty() || (cancel_pred && cancel_pred()) || !hasActiveNetworkRoute()) return out;

    const auto start_tp = std::chrono::steady_clock::now();
    const std::string safe_url = sanitize_url_for_log(url);
    const size_t req_bytes = body ? body->size() : 0;

    CurlEasyGuard easy;
    if (!easy.handle) return out;

    CancelContext cancel_ctx{nullptr, cancel_pred ? &cancel_pred : nullptr};

    curl_easy_setopt(easy.handle, CURLOPT_URL, url.c_str());
    curl_easy_setopt(easy.handle, CURLOPT_FOLLOWLOCATION, follow_redirects ? 1L : 0L);
    curl_easy_setopt(easy.handle, CURLOPT_MAXREDIRS, follow_redirects ? 8L : 0L);
    curl_easy_setopt(easy.handle, CURLOPT_ACCEPT_ENCODING, "gzip, deflate");
    curl_easy_setopt(easy.handle, CURLOPT_CONNECTTIMEOUT_MS, static_cast<long>(std::max(1000, connect_timeout_ms)));
    curl_easy_setopt(easy.handle, CURLOPT_TIMEOUT_MS, static_cast<long>(std::max(2000, connect_timeout_ms + read_timeout_ms)));
    if (cancel_pred) {
        curl_easy_setopt(easy.handle, CURLOPT_NOPROGRESS, 0L);
        curl_easy_setopt(easy.handle, CURLOPT_XFERINFOFUNCTION, &cancelProgressCallback);
        curl_easy_setopt(easy.handle, CURLOPT_XFERINFODATA, &cancel_ctx);
    } else {
        curl_easy_setopt(easy.handle, CURLOPT_NOPROGRESS, 1L);
    }

    if (method == "POST") {
        curl_easy_setopt(easy.handle, CURLOPT_POST, 1L);
        if (body && !body->empty()) {
            curl_easy_setopt(easy.handle, CURLOPT_POSTFIELDS, body->data());
            curl_easy_setopt(easy.handle, CURLOPT_POSTFIELDSIZE_LARGE, static_cast<curl_off_t>(body->size()));
        } else {
            curl_easy_setopt(easy.handle, CURLOPT_POSTFIELDS, "");
            curl_easy_setopt(easy.handle, CURLOPT_POSTFIELDSIZE_LARGE, static_cast<curl_off_t>(0));
        }
    } else if (method == "PUT") {
        curl_easy_setopt(easy.handle, CURLOPT_CUSTOMREQUEST, "PUT");
        if (body && !body->empty()) {
            curl_easy_setopt(easy.handle, CURLOPT_POSTFIELDS, body->data());
            curl_easy_setopt(easy.handle, CURLOPT_POSTFIELDSIZE_LARGE, static_cast<curl_off_t>(body->size()));
        } else {
            curl_easy_setopt(easy.handle, CURLOPT_POSTFIELDS, "");
            curl_easy_setopt(easy.handle, CURLOPT_POSTFIELDSIZE_LARGE, static_cast<curl_off_t>(0));
        }
    } else if (method != "GET") {
        curl_easy_setopt(easy.handle, CURLOPT_CUSTOMREQUEST, method.c_str());
        if (body && !body->empty()) {
            curl_easy_setopt(easy.handle, CURLOPT_POSTFIELDS, body->data());
            curl_easy_setopt(easy.handle, CURLOPT_POSTFIELDSIZE_LARGE, static_cast<curl_off_t>(body->size()));
        }
    }

    CurlSlistGuard header_list;
    for (const auto& kv : headers) {
        if (!equalsIgnoreCasePrefix(kv.first.c_str(), kv.first.size(), "accept-encoding")) {
            header_list.append(kv.first + ": " + kv.second);
        }
    }
    if ((method == "POST" || method == "PUT") && !hasHeaderCaseInsensitive(headers, "expect")) {
        header_list.append("Expect:");
    }
    if (header_list.list) {
        curl_easy_setopt(easy.handle, CURLOPT_HTTPHEADER, header_list.list);
    }

    ParsedHeaders parsed_headers;
    VectorWriteContext write_ctx{&out.body, cancel_pred ? &cancel_ctx : nullptr, 0};
    curl_easy_setopt(easy.handle, CURLOPT_HEADERFUNCTION, &headerCollectorCallback);
    curl_easy_setopt(easy.handle, CURLOPT_HEADERDATA, &parsed_headers);
    curl_easy_setopt(easy.handle, CURLOPT_WRITEFUNCTION, &vectorWriteCallback);
    curl_easy_setopt(easy.handle, CURLOPT_WRITEDATA, &write_ctx);

    const CURLcode rc = curl_easy_perform(easy.handle);
    easy.reusable = true;
    const auto elapsed_ms = std::chrono::duration_cast<std::chrono::milliseconds>(
        std::chrono::steady_clock::now() - start_tp).count();

    if (rc != CURLE_OK) {
        out.curl_code = static_cast<int32_t>(rc);
        out.error_message = curl_easy_strerror(rc);
        NET_LOGW("%s %s -> transport_failed err=%s (%d) latency=%lldms req_bytes=%zu",
                 method.c_str(),
                 safe_url.c_str(),
                 curl_easy_strerror(rc),
                 static_cast<int>(rc),
                 static_cast<long long>(elapsed_ms),
                 req_bytes);
        out.body.clear();
        return out;
    }

    long status_code = 0;
    curl_easy_getinfo(easy.handle, CURLINFO_RESPONSE_CODE, &status_code);
    char* eff_url = nullptr;
    if (curl_easy_getinfo(easy.handle, CURLINFO_EFFECTIVE_URL, &eff_url) == CURLE_OK && eff_url) {
        out.effective_url = eff_url;
    }

    out.status_code = static_cast<int32_t>(status_code);
    out.content_length = parsed_headers.content_length;
    out.accepts_ranges = parsed_headers.accepts_ranges || (status_code == 206);
    out.headers = std::move(parsed_headers.headers);
    out.transport_ok = true;

    if (out.status_code >= 200 && out.status_code < 300) {
        NET_LOGI("%s %s -> status=%d latency=%lldms req_bytes=%zu resp_bytes=%zu",
                 method.c_str(),
                 safe_url.c_str(),
                 static_cast<int>(out.status_code),
                 static_cast<long long>(elapsed_ms),
                 req_bytes,
                 out.body.size());
    } else {
        const std::string ct_err = out.getHeader("client-token-error");
        const std::string grpc_st = out.getHeader("grpc-status");
        const std::string retry_after = out.getHeader("retry-after");
        NET_LOGW("%s %s -> status=%d retry_after=%s latency=%lldms req_bytes=%zu resp_bytes=%zu grpc=%s ct_err=%s",
                 method.c_str(),
                 safe_url.c_str(),
                 static_cast<int>(out.status_code),
                 retry_after.empty() ? "-" : retry_after.c_str(),
                 static_cast<long long>(elapsed_ms),
                 req_bytes,
                 out.body.size(),
                 grpc_st.empty() ? "-" : grpc_st.c_str(),
                 ct_err.empty() ? "-" : ct_err.c_str());
    }

    return out;
}

HttpRangeProbe NativeHttpClient::probeRangeLength(
    const std::string& url,
    const std::vector<std::pair<std::string, std::string>>& extra_headers,
    const std::atomic<bool>* cancel_flag,
    int connect_timeout_ms,
    int read_timeout_ms) const {
    HttpRangeProbe probe;
    if (url.empty()) return probe;
    CancelContext cancel_ctx{cancel_flag, nullptr};
    if (cancel_ctx.isCanceled()) {
        probe.canceled = true;
        return probe;
    }
    if (!hasActiveNetworkRoute()) {
        return probe;
    }

    CurlEasyGuard easy;
    if (!easy.handle) return probe;

    curl_easy_setopt(easy.handle, CURLOPT_URL, url.c_str());
    curl_easy_setopt(easy.handle, CURLOPT_FOLLOWLOCATION, 1L);
    curl_easy_setopt(easy.handle, CURLOPT_MAXREDIRS, 8L);
    curl_easy_setopt(easy.handle, CURLOPT_RANGE, "0-0");
    curl_easy_setopt(easy.handle, CURLOPT_CONNECTTIMEOUT_MS, static_cast<long>(std::max(1000, connect_timeout_ms)));
    curl_easy_setopt(easy.handle, CURLOPT_TIMEOUT_MS, static_cast<long>(std::max(2000, connect_timeout_ms + read_timeout_ms)));
    curl_easy_setopt(easy.handle, CURLOPT_LOW_SPEED_LIMIT, 1L);
    curl_easy_setopt(easy.handle, CURLOPT_LOW_SPEED_TIME, 10L);

    CurlSlistGuard header_list;
    header_list.append("Accept-Encoding: identity");
    if (!hasHeaderCaseInsensitive(extra_headers, "User-Agent")) {
        const ClientHeaderProfile profile = auth_store_.client_profile();
        header_list.append(
            std::string("User-Agent: ") +
            (profile.user_agent.empty() ? kWebPlayerUserAgent : profile.user_agent));
    }
    for (const auto& kv : extra_headers) {
        if (!equalsIgnoreCasePrefix(kv.first.c_str(), kv.first.size(), "accept-encoding") &&
            !equalsIgnoreCasePrefix(kv.first.c_str(), kv.first.size(), "range")) {
            header_list.append(kv.first + ": " + kv.second);
        }
    }
    curl_easy_setopt(easy.handle, CURLOPT_HTTPHEADER, header_list.list);

    ParsedHeaders parsed_headers;
    std::vector<uint8_t> discard;
    VectorWriteContext write_ctx{&discard, &cancel_ctx, 1024};
    curl_easy_setopt(easy.handle, CURLOPT_HEADERFUNCTION, &headerCollectorCallback);
    curl_easy_setopt(easy.handle, CURLOPT_HEADERDATA, &parsed_headers);
    curl_easy_setopt(easy.handle, CURLOPT_WRITEFUNCTION, &vectorWriteCallback);
    curl_easy_setopt(easy.handle, CURLOPT_WRITEDATA, &write_ctx);

    if (cancel_flag) {
        curl_easy_setopt(easy.handle, CURLOPT_NOPROGRESS, 0L);
        curl_easy_setopt(easy.handle, CURLOPT_XFERINFOFUNCTION, &cancelProgressCallback);
        curl_easy_setopt(easy.handle, CURLOPT_XFERINFODATA, &cancel_ctx);
    }

    const CURLcode rc = curl_easy_perform(easy.handle);
    easy.reusable = true;
    if (cancel_ctx.isCanceled()) {
        probe.canceled = true;
        return probe;
    }
    if (rc != CURLE_OK) {
        const std::string safe_url = sanitize_url_for_log(url);
        NET_LOGW("probeRangeLength %s failed: %s (%d)",
                 safe_url.c_str(), curl_easy_strerror(rc), static_cast<int>(rc));
        return probe;
    }

    long status_code = 0;
    curl_easy_getinfo(easy.handle, CURLINFO_RESPONSE_CODE, &status_code);
    char* eff_url = nullptr;
    if (curl_easy_getinfo(easy.handle, CURLINFO_EFFECTIVE_URL, &eff_url) == CURLE_OK && eff_url) {
        probe.effective_url = eff_url;
    }

    probe.status_code = static_cast<int32_t>(status_code);
    probe.accepts_ranges = (status_code == 206) || parsed_headers.accepts_ranges;
    if (parsed_headers.content_range_total >= 0) {
        probe.content_length = parsed_headers.content_range_total;
    } else if (status_code == 200 && parsed_headers.content_length >= 0) {
        probe.content_length = parsed_headers.content_length;
    }
    probe.ok = (status_code == 206 || status_code == 200) && probe.content_length > 0;
    return probe;
}

HttpRangeResult NativeHttpClient::fetchByteRange(
    const std::string& url,
    int64_t offset,
    size_t length,
    const std::vector<std::pair<std::string, std::string>>& extra_headers,
    const std::atomic<bool>* cancel_flag,
    int connect_timeout_ms,
    int read_timeout_ms) const {
    return streamByteRange(
        url,
        offset,
        length,
        nullptr,
        extra_headers,
        cancel_flag,
        nullptr,
        connect_timeout_ms,
        read_timeout_ms);
}

HttpRangeResult NativeHttpClient::streamByteRange(
    const std::string& url,
    int64_t offset,
    size_t length,
    const RangeChunkCallback& on_chunk,
    const std::vector<std::pair<std::string, std::string>>& extra_headers,
    const std::atomic<bool>* cancel_flag,
    const CancelPredicate& cancel_pred,
    int connect_timeout_ms,
    int read_timeout_ms) const {
    HttpRangeResult out;
    if (url.empty() || offset < 0 || length == 0) {
        return out;
    }
    CancelContext cancel_ctx{cancel_flag, &cancel_pred};
    if (cancel_ctx.isCanceled()) {
        out.status = RangeFetchStatus::Canceled;
        return out;
    }
    if (!hasActiveNetworkRoute()) {
        out.status = RangeFetchStatus::Offline;
        out.error_message = "No active network route";
        return out;
    }

    CurlEasyGuard easy;
    if (!easy.handle) return out;

    const int64_t end_byte = offset + static_cast<int64_t>(length) - 1;
    char range_buf[64];
    std::snprintf(range_buf, sizeof(range_buf), "%lld-%lld",
                  static_cast<long long>(offset), static_cast<long long>(end_byte));

    curl_easy_setopt(easy.handle, CURLOPT_URL, url.c_str());
    curl_easy_setopt(easy.handle, CURLOPT_FOLLOWLOCATION, 1L);
    curl_easy_setopt(easy.handle, CURLOPT_MAXREDIRS, 8L);
    curl_easy_setopt(easy.handle, CURLOPT_RANGE, range_buf);
    curl_easy_setopt(easy.handle, CURLOPT_CONNECTTIMEOUT_MS, static_cast<long>(std::max(1000, connect_timeout_ms)));
    curl_easy_setopt(easy.handle, CURLOPT_TIMEOUT_MS, static_cast<long>(std::max(2000, connect_timeout_ms + read_timeout_ms)));
    curl_easy_setopt(easy.handle, CURLOPT_LOW_SPEED_LIMIT, 1024L);
    curl_easy_setopt(easy.handle, CURLOPT_LOW_SPEED_TIME, 8L);

    CurlSlistGuard header_list;
    header_list.append("Accept-Encoding: identity");
    if (!hasHeaderCaseInsensitive(extra_headers, "User-Agent")) {
        const ClientHeaderProfile profile = auth_store_.client_profile();
        header_list.append(
            std::string("User-Agent: ") +
            (profile.user_agent.empty() ? kWebPlayerUserAgent : profile.user_agent));
    }
    for (const auto& kv : extra_headers) {
        if (!equalsIgnoreCasePrefix(kv.first.c_str(), kv.first.size(), "accept-encoding") &&
            !equalsIgnoreCasePrefix(kv.first.c_str(), kv.first.size(), "range")) {
            header_list.append(kv.first + ": " + kv.second);
        }
    }
    curl_easy_setopt(easy.handle, CURLOPT_HTTPHEADER, header_list.list);

    ParsedHeaders parsed_headers;
    std::vector<uint8_t> raw_body;
    if (!on_chunk) {
        raw_body.reserve(length + 256);
    }

    RangeStreamWriteContext stream_ctx{
        easy.handle,
        &parsed_headers,
        on_chunk ? nullptr : &raw_body,
        &on_chunk,
        &cancel_ctx,
        offset,
        length,
        0,
        false,
        false
    };

    curl_easy_setopt(easy.handle, CURLOPT_HEADERFUNCTION, &headerCollectorCallback);
    curl_easy_setopt(easy.handle, CURLOPT_HEADERDATA, &parsed_headers);
    curl_easy_setopt(easy.handle, CURLOPT_WRITEFUNCTION, &rangeStreamWriteCallback);
    curl_easy_setopt(easy.handle, CURLOPT_WRITEDATA, &stream_ctx);

    if (cancel_flag || cancel_pred) {
        curl_easy_setopt(easy.handle, CURLOPT_NOPROGRESS, 0L);
        curl_easy_setopt(easy.handle, CURLOPT_XFERINFOFUNCTION, &cancelProgressCallback);
        curl_easy_setopt(easy.handle, CURLOPT_XFERINFODATA, &cancel_ctx);
    }

    const CURLcode rc = curl_easy_perform(easy.handle);
    easy.reusable = true;

    if (stream_ctx.aborted_by_caller || cancel_ctx.isCanceled()) {
        out.status = RangeFetchStatus::Canceled;
        return out;
    }

    long status_code = 0;
    curl_easy_getinfo(easy.handle, CURLINFO_RESPONSE_CODE, &status_code);
    out.http_status = static_cast<int32_t>(status_code);
    out.curl_code = static_cast<int32_t>(rc);
    out.total_size = parsed_headers.content_range_total;

    if (status_code == 200 && stream_ctx.completed_full_200_slice) {
        if (parsed_headers.content_length >= 0) {
            out.total_size = parsed_headers.content_length;
        }
        out.status = RangeFetchStatus::Ok;
        out.data = std::move(raw_body);
        return out;
    }

    if (rc != CURLE_OK) {
        if (rc == CURLE_ABORTED_BY_CALLBACK) {
            out.status = RangeFetchStatus::Canceled;
            return out;
        }
        out.error_message = curl_easy_strerror(rc);
        if (isCurlTlsError(rc)) {
            out.status = RangeFetchStatus::TlsError;
            return out;
        }
        if (rc == CURLE_OPERATION_TIMEDOUT) {
            out.status = RangeFetchStatus::Timeout;
            return out;
        }
        if (!hasActiveNetworkRoute()) {
            out.status = RangeFetchStatus::Offline;
            return out;
        }
        const std::string safe_url = sanitize_url_for_log(url);
        NET_LOGW("streamByteRange(%s, bytes=%s) failed: %s (%d)",
                 safe_url.c_str(), range_buf, curl_easy_strerror(rc), static_cast<int>(rc));
        out.status = RangeFetchStatus::NetworkError;
        return out;
    }

    if (status_code == 206) {
        out.status = RangeFetchStatus::Ok;
        out.data = std::move(raw_body);
        return out;
    }

    if (status_code == 200) {
        if (parsed_headers.content_length >= 0) {
            out.total_size = parsed_headers.content_length;
        }
        out.status = RangeFetchStatus::Ok;
        out.data = std::move(raw_body);
        return out;
    }

    if (status_code == 416) {
        if (parsed_headers.content_range_total >= 0 && offset >= parsed_headers.content_range_total) {
            out.status = RangeFetchStatus::Ok;
        } else {
            out.status = RangeFetchStatus::HttpError;
            out.error_message = "HTTP 416 Range Not Satisfiable";
        }
        return out;
    }

    if (status_code == 401 || status_code == 403 || status_code == 404 || status_code == 410) {
        out.status = RangeFetchStatus::ExpiredOrForbidden;
        out.error_message = "HTTP " + std::to_string(status_code);
        return out;
    }

    if (status_code == 429) {
        out.status = RangeFetchStatus::RateLimited;
        out.error_message = "HTTP 429 Too Many Requests";
        return out;
    }

    out.status = RangeFetchStatus::HttpError;
    out.error_message = "HTTP " + std::to_string(status_code);
    return out;
}

HttpStreamResult NativeHttpClient::downloadToStream(
    const std::string& url,
    const StreamChunkCallback& on_chunk,
    const std::vector<std::pair<std::string, std::string>>& extra_headers,
    const std::atomic<bool>* cancel_flag,
    int connect_timeout_ms,
    int read_timeout_ms) const {
    HttpStreamResult out;
    if (url.empty()) return out;
    CancelContext cancel_ctx{cancel_flag, nullptr};
    if (cancel_ctx.isCanceled()) {
        out.canceled = true;
        return out;
    }
    if (!hasActiveNetworkRoute()) {
        out.error_message = "No active network route";
        return out;
    }

    CurlEasyGuard easy;
    if (!easy.handle) return out;

    curl_easy_setopt(easy.handle, CURLOPT_URL, url.c_str());
    curl_easy_setopt(easy.handle, CURLOPT_FOLLOWLOCATION, 1L);
    curl_easy_setopt(easy.handle, CURLOPT_MAXREDIRS, 8L);
    curl_easy_setopt(easy.handle, CURLOPT_CONNECTTIMEOUT_MS, static_cast<long>(std::max(1000, connect_timeout_ms)));
    curl_easy_setopt(easy.handle, CURLOPT_TIMEOUT_MS, static_cast<long>(std::max(2000, connect_timeout_ms + read_timeout_ms)));
    curl_easy_setopt(easy.handle, CURLOPT_LOW_SPEED_LIMIT, 512L);
    curl_easy_setopt(easy.handle, CURLOPT_LOW_SPEED_TIME, 8L);

    CurlSlistGuard header_list;
    header_list.append("Accept-Encoding: identity");
    if (!hasHeaderCaseInsensitive(extra_headers, "User-Agent")) {
        header_list.append("User-Agent: Spotify/8.9.18 Android/34");
    }
    for (const auto& kv : extra_headers) {
        if (!equalsIgnoreCasePrefix(kv.first.c_str(), kv.first.size(), "accept-encoding")) {
            header_list.append(kv.first + ": " + kv.second);
        }
    }
    curl_easy_setopt(easy.handle, CURLOPT_HTTPHEADER, header_list.list);

    ParsedHeaders parsed_headers;
    StreamWriteContext stream_ctx{easy.handle, &on_chunk, &cancel_ctx, 0, false};

    curl_easy_setopt(easy.handle, CURLOPT_HEADERFUNCTION, &headerCollectorCallback);
    curl_easy_setopt(easy.handle, CURLOPT_HEADERDATA, &parsed_headers);
    curl_easy_setopt(easy.handle, CURLOPT_WRITEFUNCTION, &streamWriteCallback);
    curl_easy_setopt(easy.handle, CURLOPT_WRITEDATA, &stream_ctx);

    if (cancel_flag) {
        curl_easy_setopt(easy.handle, CURLOPT_NOPROGRESS, 0L);
        curl_easy_setopt(easy.handle, CURLOPT_XFERINFOFUNCTION, &cancelProgressCallback);
        curl_easy_setopt(easy.handle, CURLOPT_XFERINFODATA, &cancel_ctx);
    }

    const CURLcode rc = curl_easy_perform(easy.handle);
    easy.reusable = true;
    if (cancel_ctx.isCanceled()) {
        out.canceled = true;
        out.bytes_received = stream_ctx.bytes_received;
        return out;
    }

    long status_code = 0;
    curl_easy_getinfo(easy.handle, CURLINFO_RESPONSE_CODE, &status_code);
    out.status_code = static_cast<int32_t>(status_code);
    out.content_length = parsed_headers.content_length;
    out.bytes_received = stream_ctx.bytes_received;
    out.curl_code = static_cast<int32_t>(rc);

    if (stream_ctx.aborted_by_callback) {
        out.canceled = true;
        return out;
    }
    if (rc != CURLE_OK) {
        out.error_message = curl_easy_strerror(rc);
        const std::string safe_url = sanitize_url_for_log(url);
        NET_LOGW("downloadToStream %s failed: %s (%d)",
                 safe_url.c_str(), curl_easy_strerror(rc), static_cast<int>(rc));
        return out;
    }

    out.ok = (status_code >= 200 && status_code < 300);
    return out;
}

}  // namespace spotify::network
