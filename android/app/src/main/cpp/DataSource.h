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

#include <media/NdkMediaDataSource.h>
#include <media/NdkMediaExtractor.h>
#include <media/NdkMediaFormat.h>

// ---------------------------------------------------------------------------
// Engine-wide status and state enums, shared across all native components.
// Integer values are stable across FFI and must match the Dart mirror exactly.
// ---------------------------------------------------------------------------

enum class EngineStatus : int32_t {
    Ok                =  0,
    ErrorInvalidState = -1,
    ErrorCodec        = -2,
    ErrorStream       = -3,
    ErrorIO           = -4,
    ErrorInvalidArg   = -5,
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
// Abstract audio data source interface.
// Provides a configured AMediaExtractor to the single-decoder pipeline.
// ---------------------------------------------------------------------------

class IAudioDataSource {
public:
    virtual ~IAudioDataSource() = default;

    /// Open the data source and configure the internal AMediaExtractor.
    virtual EngineStatus open() = 0;

    /// Trigger optional asynchronous resolution of deferred body segments after initial startup.
    virtual void startBackgroundSetup() {}

    /// True if initial extractor opened with unknown size (-1) for fast TTFA and needs a one-time
    /// extractor reopen once full stream size is known to support Ogg bisect seeking.
    [[nodiscard]] virtual bool needsExtractorReopenForSeek() const { return false; }

    /// Awaits background body availability and reopens AMediaExtractor with known stream length.
    virtual EngineStatus prepareAndReopenExtractorForSeek() { return EngineStatus::Ok; }

    /// Interrupt any active blocking I/O immediately without waiting for timeout.
    virtual void cancel() {}

    /// Abort stale foreground and background range transfers from a superseded seek epoch.
    virtual void onSeek() { preemptPrefetch(); }

    /// Abort stale background read-ahead transfers on user seek.
    virtual void preemptPrefetch() {}

    /// Returns the configured AMediaExtractor (borrowed pointer, owned by this source).
    virtual AMediaExtractor* getExtractor() const = 0;

    /// Audio track index selected within the extractor.
    virtual size_t getSelectedTrack() const = 0;

    /// Sample rate of the selected audio track (Hz).
    virtual int32_t getSampleRate() const = 0;

    /// Channel count of the selected audio track.
    virtual int32_t getChannelCount() const = 0;

    /// Total duration in microseconds.
    virtual int64_t getDurationUs() const = 0;

    /// MIME type of the compressed audio (e.g. "audio/vorbis").
    virtual const char* getMimeType() const = 0;

    /// The AMediaFormat for the selected audio track (borrowed pointer).
    virtual AMediaFormat* getTrackFormat() const = 0;

    /// Release all native resources.
    virtual void close() = 0;
};

// ---------------------------------------------------------------------------
// Local file data source - Active implementation for device audio playback.
// Uses AMediaExtractor with a POSIX file descriptor.
// ---------------------------------------------------------------------------

class LocalFileDataSource final : public IAudioDataSource {
public:
    explicit LocalFileDataSource(const char* filePath);
    ~LocalFileDataSource() override;

    LocalFileDataSource(const LocalFileDataSource&) = delete;
    LocalFileDataSource& operator=(const LocalFileDataSource&) = delete;

    EngineStatus open() override;
    AMediaExtractor* getExtractor() const override;
    size_t getSelectedTrack() const override;
    int32_t getSampleRate() const override;
    int32_t getChannelCount() const override;
    int64_t getDurationUs() const override;
    const char* getMimeType() const override;
    AMediaFormat* getTrackFormat() const override;
    void close() override;

private:
    char mFilePath[4096]{};
    AMediaExtractor* mExtractor{nullptr};
    AMediaFormat* mFormat{nullptr};
    size_t mTrackIndex{0};
    int32_t mSampleRate{0};
    int32_t mChannelCount{0};
    int64_t mDurationUs{0};
    char mMimeType[128]{};
};

// ---------------------------------------------------------------------------
// Unified Ogg Vorbis + PlayPlay Hybrid Data Source
//
// Starts immediately from cleartext Chunk 0 head bytes (`[0..head_len)`) with zero
// `/storage-resolve` or `/playplay` TTFA penalty, then resolves CDN URLs and the
// PlayPlay `f1` payload asynchronously in the background and decrypts `[head_len..N)`
// strictly on-the-fly per `readAt()` call with AES-128-CTR (no plaintext cached in RAM or disk).
// ---------------------------------------------------------------------------

struct OggPlayPlayBodyResult {
    bool ok{false};
    bool restricted{false};
    bool rate_limited{false};
    bool canceled{false};
    std::vector<std::string> cdn_urls;
    spotify::crypto::keymachine::Payload16 obfuscated_key{};
    spotify::network::UrlRefreshCallback url_refresh_cb{nullptr};
    std::string error_message;
};

using OggBodyResolveCallback = std::function<OggPlayPlayBodyResult(
    const spotify::network::CancelPredicate& cancel_pred)>;
using OggBodyErrorCallback = std::function<void(
    EngineStatus status,
    const std::string& message)>;

class OggPlayPlayDataSource final : public IAudioDataSource {
public:
    OggPlayPlayDataSource(std::string fileIdHex,
                          std::string headPath,
                          int64_t knownDurationUs,
                          OggBodyResolveCallback resolveBodyCb,
                          OggBodyErrorCallback errorCb = nullptr);
    ~OggPlayPlayDataSource() override;

    OggPlayPlayDataSource(const OggPlayPlayDataSource&) = delete;
    OggPlayPlayDataSource& operator=(const OggPlayPlayDataSource&) = delete;

    EngineStatus open() override;
    void startBackgroundSetup() override;
    [[nodiscard]] bool needsExtractorReopenForSeek() const override;
    EngineStatus prepareAndReopenExtractorForSeek() override;
    void cancel() override;
    void onSeek() override;
    void preemptPrefetch() override;

    AMediaExtractor* getExtractor() const override;
    size_t getSelectedTrack() const override;
    int32_t getSampleRate() const override;
    int32_t getChannelCount() const override;
    int64_t getDurationUs() const override;
    const char* getMimeType() const override;
    AMediaFormat* getTrackFormat() const override;
    void close() override;

    ssize_t readAt(off64_t offset, void* buffer, size_t size);
    off64_t getSize();
    void onDataSourceClose();

private:
    EngineStatus configureExtractor(bool hideSizeForFastStart);
    bool waitForHeadHeaderReady();
    bool resolveAndOpenBody(bool invokeErrorCallback);
    void ensureBodyWorkerLocked();
    void backgroundWorkerFunc();
    bool waitForBodyReady();

    std::string mFileIdHex;
    std::string mHeadPath;
    int64_t mKnownDurationUs{0};
    OggBodyResolveCallback mResolveBodyCb;
    OggBodyErrorCallback mErrorCb;

    std::mutex mHeadMutex;
    int mHeadFd{-1};
    bool mHeadIsFinal{false};

    off64_t mStreamOffset{0};
    std::atomic<bool> mExtractorSawKnownSize{false};
    std::atomic<bool> mInConfigureExtractor{false};
    std::atomic<bool> mHideSizeInConfigure{false};
    std::atomic<bool> mSuppressCloseCancel{false};
    std::atomic<bool> mCanceled{false};

    std::mutex mBodyMutex;
    std::condition_variable mBodyCv;
    bool mBodyWorkerStarted{false};
    bool mBodyReady{false};
    bool mBodyFailed{false};
    EngineStatus mBodyErrorStatus{EngineStatus::ErrorIO};
    std::string mBodyErrorMessage;
    int64_t mBodyTotalRawSize{-1};
    std::shared_ptr<spotify::network::HttpRangeStreamCache> mCache;
    std::shared_ptr<spotify::crypto::Aes128Ctr> mCipher;
    std::thread mBgThread;

    AMediaExtractor* mExtractor{nullptr};
    AMediaDataSource* mNdkDataSource{nullptr};
    AMediaFormat* mFormat{nullptr};
    size_t mTrackIndex{0};
    int32_t mSampleRate{0};
    int32_t mChannelCount{0};
    int64_t mDurationUs{0};
    char mMimeType[128]{};
};

// ---------------------------------------------------------------------------
// Unencrypted HTTP/HTTPS CDN Data Source - Backed by HttpRangeStreamCache
// over AMediaDataSource for clear pass-through episode/podcast streams.
// ---------------------------------------------------------------------------

class HttpMediaDataSource final : public IAudioDataSource {
public:
    explicit HttpMediaDataSource(const char* url);
    HttpMediaDataSource(
        std::vector<std::string> urls,
        spotify::network::UrlRefreshCallback urlRefreshCb = nullptr);
    ~HttpMediaDataSource() override;

    HttpMediaDataSource(const HttpMediaDataSource&) = delete;
    HttpMediaDataSource& operator=(const HttpMediaDataSource&) = delete;

    EngineStatus open() override;
    void cancel() override;
    void onSeek() override;
    void preemptPrefetch() override;
    AMediaExtractor* getExtractor() const override;
    size_t getSelectedTrack() const override;
    int32_t getSampleRate() const override;
    int32_t getChannelCount() const override;
    int64_t getDurationUs() const override;
    const char* getMimeType() const override;
    AMediaFormat* getTrackFormat() const override;
    void close() override;

    ssize_t readAt(off64_t offset, void* buffer, size_t size);
    off64_t getSize();
    void onDataSourceClose();
    const char* getUrl() const { return mUrl; }

private:
    char mUrl[4096]{};
    std::vector<std::string> mUrls;
    spotify::network::UrlRefreshCallback mUrlRefreshCb;

    std::atomic<bool> mCanceled{false};
    std::mutex mCacheMutex;
    std::shared_ptr<spotify::network::HttpRangeStreamCache> mCache;

    AMediaExtractor* mExtractor{nullptr};
    AMediaDataSource* mNdkDataSource{nullptr};
    AMediaFormat* mFormat{nullptr};
    size_t mTrackIndex{0};
    int32_t mSampleRate{0};
    int32_t mChannelCount{0};
    int64_t mDurationUs{0};
    char mMimeType[128]{};
};
