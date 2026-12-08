#pragma once

#include <algorithm>
#include <atomic>
#include <cstddef>
#include <cstdint>
#include <cstring>
#include <memory>
#include <thread>

/// Lock-free Single-Producer Single-Consumer ring buffer for interleaved stereo float PCM.
///
/// Capacity is ~1.36 seconds of stereo audio at 48 kHz (65,536 stereo frames = 512 KiB),
/// keeping seek/A-V latency tight and memory footprint low across a 2-slot pipeline.
///
/// Cache-line isolation (`alignas(64)`) prevents false sharing on ARM64, a two-phase
/// odd/even atomic generation epoch (`mEpoch`) isolates pre-reset frames from post-reset
/// frames (odd = reset in progress, even = readable/writable), and wait-free consumer
/// critical-section fencing (`mReaderActive`) guarantees `reset()` never races with
/// `readPos`/`writePos` loads or in-flight `memcpy`s.
class RingBuffer {
public:
    static constexpr size_t kChannelCount    = 2;
    static constexpr size_t kCapacityFrames  = 65536;  // 2^16 (~1.365s at 48kHz, ~1.486s at 44.1kHz)
    static constexpr size_t kCapacitySamples = kCapacityFrames * kChannelCount;
    static constexpr size_t kMask            = kCapacityFrames - 1;

    RingBuffer()
        : mData(std::make_unique<float[]>(kCapacitySamples)) {}

    RingBuffer(const RingBuffer&) = delete;
    RingBuffer& operator=(const RingBuffer&) = delete;

    /// Producer / control-thread O(1) cursor reset with two-phase odd/even epoch barrier.
    /// Phase 1 moves `mEpoch` to an odd value so any new reader/writer immediately bails out,
    /// waits only if the RT consumer is inside its `read()` critical section, zeroes
    /// cursors safely, and Phase 2 publishes the next even epoch cleanly.
    uint64_t reset() noexcept {
        uint64_t cur = mEpoch.load(std::memory_order_acquire);
        if ((cur & 1ULL) == 0ULL) {
            cur = mEpoch.fetch_add(1, std::memory_order_seq_cst) + 1;
        }
        while (mReaderActive.load(std::memory_order_seq_cst)) {
            std::this_thread::yield();
        }
        mWriteIndex.store(0, std::memory_order_release);
        mReadIndex.store(0, std::memory_order_release);
        return mEpoch.fetch_add(1, std::memory_order_seq_cst) + 1;
    }

    [[nodiscard]] uint64_t currentEpoch() const noexcept {
        return mEpoch.load(std::memory_order_acquire);
    }

    /// Producer: write up to `frames` stereo frames from `src` only if `expectedEpoch` is even
    /// and matches the current ring buffer epoch. Returns 0 if superseded by a newer seek/reset epoch.
    size_t writeForEpoch(const float* src, size_t frames, uint64_t expectedEpoch) noexcept {
        if (!src || frames == 0 || (expectedEpoch & 1ULL) != 0ULL ||
            mEpoch.load(std::memory_order_acquire) != expectedEpoch) {
            return 0;
        }
        const size_t writePos = mWriteIndex.load(std::memory_order_relaxed);
        const size_t readPos  = mReadIndex.load(std::memory_order_acquire);
        const size_t used     = (writePos >= readPos) ? (writePos - readPos) : 0;
        const size_t space    = (kCapacityFrames > used) ? (kCapacityFrames - used) : 0;
        if (space == 0) {
            return 0;
        }

        const size_t toWrite     = std::min(frames, space);
        const size_t startIdx    = writePos & kMask;
        const size_t firstChunk  = std::min(toWrite, kCapacityFrames - startIdx);
        const size_t secondChunk = toWrite - firstChunk;

        std::memcpy(&mData[startIdx * kChannelCount],
                    src,
                    firstChunk * kChannelCount * sizeof(float));

        if (secondChunk > 0) {
            std::memcpy(&mData[0],
                        src + firstChunk * kChannelCount,
                        secondChunk * kChannelCount * sizeof(float));
        }

        if (mEpoch.load(std::memory_order_acquire) != expectedEpoch) {
            return 0;
        }
        mWriteIndex.store(writePos + toWrite, std::memory_order_release);
        return toWrite;
    }

    /// Producer: write up to `frames` stereo frames from `src` under the current even epoch.
    size_t write(const float* src, size_t frames) noexcept {
        const uint64_t ep = mEpoch.load(std::memory_order_acquire);
        if ((ep & 1ULL) != 0ULL) {
            return 0;
        }
        return writeForEpoch(src, frames, ep);
    }

    /// Consumer (real-time Oboe thread): lock-free, wait-free read of up to `frames` stereo frames.
    size_t read(float* dst, size_t frames) noexcept {
        if (!dst || frames == 0) {
            return 0;
        }
        mReaderActive.store(true, std::memory_order_seq_cst);
        const uint64_t epochBefore = mEpoch.load(std::memory_order_seq_cst);
        if ((epochBefore & 1ULL) != 0ULL) {
            mReaderActive.store(false, std::memory_order_release);
            return 0;
        }
        const size_t readPos       = mReadIndex.load(std::memory_order_relaxed);
        const size_t writePos      = mWriteIndex.load(std::memory_order_acquire);
        if (writePos <= readPos) {
            mReaderActive.store(false, std::memory_order_release);
            return 0;
        }

        const size_t available   = writePos - readPos;
        const size_t toRead      = std::min(frames, available);
        const size_t startIdx    = readPos & kMask;
        const size_t firstChunk  = std::min(toRead, kCapacityFrames - startIdx);
        const size_t secondChunk = toRead - firstChunk;

        std::memcpy(dst,
                    &mData[startIdx * kChannelCount],
                    firstChunk * kChannelCount * sizeof(float));

        if (secondChunk > 0) {
            std::memcpy(dst + firstChunk * kChannelCount,
                        &mData[0],
                        secondChunk * kChannelCount * sizeof(float));
        }

        if (mEpoch.load(std::memory_order_acquire) != epochBefore) {
            mReaderActive.store(false, std::memory_order_release);
            return 0;
        }
        mReadIndex.store(readPos + toRead, std::memory_order_release);
        mReaderActive.store(false, std::memory_order_release);
        return toRead;
    }

    /// Returns number of stereo frames available to read.
    [[nodiscard]] size_t availableToRead() const noexcept {
        const uint64_t ep = mEpoch.load(std::memory_order_acquire);
        if ((ep & 1ULL) != 0ULL) {
            return 0;
        }
        const size_t w = mWriteIndex.load(std::memory_order_acquire);
        const size_t r = mReadIndex.load(std::memory_order_acquire);
        if (mEpoch.load(std::memory_order_acquire) != ep || w <= r) {
            return 0;
        }
        return std::min(w - r, kCapacityFrames);
    }

    /// Returns number of stereo frames of free space available to write.
    [[nodiscard]] size_t availableToWrite() const noexcept {
        const uint64_t ep = mEpoch.load(std::memory_order_acquire);
        if ((ep & 1ULL) != 0ULL) {
            return 0;
        }
        const size_t w = mWriteIndex.load(std::memory_order_acquire);
        const size_t r = mReadIndex.load(std::memory_order_acquire);
        if (mEpoch.load(std::memory_order_acquire) != ep) {
            return 0;
        }
        const size_t used = (w >= r) ? std::min(w - r, kCapacityFrames) : 0;
        return kCapacityFrames - used;
    }

private:
    alignas(64) std::atomic<uint64_t> mEpoch{2};
    alignas(64) std::atomic<bool> mReaderActive{false};
    alignas(64) std::atomic<size_t> mWriteIndex{0};
    alignas(64) std::atomic<size_t> mReadIndex{0};

    std::unique_ptr<float[]> mData;
};
