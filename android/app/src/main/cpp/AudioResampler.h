#pragma once

#include <array>
#include <cstddef>
#include <cstdint>
#include <vector>

namespace musify::audio {

/// Lightweight high-quality polyphase windowed-sinc stereo float32 resampler.
///
/// Uses a 16-tap Blackman-windowed sinc kernel with 256 interpolated phases and an exact
/// integer rational accumulator (zero floating-point phase drift over long tracks).
/// When `sourceRate == targetRate`, performs a zero-latency bit-exact bypass.
class AudioResampler {
public:
    static constexpr size_t kChannelCount = 2;
    static constexpr size_t kTaps = 16;
    static constexpr size_t kHalfTaps = kTaps / 2;
    static constexpr size_t kPhases = 256;

    AudioResampler() = default;

    /// Configures source and target sample rates (Hz). Allocates staging buffer once.
    void configure(int32_t sourceRate, int32_t targetRate);

    /// Clears staging history without changing configured sample rates.
    void reset() noexcept;

    [[nodiscard]] bool isBypass() const noexcept { return mBypass; }
    [[nodiscard]] int32_t sourceRate() const noexcept { return mSourceRate; }
    [[nodiscard]] int32_t targetRate() const noexcept { return mTargetRate; }

    /// Resamples up to `inFrames` interleaved stereo frames into `outStereo` (capacity `maxOutFrames`).
    /// Sets `outConsumedInFrames` to the number of frames consumed from `inStereo` and returns
    /// the number of output frames written to `outStereo`.
    size_t process(const float* inStereo,
                   size_t inFrames,
                   float* outStereo,
                   size_t maxOutFrames,
                   size_t* outConsumedInFrames = nullptr) noexcept;

    /// Flushes remaining buffered tail frames at end-of-stream by feeding trailing zero padding once.
    size_t drain(float* outStereo, size_t maxOutFrames) noexcept;

private:
    void buildFilterTable(double cutoffRatio);
    void emitOutputFrame(size_t center, double frac, float* outPair) const noexcept;
    void compactHistoryIfNeeded() noexcept;

    int32_t mSourceRate{48000};
    int32_t mTargetRate{48000};
    bool mBypass{true};

    // Exact rational sample-step state: position = mCenter + (mPhaseNum / mTargetRate)
    uint64_t mCenter{0};
    uint64_t mPhaseNum{0};
    bool mDrainedEosPadding{false};

    static constexpr size_t kStageCapacityFrames = 4096;
    std::vector<float> mStage;
    size_t mStageFrames{0};

    // (kPhases + 1) x kTaps coefficient table for linear phase interpolation
    std::array<std::array<float, kTaps>, kPhases + 1> mTable{};
};

} // namespace musify::audio
