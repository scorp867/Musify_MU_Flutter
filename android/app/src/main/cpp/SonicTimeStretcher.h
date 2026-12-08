#pragma once

#include <cstddef>
#include <cstdint>
#include <vector>

namespace musify::audio {

/// Real-time-safe pitch-preserving WSOLA / PICOLA time-stretcher for interleaved stereo float PCM.
///
/// All internal buffers are pre-allocated once in `configure()`. `process()`, `writeInput()`,
/// `readOutput()`, `setSpeed()`, and `reset()` perform zero heap allocations, zero locks, and
/// zero syscalls so the pipeline runs deterministically in real-time audio callbacks.
class SonicTimeStretcher {
public:
    static constexpr size_t kChannelCount = 2;
    static constexpr double kMinSpeed = 0.25;
    static constexpr double kMaxSpeed = 4.0;
    static constexpr int32_t kMinPitchHz = 65;
    static constexpr int32_t kMaxPitchHz = 400;

    SonicTimeStretcher() = default;

    /// Pre-allocates all working buffers for `sampleRate` Hz stereo audio.
    void configure(int32_t sampleRate);

    /// Updates target playback speed (clamped to `[0.25, 4.0]`). Lock-free / allocation-free.
    void setSpeed(double speed) noexcept;

    [[nodiscard]] double speed() const noexcept { return mSpeed; }
    [[nodiscard]] bool isBypass() const noexcept;

    /// Clears all buffered input/output frames without reallocating memory.
    void reset() noexcept;

    /// Appends up to `frames` interleaved stereo float frames to the input buffer.
    /// Returns the number of frames actually accepted (bounded by pre-allocated capacity).
    size_t writeInput(const float* inStereo, size_t frames) noexcept;

    /// Runs pitch-preserving time-stretch processing on currently queued input frames.
    void process() noexcept;

    /// Flushes remaining input frames by padding trailing silence once at end-of-stream.
    void flush() noexcept;

    /// Reads up to `maxFrames` processed stereo float frames into `outStereo`.
    size_t readOutput(float* outStereo, size_t maxFrames) noexcept;

    /// Number of unprocessed input frames currently sitting in `mInputBuf`.
    [[nodiscard]] size_t queuedInputFrames() const noexcept { return mInputFrames; }

    /// Number of processed output frames ready in `mOutputBuf`.
    [[nodiscard]] size_t availableOutputFrames() const noexcept { return mOutputFrames; }

    /// Free capacity in input frames that can be accepted by `writeInput()`.
    [[nodiscard]] size_t availableInputSpace() const noexcept {
        return (mInputCapacityFrames > mInputFrames) ? (mInputCapacityFrames - mInputFrames) : 0;
    }

    /// Estimated input media-time frames currently held inside internal FIFOs (not yet read out).
    [[nodiscard]] int64_t bufferedInputMediaFrames() const noexcept;

private:
    [[nodiscard]] int32_t findPitchPeriod(const float* stereoSamples, int32_t minP, int32_t maxP) const noexcept;
    void downsampleMono(const float* stereoSamples, int32_t numFrames, int32_t skip) const noexcept;
    void overlapAdd(int32_t numFrames,
                    const float* fadeOutSamples,
                    const float* fadeInSamples,
                    float* outSamples) const noexcept;
    void appendToOutput(const float* stereoSamples, size_t frames) noexcept;
    void consumeInput(size_t frames) noexcept;

    int32_t mSampleRate{48000};
    double mSpeed{1.0};

    int32_t mMinPeriod{120};
    int32_t mMaxPeriod{738};
    int32_t mMaxRequired{1476};
    int32_t mDownsampleSkip{4};

    // Fractional copy/repeat debts for exact long-term tempo tracking
    double mRemainingInputToCopy{0.0};
    double mSlowFracAccum{0.0};

    size_t mInputCapacityFrames{0};
    size_t mOutputCapacityFrames{0};
    size_t mInputFrames{0};
    size_t mOutputFrames{0};
    size_t mOutputReadPos{0};

    std::vector<float> mInputBuf;
    std::vector<float> mOutputBuf;
    mutable std::vector<float> mDownsampleBuf;
};

} // namespace musify::audio
