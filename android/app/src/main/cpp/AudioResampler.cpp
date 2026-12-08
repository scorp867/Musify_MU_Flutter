#include "AudioResampler.h"

#include <algorithm>
#include <cmath>
#include <cstring>

namespace musify::audio {

namespace {

constexpr double kPi = 3.14159265358979323846;

double sinc(double x) noexcept {
    if (std::abs(x) < 1e-12) {
        return 1.0;
    }
    const double px = kPi * x;
    return std::sin(px) / px;
}

double blackmanWindow(double n, double width) noexcept {
    // n in [0, width]
    const double r = n / width;
    return 0.42 - 0.5 * std::cos(2.0 * kPi * r) + 0.08 * std::cos(4.0 * kPi * r);
}

} // namespace

void AudioResampler::configure(int32_t sourceRate, int32_t targetRate) {
    mSourceRate = (sourceRate > 0) ? sourceRate : 48000;
    mTargetRate = (targetRate > 0) ? targetRate : 48000;
    mBypass = (mSourceRate == mTargetRate);

    if (!mBypass) {
        if (mStage.size() != kStageCapacityFrames * kChannelCount) {
            mStage.assign(kStageCapacityFrames * kChannelCount, 0.0f);
        }
        const double cutoff = std::min(
            1.0,
            static_cast<double>(mTargetRate) / static_cast<double>(mSourceRate));
        buildFilterTable(cutoff);
    }
    reset();
}

void AudioResampler::reset() noexcept {
    mPhaseNum = 0;
    mDrainedEosPadding = false;
    if (mBypass) {
        mCenter = 0;
        mStageFrames = 0;
        return;
    }
    // Pre-fill (kHalfTaps - 1) zero frames so the very first real input frame sits at index
    // kHalfTaps - 1, giving exact 0-frame causal delay alignment with taps [-7 .. +8].
    constexpr size_t kLeadPad = kHalfTaps - 1;
    if (mStage.size() >= kLeadPad * kChannelCount) {
        std::memset(mStage.data(), 0, kLeadPad * kChannelCount * sizeof(float));
    }
    mStageFrames = kLeadPad;
    mCenter = kLeadPad;
}

void AudioResampler::buildFilterTable(double cutoffRatio) {
    const double fc = std::clamp(cutoffRatio * 0.94, 0.05, 1.0);
    const double windowSpan = static_cast<double>(kTaps);

    for (size_t p = 0; p <= kPhases; ++p) {
        const double frac = static_cast<double>(p) / static_cast<double>(kPhases);
        double sum = 0.0;
        for (size_t t = 0; t < kTaps; ++t) {
            // t=0..15 corresponds to relative sample offset (t - (kHalfTaps - 1)) - frac
            const double rel = static_cast<double>(static_cast<int>(t) - static_cast<int>(kHalfTaps - 1)) - frac;
            const double winPos = rel + static_cast<double>(kHalfTaps);
            double coeff = 0.0;
            if (winPos >= 0.0 && winPos <= windowSpan) {
                coeff = fc * sinc(fc * rel) * blackmanWindow(winPos, windowSpan);
            }
            mTable[p][t] = static_cast<float>(coeff);
            sum += coeff;
        }
        if (sum > 1e-12) {
            const double inv = 1.0 / sum;
            for (size_t t = 0; t < kTaps; ++t) {
                mTable[p][t] = static_cast<float>(mTable[p][t] * inv);
            }
        }
    }
}

void AudioResampler::emitOutputFrame(size_t center, double frac, float* outPair) const noexcept {
    const double scaled = std::clamp(frac, 0.0, 1.0) * static_cast<double>(kPhases);
    const size_t idx0 = std::min<size_t>(static_cast<size_t>(scaled), kPhases - 1);
    const size_t idx1 = idx0 + 1;
    const float alpha = static_cast<float>(scaled - static_cast<double>(idx0));
    const float oneMinusAlpha = 1.0f - alpha;

    const float* t0 = mTable[idx0].data();
    const float* t1 = mTable[idx1].data();
    const float* base = &mStage[(center - (kHalfTaps - 1)) * kChannelCount];

    float accL = 0.0f;
    float accR = 0.0f;
    for (size_t t = 0; t < kTaps; ++t) {
        const float w = t0[t] * oneMinusAlpha + t1[t] * alpha;
        accL += base[t * 2] * w;
        accR += base[t * 2 + 1] * w;
    }
    outPair[0] = accL;
    outPair[1] = accR;
}

void AudioResampler::compactHistoryIfNeeded() noexcept {
    constexpr size_t kKeepBefore = kHalfTaps - 1;
    if (mCenter > kKeepBefore + 64) {
        const size_t shift = mCenter - kKeepBefore;
        const size_t remain = (mStageFrames > shift) ? (mStageFrames - shift) : 0;
        if (remain > 0) {
            std::memmove(mStage.data(),
                         &mStage[shift * kChannelCount],
                         remain * kChannelCount * sizeof(float));
        }
        mStageFrames = remain;
        mCenter -= shift;
    }
}

size_t AudioResampler::process(const float* inStereo,
                               size_t inFrames,
                               float* outStereo,
                               size_t maxOutFrames,
                               size_t* outConsumedInFrames) noexcept {
    if (outConsumedInFrames) {
        *outConsumedInFrames = 0;
    }
    if (!outStereo || maxOutFrames == 0) {
        return 0;
    }
    if (mBypass) {
        if (!inStereo || inFrames == 0) {
            return 0;
        }
        const size_t n = std::min(inFrames, maxOutFrames);
        std::memcpy(outStereo, inStereo, n * kChannelCount * sizeof(float));
        if (outConsumedInFrames) {
            *outConsumedInFrames = n;
        }
        return n;
    }

    size_t consumedIn = 0;
    size_t producedOut = 0;
    const uint64_t srcRate = static_cast<uint64_t>(mSourceRate);
    const uint64_t dstRate = static_cast<uint64_t>(mTargetRate);

    while (producedOut < maxOutFrames) {
        compactHistoryIfNeeded();
        if (inStereo && consumedIn < inFrames && mStageFrames < kStageCapacityFrames) {
            const size_t canStage = std::min(inFrames - consumedIn, kStageCapacityFrames - mStageFrames);
            std::memcpy(&mStage[mStageFrames * kChannelCount],
                        inStereo + consumedIn * kChannelCount,
                        canStage * kChannelCount * sizeof(float));
            mStageFrames += canStage;
            consumedIn += canStage;
        }

        while (producedOut < maxOutFrames && (mCenter + kHalfTaps) < mStageFrames) {
            const double frac = static_cast<double>(mPhaseNum) / static_cast<double>(dstRate);
            emitOutputFrame(static_cast<size_t>(mCenter), frac, outStereo + producedOut * kChannelCount);
            ++producedOut;

            mPhaseNum += srcRate;
            mCenter += mPhaseNum / dstRate;
            mPhaseNum %= dstRate;
        }

        if ((mCenter + kHalfTaps) >= mStageFrames &&
            (!inStereo || consumedIn >= inFrames)) {
            break;
        }
    }

    if (outConsumedInFrames) {
        *outConsumedInFrames = consumedIn;
    }
    return producedOut;
}

size_t AudioResampler::drain(float* outStereo, size_t maxOutFrames) noexcept {
    if (mBypass || !outStereo || maxOutFrames == 0) {
        return 0;
    }
    if (!mDrainedEosPadding) {
        compactHistoryIfNeeded();
        const size_t pad = std::min(kHalfTaps, kStageCapacityFrames - mStageFrames);
        if (pad > 0) {
            std::memset(&mStage[mStageFrames * kChannelCount], 0, pad * kChannelCount * sizeof(float));
            mStageFrames += pad;
        }
        mDrainedEosPadding = true;
    }

    size_t producedOut = 0;
    const uint64_t srcRate = static_cast<uint64_t>(mSourceRate);
    const uint64_t dstRate = static_cast<uint64_t>(mTargetRate);
    while (producedOut < maxOutFrames && (mCenter + kHalfTaps) < mStageFrames) {
        const double frac = static_cast<double>(mPhaseNum) / static_cast<double>(dstRate);
        emitOutputFrame(static_cast<size_t>(mCenter), frac, outStereo + producedOut * kChannelCount);
        ++producedOut;

        mPhaseNum += srcRate;
        mCenter += mPhaseNum / dstRate;
        mPhaseNum %= dstRate;
    }
    return producedOut;
}

} // namespace musify::audio
