#pragma once

#include "AudioResampler.h"
#include "DataSource.h"
#include "RingBuffer.h"

#include <atomic>
#include <condition_variable>
#include <cstdint>
#include <functional>
#include <memory>
#include <mutex>
#include <string>
#include <thread>
#include <vector>

#ifdef __ANDROID__
#include <media/NdkMediaCodec.h>
#include <media/NdkMediaDataSource.h>
#include <media/NdkMediaExtractor.h>
#include <media/NdkMediaFormat.h>
#endif

namespace musify::audio {

#ifdef __ANDROID__

/// Polymorphic non-Ogg stream decoder fallback powered by Android NDK
/// `AMediaExtractor` + `AMediaCodec` (e.g., pass_through MP3/AAC HTTP or local M4A/FLAC).
///
/// Explicitly inspects `IAudioByteStream::getLastIoError()` on read failures so network/auth/
/// timeout errors are never misclassified as normal End-Of-Stream.
class MediaCodecStreamDecoder final : public IAudioStreamDecoder {
public:
    explicit MediaCodecStreamDecoder(std::shared_ptr<IAudioByteStream> stream);
    ~MediaCodecStreamDecoder() override;

    MediaCodecStreamDecoder(const MediaCodecStreamDecoder&) = delete;
    MediaCodecStreamDecoder& operator=(const MediaCodecStreamDecoder&) = delete;

    EngineStatus open(std::string* outError = nullptr) override;
    void startBackgroundSetup() override;
    void cancel() override;
    void onSeek() override;

    [[nodiscard]] int32_t getSampleRate() const noexcept override { return mSampleRate; }
    [[nodiscard]] int32_t getChannelCount() const noexcept override { return mChannelCount; }
    [[nodiscard]] int64_t getDurationUs() const noexcept override { return mDurationUs; }
    [[nodiscard]] bool hasAuthoritativeDuration() const noexcept override { return mDurationUs > 0; }
    [[nodiscard]] const char* getCodecName() const noexcept override { return mMimeType; }

    PcmDecodeResult readFrames(float* outStereoFloat, size_t maxFrames) override;

    EngineStatus seekUs(int64_t targetUs,
                        int64_t* outLandedUs = nullptr,
                        std::string* outError = nullptr) override;

    [[nodiscard]] std::shared_ptr<IAudioByteStream> byteStream() const noexcept override {
        return mByteStream;
    }

    void close() override;

    // C callback trampolines for AMediaDataSource
    ssize_t onNdkReadAt(off64_t offset, void* buffer, size_t size);
    ssize_t onNdkGetSize();
    void onNdkClose();

private:
    bool feedInput(DecoderReadStatus* outErrStatus, std::string* outErrMsg);
    bool drainCodecOutput(DecoderReadStatus* outErrStatus, std::string* outErrMsg);

    std::shared_ptr<IAudioByteStream> mByteStream;
    std::atomic<bool> mCanceled{false};
    std::atomic<bool> mSuppressCloseCancel{false};
    std::atomic<bool> mLastReadCanceled{false};

    AMediaDataSource* mNdkDataSource{nullptr};
    AMediaExtractor* mExtractor{nullptr};
    AMediaFormat* mFormat{nullptr};
    AMediaCodec* mCodec{nullptr};

    char mMimeType[128]{};
    int32_t mSampleRate{0};
    int32_t mChannelCount{2};
    int64_t mDurationUs{0};
    bool mOutputIsFloat{false};
    bool mInputEos{false};
    bool mOutputEos{false};

    // Decoded stereo float staging buffer to preserve remainder across arbitrary readFrames() sizes
    std::vector<float> mOverflowStereo;
    size_t mOverflowReadPosFrames{0};
    size_t mOverflowTotalFrames{0};
    int64_t mOverflowPtsUs{0};
};

#endif // __ANDROID__

/// Slot-scoped high-priority worker thread driving any polymorphic `IAudioStreamDecoder`,
/// resampling source PCM to the fixed Oboe mixer sample rate (`AudioResampler`), and feeding
/// an assigned `RingBuffer` under strict seek-epoch isolation with zero polling sleeps.
class DecoderSlotRunner {
public:
    using WakeCallback = std::function<void()>;

    DecoderSlotRunner(RingBuffer& ringBuffer,
                      std::shared_ptr<IAudioStreamDecoder> decoder,
                      int32_t mixerSampleRate,
                      WakeCallback wakeCb = nullptr);
    ~DecoderSlotRunner();

    DecoderSlotRunner(const DecoderSlotRunner&) = delete;
    DecoderSlotRunner& operator=(const DecoderSlotRunner&) = delete;

    EngineStatus start();
    void stop();

    void requestSeek(int64_t positionUs, uint64_t seekGeneration = 0);
    void notifyRingSpaceAvailable() noexcept;

    [[nodiscard]] bool hasPendingSeek() const noexcept {
        return mSeekRequested.load(std::memory_order_acquire) ||
               mSeekExecuting.load(std::memory_order_acquire);
    }

    [[nodiscard]] bool consumeActualSeekResult(int64_t* outMs, uint64_t* outGeneration) noexcept {
        std::lock_guard<std::mutex> lock(mSeekResultMutex);
        if (mActualSeekMs < 0) {
            return false;
        }
        if (outMs) *outMs = mActualSeekMs;
        if (outGeneration) *outGeneration = mActualSeekGeneration;
        mActualSeekMs = -1;
        mActualSeekGeneration = 0;
        return true;
    }

    [[nodiscard]] bool isEndOfStream() const noexcept {
        return mEndOfStream.load(std::memory_order_acquire);
    }

    [[nodiscard]] bool hasFatalError(EngineStatus* outStatus = nullptr,
                                     std::string* outMessage = nullptr) const {
        const EngineStatus st = mFatalErrorStatus.load(std::memory_order_acquire);
        if (st == EngineStatus::Ok) {
            return false;
        }
        if (outStatus) *outStatus = st;
        if (outMessage) {
            std::lock_guard<std::mutex> lock(mErrorMutex);
            *outMessage = mFatalErrorMessage;
        }
        return true;
    }

    [[nodiscard]] int64_t consumeActualSeekMs() noexcept {
        std::lock_guard<std::mutex> lock(mSeekResultMutex);
        const int64_t v = mActualSeekMs;
        mActualSeekMs = -1;
        mActualSeekGeneration = 0;
        return v;
    }

    [[nodiscard]] bool isRunning() const noexcept {
        return mThread.joinable() && !mShouldStop.load(std::memory_order_relaxed);
    }

    [[nodiscard]] std::shared_ptr<IAudioStreamDecoder> decoder() const noexcept {
        return mDecoder;
    }

    [[nodiscard]] int32_t mixerSampleRate() const noexcept { return mMixerSampleRate; }

private:
    void threadFunc();
    void stopWorkerThreadOnly();
    void executeSeek();
    void pushResampledToRing(const float* stereoMixerFrames, size_t frameCount);
    void signalWake() noexcept;

    RingBuffer& mRingBuffer;
    std::shared_ptr<IAudioStreamDecoder> mDecoder;
    int32_t mMixerSampleRate{48000};
    WakeCallback mWakeCallback;

    AudioResampler mResampler;
    uint64_t mActiveRingEpoch{1};

    std::thread mThread;
    mutable std::mutex mWakeMutex;
    std::condition_variable mWakeCv;
    std::atomic<bool> mShouldStop{false};
    std::atomic<bool> mEndOfStream{false};
    std::atomic<bool> mNeedsMicroFadeIn{false};

    std::atomic<bool> mSeekRequested{false};
    std::atomic<bool> mSeekExecuting{false};
    std::atomic<int64_t> mSeekTargetUs{0};
    std::atomic<uint64_t> mSeekGeneration{0};
    mutable std::mutex mSeekResultMutex;
    int64_t mActualSeekMs{-1};
    uint64_t mActualSeekGeneration{0};

    mutable std::mutex mErrorMutex;
    std::atomic<EngineStatus> mFatalErrorStatus{EngineStatus::Ok};
    std::string mFatalErrorMessage;

    static constexpr size_t kDecodeChunkFrames = 2048;
    static constexpr size_t kResampleOutChunkFrames = 4096;
    float mDecodeBuffer[kDecodeChunkFrames * RingBuffer::kChannelCount]{};
    float mResampleBuffer[kResampleOutChunkFrames * RingBuffer::kChannelCount]{};
};

} // namespace musify::audio
