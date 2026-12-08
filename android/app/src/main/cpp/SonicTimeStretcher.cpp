#include "SonicTimeStretcher.h"

#include <algorithm>
#include <cmath>
#include <cstring>
#include <limits>

namespace musify::audio {

void SonicTimeStretcher::configure(int32_t sampleRate) {
    mSampleRate = (sampleRate > 0) ? sampleRate : 48000;
    mMinPeriod = std::max(8, mSampleRate / kMaxPitchHz);
    mMaxPeriod = std::max(mMinPeriod + 1, mSampleRate / kMinPitchHz);
    mMaxRequired = 2 * mMaxPeriod;
    mDownsampleSkip = std::max(1, mSampleRate / 11025);

    mInputCapacityFrames = std::max<size_t>(8192, static_cast<size_t>(mMaxRequired) * 6);
    mOutputCapacityFrames = std::max<size_t>(16384, static_cast<size_t>(mMaxRequired) * 12);

    mInputBuf.assign(mInputCapacityFrames * kChannelCount, 0.0f);
    mOutputBuf.assign(mOutputCapacityFrames * kChannelCount, 0.0f);
    mDownsampleBuf.assign(static_cast<size_t>(mMaxRequired), 0.0f);
    reset();
}

void SonicTimeStretcher::setSpeed(double speed) noexcept {
    if (!std::isfinite(speed)) {
        return;
    }
    const double clamped = std::clamp(speed, kMinSpeed, kMaxSpeed);
    mSpeed = clamped;
}

bool SonicTimeStretcher::isBypass() const noexcept {
    return std::abs(mSpeed - 1.0) < 1e-4 && mInputFrames == 0 && mOutputFrames == 0;
}

void SonicTimeStretcher::reset() noexcept {
    mInputFrames = 0;
    mOutputFrames = 0;
    mOutputReadPos = 0;
    mRemainingInputToCopy = 0.0;
    mSlowFracAccum = 0.0;
}

int64_t SonicTimeStretcher::bufferedInputMediaFrames() const noexcept {
    const double outAsInput = static_cast<double>(mOutputFrames) * mSpeed;
    return static_cast<int64_t>(mInputFrames) + static_cast<int64_t>(std::llround(outAsInput));
}

size_t SonicTimeStretcher::writeInput(const float* inStereo, size_t frames) noexcept {
    if (!inStereo || frames == 0 || mInputCapacityFrames == 0) {
        return 0;
    }
    const size_t space = availableInputSpace();
    const size_t toCopy = std::min(frames, space);
    if (toCopy == 0) {
        return 0;
    }
    std::memcpy(&mInputBuf[mInputFrames * kChannelCount],
                inStereo,
                toCopy * kChannelCount * sizeof(float));
    mInputFrames += toCopy;
    return toCopy;
}

void SonicTimeStretcher::appendToOutput(const float* stereoSamples, size_t frames) noexcept {
    if (!stereoSamples || frames == 0 || mOutputCapacityFrames == 0) {
        return;
    }
    if (mOutputReadPos > 0) {
        if (mOutputFrames > 0) {
            std::memmove(mOutputBuf.data(),
                         &mOutputBuf[mOutputReadPos * kChannelCount],
                         mOutputFrames * kChannelCount * sizeof(float));
        }
        mOutputReadPos = 0;
    }
    const size_t space = (mOutputCapacityFrames > mOutputFrames)
                             ? (mOutputCapacityFrames - mOutputFrames)
                             : 0;
    const size_t toCopy = std::min(frames, space);
    if (toCopy > 0) {
        std::memcpy(&mOutputBuf[mOutputFrames * kChannelCount],
                    stereoSamples,
                    toCopy * kChannelCount * sizeof(float));
        mOutputFrames += toCopy;
    }
}

void SonicTimeStretcher::consumeInput(size_t frames) noexcept {
    if (frames == 0) {
        return;
    }
    if (frames >= mInputFrames) {
        mInputFrames = 0;
        return;
    }
    const size_t remain = mInputFrames - frames;
    std::memmove(mInputBuf.data(),
                 &mInputBuf[frames * kChannelCount],
                 remain * kChannelCount * sizeof(float));
    mInputFrames = remain;
}

void SonicTimeStretcher::downsampleMono(const float* stereoSamples,
                                        int32_t numFrames,
                                        int32_t skip) const noexcept {
    const int32_t outCount = numFrames / skip;
    for (int32_t i = 0; i < outCount; ++i) {
        float acc = 0.0f;
        const int32_t base = i * skip;
        for (int32_t j = 0; j < skip; ++j) {
            const size_t idx = static_cast<size_t>(base + j) * kChannelCount;
            acc += 0.5f * (stereoSamples[idx] + stereoSamples[idx + 1]);
        }
        mDownsampleBuf[static_cast<size_t>(i)] = acc / static_cast<float>(skip);
    }
}

int32_t SonicTimeStretcher::findPitchPeriod(const float* stereoSamples,
                                            int32_t minP,
                                            int32_t maxP) const noexcept {
    const int32_t skip = mDownsampleSkip;
    const int32_t dsMinP = std::max(1, minP / skip);
    const int32_t dsMaxP = std::max(dsMinP + 1, maxP / skip);
    const int32_t dsFrames = std::min(static_cast<int32_t>(mDownsampleBuf.size()), 2 * dsMaxP);

    downsampleMono(stereoSamples, dsFrames * skip, skip);

    int32_t bestPeriod = dsMinP;
    float minDiff = std::numeric_limits<float>::max();
    float maxDiff = 0.0f;

    for (int32_t period = dsMinP; period <= dsMaxP; ++period) {
        float diff = 0.0f;
        for (int32_t i = 0; i < period; ++i) {
            diff += std::abs(mDownsampleBuf[static_cast<size_t>(i)] -
                             mDownsampleBuf[static_cast<size_t>(i + period)]);
        }
        // Normalize AMDF by period length
        const float normDiff = diff / static_cast<float>(period);
        if (normDiff < minDiff) {
            minDiff = normDiff;
            bestPeriod = period;
        }
        if (normDiff > maxDiff) {
            maxDiff = normDiff;
        }
    }

    // Refine at full sample rate around `bestPeriod * skip`
    if (skip <= 1) {
        return bestPeriod;
    }
    const int32_t center = bestPeriod * skip;
    const int32_t searchLo = std::max(minP, center - skip);
    const int32_t searchHi = std::min(maxP, center + skip);

    int32_t fineBest = center;
    float fineMin = std::numeric_limits<float>::max();
    for (int32_t period = searchLo; period <= searchHi; ++period) {
        float diff = 0.0f;
        for (int32_t i = 0; i < period; ++i) {
            const float l0 = stereoSamples[static_cast<size_t>(i) * kChannelCount];
            const float r0 = stereoSamples[static_cast<size_t>(i) * kChannelCount + 1];
            const float l1 = stereoSamples[static_cast<size_t>(i + period) * kChannelCount];
            const float r1 = stereoSamples[static_cast<size_t>(i + period) * kChannelCount + 1];
            diff += std::abs((l0 + r0) - (l1 + r1));
        }
        const float normDiff = diff / static_cast<float>(period);
        if (normDiff < fineMin) {
            fineMin = normDiff;
            fineBest = period;
        }
    }
    return std::clamp(fineBest, minP, maxP);
}

void SonicTimeStretcher::overlapAdd(int32_t numFrames,
                                    const float* fadeOutSamples,
                                    const float* fadeInSamples,
                                    float* outSamples) const noexcept {
    if (numFrames <= 0) {
        return;
    }
    const float invDenom = 1.0f / static_cast<float>(numFrames);
    for (int32_t i = 0; i < numFrames; ++i) {
        const float wIn = static_cast<float>(i) * invDenom;
        const float wOut = 1.0f - wIn;
        const size_t idx = static_cast<size_t>(i) * kChannelCount;
        outSamples[idx] = fadeOutSamples[idx] * wOut + fadeInSamples[idx] * wIn;
        outSamples[idx + 1] = fadeOutSamples[idx + 1] * wOut + fadeInSamples[idx + 1] * wIn;
    }
}

void SonicTimeStretcher::process() noexcept {
    if (mInputFrames == 0 || mOutputCapacityFrames == 0) {
        return;
    }

    // Compact output read head before appending
    if (mOutputReadPos > 0) {
        if (mOutputFrames > 0) {
            std::memmove(mOutputBuf.data(),
                         &mOutputBuf[mOutputReadPos * kChannelCount],
                         mOutputFrames * kChannelCount * sizeof(float));
        }
        mOutputReadPos = 0;
    }

    if (std::abs(mSpeed - 1.0) < 1e-4) {
        const size_t outSpace = (mOutputCapacityFrames > mOutputFrames)
                                    ? (mOutputCapacityFrames - mOutputFrames)
                                    : 0;
        const size_t toMove = std::min(mInputFrames, outSpace);
        if (toMove > 0) {
            appendToOutput(mInputBuf.data(), toMove);
            consumeInput(toMove);
        }
        mRemainingInputToCopy = 0.0;
        return;
    }

    while (true) {
        const size_t outSpace = (mOutputCapacityFrames > mOutputFrames)
                                    ? (mOutputCapacityFrames - mOutputFrames)
                                    : 0;
        if (outSpace < static_cast<size_t>(mMaxRequired) * 2) {
            break;
        }

        // First copy any pending direct-pass segment queued from a previous fractional period
        if (mRemainingInputToCopy >= 1.0) {
            const size_t wantCopy = static_cast<size_t>(std::floor(mRemainingInputToCopy));
            const size_t canCopy = std::min({wantCopy, mInputFrames, outSpace});
            if (canCopy == 0) {
                break;
            }
            appendToOutput(mInputBuf.data(), canCopy);
            consumeInput(canCopy);
            mRemainingInputToCopy -= static_cast<double>(canCopy);
            continue;
        }

        if (mInputFrames < static_cast<size_t>(mMaxRequired)) {
            break;
        }

        const int32_t period = findPitchPeriod(mInputBuf.data(), mMinPeriod, mMaxPeriod);

        if (mSpeed > 1.0) {
            // Speed up: consume (period + newSamples) input, emit newSamples output.
            // newSamples = period / (speed - 1.0).
            const double newSamplesExact = static_cast<double>(period) / (mSpeed - 1.0);
            if (mSpeed >= 2.0) {
                const int32_t newSamples = std::max(1, static_cast<int32_t>(std::llround(newSamplesExact)));
                const size_t neededIn = static_cast<size_t>(period + newSamples);
                if (mInputFrames < neededIn || outSpace < static_cast<size_t>(newSamples)) {
                    break;
                }
                overlapAdd(newSamples,
                           mInputBuf.data(),
                           &mInputBuf[static_cast<size_t>(period) * kChannelCount],
                           &mOutputBuf[mOutputFrames * kChannelCount]);
                mOutputFrames += static_cast<size_t>(newSamples);
                consumeInput(neededIn);
            } else {
                const size_t neededIn = static_cast<size_t>(2 * period);
                if (mInputFrames < neededIn || outSpace < static_cast<size_t>(period)) {
                    break;
                }
                overlapAdd(period,
                           mInputBuf.data(),
                           &mInputBuf[static_cast<size_t>(period) * kChannelCount],
                           &mOutputBuf[mOutputFrames * kChannelCount]);
                mOutputFrames += static_cast<size_t>(period);
                consumeInput(static_cast<size_t>(2 * period));

                const double extraCopy = std::max(0.0, newSamplesExact - static_cast<double>(period));
                mRemainingInputToCopy += extraCopy;
            }
        } else {
            // Slow down (0.25 <= speed < 1.0): repeat pitch periods seamlessly.
            const double extraPerPeriod = (1.0 - mSpeed) / mSpeed;
            int32_t repeats = 1;
            double directCopy = 0.0;
            if (extraPerPeriod >= 1.0) {
                repeats = static_cast<int32_t>(std::floor(extraPerPeriod));
                // Accumulate fractional repeat debt (< 0 -> insert an extra repeat periodically)
                // using negative mRemainingInputToCopy sentinel? Keep dedicated fractional debt:
                // wait: mRemainingInputToCopy is >= 0 for direct copy, so handle fractional repeats
                // when extraPerPeriod > repeats by adjusting repeats cleanly:
                const double frac = extraPerPeriod - static_cast<double>(repeats);
                mSlowFracAccum += frac;
                if (mSlowFracAccum >= 1.0) {
                    ++repeats;
                    mSlowFracAccum -= 1.0;
                }
            } else {
                // 0.5 < speed < 1.0: emit (1 + 1) periods for 1 input period, then copy D frames 1:1
                // so (period + D) / (2 * period + D) = speed -> D = period * (2*speed - 1) / (1 - speed)
                repeats = 1;
                directCopy = static_cast<double>(period) * (2.0 * mSpeed - 1.0) / (1.0 - mSpeed);
            }

            const size_t neededOut = static_cast<size_t>(period) * static_cast<size_t>(repeats + 1);
            if (mInputFrames < static_cast<size_t>(2 * period) || outSpace < neededOut) {
                break;
            }

            appendToOutput(mInputBuf.data(), static_cast<size_t>(period));
            for (int32_t r = 0; r < repeats; ++r) {
                overlapAdd(period,
                           &mInputBuf[static_cast<size_t>(period) * kChannelCount],
                           mInputBuf.data(),
                           &mOutputBuf[mOutputFrames * kChannelCount]);
                mOutputFrames += static_cast<size_t>(period);
            }
            consumeInput(static_cast<size_t>(period));
            if (directCopy > 0.0) {
                mRemainingInputToCopy += directCopy;
            }
        }
    }
}

void SonicTimeStretcher::flush() noexcept {
    process();
    if (mInputFrames > 0) {
        if (mOutputReadPos > 0) {
            if (mOutputFrames > 0) {
                std::memmove(mOutputBuf.data(),
                             &mOutputBuf[mOutputReadPos * kChannelCount],
                             mOutputFrames * kChannelCount * sizeof(float));
            }
            mOutputReadPos = 0;
        }
        const size_t outSpace = (mOutputCapacityFrames > mOutputFrames)
                                    ? (mOutputCapacityFrames - mOutputFrames)
                                    : 0;
        if (std::abs(mSpeed - 1.0) < 1e-4) {
            const size_t n = std::min(mInputFrames, outSpace);
            appendToOutput(mInputBuf.data(), n);
            consumeInput(n);
        } else {
            // Simple resampled tail drain for the last <15ms sub-window fragment
            const size_t tailOut = std::min(
                outSpace,
                static_cast<size_t>(std::max<int64_t>(
                    1, static_cast<int64_t>(std::llround(static_cast<double>(mInputFrames) / mSpeed)))));
            for (size_t i = 0; i < tailOut; ++i) {
                const double srcPos = static_cast<double>(i) * mSpeed;
                const size_t idx0 = std::min(static_cast<size_t>(srcPos), mInputFrames - 1);
                const size_t idx1 = std::min(idx0 + 1, mInputFrames - 1);
                const float frac = static_cast<float>(srcPos - static_cast<double>(idx0));
                const float l = mInputBuf[idx0 * 2] * (1.0f - frac) + mInputBuf[idx1 * 2] * frac;
                const float r = mInputBuf[idx0 * 2 + 1] * (1.0f - frac) + mInputBuf[idx1 * 2 + 1] * frac;
                mOutputBuf[mOutputFrames * 2] = l;
                mOutputBuf[mOutputFrames * 2 + 1] = r;
                ++mOutputFrames;
            }
            mInputFrames = 0;
            mRemainingInputToCopy = 0.0;
        }
    }
}

size_t SonicTimeStretcher::readOutput(float* outStereo, size_t maxFrames) noexcept {
    if (!outStereo || maxFrames == 0 || mOutputFrames == 0) {
        return 0;
    }
    const size_t toRead = std::min(maxFrames, mOutputFrames);
    std::memcpy(outStereo,
                &mOutputBuf[mOutputReadPos * kChannelCount],
                toRead * kChannelCount * sizeof(float));
    mOutputReadPos += toRead;
    mOutputFrames -= toRead;
    if (mOutputFrames == 0) {
        mOutputReadPos = 0;
    }
    return toRead;
}

} // namespace musify::audio
