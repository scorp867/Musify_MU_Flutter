#pragma once

#include "crypto/Aes128Ctr.h"
#include "crypto/keymachine/Types.h"
#include "network/HttpRangeStreamCache.h"

#include <atomic>
#include <condition_variable>
#include <cstddef>
#include <cstdint>
#include <functional>
#include <memory>
#include <mutex>
#include <string>
#include <thread>
#include <vector>

// ---------------------------------------------------------------------------
// Engine-wide status and state enums, shared across all native components.
// Integer values 0..-5 are ABI-stable across FFI and must match Dart mirrors.
// ---------------------------------------------------------------------------

enum class EngineStatus : int32_t {
    Ok                =  0,
    ErrorInvalidState = -1,
    ErrorCodec        = -2,
    ErrorStream       = -3,
    ErrorIO           = -4,
    ErrorInvalidArg   = -5,
    ErrorAuth         = -6,
    ErrorTimeout      = -7,
    ErrorOffline      = -8,
};

enum class EngineState : int32_t {
    Uninitialized   = 0,
    Idle            = 1,
    Loading         = 2,
    Prebuffering    = 3,
    Playing         = 4,
    Paused          = 5,
    Stopped         = 6,
    Faulted         = 7,
};

// ---------------------------------------------------------------------------
// Explicit byte-stream I/O status (distinguishes true EOF from errors/auth)
// ---------------------------------------------------------------------------

enum class AudioIoStatus : int32_t {
    Ok           = 0,
    Eof          = 1,
    Canceled     = 2,
    ErrorIO      = 3,
    ErrorAuth    = 4,
    ErrorTimeout = 5,
    ErrorOffline = 6,
};

enum class ByteReadPriority : uint8_t {
    ActiveStream       = 0,
    InteractiveSeek    = 1,
    BackgroundPrefetch = 2,
};

struct AudioByteReadResult {
    AudioIoStatus status{AudioIoStatus::Ok};
    size_t bytes_read{0};
    int32_t http_status{0};
    std::string message;
};

[[nodiscard]] inline EngineStatus mapIoStatusToEngineStatus(AudioIoStatus status) noexcept {
    switch (status) {
        case AudioIoStatus::Ok:
        case AudioIoStatus::Eof:
            return EngineStatus::Ok;
        case AudioIoStatus::Canceled:
            return EngineStatus::ErrorInvalidState;
        case AudioIoStatus::ErrorAuth:
            return EngineStatus::ErrorAuth;
        case AudioIoStatus::ErrorTimeout:
            return EngineStatus::ErrorTimeout;
        case AudioIoStatus::ErrorOffline:
            return EngineStatus::ErrorOffline;
        case AudioIoStatus::ErrorIO:
            return EngineStatus::ErrorIO;
    }
    return EngineStatus::ErrorIO;
}

// ---------------------------------------------------------------------------
// Abstract random-access byte stream interface (`IAudioByteStream`).
// Pure byte offsets [0, size) with zero container-specific hacks.
// ---------------------------------------------------------------------------

class IAudioByteStream {
public:
    virtual ~IAudioByteStream() = default;

    /// Opens the stream (for Chunk 0 PlayPlay streams, opens only Chunk 0 head without
    /// blocking on /storage-resolve or /playplay unless head is absent).
    virtual EngineStatus open(std::string* outError = nullptr) = 0;

    /// Triggers optional deferred resolution of encrypted body segments.
    virtual void startBackgroundSetup() {}

    /// Reads up to `size` bytes at `offset`. Explicitly distinguishes true EOF (`Eof`)
    /// from transient/fatal errors (`ErrorIO`, `ErrorAuth`, `ErrorTimeout`, `ErrorOffline`).
    virtual AudioByteReadResult readAt(
        int64_t offset,
        void* buffer,
        size_t size,
        ByteReadPriority priority = ByteReadPriority::ActiveStream) = 0;

    /// Total byte length if currently known, or -1 if deferred/unknown.
    [[nodiscard]] virtual int64_t getSize() const = 0;

    /// Ensures full stream length is known (e.g. awaits body resolution for PlayPlay seek).
    virtual EngineStatus ensureSizeKnown(int64_t* outSize, std::string* outError = nullptr) {
        const int64_t sz = getSize();
        if (outSize) *outSize = sz;
        if (sz <= 0) {
            if (outError && outError->empty()) {
                *outError = "Stream length unavailable";
            }
            return EngineStatus::ErrorIO;
        }
        return EngineStatus::Ok;
    }

    /// True if body decryption/entitlement has been verified (always true for local/clear HTTP).
    [[nodiscard]] virtual bool isAuthorized() const noexcept { return true; }

    /// Blocks cancellably until entitlement/body resolution succeeds or fails.
    virtual EngineStatus waitForAuthorization(std::string* /*outError*/ = nullptr) {
        return EngineStatus::Ok;
    }

    /// True if backed directly by a local filesystem file.
    [[nodiscard]] virtual bool isLocalFile() const noexcept { return false; }

    /// Local filesystem path if `isLocalFile()` is true, or nullptr.
    [[nodiscard]] virtual const char* getLocalFilePath() const noexcept { return nullptr; }

    /// Metadata duration hint in microseconds (0 if unknown).
    [[nodiscard]] virtual int64_t getKnownDurationUs() const noexcept { return 0; }

    /// Last non-OK I/O error observed on this stream (for non-Ogg wrappers whose C callbacks return -1).
    [[nodiscard]] virtual AudioIoStatus getLastIoError(std::string* outMessage = nullptr) const {
        if (outMessage) outMessage->clear();
        return AudioIoStatus::Ok;
    }

    /// Interrupts any blocking open/read/wait immediately.
    virtual void cancel() = 0;

    /// Aborts stale in-flight transfers from a superseded seek epoch.
    virtual void onSeek() = 0;

    /// Alias for `onSeek()`.
    virtual void preemptPrefetch() { onSeek(); }

    /// Releases underlying descriptors/caches and joins internal workers.
    virtual void close() = 0;
};

// ---------------------------------------------------------------------------
// Abstract polymorphic demuxer + decoder interface (`IAudioStreamDecoder`).
// Produces interleaved stereo float32 PCM at `getSampleRate()`.
// ---------------------------------------------------------------------------

enum class DecoderReadStatus : int32_t {
    Ok           = 0,
    EndOfStream  = 1,
    Canceled     = 2,
    ErrorIO      = 3,
    ErrorAuth    = 4,
    ErrorCodec   = 5,
    ErrorTimeout = 6,
    ErrorOffline = 7,
};

struct PcmDecodeResult {
    DecoderReadStatus status{DecoderReadStatus::Ok};
    size_t frames_decoded{0};
    int64_t pts_us{0};
    std::string error_message;
};

[[nodiscard]] inline EngineStatus mapDecoderStatusToEngineStatus(DecoderReadStatus status) noexcept {
    switch (status) {
        case DecoderReadStatus::Ok:
        case DecoderReadStatus::EndOfStream:
            return EngineStatus::Ok;
        case DecoderReadStatus::Canceled:
            return EngineStatus::ErrorInvalidState;
        case DecoderReadStatus::ErrorAuth:
            return EngineStatus::ErrorAuth;
        case DecoderReadStatus::ErrorTimeout:
            return EngineStatus::ErrorTimeout;
        case DecoderReadStatus::ErrorOffline:
            return EngineStatus::ErrorOffline;
        case DecoderReadStatus::ErrorCodec:
            return EngineStatus::ErrorCodec;
        case DecoderReadStatus::ErrorIO:
            return EngineStatus::ErrorIO;
    }
    return EngineStatus::ErrorIO;
}

class IAudioStreamDecoder {
public:
    virtual ~IAudioStreamDecoder() = default;

    /// Opens byte stream and parses container headers ONLY (Block 0 / Chunk 0 for Ogg).
    virtual EngineStatus open(std::string* outError = nullptr) = 0;

    /// Starts optional asynchronous body setup on underlying byte stream.
    virtual void startBackgroundSetup() {}

    /// Interrupts any active blocking I/O immediately.
    virtual void cancel() = 0;

    /// Notifies underlying byte stream of seek preemption.
    virtual void onSeek() {}

    [[nodiscard]] virtual int32_t getSampleRate() const noexcept = 0;
    [[nodiscard]] virtual int32_t getChannelCount() const noexcept = 0;
    [[nodiscard]] virtual int64_t getDurationUs() const noexcept = 0;
    [[nodiscard]] virtual bool hasAuthoritativeDuration() const noexcept { return false; }
    [[nodiscard]] virtual const char* getCodecName() const noexcept = 0;

    /// Decodes up to `maxFrames` interleaved stereo float32 frames into `outStereoFloat`.
    virtual PcmDecodeResult readFrames(float* outStereoFloat, size_t maxFrames) = 0;

    /// Seeks to `targetUs` with zero extractor/codec teardown.
    virtual EngineStatus seekUs(int64_t targetUs,
                                int64_t* outLandedUs = nullptr,
                                std::string* outError = nullptr) = 0;

    /// Returns underlying byte stream (for authorization gating / background setup).
    [[nodiscard]] virtual std::shared_ptr<IAudioByteStream> byteStream() const noexcept = 0;

    virtual void close() = 0;
};

// ---------------------------------------------------------------------------
// Local POSIX file byte stream (host + Android compatible)
// ---------------------------------------------------------------------------

class LocalFileByteStream final : public IAudioByteStream {
public:
    explicit LocalFileByteStream(const char* filePath, int64_t knownDurationUs = 0);
    ~LocalFileByteStream() override;

    LocalFileByteStream(const LocalFileByteStream&) = delete;
    LocalFileByteStream& operator=(const LocalFileByteStream&) = delete;

    EngineStatus open(std::string* outError = nullptr) override;
    AudioByteReadResult readAt(int64_t offset,
                               void* buffer,
                               size_t size,
                               ByteReadPriority priority = ByteReadPriority::ActiveStream) override;
    [[nodiscard]] int64_t getSize() const override;
    [[nodiscard]] bool isLocalFile() const noexcept override { return true; }
    [[nodiscard]] const char* getLocalFilePath() const noexcept override { return mFilePath; }
    [[nodiscard]] int64_t getKnownDurationUs() const noexcept override { return mKnownDurationUs; }
    [[nodiscard]] AudioIoStatus getLastIoError(std::string* outMessage = nullptr) const override;
    void cancel() override;
    void onSeek() override {}
    void close() override;

private:
    char mFilePath[4096]{};
    int64_t mKnownDurationUs{0};
    int mFd{-1};
    int64_t mSize{-1};
    std::atomic<bool> mCanceled{false};
    mutable std::mutex mErrMutex;
    AudioIoStatus mLastError{AudioIoStatus::Ok};
    std::string mLastErrorMsg;
};

// ---------------------------------------------------------------------------
// PlayPlay Ogg Vorbis hybrid byte stream (cleartext Chunk 0 + AES-CTR CDN body)
// ---------------------------------------------------------------------------

struct OggPlayPlayBodyResult {
    bool ok{false};
    bool restricted{false};
    bool rate_limited{false};
    bool canceled{false};
    bool from_disk_cache{false};
    bool background_complete_active{true};
    std::vector<std::string> cdn_urls;
    spotify::crypto::keymachine::Payload16 obfuscated_key{};
    spotify::network::UrlRefreshCallback url_refresh_cb{nullptr};
    std::string error_message;
    int32_t http_status{0};
    EngineStatus error_status{EngineStatus::ErrorIO};
};

using OggBodyResolveCallback = std::function<OggPlayPlayBodyResult(
    const spotify::network::CancelPredicate& cancel_pred)>;
using OggBodyErrorCallback = std::function<void(
    EngineStatus status,
    const std::string& message)>;
using OggBodyReadyCallback = std::function<void(
    bool ok,
    EngineStatus status,
    const std::string& message)>;

class OggPlayPlayByteStream final : public IAudioByteStream {
public:
    OggPlayPlayByteStream(std::string fileIdHex,
                          std::string headPath,
                          int64_t knownDurationUs,
                          OggBodyResolveCallback resolveBodyCb,
                          OggBodyErrorCallback errorCb = nullptr,
                          OggBodyReadyCallback readyCb = nullptr,
                          bool isBackgroundPrefetch = false);
    ~OggPlayPlayByteStream() override;

    OggPlayPlayByteStream(const OggPlayPlayByteStream&) = delete;
    OggPlayPlayByteStream& operator=(const OggPlayPlayByteStream&) = delete;

    EngineStatus open(std::string* outError = nullptr) override;
    void startBackgroundSetup() override;
    AudioByteReadResult readAt(int64_t offset,
                               void* buffer,
                               size_t size,
                               ByteReadPriority priority = ByteReadPriority::ActiveStream) override;
    [[nodiscard]] int64_t getSize() const override;
    EngineStatus ensureSizeKnown(int64_t* outSize, std::string* outError = nullptr) override;
    [[nodiscard]] bool isAuthorized() const noexcept override;
    EngineStatus waitForAuthorization(std::string* outError = nullptr) override;
    [[nodiscard]] int64_t getKnownDurationUs() const noexcept override { return mKnownDurationUs; }
    [[nodiscard]] AudioIoStatus getLastIoError(std::string* outMessage = nullptr) const override;
    void cancel() override;
    void onSeek() override;
    void preemptPrefetch() override;
    void close() override;

private:
    bool waitForHeadHeaderReady();
    bool resolveAndOpenBody(bool invokeCallbacks);
    void ensureBodyWorkerLocked();
    void backgroundWorkerFunc();

    std::string mFileIdHex;
    std::string mHeadPath;
    int64_t mKnownDurationUs{0};
    OggBodyResolveCallback mResolveBodyCb;
    OggBodyErrorCallback mErrorCb;
    OggBodyReadyCallback mReadyCb;
    bool mIsBackgroundPrefetch{false};

    std::mutex mHeadMutex;
    int mHeadFd{-1};
    bool mHeadIsFinal{false};

    std::atomic<bool> mCanceled{false};
    std::atomic<bool> mBodyAuthorized{false};

    mutable std::mutex mBodyMutex;
    std::condition_variable mBodyCv;
    bool mBodyWorkerStarted{false};
    bool mBodyReady{false};
    bool mBodyFailed{false};
    AudioIoStatus mBodyIoError{AudioIoStatus::Ok};
    EngineStatus mBodyErrorStatus{EngineStatus::ErrorIO};
    std::string mBodyErrorMessage;
    int64_t mBodyTotalRawSize{-1};
    std::shared_ptr<spotify::network::HttpRangeStreamCache> mCache;
    std::shared_ptr<spotify::crypto::Aes128Ctr> mCipher;
    std::thread mBgThread;
};

// ---------------------------------------------------------------------------
// Unencrypted HTTP/HTTPS CDN byte stream (clear podcast/episode fallback)
// ---------------------------------------------------------------------------

class HttpByteStream final : public IAudioByteStream {
public:
    explicit HttpByteStream(const char* url, int64_t knownDurationUs = 0);
    HttpByteStream(std::vector<std::string> urls,
                   spotify::network::UrlRefreshCallback urlRefreshCb = nullptr,
                   int64_t knownDurationUs = 0);
    ~HttpByteStream() override;

    HttpByteStream(const HttpByteStream&) = delete;
    HttpByteStream& operator=(const HttpByteStream&) = delete;

    EngineStatus open(std::string* outError = nullptr) override;
    AudioByteReadResult readAt(int64_t offset,
                               void* buffer,
                               size_t size,
                               ByteReadPriority priority = ByteReadPriority::ActiveStream) override;
    [[nodiscard]] int64_t getSize() const override;
    [[nodiscard]] int64_t getKnownDurationUs() const noexcept override { return mKnownDurationUs; }
    [[nodiscard]] AudioIoStatus getLastIoError(std::string* outMessage = nullptr) const override;
    void cancel() override;
    void onSeek() override;
    void preemptPrefetch() override;
    void close() override;

    [[nodiscard]] const char* getUrl() const noexcept { return mUrl; }

private:
    char mUrl[4096]{};
    std::vector<std::string> mUrls;
    spotify::network::UrlRefreshCallback mUrlRefreshCb;
    int64_t mKnownDurationUs{0};

    std::atomic<bool> mCanceled{false};
    mutable std::mutex mCacheMutex;
    std::shared_ptr<spotify::network::HttpRangeStreamCache> mCache;
    AudioIoStatus mLastError{AudioIoStatus::Ok};
    std::string mLastErrorMsg;
};

// ---------------------------------------------------------------------------
// Polymorphic decoder factory (inspects header bytes: Ogg Vorbis vs fallback)
// ---------------------------------------------------------------------------

[[nodiscard]] std::unique_ptr<IAudioStreamDecoder> createAudioStreamDecoder(
    std::shared_ptr<IAudioByteStream> stream,
    bool forceOggVorbis = false,
    EngineStatus* outOpenError = nullptr,
    std::string* outOpenErrorMessage = nullptr);

namespace musify::audio::detail {

template <typename ErrT>
[[nodiscard]] inline AudioIoStatus mapCacheErrorKind(const ErrT& err) noexcept {
    using Kind = decltype(err.kind);
    if (err.kind == Kind::None) {
        return AudioIoStatus::Ok;
    }
    if (err.kind == Kind::Canceled || err.kind == Kind::PreemptedBySeek) {
        return AudioIoStatus::Canceled;
    }
    if (err.kind == Kind::ExpiredOrForbidden ||
        err.http_status == 401 || err.http_status == 403 || err.http_status == 410) {
        return AudioIoStatus::ErrorAuth;
    }
    if (err.kind == Kind::Offline) {
        return AudioIoStatus::ErrorOffline;
    }
    if (err.kind == Kind::Timeout || err.kind == Kind::RateLimited || err.http_status == 429) {
        return AudioIoStatus::ErrorTimeout;
    }
    return AudioIoStatus::ErrorIO;
}

template <typename CacheT>
[[nodiscard]] inline bool openCacheAdaptive(
    CacheT& cache, AudioIoStatus& outErr, std::string& outMsg) {
    if constexpr (requires { cache.openWithStatus(); }) {
        const auto err = cache.openWithStatus();
        using Kind = decltype(err.kind);
        if (err.kind == Kind::None) {
            outErr = AudioIoStatus::Ok;
            outMsg.clear();
            return true;
        }
        outErr = mapCacheErrorKind(err);
        if (outErr == AudioIoStatus::Ok) {
            outErr = AudioIoStatus::ErrorIO;
        }
        outMsg = err.message;
        return false;
    } else {
        if (cache.open()) {
            outErr = AudioIoStatus::Ok;
            outMsg.clear();
            return true;
        }
        if constexpr (requires { cache.lastError(); }) {
            const auto err = cache.lastError();
            outErr = mapCacheErrorKind(err);
            if (outErr == AudioIoStatus::Ok) {
                outErr = cache.isCanceled() ? AudioIoStatus::Canceled : AudioIoStatus::ErrorIO;
            }
            outMsg = err.message.empty() ? "Failed to open HTTP range stream" : err.message;
        } else {
            outErr = cache.isCanceled() ? AudioIoStatus::Canceled : AudioIoStatus::ErrorIO;
            outMsg = "Failed to open HTTP range stream";
        }
        return false;
    }
}

template <typename Ret, typename PrioEnum, typename CacheT>
[[nodiscard]] inline Ret invokeReadAtResultImpl(
    CacheT& cache,
    int64_t offset,
    void* buffer,
    size_t size,
    ByteReadPriority priority,
    Ret (CacheT::*fn)(int64_t, void*, size_t, PrioEnum)) {
    // Matches StreamReadPriority { Auto=0, InteractiveSeek=1, ActiveStream=2, BackgroundPrefetch=3 }
    uint8_t ord = 2;
    switch (priority) {
        case ByteReadPriority::InteractiveSeek:
            ord = 1;
            break;
        case ByteReadPriority::BackgroundPrefetch:
            ord = 3;
            break;
        case ByteReadPriority::ActiveStream:
        default:
            ord = 2;
            break;
    }
    return (cache.*fn)(offset, buffer, size, static_cast<PrioEnum>(ord));
}

template <typename CacheT>
[[nodiscard]] inline AudioByteReadResult readCacheAdaptive(
    CacheT& cache,
    int64_t offset,
    void* buffer,
    size_t size,
    ByteReadPriority priority) {
    if (size == 0) {
        AudioByteReadResult okZero;
        okZero.status = AudioIoStatus::Ok;
        okZero.bytes_read = 0;
        return okZero;
    }
    if constexpr (requires { &CacheT::readAtResult; }) {
        const auto res = invokeReadAtResultImpl(
            cache, offset, buffer, size, priority, &CacheT::readAtResult);
        AudioByteReadResult out;
        out.http_status = res.error.http_status;
        out.message = res.error.message;
        if (res.bytes_read > 0) {
            out.status = AudioIoStatus::Ok;
            out.bytes_read = static_cast<size_t>(res.bytes_read);
            return out;
        }
        if (res.eof) {
            out.status = AudioIoStatus::Eof;
            return out;
        }
        out.status = mapCacheErrorKind(res.error);
        if (out.status == AudioIoStatus::Ok) {
            out.status = AudioIoStatus::ErrorIO;
        }
        return out;
    } else {
        const ssize_t n = cache.readAt(offset, buffer, size);
        AudioByteReadResult out;
        if (n > 0) {
            out.status = AudioIoStatus::Ok;
            out.bytes_read = static_cast<size_t>(n);
        } else if (n == 0) {
            const int64_t total = cache.getSize();
            if (total > 0 && offset >= total) {
                out.status = AudioIoStatus::Eof;
            } else if constexpr (requires { cache.lastError(); }) {
                out.status = mapCacheErrorKind(cache.lastError());
                if (out.status == AudioIoStatus::Ok) {
                    out.status = cache.isCanceled() ? AudioIoStatus::Canceled : AudioIoStatus::ErrorIO;
                }
            } else {
                out.status = cache.isCanceled() ? AudioIoStatus::Canceled : AudioIoStatus::ErrorIO;
            }
        } else {
            if constexpr (requires { cache.lastError(); }) {
                const auto err = cache.lastError();
                out.http_status = err.http_status;
                out.message = err.message;
                out.status = mapCacheErrorKind(err);
                if (out.status == AudioIoStatus::Ok) {
                    out.status = cache.isCanceled() ? AudioIoStatus::Canceled : AudioIoStatus::ErrorIO;
                }
            } else {
                out.status = cache.isCanceled() ? AudioIoStatus::Canceled : AudioIoStatus::ErrorIO;
            }
            if (out.status == AudioIoStatus::ErrorIO && out.message.empty()) {
                out.message = "Range cache read failed";
            }
        }
        return out;
    }
}

} // namespace musify::audio::detail
