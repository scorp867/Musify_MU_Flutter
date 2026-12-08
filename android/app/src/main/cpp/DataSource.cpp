#include "DataSource.h"
#include "content_delivery/HeadFileManager.h"
#include "crypto/TrackDecryptor.h"

#include <android/log.h>
#include <fcntl.h>
#include <sys/stat.h>
#include <unistd.h>

#include <algorithm>
#include <chrono>
#include <cstdio>
#include <cstring>
#include <limits>
#include <thread>

#define LOG_TAG "MusifyDataSource"
#define LOGI(...) __android_log_print(ANDROID_LOG_INFO,  LOG_TAG, __VA_ARGS__)
#define LOGE(...) __android_log_print(ANDROID_LOG_ERROR, LOG_TAG, __VA_ARGS__)

namespace {

constexpr int64_t kMinHeadValidBytes = 512;
constexpr int kHeadOpenMaxWaitMs = 4000;

void secureZero(void* ptr, size_t size) noexcept {
    volatile auto* p = static_cast<volatile uint8_t*>(ptr);
    for (size_t i = 0; i < size; ++i) {
        p[i] = 0;
    }
}

/// Shared audio track selector across Local, PlayPlay Ogg, and HTTP extractors.
EngineStatus selectFirstAudioTrack(
    AMediaExtractor* extractor,
    size_t& outTrackIndex,
    AMediaFormat*& outFormat,
    char (&outMimeType)[128],
    int32_t& outSampleRate,
    int32_t& outChannelCount,
    int64_t& outDurationUs,
    const char* contextLabel) {
    const size_t trackCount = AMediaExtractor_getTrackCount(extractor);
    for (size_t i = 0; i < trackCount; ++i) {
        AMediaFormat* format = AMediaExtractor_getTrackFormat(extractor, i);
        const char* mime = nullptr;
        if (AMediaFormat_getString(format, AMEDIAFORMAT_KEY_MIME, &mime) && mime) {
            if (std::strncmp(mime, "audio/", 6) == 0) {
                outTrackIndex = i;
                outFormat = format;
                std::strncpy(outMimeType, mime, sizeof(outMimeType) - 1);
                outMimeType[sizeof(outMimeType) - 1] = '\0';

                int32_t sr = 0;
                AMediaFormat_getInt32(format, AMEDIAFORMAT_KEY_SAMPLE_RATE, &sr);
                outSampleRate = sr;

                int32_t cc = 0;
                AMediaFormat_getInt32(format, AMEDIAFORMAT_KEY_CHANNEL_COUNT, &cc);
                outChannelCount = cc;

                int64_t dur = 0;
                AMediaFormat_getInt64(format, AMEDIAFORMAT_KEY_DURATION, &dur);
                outDurationUs = dur;

                media_status_t selStatus = AMediaExtractor_selectTrack(extractor, i);
                if (selStatus != AMEDIA_OK) {
                    LOGE("AMediaExtractor_selectTrack failed (%s): %d",
                         contextLabel, static_cast<int>(selStatus));
                    AMediaFormat_delete(format);
                    outFormat = nullptr;
                    return EngineStatus::ErrorCodec;
                }
                return EngineStatus::Ok;
            }
        }
        AMediaFormat_delete(format);
    }

    LOGE("No audio track found (%s)", contextLabel);
    return EngineStatus::ErrorIO;
}

/// Scans leading header bytes for Spotify's ~167-byte wrapper page so AMediaExtractor
/// starts cleanly on the canonical `\x01vorbis` BOS `OggS` page.
off64_t detectVorbisStreamOffsetFromBytes(const uint8_t* headerBuf,
                                          ssize_t bytesRead,
                                          const char* label) {
    if (!headerBuf || bytesRead < 35) {
        return 0;
    }
    if (headerBuf[0] == 'O' && headerBuf[1] == 'g' &&
        headerBuf[2] == 'g' && headerBuf[3] == 'S') {
        const bool isDirectVorbis = (headerBuf[5] == 0x02 &&
                                     std::memcmp(&headerBuf[28], "\x01vorbis", 7) == 0);
        if (!isDirectVorbis) {
            for (ssize_t i = 4; i + 35 <= bytesRead; ++i) {
                if (headerBuf[i] == 'O' && headerBuf[i + 1] == 'g' &&
                    headerBuf[i + 2] == 'g' && headerBuf[i + 3] == 'S' &&
                    headerBuf[i + 5] == 0x02 &&
                    std::memcmp(&headerBuf[i + 28], "\x01vorbis", 7) == 0) {
                    LOGI("Detected Spotify Vorbis stream offset at %zd bytes (%s)",
                         i, label);
                    return static_cast<off64_t>(i);
                }
            }
        }
    }
    return 0;
}

off64_t detectVorbisStreamOffsetFromFd(int fd, const char* label) {
    uint8_t headerBuf[512];
    const ssize_t bytesRead = ::pread(fd, headerBuf, sizeof(headerBuf), 0);
    return detectVorbisStreamOffsetFromBytes(headerBuf, bytesRead, label);
}

ssize_t toNdkDataSourceSize(off64_t size) {
    if (size < 0 || size > static_cast<off64_t>(std::numeric_limits<ssize_t>::max())) {
        return -1;
    }
    return static_cast<ssize_t>(size);
}

ssize_t oggPlayPlayReadAtCallback(void* userdata, off64_t offset, void* buffer, size_t size) {
    if (!userdata) return -1;
    return static_cast<OggPlayPlayDataSource*>(userdata)->readAt(offset, buffer, size);
}

ssize_t oggPlayPlayGetSizeCallback(void* userdata) {
    if (!userdata) return -1;
    return toNdkDataSourceSize(static_cast<OggPlayPlayDataSource*>(userdata)->getSize());
}

void oggPlayPlayCloseCallback(void* userdata) {
    if (userdata) {
        static_cast<OggPlayPlayDataSource*>(userdata)->onDataSourceClose();
    }
}

ssize_t httpReadAtCallback(void* userdata, off64_t offset, void* buffer, size_t size) {
    if (!userdata) return -1;
    return static_cast<HttpMediaDataSource*>(userdata)->readAt(offset, buffer, size);
}

ssize_t httpGetSizeCallback(void* userdata) {
    if (!userdata) return -1;
    return toNdkDataSourceSize(static_cast<HttpMediaDataSource*>(userdata)->getSize());
}

void httpCloseCallback(void* userdata) {
    if (userdata) {
        static_cast<HttpMediaDataSource*>(userdata)->onDataSourceClose();
    }
}

} // namespace

// ===========================================================================
// LocalFileDataSource
// ===========================================================================

LocalFileDataSource::LocalFileDataSource(const char* filePath) {
    if (filePath) {
        std::strncpy(mFilePath, filePath, sizeof(mFilePath) - 1);
        mFilePath[sizeof(mFilePath) - 1] = '\0';
    }
}

LocalFileDataSource::~LocalFileDataSource() {
    close();
}

EngineStatus LocalFileDataSource::open() {
    close();

    mExtractor = AMediaExtractor_new();
    if (!mExtractor) {
        LOGE("AMediaExtractor_new failed");
        return EngineStatus::ErrorCodec;
    }

    int fd = ::open(mFilePath, O_RDONLY);
    if (fd < 0) {
        LOGE("Cannot open file: %s", mFilePath);
        AMediaExtractor_delete(mExtractor);
        mExtractor = nullptr;
        return EngineStatus::ErrorIO;
    }

    struct stat st{};
    if (::fstat(fd, &st) != 0) {
        LOGE("fstat failed: %s", mFilePath);
        ::close(fd);
        AMediaExtractor_delete(mExtractor);
        mExtractor = nullptr;
        return EngineStatus::ErrorIO;
    }

    const off64_t streamOffset = detectVorbisStreamOffsetFromFd(fd, mFilePath);
    const off64_t streamLength = (st.st_size > streamOffset)
                                     ? (static_cast<off64_t>(st.st_size) - streamOffset)
                                     : 0;

    media_status_t status = AMediaExtractor_setDataSourceFd(
        mExtractor, fd, streamOffset, streamLength);
    ::close(fd);

    if (status != AMEDIA_OK) {
        LOGE("AMediaExtractor_setDataSourceFd failed: %d", static_cast<int>(status));
        AMediaExtractor_delete(mExtractor);
        mExtractor = nullptr;
        return EngineStatus::ErrorIO;
    }

    return selectFirstAudioTrack(
        mExtractor, mTrackIndex, mFormat, mMimeType,
        mSampleRate, mChannelCount, mDurationUs, mFilePath);
}

AMediaExtractor* LocalFileDataSource::getExtractor() const { return mExtractor; }
size_t LocalFileDataSource::getSelectedTrack() const { return mTrackIndex; }
int32_t LocalFileDataSource::getSampleRate() const { return mSampleRate; }
int32_t LocalFileDataSource::getChannelCount() const { return mChannelCount; }
int64_t LocalFileDataSource::getDurationUs() const { return mDurationUs; }
const char* LocalFileDataSource::getMimeType() const { return mMimeType; }
AMediaFormat* LocalFileDataSource::getTrackFormat() const { return mFormat; }

void LocalFileDataSource::close() {
    if (mFormat) {
        AMediaFormat_delete(mFormat);
        mFormat = nullptr;
    }
    if (mExtractor) {
        AMediaExtractor_delete(mExtractor);
        mExtractor = nullptr;
    }
    mSampleRate = 0;
    mChannelCount = 0;
    mDurationUs = 0;
    mMimeType[0] = '\0';
}

// ===========================================================================
// OggPlayPlayDataSource
// ===========================================================================

OggPlayPlayDataSource::OggPlayPlayDataSource(std::string fileIdHex,
                                             std::string headPath,
                                             int64_t knownDurationUs,
                                             OggBodyResolveCallback resolveBodyCb,
                                             OggBodyErrorCallback errorCb)
    : mFileIdHex(std::move(fileIdHex)),
      mHeadPath(std::move(headPath)),
      mKnownDurationUs(knownDurationUs),
      mResolveBodyCb(std::move(resolveBodyCb)),
      mErrorCb(std::move(errorCb)) {}

OggPlayPlayDataSource::~OggPlayPlayDataSource() {
    close();
}

void OggPlayPlayDataSource::cancel() {
    mCanceled.store(true, std::memory_order_release);
    spotify::content_delivery::HeadFileManager::wakeAllWaiters();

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

void OggPlayPlayDataSource::onSeek() {
    std::shared_ptr<spotify::network::HttpRangeStreamCache> cacheSnapshot;
    {
        std::lock_guard<std::mutex> lock(mBodyMutex);
        cacheSnapshot = mCache;
    }
    if (cacheSnapshot) {
        cacheSnapshot->onSeek();
    }
}

void OggPlayPlayDataSource::preemptPrefetch() {
    onSeek();
}

bool OggPlayPlayDataSource::waitForHeadHeaderReady() {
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

        const bool stillAlive = spotify::content_delivery::HeadFileManager::waitForHeadBytes(
            mHeadPath, kMinHeadValidBytes, 80, mCanceled);
        if (!stillAlive) {
            break;
        }
        std::this_thread::sleep_for(std::chrono::milliseconds(10));
    }

    return false;
}

bool OggPlayPlayDataSource::resolveAndOpenBody(bool invokeErrorCallback) {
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

    auto recordFailure = [&](EngineStatus status, const std::string& msg) {
        {
            std::lock_guard<std::mutex> lock(mBodyMutex);
            mBodyFailed = true;
            mBodyErrorStatus = status;
            mBodyErrorMessage = msg;
        }
        mBodyCv.notify_all();
        if (invokeErrorCallback && mErrorCb && !mCanceled.load(std::memory_order_acquire)) {
            mErrorCb(status, msg);
        }
    };

    if (!body.ok || body.cdn_urls.empty()) {
        std::string errMsg = body.error_message;
        if (errMsg.empty()) {
            if (body.rate_limited) {
                errMsg = "Spotify stream setup rate limited (HTTP 429)";
            } else if (body.restricted) {
                errMsg = "Spotify track is restricted in this region or tier";
            } else {
                errMsg = "Failed to resolve PlayPlay stream or CDN URLs";
            }
        }
        recordFailure(EngineStatus::ErrorIO, errMsg);
        return false;
    }

    spotify::crypto::TrackDecryptor decryptor;
    spotify::crypto::AesKey aesKey = decryptor.deriveAesKey(body.obfuscated_key);
    auto cipher = std::make_shared<spotify::crypto::Aes128Ctr>(aesKey);
    secureZero(aesKey.data(), aesKey.size());

    auto cache = std::make_shared<spotify::network::HttpRangeStreamCache>(
        body.cdn_urls,
        std::vector<std::pair<std::string, std::string>>{},
        body.url_refresh_cb);

    if (mCanceled.load(std::memory_order_acquire) || !cache->open()) {
        cache->close();
        cipher->wipe();
        if (!mCanceled.load(std::memory_order_acquire)) {
            recordFailure(EngineStatus::ErrorIO, "Failed to open encrypted CDN range stream");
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
    mBodyCv.notify_all();

    LOGI("OggPlayPlay body ready for fileId=%s (totalRawBytes=%lld)",
         mFileIdHex.c_str(),
         static_cast<long long>(mBodyTotalRawSize));
    return true;
}

void OggPlayPlayDataSource::ensureBodyWorkerLocked() {
    if (mBodyWorkerStarted || mBodyReady || mBodyFailed ||
        mCanceled.load(std::memory_order_acquire) || !mResolveBodyCb) {
        return;
    }
    mBodyWorkerStarted = true;
    mBgThread = std::thread(&OggPlayPlayDataSource::backgroundWorkerFunc, this);
}

void OggPlayPlayDataSource::startBackgroundSetup() {
    std::lock_guard<std::mutex> lock(mBodyMutex);
    ensureBodyWorkerLocked();
}

void OggPlayPlayDataSource::backgroundWorkerFunc() {
    (void)resolveAndOpenBody(true);
}

bool OggPlayPlayDataSource::waitForBodyReady() {
    std::unique_lock<std::mutex> lock(mBodyMutex);
    mBodyCv.wait(lock, [this]() {
        return mBodyReady || mBodyFailed || mCanceled.load(std::memory_order_acquire);
    });
    return mBodyReady && !mBodyFailed && !mCanceled.load(std::memory_order_acquire);
}

EngineStatus OggPlayPlayDataSource::configureExtractor(bool hideSizeForFastStart) {
    mSuppressCloseCancel.store(true, std::memory_order_release);
    if (mNdkDataSource) {
        AMediaDataSource_setClose(mNdkDataSource, nullptr);
        AMediaDataSource_setUserdata(mNdkDataSource, nullptr);
    }
    if (mFormat) {
        AMediaFormat_delete(mFormat);
        mFormat = nullptr;
    }
    if (mExtractor) {
        AMediaExtractor_delete(mExtractor);
        mExtractor = nullptr;
    }
    if (mNdkDataSource) {
        AMediaDataSource_delete(mNdkDataSource);
        mNdkDataSource = nullptr;
    }
    mSuppressCloseCancel.store(false, std::memory_order_release);

    mExtractor = AMediaExtractor_new();
    if (!mExtractor) {
        LOGE("AMediaExtractor_new failed for OggPlayPlayDataSource");
        return EngineStatus::ErrorCodec;
    }

    mNdkDataSource = AMediaDataSource_new();
    if (!mNdkDataSource) {
        LOGE("AMediaDataSource_new failed for OggPlayPlayDataSource");
        AMediaExtractor_delete(mExtractor);
        mExtractor = nullptr;
        return EngineStatus::ErrorCodec;
    }

    AMediaDataSource_setUserdata(mNdkDataSource, this);
    AMediaDataSource_setReadAt(mNdkDataSource, oggPlayPlayReadAtCallback);
    AMediaDataSource_setGetSize(mNdkDataSource, oggPlayPlayGetSizeCallback);
    AMediaDataSource_setClose(mNdkDataSource, oggPlayPlayCloseCallback);

    mHideSizeInConfigure.store(hideSizeForFastStart, std::memory_order_release);
    mInConfigureExtractor.store(true, std::memory_order_release);
    // Record whether size was exposed at extractor init so seekMs knows if reopen is needed.
    const off64_t reportedSize = getSize();
    mExtractorSawKnownSize.store(reportedSize > 0, std::memory_order_release);

    LOGI("OggPlayPlayDataSource::configureExtractor begin fileId=%s headFd=%d streamOffset=%lld size=%lld hideSize=%d",
         mFileIdHex.c_str(), mHeadFd,
         static_cast<long long>(mStreamOffset), static_cast<long long>(reportedSize),
         hideSizeForFastStart ? 1 : 0);
    const media_status_t status = AMediaExtractor_setDataSourceCustom(mExtractor, mNdkDataSource);
    mInConfigureExtractor.store(false, std::memory_order_release);
    mHideSizeInConfigure.store(false, std::memory_order_release);
    if (status != AMEDIA_OK) {
        LOGE("AMediaExtractor_setDataSourceCustom failed for OggPlayPlay %s: %d",
             mFileIdHex.c_str(), static_cast<int>(status));
        return EngineStatus::ErrorIO;
    }

    int64_t extractorDurUs = 0;
    const EngineStatus trackStatus = selectFirstAudioTrack(
        mExtractor, mTrackIndex, mFormat, mMimeType,
        mSampleRate, mChannelCount, extractorDurUs, mFileIdHex.c_str());
    if (trackStatus != EngineStatus::Ok) {
        return trackStatus;
    }

    mDurationUs = (mKnownDurationUs > 0) ? mKnownDurationUs : extractorDurUs;
    LOGI("Configured OggPlayPlayDataSource fileId=%s: mime=%s sr=%d cc=%d durUs=%lld knownSize=%d",
         mFileIdHex.c_str(),
         mMimeType,
         mSampleRate,
         mChannelCount,
         static_cast<long long>(mDurationUs),
         mExtractorSawKnownSize.load(std::memory_order_relaxed) ? 1 : 0);
    return EngineStatus::Ok;
}

EngineStatus OggPlayPlayDataSource::open() {
    close();
    mCanceled.store(false, std::memory_order_release);
    mInConfigureExtractor.store(false, std::memory_order_release);
    mHideSizeInConfigure.store(false, std::memory_order_release);
    mSuppressCloseCancel.store(false, std::memory_order_release);
    {
        std::lock_guard<std::mutex> lock(mBodyMutex);
        mBodyWorkerStarted = false;
        mBodyReady = false;
        mBodyFailed = false;
        mBodyTotalRawSize = -1;
        mBodyErrorStatus = EngineStatus::ErrorIO;
        mBodyErrorMessage.clear();
    }

    if (waitForHeadHeaderReady()) {
        std::lock_guard<std::mutex> hlk(mHeadMutex);
        mStreamOffset = detectVorbisStreamOffsetFromFd(mHeadFd, mFileIdHex.c_str());
    } else {
        // No cleartext head available (resume seek or head unavailable): resolve encrypted body now.
        if (!resolveAndOpenBody(false)) {
            close();
            return EngineStatus::ErrorIO;
        }
        std::shared_ptr<spotify::network::HttpRangeStreamCache> cacheSnapshot;
        std::shared_ptr<spotify::crypto::Aes128Ctr> cipherSnapshot;
        {
            std::lock_guard<std::mutex> lock(mBodyMutex);
            cacheSnapshot = mCache;
            cipherSnapshot = mCipher;
        }
        if (!cacheSnapshot || !cipherSnapshot) {
            close();
            return EngineStatus::ErrorIO;
        }
        uint8_t headerBuf[512];
        const ssize_t n = cacheSnapshot->readAt(0, headerBuf, sizeof(headerBuf));
        if (n <= 0) {
            close();
            return EngineStatus::ErrorIO;
        }
        cipherSnapshot->decryptAt(0, headerBuf, static_cast<size_t>(n), headerBuf);
        mStreamOffset = detectVorbisStreamOffsetFromBytes(headerBuf, n, mFileIdHex.c_str());
    }

    // Keep getSize() unknown during initial open so Android OggExtractor skips scanning
    // every page to EOF before playback starts; seek reopen exposes exact stream length.
    EngineStatus st = configureExtractor(/*hideSizeForFastStart=*/true);
    bool bodyFailedInOpen = false;
    EngineStatus bodyErr = EngineStatus::ErrorIO;
    {
        std::lock_guard<std::mutex> lock(mBodyMutex);
        bodyFailedInOpen = mBodyFailed;
        bodyErr = mBodyErrorStatus;
    }
    if (st != EngineStatus::Ok || bodyFailedInOpen) {
        close();
        return (st != EngineStatus::Ok) ? st : bodyErr;
    }
    return EngineStatus::Ok;
}

bool OggPlayPlayDataSource::needsExtractorReopenForSeek() const {
    return !mExtractorSawKnownSize.load(std::memory_order_acquire);
}

EngineStatus OggPlayPlayDataSource::prepareAndReopenExtractorForSeek() {
    if (mCanceled.load(std::memory_order_acquire)) {
        return EngineStatus::ErrorInvalidState;
    }

    startBackgroundSetup();
    if (!waitForBodyReady()) {
        std::lock_guard<std::mutex> lock(mBodyMutex);
        return mCanceled.load(std::memory_order_acquire)
                   ? EngineStatus::ErrorInvalidState
                   : mBodyErrorStatus;
    }

    std::shared_ptr<spotify::network::HttpRangeStreamCache> cacheSnapshot;
    {
        std::lock_guard<std::mutex> lock(mBodyMutex);
        cacheSnapshot = mCache;
    }
    if (cacheSnapshot) {
        cacheSnapshot->setSeekScanMode(true);
    }
    const EngineStatus st = configureExtractor(/*hideSizeForFastStart=*/false);
    if (cacheSnapshot) {
        cacheSnapshot->setSeekScanMode(false);
    }
    return st;
}

ssize_t OggPlayPlayDataSource::readAt(off64_t offset, void* buffer, size_t size) {
    if (offset < 0 || !buffer || mCanceled.load(std::memory_order_acquire)) {
        return -1;
    }
    if (size == 0) {
        return 0;
    }

    off64_t rawCursor = offset + mStreamOffset;
    auto* out = static_cast<uint8_t*>(buffer);
    size_t copied = 0;

    while (copied < size) {
        if (mCanceled.load(std::memory_order_acquire)) {
            return -1;
        }

        int64_t knownTotalRaw = -1;
        bool bodyReadySnapshot = false;
        bool bodyFailedSnapshot = false;
        {
            std::lock_guard<std::mutex> lock(mBodyMutex);
            bodyReadySnapshot = mBodyReady;
            bodyFailedSnapshot = mBodyFailed;
            knownTotalRaw = mBodyTotalRawSize;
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
                        const ssize_t n = ::pread(mHeadFd, out + copied, want, rawCursor);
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
                // If we already read bytes from cleartext head and the full encrypted body isn't
                // ready yet, return the short read immediately instead of crossing into a blocking
                // background wait (critical during initial AMediaExtractor_setDataSourceCustom!).
                bool bodyReadyNow = false;
                {
                    std::lock_guard<std::mutex> lock(mBodyMutex);
                    bodyReadyNow = mBodyReady;
                }
                if (!bodyReadyNow) {
                    return static_cast<ssize_t>(copied);
                }
                continue;
            }

            if (headWaitMore) {
                const bool waitOk = spotify::content_delivery::HeadFileManager::waitForHeadBytes(
                    mHeadPath, rawCursor + 1, 80, mCanceled);
                if (waitOk) {
                    std::lock_guard<std::mutex> hlk(mHeadMutex);
                    if (mHeadFd >= 0) {
                        struct stat finalSt {};
                        if (!mHeadIsFinal &&
                            ::stat(mHeadPath.c_str(), &finalSt) == 0 &&
                            finalSt.st_size >= kMinHeadValidBytes) {
                            const int finalFd = ::open(mHeadPath.c_str(), O_RDONLY);
                            if (finalFd >= 0) {
                                ::close(mHeadFd);
                                mHeadFd = finalFd;
                                mHeadIsFinal = true;
                            }
                        }
                        struct stat afterSt {};
                        if (::fstat(mHeadFd, &afterSt) == 0 && rawCursor < afterSt.st_size) {
                            continue;
                        }
                    }
                }
            }
        }

        // Return any bytes already obtained from head before waiting on background resolution.
        if (copied > 0) {
            bool bodyReadyNow = false;
            {
                std::lock_guard<std::mutex> lock(mBodyMutex);
                bodyReadyNow = mBodyReady;
            }
            if (!bodyReadyNow) {
                return static_cast<ssize_t>(copied);
            }
        }

        // During fast-start configureExtractor, do not stall AMediaExtractor sniffers past a
        // completed >=32 KiB Chunk 0 head waiting for background StorageResolve/PlayPlay.
        if (mInConfigureExtractor.load(std::memory_order_acquire) &&
            mHideSizeInConfigure.load(std::memory_order_acquire) &&
            tryHead) {
            bool headFinalAndExhausted = false;
            {
                std::lock_guard<std::mutex> hlk(mHeadMutex);
                struct stat curSt {};
                if (mHeadFd >= 0 && mHeadIsFinal &&
                    ::fstat(mHeadFd, &curSt) == 0 &&
                    curSt.st_size >= 32768 &&
                    rawCursor >= curSt.st_size) {
                    headFinalAndExhausted = true;
                }
            }
            bool bodyReadyNow = false;
            {
                std::lock_guard<std::mutex> lock(mBodyMutex);
                bodyReadyNow = mBodyReady;
            }
            if (headFinalAndExhausted && !bodyReadyNow) {
                return static_cast<ssize_t>(copied);
            }
        }

        // Read encrypted CDN bytes and decrypt strictly on the fly into `out + copied`.
        std::shared_ptr<spotify::network::HttpRangeStreamCache> cacheSnapshot;
        std::shared_ptr<spotify::crypto::Aes128Ctr> cipherSnapshot;
        {
            std::unique_lock<std::mutex> lock(mBodyMutex);
            // Guarantee background worker is started if a reader genuinely demands bytes beyond
            // Chunk 0 head before open()/playback started (prevents deadlock in setDataSourceCustom).
            if (!mBodyReady && !mBodyFailed) {
                LOGI("OggPlayPlayDataSource::readAt awaiting body at offset=%lld rawCursor=%lld copied=%zu (started=%d)",
                     static_cast<long long>(offset), static_cast<long long>(rawCursor),
                     copied, mBodyWorkerStarted ? 1 : 0);
                ensureBodyWorkerLocked();
            }
            mBodyCv.wait(lock, [this]() {
                return mBodyReady || mBodyFailed || mCanceled.load(std::memory_order_acquire);
            });
            if (mCanceled.load(std::memory_order_acquire) || mBodyFailed || !mBodyReady) {
                return -1;
            }
            cacheSnapshot = mCache;
            cipherSnapshot = mCipher;
            knownTotalRaw = mBodyTotalRawSize;
        }

        if (!cacheSnapshot || !cipherSnapshot) {
            return -1;
        }
        if (knownTotalRaw > 0 && rawCursor >= knownTotalRaw) {
            break;
        }

        size_t toRead = size - copied;
        if (knownTotalRaw > 0) {
            const off64_t remainRaw = knownTotalRaw - rawCursor;
            if (static_cast<off64_t>(toRead) > remainRaw) {
                toRead = static_cast<size_t>(remainRaw);
            }
        }

        const ssize_t n = cacheSnapshot->readAt(
            static_cast<int64_t>(rawCursor), out + copied, toRead);
        if (n < 0) {
            return -1;
        }
        if (n == 0) {
            break;
        }

        cipherSnapshot->decryptAt(
            static_cast<uint64_t>(rawCursor),
            out + copied,
            static_cast<size_t>(n),
            out + copied);
        copied += static_cast<size_t>(n);
        rawCursor += n;
    }

    if (copied == 0) {
        std::lock_guard<std::mutex> lock(mBodyMutex);
        if (mBodyFailed) {
            return -1;
        }
    }

    return static_cast<ssize_t>(copied);
}

off64_t OggPlayPlayDataSource::getSize() {
    if (mInConfigureExtractor.load(std::memory_order_acquire) &&
        mHideSizeInConfigure.load(std::memory_order_acquire)) {
        return -1;
    }
    std::lock_guard<std::mutex> lock(mBodyMutex);
    if (!mBodyReady || mBodyTotalRawSize <= mStreamOffset) {
        return -1;
    }
    return static_cast<off64_t>(mBodyTotalRawSize) - mStreamOffset;
}

void OggPlayPlayDataSource::onDataSourceClose() {
    if (mSuppressCloseCancel.load(std::memory_order_acquire)) {
        return;
    }
    cancel();
}

AMediaExtractor* OggPlayPlayDataSource::getExtractor() const { return mExtractor; }
size_t OggPlayPlayDataSource::getSelectedTrack() const { return mTrackIndex; }
int32_t OggPlayPlayDataSource::getSampleRate() const { return mSampleRate; }
int32_t OggPlayPlayDataSource::getChannelCount() const { return mChannelCount; }
int64_t OggPlayPlayDataSource::getDurationUs() const { return mDurationUs; }
const char* OggPlayPlayDataSource::getMimeType() const { return mMimeType; }
AMediaFormat* OggPlayPlayDataSource::getTrackFormat() const { return mFormat; }

void OggPlayPlayDataSource::close() {
    cancel();

    if (mBgThread.joinable()) {
        mBgThread.join();
    }

    if (mFormat) {
        AMediaFormat_delete(mFormat);
        mFormat = nullptr;
    }
    if (mExtractor) {
        AMediaExtractor_delete(mExtractor);
        mExtractor = nullptr;
    }
    if (mNdkDataSource) {
        AMediaDataSource_delete(mNdkDataSource);
        mNdkDataSource = nullptr;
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

    mStreamOffset = 0;
    mExtractorSawKnownSize.store(false, std::memory_order_release);
    mSampleRate = 0;
    mChannelCount = 0;
    mDurationUs = 0;
    mMimeType[0] = '\0';
}

// ===========================================================================
// HttpMediaDataSource (Unencrypted pass-through HTTP/HTTPS AMediaDataSource)
// ===========================================================================

HttpMediaDataSource::HttpMediaDataSource(const char* url) {
    if (url && url[0] != '\0') {
        std::strncpy(mUrl, url, sizeof(mUrl) - 1);
        mUrl[sizeof(mUrl) - 1] = '\0';
        mUrls.emplace_back(mUrl);
    }
}

HttpMediaDataSource::HttpMediaDataSource(
    std::vector<std::string> urls,
    spotify::network::UrlRefreshCallback urlRefreshCb)
    : mUrls(std::move(urls)),
      mUrlRefreshCb(std::move(urlRefreshCb)) {
    if (!mUrls.empty()) {
        std::strncpy(mUrl, mUrls.front().c_str(), sizeof(mUrl) - 1);
        mUrl[sizeof(mUrl) - 1] = '\0';
    }
}

HttpMediaDataSource::~HttpMediaDataSource() {
    close();
}

void HttpMediaDataSource::cancel() {
    mCanceled.store(true, std::memory_order_release);
    std::shared_ptr<spotify::network::HttpRangeStreamCache> cacheSnapshot;
    {
        std::lock_guard<std::mutex> lock(mCacheMutex);
        cacheSnapshot = mCache;
    }
    if (cacheSnapshot) {
        cacheSnapshot->cancel();
    }
}

void HttpMediaDataSource::onSeek() {
    std::shared_ptr<spotify::network::HttpRangeStreamCache> cacheSnapshot;
    {
        std::lock_guard<std::mutex> lock(mCacheMutex);
        cacheSnapshot = mCache;
    }
    if (cacheSnapshot) {
        cacheSnapshot->onSeek();
    }
}

void HttpMediaDataSource::preemptPrefetch() {
    onSeek();
}

EngineStatus HttpMediaDataSource::open() {
    close();
    mCanceled.store(false, std::memory_order_release);

    if (mUrls.empty()) {
        LOGE("HttpMediaDataSource::open called with empty CDN URL list");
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

    if (mCanceled.load(std::memory_order_acquire) || !cache->open()) {
        LOGE("HttpRangeStreamCache::open failed for %s", mUrl);
        close();
        return EngineStatus::ErrorIO;
    }

    mExtractor = AMediaExtractor_new();
    if (!mExtractor) {
        LOGE("AMediaExtractor_new failed for HTTP data source");
        close();
        return EngineStatus::ErrorCodec;
    }

    mNdkDataSource = AMediaDataSource_new();
    if (!mNdkDataSource) {
        LOGE("AMediaDataSource_new failed for HTTP data source");
        close();
        return EngineStatus::ErrorCodec;
    }

    AMediaDataSource_setUserdata(mNdkDataSource, this);
    AMediaDataSource_setReadAt(mNdkDataSource, httpReadAtCallback);
    AMediaDataSource_setGetSize(mNdkDataSource, httpGetSizeCallback);
    AMediaDataSource_setClose(mNdkDataSource, httpCloseCallback);

    media_status_t status = AMediaExtractor_setDataSourceCustom(mExtractor, mNdkDataSource);
    if (status != AMEDIA_OK) {
        LOGE("AMediaExtractor_setDataSourceCustom failed for URL %s: %d",
             mUrl, static_cast<int>(status));
        close();
        return EngineStatus::ErrorIO;
    }

    EngineStatus trackStatus = selectFirstAudioTrack(
        mExtractor, mTrackIndex, mFormat, mMimeType,
        mSampleRate, mChannelCount, mDurationUs, mUrl);
    if (trackStatus != EngineStatus::Ok) {
        return trackStatus;
    }

    LOGI("Selected clear HTTP audio track %zu: mime=%s sr=%d cc=%d dur=%lldus",
         mTrackIndex, mMimeType, mSampleRate, mChannelCount, static_cast<long long>(mDurationUs));
    return EngineStatus::Ok;
}

ssize_t HttpMediaDataSource::readAt(off64_t offset, void* buffer, size_t size) {
    if (mCanceled.load(std::memory_order_acquire)) {
        return -1;
    }
    std::shared_ptr<spotify::network::HttpRangeStreamCache> cacheSnapshot;
    {
        std::lock_guard<std::mutex> lock(mCacheMutex);
        cacheSnapshot = mCache;
    }
    if (!cacheSnapshot) {
        return -1;
    }
    return cacheSnapshot->readAt(static_cast<int64_t>(offset), buffer, size);
}

off64_t HttpMediaDataSource::getSize() {
    std::shared_ptr<spotify::network::HttpRangeStreamCache> cacheSnapshot;
    {
        std::lock_guard<std::mutex> lock(mCacheMutex);
        cacheSnapshot = mCache;
    }
    if (!cacheSnapshot) {
        return -1;
    }
    return static_cast<off64_t>(cacheSnapshot->getSize());
}

void HttpMediaDataSource::onDataSourceClose() {
    cancel();
}

AMediaExtractor* HttpMediaDataSource::getExtractor() const { return mExtractor; }
size_t HttpMediaDataSource::getSelectedTrack() const { return mTrackIndex; }
int32_t HttpMediaDataSource::getSampleRate() const { return mSampleRate; }
int32_t HttpMediaDataSource::getChannelCount() const { return mChannelCount; }
int64_t HttpMediaDataSource::getDurationUs() const { return mDurationUs; }
const char* HttpMediaDataSource::getMimeType() const { return mMimeType; }
AMediaFormat* HttpMediaDataSource::getTrackFormat() const { return mFormat; }

void HttpMediaDataSource::close() {
    cancel();

    if (mFormat) {
        AMediaFormat_delete(mFormat);
        mFormat = nullptr;
    }
    if (mExtractor) {
        AMediaExtractor_delete(mExtractor);
        mExtractor = nullptr;
    }
    if (mNdkDataSource) {
        AMediaDataSource_delete(mNdkDataSource);
        mNdkDataSource = nullptr;
    }

    std::shared_ptr<spotify::network::HttpRangeStreamCache> cacheToClose;
    {
        std::lock_guard<std::mutex> lock(mCacheMutex);
        cacheToClose = std::move(mCache);
    }
    if (cacheToClose) {
        cacheToClose->close();
    }

    mSampleRate = 0;
    mChannelCount = 0;
    mDurationUs = 0;
    mMimeType[0] = '\0';
}
