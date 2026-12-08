#include "NativeDecoder.h"

#include <algorithm>
#include <cstring>
#include <limits>
#include <vector>

#ifdef __ANDROID__
#include <android/log.h>
#include <fcntl.h>
#include <sys/resource.h>
#include <unistd.h>
#define LOG_TAG "MusifyDecoder"
#define LOGI(...) __android_log_print(ANDROID_LOG_INFO,  LOG_TAG, __VA_ARGS__)
#define LOGW(...) __android_log_print(ANDROID_LOG_WARN,  LOG_TAG, __VA_ARGS__)
#define LOGE(...) __android_log_print(ANDROID_LOG_ERROR, LOG_TAG, __VA_ARGS__)
#else
#define LOGI(...) ((void)0)
#define LOGW(...) ((void)0)
#define LOGE(...) ((void)0)
#endif

namespace musify::audio {

namespace {

constexpr int kAudioThreadPriority = -4; // THREAD_PRIORITY_AUDIO
constexpr size_t kMinRingSpaceToRun = 512;

#ifdef __ANDROID__
constexpr int64_t kCodecTimeoutUs = 2000;

ssize_t toNdkSize(int64_t sz) noexcept {
    if (sz < 0 || sz > static_cast<int64_t>(std::numeric_limits<ssize_t>::max())) {
        return -1;
    }
    return static_cast<ssize_t>(sz);
}

ssize_t ndkReadAtTrampoline(void* userdata, off64_t offset, void* buffer, size_t size) {
    if (!userdata) return -1;
    return static_cast<MediaCodecStreamDecoder*>(userdata)->onNdkReadAt(offset, buffer, size);
}

ssize_t ndkGetSizeTrampoline(void* userdata) {
    if (!userdata) return -1;
    return static_cast<MediaCodecStreamDecoder*>(userdata)->onNdkGetSize();
}

void ndkCloseTrampoline(void* userdata) {
    if (userdata) {
        static_cast<MediaCodecStreamDecoder*>(userdata)->onNdkClose();
    }
}

DecoderReadStatus mapIoToDecoderStatus(AudioIoStatus st) noexcept {
    switch (st) {
        case AudioIoStatus::Ok:
        case AudioIoStatus::Eof:
            return DecoderReadStatus::Ok;
        case AudioIoStatus::Canceled:
            return DecoderReadStatus::Canceled;
        case AudioIoStatus::ErrorAuth:
            return DecoderReadStatus::ErrorAuth;
        case AudioIoStatus::ErrorTimeout:
            return DecoderReadStatus::ErrorTimeout;
        case AudioIoStatus::ErrorOffline:
            return DecoderReadStatus::ErrorOffline;
        case AudioIoStatus::ErrorIO:
            return DecoderReadStatus::ErrorIO;
    }
    return DecoderReadStatus::ErrorIO;
}
#endif

} // namespace

#ifdef __ANDROID__

// ===========================================================================
// MediaCodecStreamDecoder (polymorphic non-Ogg fallback)
// ===========================================================================

MediaCodecStreamDecoder::MediaCodecStreamDecoder(std::shared_ptr<IAudioByteStream> stream)
    : mByteStream(std::move(stream)) {}

MediaCodecStreamDecoder::~MediaCodecStreamDecoder() {
    close();
}

ssize_t MediaCodecStreamDecoder::onNdkReadAt(off64_t offset, void* buffer, size_t size) {
    if (!mByteStream || mCanceled.load(std::memory_order_acquire) || offset < 0 || !buffer) {
        return -1;
    }
    if (size == 0) {
        return 0;
    }
    const AudioByteReadResult r = mByteStream->readAt(
        static_cast<int64_t>(offset), buffer, size, ByteReadPriority::ActiveStream);
    if (r.status == AudioIoStatus::Ok) {
        mLastReadCanceled.store(false, std::memory_order_release);
        return static_cast<ssize_t>(r.bytes_read);
    }
    if (r.status == AudioIoStatus::Eof) {
        mLastReadCanceled.store(false, std::memory_order_release);
        return 0;
    }
    if (r.status == AudioIoStatus::Canceled) {
        mLastReadCanceled.store(true, std::memory_order_release);
    }
    return -1;
}

ssize_t MediaCodecStreamDecoder::onNdkGetSize() {
    if (!mByteStream) return -1;
    return toNdkSize(mByteStream->getSize());
}

void MediaCodecStreamDecoder::onNdkClose() {
    if (mSuppressCloseCancel.load(std::memory_order_acquire)) {
        return;
    }
    cancel();
}

void MediaCodecStreamDecoder::startBackgroundSetup() {
    if (mByteStream) {
        mByteStream->startBackgroundSetup();
    }
}

void MediaCodecStreamDecoder::cancel() {
    mCanceled.store(true, std::memory_order_release);
    if (mByteStream) {
        mByteStream->cancel();
    }
}

void MediaCodecStreamDecoder::onSeek() {
    mLastReadCanceled.store(false, std::memory_order_release);
    if (mByteStream) {
        mByteStream->onSeek();
    }
}

EngineStatus MediaCodecStreamDecoder::open(std::string* outError) {
    close();
    mCanceled.store(false, std::memory_order_release);

    if (!mByteStream) {
        if (outError) *outError = "Null byte stream";
        return EngineStatus::ErrorInvalidArg;
    }

    if (mByteStream->getSize() < 0) {
        const EngineStatus bsStatus = mByteStream->open(outError);
        if (bsStatus != EngineStatus::Ok) {
            return bsStatus;
        }
    }

    mExtractor = AMediaExtractor_new();
    if (!mExtractor) {
        if (outError) *outError = "AMediaExtractor_new failed";
        return EngineStatus::ErrorCodec;
    }

    media_status_t status = AMEDIA_ERROR_UNKNOWN;
    if (mByteStream->isLocalFile() && mByteStream->getLocalFilePath() != nullptr) {
        const int fd = ::open(mByteStream->getLocalFilePath(), O_RDONLY);
        if (fd < 0) {
            if (outError) *outError = "Cannot open local audio file";
            close();
            return EngineStatus::ErrorIO;
        }
        const int64_t len = std::max<int64_t>(0, mByteStream->getSize());
        status = AMediaExtractor_setDataSourceFd(mExtractor, fd, 0, len);
        ::close(fd);
    } else {
        mNdkDataSource = AMediaDataSource_new();
        if (!mNdkDataSource) {
            if (outError) *outError = "AMediaDataSource_new failed";
            close();
            return EngineStatus::ErrorCodec;
        }
        AMediaDataSource_setUserdata(mNdkDataSource, this);
        AMediaDataSource_setReadAt(mNdkDataSource, ndkReadAtTrampoline);
        AMediaDataSource_setGetSize(mNdkDataSource, ndkGetSizeTrampoline);
        AMediaDataSource_setClose(mNdkDataSource, ndkCloseTrampoline);
        status = AMediaExtractor_setDataSourceCustom(mExtractor, mNdkDataSource);
    }

    if (status != AMEDIA_OK) {
        std::string ioMsg;
        const AudioIoStatus ioErr = mByteStream->getLastIoError(&ioMsg);
        if (ioErr != AudioIoStatus::Ok) {
            if (outError) *outError = ioMsg;
            close();
            return mapIoStatusToEngineStatus(ioErr);
        }
        if (outError) *outError = "AMediaExtractor_setDataSource failed";
        close();
        return EngineStatus::ErrorIO;
    }

    bool foundTrack = false;
    const size_t trackCount = AMediaExtractor_getTrackCount(mExtractor);
    for (size_t i = 0; i < trackCount; ++i) {
        AMediaFormat* fmt = AMediaExtractor_getTrackFormat(mExtractor, i);
        const char* mime = nullptr;
        if (fmt && AMediaFormat_getString(fmt, AMEDIAFORMAT_KEY_MIME, &mime) && mime &&
            std::strncmp(mime, "audio/", 6) == 0) {
            std::strncpy(mMimeType, mime, sizeof(mMimeType) - 1);
            mMimeType[sizeof(mMimeType) - 1] = '\0';
            AMediaFormat_getInt32(fmt, AMEDIAFORMAT_KEY_SAMPLE_RATE, &mSampleRate);
            AMediaFormat_getInt32(fmt, AMEDIAFORMAT_KEY_CHANNEL_COUNT, &mChannelCount);
            AMediaFormat_getInt64(fmt, AMEDIAFORMAT_KEY_DURATION, &mDurationUs);
            if (AMediaExtractor_selectTrack(mExtractor, i) == AMEDIA_OK) {
                mFormat = fmt;
                foundTrack = true;
                break;
            }
        }
        if (fmt) {
            AMediaFormat_delete(fmt);
        }
    }

    if (!foundTrack || mSampleRate <= 0 || mChannelCount <= 0) {
        if (outError) *outError = "No valid audio track found in non-Ogg stream";
        close();
        return EngineStatus::ErrorCodec;
    }

    if (mDurationUs <= 0 && mByteStream->getKnownDurationUs() > 0) {
        mDurationUs = mByteStream->getKnownDurationUs();
    }

    mCodec = AMediaCodec_createDecoderByType(mMimeType);
    if (!mCodec) {
        if (outError) *outError = std::string("AMediaCodec_createDecoderByType failed for ") + mMimeType;
        close();
        return EngineStatus::ErrorCodec;
    }

    AMediaFormat* configFormat = AMediaFormat_new();
    AMediaFormat_setString(configFormat, AMEDIAFORMAT_KEY_MIME, mMimeType);
    AMediaFormat_setInt32(configFormat, AMEDIAFORMAT_KEY_SAMPLE_RATE, mSampleRate);
    AMediaFormat_setInt32(configFormat, AMEDIAFORMAT_KEY_CHANNEL_COUNT, mChannelCount);
    if (mDurationUs > 0) {
        AMediaFormat_setInt64(configFormat, AMEDIAFORMAT_KEY_DURATION, mDurationUs);
    }
    void* csd = nullptr;
    size_t csdSize = 0;
    if (AMediaFormat_getBuffer(mFormat, "csd-0", &csd, &csdSize) && csd && csdSize > 0) {
        AMediaFormat_setBuffer(configFormat, "csd-0", csd, csdSize);
    }
    if (AMediaFormat_getBuffer(mFormat, "csd-1", &csd, &csdSize) && csd && csdSize > 0) {
        AMediaFormat_setBuffer(configFormat, "csd-1", csd, csdSize);
    }
    int32_t aacProfile = 0;
    if (AMediaFormat_getInt32(mFormat, "aac-profile", &aacProfile)) {
        AMediaFormat_setInt32(configFormat, "aac-profile", aacProfile);
    }

    const media_status_t cfgSt = AMediaCodec_configure(mCodec, configFormat, nullptr, nullptr, 0);
    AMediaFormat_delete(configFormat);
    if (cfgSt != AMEDIA_OK || AMediaCodec_start(mCodec) != AMEDIA_OK) {
        if (outError) *outError = "AMediaCodec configure/start failed";
        close();
        return EngineStatus::ErrorCodec;
    }

    mOutputIsFloat = false;
    AMediaFormat* outFmt = AMediaCodec_getOutputFormat(mCodec);
    if (outFmt) {
        int32_t pcmEnc = 2;
        if (AMediaFormat_getInt32(outFmt, "pcm-encoding", &pcmEnc)) {
            mOutputIsFloat = (pcmEnc == 4);
        }
        int32_t outCc = 0;
        if (AMediaFormat_getInt32(outFmt, AMEDIAFORMAT_KEY_CHANNEL_COUNT, &outCc) && outCc > 0) {
            mChannelCount = outCc;
        }
        AMediaFormat_delete(outFmt);
    }

    mInputEos = false;
    mOutputEos = false;
    mOverflowReadPosFrames = 0;
    mOverflowTotalFrames = 0;
    return EngineStatus::Ok;
}

bool MediaCodecStreamDecoder::feedInput(DecoderReadStatus* outErrStatus, std::string* outErrMsg) {
    const ssize_t inputIdx = AMediaCodec_dequeueInputBuffer(mCodec, kCodecTimeoutUs);
    if (inputIdx < 0) {
        return false;
    }
    size_t cap = 0;
    uint8_t* buf = AMediaCodec_getInputBuffer(mCodec, static_cast<size_t>(inputIdx), &cap);
    if (!buf) {
        return false;
    }

    const ssize_t sampleSize = AMediaExtractor_readSampleData(mExtractor, buf, cap);
    if (sampleSize > 0) {
        const int64_t pts = AMediaExtractor_getSampleTime(mExtractor);
        const uint64_t safePts = static_cast<uint64_t>(std::max<int64_t>(0, pts));
        (void)AMediaCodec_queueInputBuffer(
            mCodec, static_cast<size_t>(inputIdx), 0, static_cast<size_t>(sampleSize), safePts, 0);
        AMediaExtractor_advance(mExtractor);
        return true;
    }

    if (mCanceled.load(std::memory_order_acquire) ||
        mLastReadCanceled.exchange(false, std::memory_order_acq_rel)) {
        (void)AMediaCodec_queueInputBuffer(mCodec, static_cast<size_t>(inputIdx), 0, 0, 0, 0);
        *outErrStatus = DecoderReadStatus::Canceled;
        return false;
    }

    // Check underlying byte stream error BEFORE declaring EOS so network/403/timeout failures
    // propagate explicitly rather than cutting off playback as EndOfStream!
    if (mByteStream) {
        std::string ioMsg;
        const AudioIoStatus ioErr = mByteStream->getLastIoError(&ioMsg);
        if (ioErr != AudioIoStatus::Ok && ioErr != AudioIoStatus::Eof) {
            (void)AMediaCodec_queueInputBuffer(mCodec, static_cast<size_t>(inputIdx), 0, 0, 0, 0);
            *outErrStatus = mapIoToDecoderStatus(ioErr);
            if (outErrMsg) *outErrMsg = std::move(ioMsg);
            return false;
        }
    }

    (void)AMediaCodec_queueInputBuffer(
        mCodec, static_cast<size_t>(inputIdx), 0, 0, 0, AMEDIACODEC_BUFFER_FLAG_END_OF_STREAM);
    mInputEos = true;
    return true;
}

bool MediaCodecStreamDecoder::drainCodecOutput(DecoderReadStatus* outErrStatus, std::string* outErrMsg) {
    AMediaCodecBufferInfo info{};
    const ssize_t outIdx = AMediaCodec_dequeueOutputBuffer(mCodec, &info, kCodecTimeoutUs);
    if (outIdx == AMEDIACODEC_INFO_OUTPUT_FORMAT_CHANGED) {
        AMediaFormat* newFmt = AMediaCodec_getOutputFormat(mCodec);
        if (newFmt) {
            int32_t pcmEnc = 2;
            if (AMediaFormat_getInt32(newFmt, "pcm-encoding", &pcmEnc)) {
                mOutputIsFloat = (pcmEnc == 4);
            }
            int32_t cc = 0;
            if (AMediaFormat_getInt32(newFmt, AMEDIAFORMAT_KEY_CHANNEL_COUNT, &cc) && cc > 0) {
                mChannelCount = cc;
            }
            int32_t sr = 0;
            if (AMediaFormat_getInt32(newFmt, AMEDIAFORMAT_KEY_SAMPLE_RATE, &sr) && sr > 0) {
                mSampleRate = sr;
            }
            AMediaFormat_delete(newFmt);
        }
        return true;
    }
    if (outIdx < 0) {
        return false;
    }

    if (info.size > 0) {
        size_t outBufSize = 0;
        uint8_t* outBuf = AMediaCodec_getOutputBuffer(mCodec, static_cast<size_t>(outIdx), &outBufSize);
        if (outBuf) {
            const size_t bytesPerSample = mOutputIsFloat ? sizeof(float) : sizeof(int16_t);
            const size_t totalSamples = static_cast<size_t>(info.size) / bytesPerSample;
            const size_t ch = static_cast<size_t>(std::max(1, mChannelCount));
            const size_t frames = totalSamples / ch;
            mOverflowStereo.resize(frames * RingBuffer::kChannelCount);
            mOverflowReadPosFrames = 0;
            mOverflowTotalFrames = frames;
            mOverflowPtsUs = info.presentationTimeUs;

            if (mOutputIsFloat) {
                const auto* src = reinterpret_cast<const float*>(outBuf + info.offset);
                for (size_t i = 0; i < frames; ++i) {
                    if (ch == 1) {
                        mOverflowStereo[i * 2] = src[i];
                        mOverflowStereo[i * 2 + 1] = src[i];
                    } else {
                        mOverflowStereo[i * 2] = src[i * ch];
                        mOverflowStereo[i * 2 + 1] = src[i * ch + 1];
                    }
                }
            } else {
                const auto* src = reinterpret_cast<const int16_t*>(outBuf + info.offset);
                constexpr float kInv32768 = 1.0f / 32768.0f;
                for (size_t i = 0; i < frames; ++i) {
                    if (ch == 1) {
                        const float s = static_cast<float>(src[i]) * kInv32768;
                        mOverflowStereo[i * 2] = s;
                        mOverflowStereo[i * 2 + 1] = s;
                    } else {
                        mOverflowStereo[i * 2] = static_cast<float>(src[i * ch]) * kInv32768;
                        mOverflowStereo[i * 2 + 1] = static_cast<float>(src[i * ch + 1]) * kInv32768;
                    }
                }
            }
        }
    }

    AMediaCodec_releaseOutputBuffer(mCodec, static_cast<size_t>(outIdx), false);
    if (info.flags & AMEDIACODEC_BUFFER_FLAG_END_OF_STREAM) {
        if (mCanceled.load(std::memory_order_acquire) ||
            mLastReadCanceled.exchange(false, std::memory_order_acq_rel)) {
            *outErrStatus = DecoderReadStatus::Canceled;
            return false;
        }
        if (mByteStream) {
            std::string ioMsg;
            const AudioIoStatus ioErr = mByteStream->getLastIoError(&ioMsg);
            if (ioErr != AudioIoStatus::Ok && ioErr != AudioIoStatus::Eof) {
                *outErrStatus = mapIoToDecoderStatus(ioErr);
                if (outErrMsg) *outErrMsg = std::move(ioMsg);
                return false;
            }
        }
        mOutputEos = true;
    }
    return true;
}

PcmDecodeResult MediaCodecStreamDecoder::readFrames(float* outStereoFloat, size_t maxFrames) {
    PcmDecodeResult res;
    if (!mCodec || !mExtractor) {
        res.status = DecoderReadStatus::ErrorCodec;
        res.error_message = "MediaCodecStreamDecoder not open";
        return res;
    }
    if (!outStereoFloat || maxFrames == 0) {
        res.status = DecoderReadStatus::Ok;
        return res;
    }

    size_t copied = 0;
    bool setPts = false;

    while (copied < maxFrames) {
        if (mCanceled.load(std::memory_order_acquire)) {
            res.status = DecoderReadStatus::Canceled;
            res.frames_decoded = copied;
            return res;
        }

        if (mOverflowReadPosFrames < mOverflowTotalFrames) {
            if (!setPts) {
                res.pts_us = mOverflowPtsUs;
                setPts = true;
            }
            const size_t avail = mOverflowTotalFrames - mOverflowReadPosFrames;
            const size_t take = std::min(maxFrames - copied, avail);
            std::memcpy(
                outStereoFloat + copied * RingBuffer::kChannelCount,
                &mOverflowStereo[mOverflowReadPosFrames * RingBuffer::kChannelCount],
                take * RingBuffer::kChannelCount * sizeof(float));
            mOverflowReadPosFrames += take;
            copied += take;
            continue;
        }

        if (mOutputEos) {
            res.status = (copied > 0) ? DecoderReadStatus::Ok : DecoderReadStatus::EndOfStream;
            res.frames_decoded = copied;
            return res;
        }

        DecoderReadStatus errStatus = DecoderReadStatus::Ok;
        std::string errMsg;
        if (!mInputEos) {
            (void)feedInput(&errStatus, &errMsg);
            if (errStatus != DecoderReadStatus::Ok) {
                res.status = errStatus;
                res.frames_decoded = copied;
                res.error_message = std::move(errMsg);
                return res;
            }
        }

        (void)drainCodecOutput(&errStatus, &errMsg);
        if (errStatus != DecoderReadStatus::Ok) {
            res.status = errStatus;
            res.frames_decoded = copied;
            res.error_message = std::move(errMsg);
            return res;
        }

        if (copied > 0 && mOverflowReadPosFrames >= mOverflowTotalFrames && !mOutputEos) {
            // Return decoded chunk promptly without spinning on codec dequeue
            break;
        }
    }

    res.status = DecoderReadStatus::Ok;
    res.frames_decoded = copied;
    return res;
}

EngineStatus MediaCodecStreamDecoder::seekUs(int64_t targetUs,
                                             int64_t* outLandedUs,
                                             std::string* outError) {
    if (!mExtractor || !mCodec) {
        return EngineStatus::ErrorInvalidState;
    }
    mLastReadCanceled.store(false, std::memory_order_release);
    if (mByteStream) {
        mByteStream->onSeek();
    }
    const int64_t clampedUs = std::max<int64_t>(0, targetUs);
    const media_status_t st = AMediaExtractor_seekTo(
        mExtractor, clampedUs, AMEDIAEXTRACTOR_SEEK_CLOSEST_SYNC);
    if (st != AMEDIA_OK) {
        if (outError) *outError = "AMediaExtractor_seekTo failed";
        return EngineStatus::ErrorIO;
    }
    AMediaCodec_flush(mCodec);
    mInputEos = false;
    mOutputEos = false;
    mOverflowReadPosFrames = 0;
    mOverflowTotalFrames = 0;

    const int64_t pts = AMediaExtractor_getSampleTime(mExtractor);
    if (outLandedUs) {
        *outLandedUs = (pts >= 0) ? pts : clampedUs;
    }
    return EngineStatus::Ok;
}

void MediaCodecStreamDecoder::close() {
    cancel();
    mSuppressCloseCancel.store(true, std::memory_order_release);
    if (mNdkDataSource) {
        AMediaDataSource_setClose(mNdkDataSource, nullptr);
        AMediaDataSource_setUserdata(mNdkDataSource, nullptr);
    }
    if (mCodec) {
        AMediaCodec_stop(mCodec);
        AMediaCodec_delete(mCodec);
        mCodec = nullptr;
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
    if (mByteStream) {
        mByteStream->close();
    }
    mSampleRate = 0;
    mChannelCount = 2;
    mDurationUs = 0;
    mMimeType[0] = '\0';
}

#endif // __ANDROID__

// ===========================================================================
// DecoderSlotRunner (cross-platform polymorphic decoder + resampler -> RingBuffer)
// ===========================================================================

DecoderSlotRunner::DecoderSlotRunner(RingBuffer& ringBuffer,
                                     std::shared_ptr<IAudioStreamDecoder> decoder,
                                     int32_t mixerSampleRate,
                                     WakeCallback wakeCb)
    : mRingBuffer(ringBuffer),
      mDecoder(std::move(decoder)),
      mMixerSampleRate(mixerSampleRate > 0 ? mixerSampleRate : 48000),
      mWakeCallback(std::move(wakeCb)) {
    const int32_t srcRate = (mDecoder && mDecoder->getSampleRate() > 0)
                                ? mDecoder->getSampleRate()
                                : mMixerSampleRate;
    mResampler.configure(srcRate, mMixerSampleRate);
}

DecoderSlotRunner::~DecoderSlotRunner() {
    stop();
}

void DecoderSlotRunner::signalWake() noexcept {
    if (mWakeCallback) {
        mWakeCallback();
    }
}

EngineStatus DecoderSlotRunner::start() {
    if (!mDecoder) {
        return EngineStatus::ErrorInvalidArg;
    }
    stopWorkerThreadOnly();

    mActiveRingEpoch = mRingBuffer.currentEpoch();
    mShouldStop.store(false, std::memory_order_release);
    mEndOfStream.store(false, std::memory_order_release);
    mFatalErrorStatus.store(EngineStatus::Ok, std::memory_order_release);
    {
        std::lock_guard<std::mutex> lock(mErrorMutex);
        mFatalErrorMessage.clear();
    }
    mResampler.reset();

    mThread = std::thread(&DecoderSlotRunner::threadFunc, this);
    return EngineStatus::Ok;
}

void DecoderSlotRunner::stopWorkerThreadOnly() {
    mShouldStop.store(true, std::memory_order_release);
    mWakeCv.notify_all();
    if (mThread.joinable()) {
        mThread.join();
    }
}

void DecoderSlotRunner::stop() {
    mShouldStop.store(true, std::memory_order_release);
    if (mDecoder) {
        mDecoder->cancel();
    }
    mWakeCv.notify_all();
    if (mThread.joinable()) {
        mThread.join();
    }
}

void DecoderSlotRunner::requestSeek(int64_t positionUs, uint64_t seekGeneration) {
    {
        std::lock_guard<std::mutex> lock(mSeekResultMutex);
        mActualSeekMs = -1;
        mActualSeekGeneration = 0;
    }
    mSeekGeneration.store(seekGeneration, std::memory_order_release);
    mSeekTargetUs.store(positionUs, std::memory_order_release);
    mSeekRequested.store(true, std::memory_order_release);
    if (mDecoder) {
        mDecoder->onSeek();
    }
    mWakeCv.notify_all();
}

void DecoderSlotRunner::notifyRingSpaceAvailable() noexcept {
    mWakeCv.notify_one();
}

void DecoderSlotRunner::pushResampledToRing(const float* stereoMixerFrames, size_t frameCount) {
    size_t offset = 0;
    size_t remaining = frameCount;
    while (remaining > 0 &&
           !mShouldStop.load(std::memory_order_acquire) &&
           !mSeekRequested.load(std::memory_order_acquire)) {
        const size_t space = mRingBuffer.availableToWrite();
        if (space == 0) {
            std::unique_lock<std::mutex> lock(mWakeMutex);
            mWakeCv.wait(lock, [this]() {
                return mShouldStop.load(std::memory_order_acquire) ||
                       mSeekRequested.load(std::memory_order_acquire) ||
                       mRingBuffer.availableToWrite() > 0;
            });
            continue;
        }
        const size_t chunk = std::min(remaining, space);
        const size_t written = mRingBuffer.writeForEpoch(
            stereoMixerFrames + offset * RingBuffer::kChannelCount,
            chunk,
            mActiveRingEpoch);
        if (written > 0) {
            offset += written;
            remaining -= written;
            signalWake();
        } else if (mRingBuffer.currentEpoch() != mActiveRingEpoch) {
            break;
        }
    }
}

void DecoderSlotRunner::executeSeek() {
    mSeekExecuting.store(true, std::memory_order_release);
    const uint64_t seekGen = mSeekGeneration.load(std::memory_order_acquire);
    const int64_t targetUs = mSeekTargetUs.load(std::memory_order_acquire);
    mSeekRequested.store(false, std::memory_order_release);

    int64_t landedUs = targetUs;
    std::string seekErr;
    const EngineStatus st = mDecoder->seekUs(targetUs, &landedUs, &seekErr);
    if (mShouldStop.load(std::memory_order_acquire)) {
        mSeekExecuting.store(false, std::memory_order_release);
        return;
    }
    if (mSeekRequested.load(std::memory_order_acquire)) {
        // Newer seek superseded this one before commit
        mSeekExecuting.store(false, std::memory_order_release);
        return;
    }
    if (st != EngineStatus::Ok) {
        mSeekExecuting.store(false, std::memory_order_release);
        if (st != EngineStatus::ErrorInvalidState) {
            std::lock_guard<std::mutex> lock(mErrorMutex);
            mFatalErrorMessage = seekErr.empty() ? "Seek failed" : seekErr;
            mFatalErrorStatus.store(st, std::memory_order_release);
            signalWake();
        }
        return;
    }

    mResampler.reset();
    mActiveRingEpoch = mRingBuffer.reset();
    mEndOfStream.store(false, std::memory_order_release);
    mNeedsMicroFadeIn.store(landedUs > 0, std::memory_order_release);
    {
        std::lock_guard<std::mutex> lock(mSeekResultMutex);
        mActualSeekMs = landedUs / 1000LL;
        mActualSeekGeneration = seekGen;
    }
    mSeekExecuting.store(false, std::memory_order_release);
    signalWake();
}

void DecoderSlotRunner::threadFunc() {
#ifdef __ANDROID__
    setpriority(PRIO_PROCESS, 0, kAudioThreadPriority);
#endif

    size_t pendingInOffset = 0;
    size_t pendingInFrames = 0;

    while (!mShouldStop.load(std::memory_order_acquire)) {
        if (mSeekRequested.load(std::memory_order_acquire)) {
            pendingInOffset = 0;
            pendingInFrames = 0;
            executeSeek();
            continue;
        }

        if (mEndOfStream.load(std::memory_order_acquire) ||
            mFatalErrorStatus.load(std::memory_order_acquire) != EngineStatus::Ok) {
            std::unique_lock<std::mutex> lock(mWakeMutex);
            mWakeCv.wait(lock, [this]() {
                return mShouldStop.load(std::memory_order_acquire) ||
                       mSeekRequested.load(std::memory_order_acquire);
            });
            continue;
        }

        if (mRingBuffer.availableToWrite() < kMinRingSpaceToRun) {
            std::unique_lock<std::mutex> lock(mWakeMutex);
            mWakeCv.wait(lock, [this]() {
                return mShouldStop.load(std::memory_order_acquire) ||
                       mSeekRequested.load(std::memory_order_acquire) ||
                       mRingBuffer.availableToWrite() >= kMinRingSpaceToRun;
            });
            continue;
        }

        bool eosAfterThis = false;
        if (pendingInOffset >= pendingInFrames) {
            const PcmDecodeResult dec = mDecoder->readFrames(mDecodeBuffer, kDecodeChunkFrames);
            if (mShouldStop.load(std::memory_order_acquire) ||
                mSeekRequested.load(std::memory_order_acquire)) {
                continue;
            }
            if (dec.status == DecoderReadStatus::Canceled) {
                continue;
            }
            if (dec.status != DecoderReadStatus::Ok &&
                dec.status != DecoderReadStatus::EndOfStream) {
                {
                    std::lock_guard<std::mutex> lock(mErrorMutex);
                    mFatalErrorMessage = dec.error_message.empty()
                                             ? "Stream decode failed"
                                             : dec.error_message;
                }
                mFatalErrorStatus.store(
                    mapDecoderStatusToEngineStatus(dec.status), std::memory_order_release);
                signalWake();
                continue;
            }
            if (dec.status == DecoderReadStatus::EndOfStream && dec.frames_decoded == 0) {
                // Drain resampler tail cleanly on true EOS
                while (!mShouldStop.load(std::memory_order_acquire) &&
                       !mSeekRequested.load(std::memory_order_acquire)) {
                    const size_t drained = mResampler.drain(mResampleBuffer, kResampleOutChunkFrames);
                    if (drained == 0) break;
                    pushResampledToRing(mResampleBuffer, drained);
                }
                if (!mSeekRequested.load(std::memory_order_acquire)) {
                    mEndOfStream.store(true, std::memory_order_release);
                    signalWake();
                }
                continue;
            }
            pendingInOffset = 0;
            pendingInFrames = dec.frames_decoded;
            eosAfterThis = (dec.status == DecoderReadStatus::EndOfStream);
        }

        // Handle rare mid-stream sample rate changes cleanly
        const int32_t curSrcRate = mDecoder->getSampleRate();
        if (curSrcRate > 0 && curSrcRate != mResampler.sourceRate()) {
            mResampler.configure(curSrcRate, mMixerSampleRate);
        }

        while (pendingInOffset < pendingInFrames &&
               !mShouldStop.load(std::memory_order_acquire) &&
               !mSeekRequested.load(std::memory_order_acquire)) {
            size_t consumed = 0;
            const size_t produced = mResampler.process(
                mDecodeBuffer + pendingInOffset * RingBuffer::kChannelCount,
                pendingInFrames - pendingInOffset,
                mResampleBuffer,
                kResampleOutChunkFrames,
                &consumed);
            pendingInOffset += consumed;

            if (produced > 0) {
                if (mNeedsMicroFadeIn.exchange(false, std::memory_order_relaxed)) {
                    const size_t ramp = std::min<size_t>(256, produced);
                    for (size_t i = 0; i < ramp; ++i) {
                        const float gain = static_cast<float>(i + 1) / static_cast<float>(ramp);
                        mResampleBuffer[i * 2] *= gain;
                        mResampleBuffer[i * 2 + 1] *= gain;
                    }
                }
                pushResampledToRing(mResampleBuffer, produced);
            } else if (consumed == 0) {
                break;
            }
        }

        if (eosAfterThis &&
            !mShouldStop.load(std::memory_order_acquire) &&
            !mSeekRequested.load(std::memory_order_acquire)) {
            while (!mShouldStop.load(std::memory_order_acquire) &&
                   !mSeekRequested.load(std::memory_order_acquire)) {
                const size_t drained = mResampler.drain(mResampleBuffer, kResampleOutChunkFrames);
                if (drained == 0) break;
                pushResampledToRing(mResampleBuffer, drained);
            }
            if (!mSeekRequested.load(std::memory_order_acquire)) {
                mEndOfStream.store(true, std::memory_order_release);
                signalWake();
            }
        }
    }
}

} // namespace musify::audio
