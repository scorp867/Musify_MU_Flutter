#include "DataSource.h"
#include "OggVorbisDecoder.h"
#include "NativeDecoder.h"

#if !defined(MUSIFY_AUDIO_HOST_TEST)
#include "content_delivery/HeadFileManager.h"
#include "crypto/TrackDecryptor.h"
#include "network/NativeTrafficController.h"
#endif

#ifdef __ANDROID__
#include <android/log.h>
#define LOG_TAG "MusifyDataSource"
#define LOGI(...) __android_log_print(ANDROID_LOG_INFO,  LOG_TAG, __VA_ARGS__)
#define LOGE(...) __android_log_print(ANDROID_LOG_ERROR, LOG_TAG, __VA_ARGS__)
#else
#define LOGI(...) ((void)0)
#define LOGE(...) ((void)0)
#endif

#include <cerrno>
#include <fcntl.h>
#include <sys/stat.h>
#include <unistd.h>

#include <algorithm>
#include <chrono>
#include <cstring>

namespace {

#if !defined(MUSIFY_AUDIO_HOST_TEST)
constexpr int64_t kMinHeadValidBytes = 512;
constexpr int kHeadOpenMaxWaitMs = 4000;

void secureZero(void* ptr, size_t size) noexcept {
    volatile auto* p = static_cast<volatile uint8_t*>(ptr);
    for (size_t i = 0; i < size; ++i) {
        p[i] = 0;
    }
}
#endif

bool containsVorbisIdentification(const uint8_t* data, size_t len) noexcept {
    if (!data || len < 35) {
        return false;
    }
    if (data[0] != 'O' || data[1] != 'g' || data[2] != 'g' || data[3] != 'S') {
        return false;
    }
    for (size_t i = 0; i + 35 <= len; ++i) {
        if (data[i] == 'O' && data[i + 1] == 'g' &&
            data[i + 2] == 'g' && data[i + 3] == 'S' &&
            std::memcmp(&data[i + 28], "\x01vorbis", 7) == 0) {
            return true;
        }
    }
    return false;
}

} // namespace

// ===========================================================================
// LocalFileByteStream
// ===========================================================================

LocalFileByteStream::LocalFileByteStream(const char* filePath, int64_t knownDurationUs)
    : mKnownDurationUs(knownDurationUs) {
    if (filePath) {
        std::strncpy(mFilePath, filePath, sizeof(mFilePath) - 1);
        mFilePath[sizeof(mFilePath) - 1] = '\0';
    }
}

LocalFileByteStream::~LocalFileByteStream() {
    close();
}

EngineStatus LocalFileByteStream::open(std::string* outError) {
    close();
    mCanceled.store(false, std::memory_order_release);
    {
        std::lock_guard<std::mutex> lock(mErrMutex);
        mLastError = AudioIoStatus::Ok;
        mLastErrorMsg.clear();
    }

    if (mFilePath[0] == '\0') {
        if (outError) *outError = "Empty local file path";
        return EngineStatus::ErrorInvalidArg;
    }

    const int fd = ::open(mFilePath, O_RDONLY);
    if (fd < 0) {
        const int err = errno;
        if (outError) *outError = std::string("Cannot open file: ") + std::strerror(err);
        std::lock_guard<std::mutex> lock(mErrMutex);
        mLastError = (err == EACCES || err == EPERM) ? AudioIoStatus::ErrorAuth : AudioIoStatus::ErrorIO;
        mLastErrorMsg = std::strerror(err);
        return (mLastError == AudioIoStatus::ErrorAuth) ? EngineStatus::ErrorAuth : EngineStatus::ErrorIO;
    }

    struct stat st{};
    if (::fstat(fd, &st) != 0) {
        const int err = errno;
        ::close(fd);
        if (outError) *outError = std::string("fstat failed: ") + std::strerror(err);
        return EngineStatus::ErrorIO;
    }

    mFd = fd;
    mSize = static_cast<int64_t>(st.st_size);
    return EngineStatus::Ok;
}

AudioByteReadResult LocalFileByteStream::readAt(int64_t offset,
                                                void* buffer,
                                                size_t size,
                                                ByteReadPriority /*priority*/) {
    AudioByteReadResult res;
    if (mCanceled.load(std::memory_order_acquire)) {
        res.status = AudioIoStatus::Canceled;
        return res;
    }
    if (mFd < 0 || offset < 0 || !buffer) {
        res.status = AudioIoStatus::ErrorIO;
        res.message = "Invalid local stream state or read arguments";
        return res;
    }
    if (size == 0) {
        res.status = AudioIoStatus::Ok;
        return res;
    }
    if (mSize >= 0 && offset >= mSize) {
        res.status = AudioIoStatus::Eof;
        return res;
    }

    auto* out = static_cast<uint8_t*>(buffer);
    size_t totalRead = 0;
    while (totalRead < size) {
        if (mCanceled.load(std::memory_order_acquire)) {
            res.status = AudioIoStatus::Canceled;
            res.bytes_read = totalRead;
            return res;
        }
        const ssize_t n = ::pread(
            mFd,
            out + totalRead,
            size - totalRead,
            static_cast<off_t>(offset + static_cast<int64_t>(totalRead)));
        if (n > 0) {
            totalRead += static_cast<size_t>(n);
            continue;
        }
        if (n == 0) {
            break;
        }
        if (errno == EINTR) {
            continue;
        }
        const int err = errno;
        res.status = AudioIoStatus::ErrorIO;
        res.message = std::strerror(err);
        {
            std::lock_guard<std::mutex> lock(mErrMutex);
            mLastError = AudioIoStatus::ErrorIO;
            mLastErrorMsg = res.message;
        }
        if (totalRead > 0) {
            res.status = AudioIoStatus::Ok;
            res.bytes_read = totalRead;
        }
        return res;
    }

    if (totalRead == 0) {
        res.status = AudioIoStatus::Eof;
        return res;
    }
    res.status = AudioIoStatus::Ok;
    res.bytes_read = totalRead;
    return res;
}

int64_t LocalFileByteStream::getSize() const {
    return mSize;
}

AudioIoStatus LocalFileByteStream::getLastIoError(std::string* outMessage) const {
    std::lock_guard<std::mutex> lock(mErrMutex);
    if (outMessage) *outMessage = mLastErrorMsg;
    return mLastError;
}

void LocalFileByteStream::cancel() {
    mCanceled.store(true, std::memory_order_release);
}

void LocalFileByteStream::close() {
    mCanceled.store(true, std::memory_order_release);
    if (mFd >= 0) {
        ::close(mFd);
        mFd = -1;
    }
    mSize = -1;
}

#if !defined(MUSIFY_AUDIO_HOST_TEST)

// ===========================================================================
// OggPlayPlayByteStream
// ===========================================================================

OggPlayPlayByteStream::OggPlayPlayByteStream(std::string fileIdHex,
                                             std::string headPath,
                                             int64_t knownDurationUs,
                                             OggBodyResolveCallback resolveBodyCb,
                                             OggBodyErrorCallback errorCb,
                                             OggBodyReadyCallback readyCb,
                                             bool isBackgroundPrefetch)
    : mFileIdHex(std::move(fileIdHex)),
      mHeadPath(std::move(headPath)),
      mKnownDurationUs(knownDurationUs),
      mResolveBodyCb(std::move(resolveBodyCb)),
      mErrorCb(std::move(errorCb)),
      mReadyCb(std::move(readyCb)),
      mIsBackgroundPrefetch(isBackgroundPrefetch) {}

OggPlayPlayByteStream::~OggPlayPlayByteStream() {
    close();
}

void OggPlayPlayByteStream::cancel() {
    mCanceled.store(true, std::memory_order_release);
    spotify::content_delivery::HeadFileManager::wakeAllWaiters();
    // Always wake NativeTrafficController even when mCache is null (e.g. during
    // /storage-resolve or /playplay before CDN cache creation).
    spotify::network::NativeTrafficController::instance().notifyAllWaiters();

    std::shared_ptr<spotify::network::HttpRangeStreamCache> cacheSnapshot;
    {
        std::lock_guard<std::mutex> lock(mBodyMutex);
        cacheSnapshot = mCache;
        mBodyCv.notify_all();
    }
    if (cacheSnapshot) {
        cacheSnapshot->cancel();
    }
}

void OggPlayPlayByteStream::onSeek() {
    std::shared_ptr<spotify::network::HttpRangeStreamCache> cacheSnapshot;
    {
        std::lock_guard<std::mutex> lock(mBodyMutex);
        cacheSnapshot = mCache;
    }
    if (cacheSnapshot) {
        cacheSnapshot->onSeek();
    }
}

void OggPlayPlayByteStream::preemptPrefetch() {
    onSeek();
}

bool OggPlayPlayByteStream::isAuthorized() const noexcept {
    return mBodyAuthorized.load(std::memory_order_acquire);
}

EngineStatus OggPlayPlayByteStream::waitForAuthorization(std::string* outError) {
    {
        std::lock_guard<std::mutex> lock(mBodyMutex);
        if (!mBodyReady && !mBodyFailed && !mCanceled.load(std::memory_order_acquire)) {
            ensureBodyWorkerLocked();
        }
    }
    std::unique_lock<std::mutex> lock(mBodyMutex);
    mBodyCv.wait(lock, [this]() {
        return mBodyReady || mBodyFailed || mCanceled.load(std::memory_order_acquire);
    });
    if (mCanceled.load(std::memory_order_acquire)) {
        if (outError) *outError = "Canceled waiting for track authorization";
        return EngineStatus::ErrorInvalidState;
    }
    if (mBodyFailed || !mBodyReady) {
        if (outError) *outError = mBodyErrorMessage;
        return mBodyErrorStatus;
    }
    return EngineStatus::Ok;
}

bool OggPlayPlayByteStream::waitForHeadHeaderReady() {
    if (mHeadPath.empty()) {
        return false;
    }

    const std::string partPath = mHeadPath + ".part";
    const auto start = std::chrono::steady_clock::now();

    while (!mCanceled.load(std::memory_order_acquire)) {
        struct stat finalSt {};
        if (::stat(mHeadPath.c_str(), &finalSt) == 0 && finalSt.st_size >= kMinHeadValidBytes) {
            const int fd = ::open(mHeadPath.c_str(), O_RDONLY);
            if (fd >= 0) {
                std::lock_guard<std::mutex> hlk(mHeadMutex);
                if (mHeadFd >= 0) ::close(mHeadFd);
                mHeadFd = fd;
                mHeadIsFinal = true;
                return true;
            }
        }

        struct stat partSt {};
        if (::stat(partPath.c_str(), &partSt) == 0 && partSt.st_size >= kMinHeadValidBytes) {
            const int fd = ::open(partPath.c_str(), O_RDONLY);
            if (fd >= 0) {
                std::lock_guard<std::mutex> hlk(mHeadMutex);
                if (mHeadFd >= 0) ::close(mHeadFd);
                mHeadFd = fd;
                mHeadIsFinal = false;
                return true;
            }
        }

        const auto elapsedMs = std::chrono::duration_cast<std::chrono::milliseconds>(
                                   std::chrono::steady_clock::now() - start)
                                   .count();
        if (elapsedMs >= kHeadOpenMaxWaitMs) {
            break;
        }

        const bool hasBytes = spotify::content_delivery::HeadFileManager::waitForHeadBytes(
            mHeadPath, kMinHeadValidBytes, 250, mCanceled);
        if (!hasBytes) {
            // Re-check final/part once before giving up so we never sleep-poll on missing heads.
            if (::stat(mHeadPath.c_str(), &finalSt) == 0 && finalSt.st_size >= kMinHeadValidBytes) {
                continue;
            }
            if (::stat(partPath.c_str(), &partSt) == 0 && partSt.st_size >= kMinHeadValidBytes) {
                continue;
            }
            break;
        }
    }

    return false;
}

bool OggPlayPlayByteStream::resolveAndOpenBody(bool invokeCallbacks) {
    if (!mResolveBodyCb || mCanceled.load(std::memory_order_acquire)) {
        return false;
    }

    const spotify::network::CancelPredicate cancelPred = [this]() {
        return mCanceled.load(std::memory_order_acquire);
    };

    const OggPlayPlayBodyResult body = mResolveBodyCb(cancelPred);
    if (mCanceled.load(std::memory_order_acquire) || body.canceled) {
        return false;
    }

    auto recordFailure = [&](EngineStatus status, AudioIoStatus ioStatus, const std::string& msg) {
        {
            std::lock_guard<std::mutex> lock(mBodyMutex);
            mBodyFailed = true;
            mBodyIoError = ioStatus;
            mBodyErrorStatus = status;
            mBodyErrorMessage = msg;
        }
        mBodyAuthorized.store(false, std::memory_order_release);
        mBodyCv.notify_all();
        if (invokeCallbacks && !mCanceled.load(std::memory_order_acquire)) {
            if (mReadyCb) mReadyCb(false, status, msg);
            if (mErrorCb) mErrorCb(status, msg);
        }
    };

    if (!body.ok || body.cdn_urls.empty()) {
        std::string errMsg = body.error_message;
        EngineStatus errStatus = body.error_status;
        AudioIoStatus ioStatus = AudioIoStatus::ErrorIO;
        if (body.restricted || body.http_status == 401 || body.http_status == 403 || body.http_status == 410) {
            errStatus = EngineStatus::ErrorAuth;
            ioStatus = AudioIoStatus::ErrorAuth;
            if (errMsg.empty()) {
                errMsg = "Spotify track is restricted or unauthorized (HTTP 403)";
            }
        } else if (body.rate_limited || body.http_status == 429) {
            errStatus = EngineStatus::ErrorTimeout;
            ioStatus = AudioIoStatus::ErrorTimeout;
            if (errMsg.empty()) {
                errMsg = "Spotify stream setup rate limited (HTTP 429)";
            }
        } else {
            if (errStatus == EngineStatus::Ok) {
                errStatus = EngineStatus::ErrorIO;
            }
            if (errStatus == EngineStatus::ErrorAuth) {
                ioStatus = AudioIoStatus::ErrorAuth;
            } else if (errStatus == EngineStatus::ErrorTimeout) {
                ioStatus = AudioIoStatus::ErrorTimeout;
            } else if (errStatus == EngineStatus::ErrorOffline) {
                ioStatus = AudioIoStatus::ErrorOffline;
            }
            if (errMsg.empty()) {
                errMsg = "Failed to resolve PlayPlay stream or CDN URLs";
            }
        }
        recordFailure(errStatus, ioStatus, errMsg);
        return false;
    }

    spotify::crypto::TrackDecryptor decryptor;
    spotify::crypto::AesKey aesKey = decryptor.deriveAesKey(body.obfuscated_key);
    auto cipher = std::make_shared<spotify::crypto::Aes128Ctr>(aesKey);
    secureZero(aesKey.data(), aesKey.size());

    auto cache = std::make_shared<spotify::network::HttpRangeStreamCache>(
        body.cdn_urls,
        std::vector<std::pair<std::string, std::string>>{},
        body.url_refresh_cb,
        spotify::network::NativeHttpClient::defaultInstance(),
        spotify::cache::DiskCache::defaultInstance(),
        mIsBackgroundPrefetch
            ? spotify::network::AcquisitionIntent::BackgroundPrefetch
            : spotify::network::AcquisitionIntent::InteractivePlayback);

    AudioIoStatus openIoErr = AudioIoStatus::Ok;
    std::string openErrMsg;
    if (mCanceled.load(std::memory_order_acquire) ||
        !musify::audio::detail::openCacheAdaptive(*cache, openIoErr, openErrMsg)) {
        cache->close();
        cipher->wipe();
        if (!mCanceled.load(std::memory_order_acquire) &&
            openIoErr != AudioIoStatus::Canceled) {
            if (openErrMsg.empty()) {
                openErrMsg = "Failed to open encrypted CDN range stream";
            }
            recordFailure(mapIoStatusToEngineStatus(openIoErr), openIoErr, openErrMsg);
        }
        return false;
    }

    {
        std::lock_guard<std::mutex> lock(mBodyMutex);
        if (mCanceled.load(std::memory_order_acquire)) {
            cache->close();
            cipher->wipe();
            return false;
        }
        mCache = std::move(cache);
        mCipher = std::move(cipher);
        mBodyTotalRawSize = mCache->getSize();
        mBodyReady = true;
    }
    mBodyAuthorized.store(true, std::memory_order_release);
    mBodyCv.notify_all();

    if (invokeCallbacks && mReadyCb && !mCanceled.load(std::memory_order_acquire)) {
        mReadyCb(true, EngineStatus::Ok, {});
    }

    if (!mIsBackgroundPrefetch &&
        body.background_complete_active &&
        !body.from_disk_cache &&
        !body.cdn_urls.empty() &&
        !spotify::network::HttpRangeStreamCache::isOfflineSyntheticUrl(body.cdn_urls.front())) {
        std::shared_ptr<spotify::network::HttpRangeStreamCache> cacheForBg;
        {
            std::lock_guard<std::mutex> lock(mBodyMutex);
            cacheForBg = mCache;
        }
        if (cacheForBg) {
            cacheForBg->startBackgroundCompletion();
        }
    }

    LOGI("OggPlayPlay body ready for fileId=%s (totalRawBytes=%lld)",
         mFileIdHex.c_str(),
         static_cast<long long>(mBodyTotalRawSize));
    return true;
}

void OggPlayPlayByteStream::ensureBodyWorkerLocked() {
    if (mBodyWorkerStarted || mBodyReady || mBodyFailed ||
        mCanceled.load(std::memory_order_acquire) || !mResolveBodyCb) {
        return;
    }
    mBodyWorkerStarted = true;
    mBgThread = std::thread(&OggPlayPlayByteStream::backgroundWorkerFunc, this);
}

void OggPlayPlayByteStream::startBackgroundSetup() {
    std::lock_guard<std::mutex> lock(mBodyMutex);
    ensureBodyWorkerLocked();
}

void OggPlayPlayByteStream::backgroundWorkerFunc() {
    (void)resolveAndOpenBody(true);
}

EngineStatus OggPlayPlayByteStream::open(std::string* outError) {
    close();
    mCanceled.store(false, std::memory_order_release);
    mBodyAuthorized.store(false, std::memory_order_release);
    {
        std::lock_guard<std::mutex> lock(mBodyMutex);
        mBodyWorkerStarted = false;
        mBodyReady = false;
        mBodyFailed = false;
        mBodyTotalRawSize = -1;
        mBodyIoError = AudioIoStatus::Ok;
        mBodyErrorStatus = EngineStatus::ErrorIO;
        mBodyErrorMessage.clear();
    }

    if (waitForHeadHeaderReady()) {
        return EngineStatus::Ok;
    }

    // No cleartext head available (resume seek or head unavailable): resolve encrypted body now.
    if (!resolveAndOpenBody(false)) {
        std::lock_guard<std::mutex> lock(mBodyMutex);
        if (outError) *outError = mBodyErrorMessage;
        return mCanceled.load(std::memory_order_acquire)
                   ? EngineStatus::ErrorInvalidState
                   : mBodyErrorStatus;
    }
    return EngineStatus::Ok;
}

int64_t OggPlayPlayByteStream::getSize() const {
    std::lock_guard<std::mutex> lock(mBodyMutex);
    if (!mBodyReady || mBodyTotalRawSize <= 0) {
        return -1;
    }
    return mBodyTotalRawSize;
}

EngineStatus OggPlayPlayByteStream::ensureSizeKnown(int64_t* outSize, std::string* outError) {
    const EngineStatus st = waitForAuthorization(outError);
    if (st != EngineStatus::Ok) {
        return st;
    }
    const int64_t sz = getSize();
    if (outSize) *outSize = sz;
    if (sz <= 0) {
        if (outError && outError->empty()) *outError = "OggPlayPlay total stream size unknown";
        return EngineStatus::ErrorIO;
    }
    return EngineStatus::Ok;
}

AudioIoStatus OggPlayPlayByteStream::getLastIoError(std::string* outMessage) const {
    std::lock_guard<std::mutex> lock(mBodyMutex);
    if (outMessage) *outMessage = mBodyErrorMessage;
    return mBodyIoError;
}

AudioByteReadResult OggPlayPlayByteStream::readAt(int64_t offset,
                                                  void* buffer,
                                                  size_t size,
                                                  ByteReadPriority priority) {
    AudioByteReadResult result;
    if (mCanceled.load(std::memory_order_acquire)) {
        result.status = AudioIoStatus::Canceled;
        return result;
    }
    if (offset < 0 || !buffer) {
        result.status = AudioIoStatus::ErrorIO;
        result.message = "Invalid offset or buffer";
        return result;
    }
    if (size == 0) {
        result.status = AudioIoStatus::Ok;
        return result;
    }

    if (mIsBackgroundPrefetch && priority == ByteReadPriority::ActiveStream) {
        priority = ByteReadPriority::BackgroundPrefetch;
    }

    int64_t rawCursor = offset;
    auto* out = static_cast<uint8_t*>(buffer);
    size_t copied = 0;

    while (copied < size) {
        if (mCanceled.load(std::memory_order_acquire)) {
            result.status = AudioIoStatus::Canceled;
            result.bytes_read = copied;
            return result;
        }

        int64_t knownTotalRaw = -1;
        bool bodyReadySnapshot = false;
        bool bodyFailedSnapshot = false;
        AudioIoStatus bodyIoErr = AudioIoStatus::Ok;
        std::string bodyErrMsg;
        {
            std::lock_guard<std::mutex> lock(mBodyMutex);
            bodyReadySnapshot = mBodyReady;
            bodyFailedSnapshot = mBodyFailed;
            knownTotalRaw = mBodyTotalRawSize;
            bodyIoErr = mBodyIoError;
            bodyErrMsg = mBodyErrorMessage;
        }
        if (bodyReadySnapshot && knownTotalRaw > 0 && rawCursor >= knownTotalRaw) {
            break;
        }

        bool tryHead = false;
        {
            std::lock_guard<std::mutex> hlk(mHeadMutex);
            tryHead = (mHeadFd >= 0);
        }

        if (tryHead) {
            bool headServed = false;
            bool headWaitMore = false;
            {
                std::lock_guard<std::mutex> hlk(mHeadMutex);
                if (mHeadFd >= 0) {
                    if (!mHeadIsFinal) {
                        struct stat finalSt {};
                        if (::stat(mHeadPath.c_str(), &finalSt) == 0 &&
                            finalSt.st_size >= kMinHeadValidBytes) {
                            const int finalFd = ::open(mHeadPath.c_str(), O_RDONLY);
                            if (finalFd >= 0) {
                                ::close(mHeadFd);
                                mHeadFd = finalFd;
                                mHeadIsFinal = true;
                            }
                        }
                    }

                    struct stat curSt {};
                    if (::fstat(mHeadFd, &curSt) == 0 && rawCursor < curSt.st_size) {
                        const size_t avail = static_cast<size_t>(curSt.st_size - rawCursor);
                        const size_t want = std::min(size - copied, avail);
                        const ssize_t n = ::pread(
                            mHeadFd, out + copied, want, static_cast<off_t>(rawCursor));
                        if (n > 0) {
                            copied += static_cast<size_t>(n);
                            rawCursor += n;
                            headServed = true;
                        }
                    } else if (!mHeadIsFinal && !bodyReadySnapshot && !bodyFailedSnapshot) {
                        headWaitMore = true;
                    }
                }
            }

            if (headServed) {
                bool bodyReadyNow = false;
                {
                    std::lock_guard<std::mutex> lock(mBodyMutex);
                    bodyReadyNow = mBodyReady;
                }
                // If body isn't ready yet, return the cleartext head bytes immediately so
                // header parsing (Block 0 / Chunk 0) finishes with zero blocking on network.
                if (!bodyReadyNow) {
                    result.status = AudioIoStatus::Ok;
                    result.bytes_read = copied;
                    return result;
                }
                continue;
            }

            if (headWaitMore) {
                const bool waitOk = spotify::content_delivery::HeadFileManager::waitForHeadBytes(
                    mHeadPath, rawCursor + 1, 250, mCanceled);
                if (waitOk) {
                    std::lock_guard<std::mutex> hlk(mHeadMutex);
                    if (mHeadFd >= 0) {
                        struct stat afterSt {};
                        if (::fstat(mHeadFd, &afterSt) == 0 && rawCursor < afterSt.st_size) {
                            continue;
                        }
                    }
                }
            }
        }

        if (copied > 0) {
            bool bodyReadyNow = false;
            {
                std::lock_guard<std::mutex> lock(mBodyMutex);
                bodyReadyNow = mBodyReady;
            }
            if (!bodyReadyNow) {
                result.status = AudioIoStatus::Ok;
                result.bytes_read = copied;
                return result;
            }
        }

        std::shared_ptr<spotify::network::HttpRangeStreamCache> cacheSnapshot;
        std::shared_ptr<spotify::crypto::Aes128Ctr> cipherSnapshot;
        {
            std::unique_lock<std::mutex> lock(mBodyMutex);
            if (!mBodyReady && !mBodyFailed) {
                ensureBodyWorkerLocked();
            }
            mBodyCv.wait(lock, [this]() {
                return mBodyReady || mBodyFailed || mCanceled.load(std::memory_order_acquire);
            });
            if (mCanceled.load(std::memory_order_acquire)) {
                result.status = AudioIoStatus::Canceled;
                result.bytes_read = copied;
                return result;
            }
            if (mBodyFailed || !mBodyReady) {
                if (copied > 0) {
                    result.status = AudioIoStatus::Ok;
                    result.bytes_read = copied;
                    return result;
                }
                result.status = (mBodyIoError != AudioIoStatus::Ok)
                                    ? mBodyIoError
                                    : AudioIoStatus::ErrorIO;
                result.message = mBodyErrorMessage;
                return result;
            }
            cacheSnapshot = mCache;
            cipherSnapshot = mCipher;
            knownTotalRaw = mBodyTotalRawSize;
            bodyIoErr = mBodyIoError;
            bodyErrMsg = mBodyErrorMessage;
        }
        (void)bodyIoErr;
        (void)bodyErrMsg;

        if (!cacheSnapshot || !cipherSnapshot) {
            result.status = AudioIoStatus::ErrorIO;
            result.message = "Encrypted body cache/cipher missing";
            return result;
        }
        if (knownTotalRaw > 0 && rawCursor >= knownTotalRaw) {
            break;
        }

        size_t toRead = size - copied;
        if (knownTotalRaw > 0) {
            const int64_t remainRaw = knownTotalRaw - rawCursor;
            if (static_cast<int64_t>(toRead) > remainRaw) {
                toRead = static_cast<size_t>(remainRaw);
            }
        }

        const AudioByteReadResult chunk = musify::audio::detail::readCacheAdaptive(
            *cacheSnapshot, rawCursor, out + copied, toRead, priority);

        if (chunk.status == AudioIoStatus::Ok && chunk.bytes_read > 0) {
            cipherSnapshot->decryptAt(
                static_cast<uint64_t>(rawCursor),
                out + copied,
                chunk.bytes_read,
                out + copied);
            copied += chunk.bytes_read;
            rawCursor += static_cast<int64_t>(chunk.bytes_read);
            continue;
        }

        if (chunk.status == AudioIoStatus::Eof) {
            break;
        }

        // Transient seek preemption / cancel (AudioIoStatus::Canceled) must never latch
        // as a sticky failure into mBodyIoError / mBodyErrorMessage.
        if (chunk.status != AudioIoStatus::Canceled) {
            std::lock_guard<std::mutex> lock(mBodyMutex);
            mBodyIoError = chunk.status;
            mBodyErrorStatus = mapIoStatusToEngineStatus(chunk.status);
            mBodyErrorMessage = chunk.message;
        }
        if (copied > 0) {
            result.status = AudioIoStatus::Ok;
            result.bytes_read = copied;
            return result;
        }
        return chunk;
    }

    if (copied > 0) {
        result.status = AudioIoStatus::Ok;
        result.bytes_read = copied;
        return result;
    }
    result.status = AudioIoStatus::Eof;
    return result;
}

void OggPlayPlayByteStream::close() {
    cancel();

    if (mBgThread.joinable()) {
        mBgThread.join();
    }

    std::shared_ptr<spotify::network::HttpRangeStreamCache> cacheToClose;
    std::shared_ptr<spotify::crypto::Aes128Ctr> cipherToWipe;
    {
        std::lock_guard<std::mutex> lock(mBodyMutex);
        cacheToClose = std::move(mCache);
        cipherToWipe = std::move(mCipher);
        mBodyWorkerStarted = false;
        mBodyReady = false;
        mBodyFailed = false;
        mBodyTotalRawSize = -1;
    }
    mBodyAuthorized.store(false, std::memory_order_release);
    if (cipherToWipe) {
        cipherToWipe->wipe();
    }
    if (cacheToClose) {
        cacheToClose->close();
    }

    {
        std::lock_guard<std::mutex> hlk(mHeadMutex);
        if (mHeadFd >= 0) {
            ::close(mHeadFd);
            mHeadFd = -1;
        }
        mHeadIsFinal = false;
    }
}

// ===========================================================================
// HttpByteStream (Unencrypted pass-through HTTP/HTTPS CDN stream)
// ===========================================================================

HttpByteStream::HttpByteStream(const char* url, int64_t knownDurationUs)
    : mKnownDurationUs(knownDurationUs) {
    if (url && url[0] != '\0') {
        std::strncpy(mUrl, url, sizeof(mUrl) - 1);
        mUrl[sizeof(mUrl) - 1] = '\0';
        mUrls.emplace_back(mUrl);
    }
}

HttpByteStream::HttpByteStream(std::vector<std::string> urls,
                               spotify::network::UrlRefreshCallback urlRefreshCb,
                               int64_t knownDurationUs)
    : mUrls(std::move(urls)),
      mUrlRefreshCb(std::move(urlRefreshCb)),
      mKnownDurationUs(knownDurationUs) {
    if (!mUrls.empty()) {
        std::strncpy(mUrl, mUrls.front().c_str(), sizeof(mUrl) - 1);
        mUrl[sizeof(mUrl) - 1] = '\0';
    }
}

HttpByteStream::~HttpByteStream() {
    close();
}

void HttpByteStream::cancel() {
    mCanceled.store(true, std::memory_order_release);
    spotify::network::NativeTrafficController::instance().notifyAllWaiters();
    std::shared_ptr<spotify::network::HttpRangeStreamCache> cacheSnapshot;
    {
        std::lock_guard<std::mutex> lock(mCacheMutex);
        cacheSnapshot = mCache;
    }
    if (cacheSnapshot) {
        cacheSnapshot->cancel();
    }
}

void HttpByteStream::onSeek() {
    std::shared_ptr<spotify::network::HttpRangeStreamCache> cacheSnapshot;
    {
        std::lock_guard<std::mutex> lock(mCacheMutex);
        cacheSnapshot = mCache;
    }
    if (cacheSnapshot) {
        cacheSnapshot->onSeek();
    }
}

void HttpByteStream::preemptPrefetch() {
    onSeek();
}

EngineStatus HttpByteStream::open(std::string* outError) {
    {
        std::lock_guard<std::mutex> lock(mCacheMutex);
        if (mCache && !mCanceled.load(std::memory_order_acquire) && mCache->getSize() > 0) {
            return EngineStatus::Ok;
        }
    }
    close();
    mCanceled.store(false, std::memory_order_release);
    {
        std::lock_guard<std::mutex> lock(mCacheMutex);
        mLastError = AudioIoStatus::Ok;
        mLastErrorMsg.clear();
    }

    if (mUrls.empty()) {
        if (outError) *outError = "Empty CDN URL list";
        return EngineStatus::ErrorInvalidArg;
    }

    auto cache = std::make_shared<spotify::network::HttpRangeStreamCache>(
        mUrls,
        std::vector<std::pair<std::string, std::string>>{},
        mUrlRefreshCb);

    {
        std::lock_guard<std::mutex> lock(mCacheMutex);
        mCache = cache;
    }

    AudioIoStatus openErr = AudioIoStatus::Ok;
    std::string openMsg;
    if (mCanceled.load(std::memory_order_acquire) ||
        !musify::audio::detail::openCacheAdaptive(*cache, openErr, openMsg)) {
        if (outError) *outError = openMsg;
        if (openErr != AudioIoStatus::Canceled) {
            std::lock_guard<std::mutex> lock(mCacheMutex);
            mLastError = openErr;
            mLastErrorMsg = openMsg;
        }
        close();
        return (mCanceled.load(std::memory_order_acquire) || openErr == AudioIoStatus::Canceled)
                   ? EngineStatus::ErrorInvalidState
                   : mapIoStatusToEngineStatus(openErr);
    }
    return EngineStatus::Ok;
}

AudioByteReadResult HttpByteStream::readAt(int64_t offset,
                                           void* buffer,
                                           size_t size,
                                           ByteReadPriority priority) {
    AudioByteReadResult out;
    if (mCanceled.load(std::memory_order_acquire)) {
        out.status = AudioIoStatus::Canceled;
        return out;
    }
    std::shared_ptr<spotify::network::HttpRangeStreamCache> cacheSnapshot;
    {
        std::lock_guard<std::mutex> lock(mCacheMutex);
        cacheSnapshot = mCache;
    }
    if (!cacheSnapshot) {
        out.status = AudioIoStatus::ErrorIO;
        out.message = "HTTP range cache is closed";
        return out;
    }

    out = musify::audio::detail::readCacheAdaptive(*cacheSnapshot, offset, buffer, size, priority);
    // Transient seek preemption / cancel (AudioIoStatus::Canceled) must never latch
    // into mLastError / mLastErrorMsg.
    if (out.status != AudioIoStatus::Ok &&
        out.status != AudioIoStatus::Eof &&
        out.status != AudioIoStatus::Canceled) {
        std::lock_guard<std::mutex> lock(mCacheMutex);
        mLastError = out.status;
        mLastErrorMsg = out.message;
    }
    return out;
}

int64_t HttpByteStream::getSize() const {
    std::shared_ptr<spotify::network::HttpRangeStreamCache> cacheSnapshot;
    {
        std::lock_guard<std::mutex> lock(mCacheMutex);
        cacheSnapshot = mCache;
    }
    return cacheSnapshot ? cacheSnapshot->getSize() : -1;
}

AudioIoStatus HttpByteStream::getLastIoError(std::string* outMessage) const {
    std::lock_guard<std::mutex> lock(mCacheMutex);
    if (outMessage) *outMessage = mLastErrorMsg;
    return mLastError;
}

void HttpByteStream::close() {
    cancel();
    std::shared_ptr<spotify::network::HttpRangeStreamCache> cacheToClose;
    {
        std::lock_guard<std::mutex> lock(mCacheMutex);
        cacheToClose = std::move(mCache);
    }
    if (cacheToClose) {
        cacheToClose->close();
    }
}

#endif // !MUSIFY_AUDIO_HOST_TEST

// ===========================================================================
// Polymorphic Stream Decoder Factory
// ===========================================================================

std::unique_ptr<IAudioStreamDecoder> createAudioStreamDecoder(
    std::shared_ptr<IAudioByteStream> stream,
    bool forceOggVorbis,
    EngineStatus* outOpenError,
    std::string* outOpenErrorMessage) {
    if (outOpenError) *outOpenError = EngineStatus::Ok;
    if (outOpenErrorMessage) outOpenErrorMessage->clear();
    if (!stream) {
        if (outOpenError) *outOpenError = EngineStatus::ErrorInvalidArg;
        return nullptr;
    }
    if (forceOggVorbis) {
        return std::make_unique<musify::audio::OggVorbisStreamDecoder>(std::move(stream));
    }

    // Sniff initial 512 bytes cleanly. Leave HTTP streams warm so Block 0 stays cached in RAM.
    const EngineStatus openSt = stream->open(outOpenErrorMessage);
    if (openSt != EngineStatus::Ok) {
        if (outOpenError) *outOpenError = openSt;
        return nullptr;
    }
    uint8_t probe[512]{};
    const AudioByteReadResult r = stream->readAt(0, probe, sizeof(probe), ByteReadPriority::ActiveStream);
    const bool isOggVorbis =
        (r.status == AudioIoStatus::Ok && containsVorbisIdentification(probe, r.bytes_read));
    if (stream->isLocalFile()) {
        stream->close();
    }
    if (r.status != AudioIoStatus::Ok && r.status != AudioIoStatus::Eof) {
        if (outOpenError) *outOpenError = mapIoStatusToEngineStatus(r.status);
        if (outOpenErrorMessage && outOpenErrorMessage->empty()) {
            *outOpenErrorMessage = r.message;
        }
        return nullptr;
    }
    if (isOggVorbis) {
        return std::make_unique<musify::audio::OggVorbisStreamDecoder>(std::move(stream));
    }

#ifdef __ANDROID__
    return std::make_unique<musify::audio::MediaCodecStreamDecoder>(std::move(stream));
#else
    return std::make_unique<musify::audio::OggVorbisStreamDecoder>(std::move(stream));
#endif
}
