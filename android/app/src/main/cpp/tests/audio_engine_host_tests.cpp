#include "AudioResampler.h"
#include "DataSource.h"
#include "NativeDecoder.h"
#include "OggVorbisDecoder.h"
#include "RingBuffer.h"
#include "SonicTimeStretcher.h"

#include <algorithm>
#include <atomic>
#include <chrono>
#include <cmath>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <filesystem>
#include <fstream>
#include <memory>
#include <mutex>
#include <string>
#include <thread>
#include <vector>

namespace {

int gFailureCount = 0;

#define ASSERT_TRUE(cond)                                                               \
    do {                                                                                \
        if (!(cond)) {                                                                  \
            std::fprintf(stderr, "[FAIL] %s:%d: ASSERT_TRUE(%s) failed\n",              \
                         __FILE__, __LINE__, #cond);                                    \
            ++gFailureCount;                                                            \
            return;                                                                     \
        }                                                                               \
    } while (0)

#define ASSERT_EQ(a, b)                                                                 \
    do {                                                                                \
        const auto _va = (a);                                                           \
        const auto _vb = (b);                                                           \
        if (!(_va == _vb)) {                                                            \
            std::fprintf(stderr, "[FAIL] %s:%d: ASSERT_EQ(%s, %s) failed (%lld != %lld)\n", \
                         __FILE__, __LINE__, #a, #b,                                    \
                         static_cast<long long>(_va), static_cast<long long>(_vb));     \
            ++gFailureCount;                                                            \
            return;                                                                     \
        }                                                                               \
    } while (0)

std::string fixturePath(const char* filename) {
    return std::string(MUSIFY_REPO_ROOT) + "/" + filename;
}

std::vector<uint8_t> readWholeFile(const std::string& path) {
    std::ifstream ifs(path, std::ios::binary | std::ios::ate);
    if (!ifs.is_open()) return {};
    const auto sz = ifs.tellg();
    ifs.seekg(0, std::ios::beg);
    std::vector<uint8_t> data(static_cast<size_t>(sz));
    if (sz > 0) {
        ifs.read(reinterpret_cast<char*>(data.data()), sz);
    }
    return data;
}

/// Mock stream simulating Spotify Chunk 0 head + deferred remote body,
/// counting reads, bytes, and injecting explicit Auth/Timeout/Offline/IO errors.
class MockRemoteOggByteStream final : public IAudioByteStream {
public:
    explicit MockRemoteOggByteStream(std::vector<uint8_t> data,
                                     size_t chunk0Bytes = 32768,
                                     bool startWithDeferredSize = true)
        : mData(std::move(data)),
          mChunk0Bytes(chunk0Bytes),
          mDeferSize(startWithDeferredSize),
          mBodyAuthorized(!startWithDeferredSize) {}

    EngineStatus open(std::string* outError = nullptr) override {
        mCanceled.store(false, std::memory_order_release);
        if (mFailOpenStatus != EngineStatus::Ok) {
            if (outError) *outError = "Injected open error";
            return mFailOpenStatus;
        }
        return EngineStatus::Ok;
    }

    void startBackgroundSetup() override {
        mBodyAuthorized.store(true, std::memory_order_release);
        mDeferSize = false;
    }

    void injectReadErrorAtOffset(int64_t failOffset,
                                 AudioIoStatus status,
                                 const std::string& msg) {
        mFailAtOffset = failOffset;
        mFailStatus = status;
        mFailMsg = msg;
    }

    void resetStats() {
        mReadCount.store(0, std::memory_order_relaxed);
        mBytesRead.store(0, std::memory_order_relaxed);
        mMaxOffsetRead.store(0, std::memory_order_relaxed);
    }

    AudioByteReadResult readAt(int64_t offset,
                               void* buffer,
                               size_t size,
                               ByteReadPriority /*priority*/) override {
        AudioByteReadResult res;
        if (mCanceled.load(std::memory_order_acquire)) {
            res.status = AudioIoStatus::Canceled;
            return res;
        }
        if (offset < 0 || !buffer) {
            res.status = AudioIoStatus::ErrorIO;
            return res;
        }
        if (mFailAtOffset >= 0 && offset >= mFailAtOffset) {
            {
                std::lock_guard<std::mutex> lock(mErrMu);
                mLastErr = mFailStatus;
                mLastErrMsg = mFailMsg;
            }
            res.status = mFailStatus;
            res.message = mFailMsg;
            return res;
        }
        if (mDeferSize && static_cast<size_t>(offset) >= mChunk0Bytes) {
            res.status = AudioIoStatus::ErrorTimeout;
            res.message = "Blocked read beyond Chunk 0 while size deferred";
            return res;
        }

        const size_t availLimit = mDeferSize
                                      ? std::min(mData.size(), mChunk0Bytes)
                                      : mData.size();
        if (static_cast<size_t>(offset) >= availLimit) {
            res.status = AudioIoStatus::Eof;
            return res;
        }

        const size_t avail = availLimit - static_cast<size_t>(offset);
        const size_t n = std::min(size, avail);
        std::memcpy(buffer, mData.data() + offset, n);
        mReadCount.fetch_add(1, std::memory_order_relaxed);
        mBytesRead.fetch_add(n, std::memory_order_relaxed);

        int64_t endOff = offset + static_cast<int64_t>(n);
        int64_t prev = mMaxOffsetRead.load(std::memory_order_relaxed);
        while (endOff > prev && !mMaxOffsetRead.compare_exchange_weak(prev, endOff)) {
        }

        res.status = AudioIoStatus::Ok;
        res.bytes_read = n;
        return res;
    }

    int64_t getSize() const override {
        return mDeferSize ? -1 : static_cast<int64_t>(mData.size());
    }

    EngineStatus ensureSizeKnown(int64_t* outSize, std::string* outError) override {
        if (mCanceled.load(std::memory_order_acquire)) {
            return EngineStatus::ErrorInvalidState;
        }
        if (mEnsureSizeFailStatus != EngineStatus::Ok) {
            if (outError) *outError = "Injected size resolution failure";
            return mEnsureSizeFailStatus;
        }
        mDeferSize = false;
        mBodyAuthorized.store(true, std::memory_order_release);
        if (outSize) *outSize = static_cast<int64_t>(mData.size());
        return EngineStatus::Ok;
    }

    bool isAuthorized() const noexcept override {
        return mBodyAuthorized.load(std::memory_order_acquire);
    }

    AudioIoStatus getLastIoError(std::string* outMessage) const override {
        std::lock_guard<std::mutex> lock(mErrMu);
        if (outMessage) *outMessage = mLastErrMsg;
        return mLastErr;
    }

    void cancel() override { mCanceled.store(true, std::memory_order_release); }
    void onSeek() override {}
    void close() override { mCanceled.store(true, std::memory_order_release); }

    EngineStatus mFailOpenStatus{EngineStatus::Ok};
    EngineStatus mEnsureSizeFailStatus{EngineStatus::Ok};
    std::atomic<int64_t> mReadCount{0};
    std::atomic<int64_t> mBytesRead{0};
    std::atomic<int64_t> mMaxOffsetRead{0};

private:
    std::vector<uint8_t> mData;
    size_t mChunk0Bytes;
    bool mDeferSize;
    std::atomic<bool> mBodyAuthorized;
    std::atomic<bool> mCanceled{false};
    int64_t mFailAtOffset{-1};
    AudioIoStatus mFailStatus{AudioIoStatus::Ok};
    std::string mFailMsg;
    mutable std::mutex mErrMu;
    AudioIoStatus mLastErr{AudioIoStatus::Ok};
    std::string mLastErrMsg;
};

double estimateSineFrequencyHz(const float* stereo, size_t frames, int32_t sampleRate) {
    if (frames < 64) return 0.0;
    // Skip first 10% to settle boundary, count positive-going zero crossings on L channel
    const size_t start = frames / 10;
    const size_t end = frames - frames / 10;
    size_t firstCross = 0;
    size_t lastCross = 0;
    size_t crossings = 0;
    for (size_t i = start + 1; i < end; ++i) {
        if (stereo[(i - 1) * 2] <= 0.0f && stereo[i * 2] > 0.0f) {
            if (crossings == 0) firstCross = i;
            lastCross = i;
            ++crossings;
        }
    }
    if (crossings < 2 || lastCross <= firstCross) return 0.0;
    const double cycles = static_cast<double>(crossings - 1);
    const double secs = static_cast<double>(lastCross - firstCross) / static_cast<double>(sampleRate);
    return cycles / secs;
}

void testRingBufferSpscAndEpoch() {
    std::printf("[TEST] RingBuffer SPSC + capacity + epoch reset...\n");
    RingBuffer rb;
    ASSERT_EQ(RingBuffer::kCapacityFrames, static_cast<size_t>(65536));

    // Fill 40000 frames, wrap around by reading 30000, writing 40000
    std::vector<float> src(40000 * 2);
    for (size_t i = 0; i < 40000; ++i) {
        src[i * 2] = static_cast<float>(i);
        src[i * 2 + 1] = -static_cast<float>(i);
    }
    ASSERT_EQ(rb.write(src.data(), 40000), static_cast<size_t>(40000));
    ASSERT_EQ(rb.availableToRead(), static_cast<size_t>(40000));
    ASSERT_EQ(rb.availableToWrite(), static_cast<size_t>(25536));

    std::vector<float> dst(30000 * 2);
    ASSERT_EQ(rb.read(dst.data(), 30000), static_cast<size_t>(30000));
    for (size_t i = 0; i < 30000; ++i) {
        ASSERT_TRUE(dst[i * 2] == static_cast<float>(i));
        ASSERT_TRUE(dst[i * 2 + 1] == -static_cast<float>(i));
    }

    const uint64_t initialEpoch = rb.currentEpoch();
    ASSERT_TRUE((initialEpoch & 1ULL) == 0ULL);

    const uint64_t staleEpoch = rb.currentEpoch();
    const uint64_t newEpoch = rb.reset();
    ASSERT_TRUE(newEpoch > staleEpoch);
    ASSERT_TRUE((newEpoch & 1ULL) == 0ULL);
    ASSERT_EQ(rb.availableToRead(), static_cast<size_t>(0));
    ASSERT_EQ(rb.writeForEpoch(src.data(), 100, staleEpoch), static_cast<size_t>(0));
    ASSERT_EQ(rb.writeForEpoch(src.data(), 100, newEpoch - 1), static_cast<size_t>(0)); // odd in-reset epoch
    ASSERT_EQ(rb.writeForEpoch(src.data(), 100, newEpoch), static_cast<size_t>(100));

    // Concurrent SPSC stress test (500k frames across producer/consumer threads)
    rb.reset();
    constexpr size_t kTotalFrames = 300000;
    std::atomic<bool> producerDone{false};
    std::thread producer([&]() {
        std::vector<float> chunk(512 * 2);
        size_t sent = 0;
        while (sent < kTotalFrames) {
            const size_t n = std::min<size_t>(512, kTotalFrames - sent);
            for (size_t i = 0; i < n; ++i) {
                chunk[i * 2] = static_cast<float>(sent + i);
                chunk[i * 2 + 1] = static_cast<float>((sent + i) * 2);
            }
            const size_t w = rb.write(chunk.data(), n);
            sent += w;
            if (w == 0) std::this_thread::yield();
        }
        producerDone.store(true, std::memory_order_release);
    });

    std::vector<float> rx(256 * 2);
    size_t received = 0;
    while (received < kTotalFrames) {
        const size_t r = rb.read(rx.data(), 256);
        for (size_t i = 0; i < r; ++i) {
            ASSERT_TRUE(rx[i * 2] == static_cast<float>(received + i));
            ASSERT_TRUE(rx[i * 2 + 1] == static_cast<float>((received + i) * 2));
        }
        received += r;
        if (r == 0 && !producerDone.load(std::memory_order_acquire)) {
            std::this_thread::yield();
        }
    }
    producer.join();
    ASSERT_EQ(received, kTotalFrames);

    // Concurrent consumer read() vs producer reset() race stress (reproduces Bug #1 single-epoch
    // readPos/writePos corruption and validates two-phase odd/even epoch + mReaderActive fence).
    // Each reset produces one fresh even epoch; L carries the small exact epoch tag (1..4000)
    // and R carries the contiguous frame index (0..1023) within that epoch.
    rb.reset();
    std::atomic<bool> stopResetRace{false};
    std::atomic<uint64_t> raceCorruptionCount{0};
    std::atomic<size_t> totalFramesReadDuringStress{0};
    std::thread readerThread([&]() {
        std::vector<float> tmp(256 * 2);
        float maxSeenEpochTag = 0.0f;
        float expectedNextIdxInSameEpoch = 0.0f;
        while (!stopResetRace.load(std::memory_order_acquire)) {
            const size_t avail = rb.availableToRead();
            if (avail > RingBuffer::kCapacityFrames) {
                raceCorruptionCount.fetch_add(1, std::memory_order_relaxed);
            }
            const size_t n = rb.read(tmp.data(), 256);
            if (n > 0) {
                totalFramesReadDuringStress.fetch_add(n, std::memory_order_relaxed);
                for (size_t i = 0; i < n; ++i) {
                    const float epTag = tmp[i * 2];
                    const float idx = tmp[i * 2 + 1];
                    if (epTag < 1.0f || epTag < maxSeenEpochTag || idx < 0.0f || idx >= 1024.0f) {
                        raceCorruptionCount.fetch_add(1, std::memory_order_relaxed);
                        break;
                    }
                    if (epTag == maxSeenEpochTag) {
                        if (idx != expectedNextIdxInSameEpoch) {
                            raceCorruptionCount.fetch_add(1, std::memory_order_relaxed);
                            break;
                        }
                    } else {
                        maxSeenEpochTag = epTag;
                    }
                    expectedNextIdxInSameEpoch = idx + 1.0f;
                }
            }
        }
    });
    std::vector<float> taggedBatch(1024 * 2);
    for (int iter = 1; iter <= 3000; ++iter) {
        const uint64_t ep = rb.reset();
        if ((ep & 1ULL) != 0ULL || rb.availableToRead() != 0) {
            raceCorruptionCount.fetch_add(1, std::memory_order_relaxed);
        }

        const float epTag = static_cast<float>(iter);
        for (size_t i = 0; i < 1024; ++i) {
            taggedBatch[i * 2] = epTag;
            taggedBatch[i * 2 + 1] = static_cast<float>(i);
        }
        (void)rb.writeForEpoch(taggedBatch.data(), 1024, ep);
        // Yield briefly on alternating iterations so reader enters and overlaps reset().
        if ((iter & 3) == 0) {
            std::this_thread::yield();
        }
    }
    stopResetRace.store(true, std::memory_order_release);
    readerThread.join();
    ASSERT_EQ(raceCorruptionCount.load(std::memory_order_relaxed), static_cast<uint64_t>(0));
    ASSERT_TRUE(rb.availableToRead() <= RingBuffer::kCapacityFrames);
    ASSERT_TRUE(totalFramesReadDuringStress.load(std::memory_order_relaxed) > 0);
}

void testAudioResampler() {
    std::printf("[TEST] AudioResampler bypass + 44.1->48kHz + 96->48kHz quality...\n");
    musify::audio::AudioResampler r;

    // 1. Bypass 48000 -> 48000
    r.configure(48000, 48000);
    ASSERT_TRUE(r.isBypass());
    std::vector<float> in48(1024 * 2);
    for (size_t i = 0; i < in48.size(); ++i) in48[i] = std::sin(static_cast<float>(i) * 0.1f);
    std::vector<float> out48(1024 * 2);
    size_t consumed = 0;
    const size_t got = r.process(in48.data(), 1024, out48.data(), 1024, &consumed);
    ASSERT_EQ(got, static_cast<size_t>(1024));
    ASSERT_EQ(consumed, static_cast<size_t>(1024));
    ASSERT_EQ(std::memcmp(in48.data(), out48.data(), in48.size() * sizeof(float)), 0);

    // 2. Upsample 1s of 1 kHz sine from 44100 -> 48000
    r.configure(44100, 48000);
    ASSERT_TRUE(!r.isBypass());
    std::vector<float> sine44(44100 * 2);
    for (size_t i = 0; i < 44100; ++i) {
        const float s = 0.8f * std::sin(2.0f * 3.14159265f * 1000.0f * static_cast<float>(i) / 44100.0f);
        sine44[i * 2] = s;
        sine44[i * 2 + 1] = s;
    }
    std::vector<float> resampled;
    std::vector<float> tmp(4096 * 2);
    size_t pos = 0;
    while (pos < 44100) {
        const size_t chunk = std::min<size_t>(1024, 44100 - pos);
        size_t c = 0;
        const size_t p = r.process(sine44.data() + pos * 2, chunk, tmp.data(), 4096, &c);
        pos += c;
        resampled.insert(resampled.end(), tmp.data(), tmp.data() + p * 2);
    }
    while (true) {
        const size_t d = r.drain(tmp.data(), 4096);
        if (d == 0) break;
        resampled.insert(resampled.end(), tmp.data(), tmp.data() + d * 2);
    }

    const size_t outFrames = resampled.size() / 2;
    ASSERT_TRUE(outFrames >= 47980 && outFrames <= 48020);
    const double measuredHz = estimateSineFrequencyHz(resampled.data(), outFrames, 48000);
    ASSERT_TRUE(std::abs(measuredHz - 1000.0) < 2.0);
    for (float s : resampled) {
        ASSERT_TRUE(std::isfinite(s));
        ASSERT_TRUE(std::abs(s) <= 0.85f);
    }

    // 3. Downsample 96000 -> 48000
    r.configure(96000, 48000);
    std::vector<float> sine96(48000 * 2);
    for (size_t i = 0; i < 48000; ++i) {
        const float s = 0.7f * std::sin(2.0f * 3.14159265f * 1000.0f * static_cast<float>(i) / 96000.0f);
        sine96[i * 2] = s;
        sine96[i * 2 + 1] = s;
    }
    std::vector<float> outDown(30000 * 2);
    size_t cDown = 0;
    const size_t pDown = r.process(sine96.data(), 48000, outDown.data(), 30000, &cDown);
    ASSERT_TRUE(pDown >= 23980 && pDown <= 24010);
    const double downHz = estimateSineFrequencyHz(outDown.data(), pDown, 48000);
    ASSERT_TRUE(std::abs(downHz - 1000.0) < 2.0);
}

void testSonicTimeStretcher() {
    std::printf("[TEST] SonicTimeStretcher pitch preservation & speed scaling...\n");
    musify::audio::SonicTimeStretcher sonic;
    sonic.configure(48000);

    // 1. Bypass at 1.0x
    sonic.setSpeed(1.0);
    ASSERT_TRUE(sonic.isBypass());

    // Generate 1 second of 440 Hz stereo sine at 48000 Hz
    std::vector<float> src440(48000 * 2);
    for (size_t i = 0; i < 48000; ++i) {
        const float s = 0.6f * std::sin(2.0f * 3.14159265f * 440.0f * static_cast<float>(i) / 48000.0f);
        src440[i * 2] = s;
        src440[i * 2 + 1] = s;
    }

    const double speeds[] = {0.30, 0.5, 0.75, 1.25, 1.5, 2.0, 3.0};
    for (double sp : speeds) {
        sonic.reset();
        sonic.setSpeed(sp);
        std::vector<float> stretched;
        std::vector<float> outChunk(4096 * 2);
        size_t pos = 0;
        while (pos < 48000) {
            const size_t n = std::min<size_t>(1024, 48000 - pos);
            const size_t accepted = sonic.writeInput(src440.data() + pos * 2, n);
            pos += accepted;
            sonic.process();
            while (true) {
                const size_t r = sonic.readOutput(outChunk.data(), 4096);
                if (r == 0) break;
                stretched.insert(stretched.end(), outChunk.data(), outChunk.data() + r * 2);
            }
        }
        sonic.flush();
        while (true) {
            const size_t r = sonic.readOutput(outChunk.data(), 4096);
            if (r == 0) break;
            stretched.insert(stretched.end(), outChunk.data(), outChunk.data() + r * 2);
        }

        const size_t outFrames = stretched.size() / 2;
        const double expectedFrames = 48000.0 / sp;
        const double ratioErr = std::abs(static_cast<double>(outFrames) - expectedFrames) / expectedFrames;
        const double pitchHz = estimateSineFrequencyHz(stretched.data(), outFrames, 48000);
        std::printf("  speed=%.2f outFrames=%zu (expected=%.0f, err=%.2f%%) pitch=%.1f Hz\n",
                    sp, outFrames, expectedFrames, ratioErr * 100.0, pitchHz);
        ASSERT_TRUE(ratioErr < 0.04);
        ASSERT_TRUE(std::abs(pitchHz - 440.0) < 12.0);
        for (float s : stretched) {
            ASSERT_TRUE(std::isfinite(s));
            ASSERT_TRUE(std::abs(s) <= 0.75f);
        }
    }

    // Dynamic mid-stream speed switch (1.0 -> 1.5 -> 0.75 -> 2.0 -> 1.0) without reconfiguring
    sonic.reset();
    const double seqSpeeds[] = {1.0, 1.5, 0.75, 2.0, 1.0};
    std::vector<float> outChunk(4096 * 2);
    for (double sp : seqSpeeds) {
        sonic.setSpeed(sp);
        size_t pos = 0;
        while (pos < 12000) {
            const size_t n = std::min<size_t>(1024, 12000 - pos);
            pos += sonic.writeInput(src440.data() + pos * 2, n);
            sonic.process();
            while (sonic.readOutput(outChunk.data(), 4096) > 0) {
            }
        }
    }
    sonic.flush();
    while (sonic.readOutput(outChunk.data(), 4096) > 0) {
    }
    ASSERT_EQ(sonic.queuedInputFrames(), static_cast<size_t>(0));
    ASSERT_EQ(sonic.availableOutputFrames(), static_cast<size_t>(0));
    ASSERT_EQ(sonic.bufferedInputMediaFrames(), static_cast<int64_t>(0));
}

void verifyOggFixtureDecodeAndSeek(const char* filename, int64_t expectedTotalGranules) {
    const std::string path = fixturePath(filename);
    std::printf("[TEST] OggVorbisStreamDecoder real fixture: %s...\n", filename);
    ASSERT_TRUE(std::filesystem::exists(path));

    // 1. Open via LocalFileByteStream + polymorphic createAudioStreamDecoder
    auto localStream = std::make_shared<LocalFileByteStream>(path.c_str());
    EngineStatus openErr = EngineStatus::Ok;
    std::string openMsg;
    auto decoder = createAudioStreamDecoder(localStream, false, &openErr, &openMsg);
    ASSERT_TRUE(decoder != nullptr);
    ASSERT_EQ(openErr, EngineStatus::Ok);
    ASSERT_EQ(decoder->open(&openMsg), EngineStatus::Ok);
    ASSERT_EQ(decoder->getSampleRate(), 44100);
    ASSERT_EQ(decoder->getChannelCount(), 2);
    ASSERT_TRUE(decoder->hasAuthoritativeDuration());

    auto* oggDec = dynamic_cast<musify::audio::OggVorbisStreamDecoder*>(decoder.get());
    ASSERT_TRUE(oggDec != nullptr);
    ASSERT_EQ(oggDec->vorbisStreamOffset(), static_cast<int64_t>(167));
    ASSERT_EQ(oggDec->audioDataStartOffset(), static_cast<int64_t>(4080));
    ASSERT_EQ(oggDec->totalGranules(), expectedTotalGranules);

    // 2. Full sequential decode and capture reference samples
    std::vector<float> fullPcm;
    fullPcm.reserve(static_cast<size_t>(expectedTotalGranules) * 2);
    std::vector<float> buf(2048 * 2);
    while (true) {
        const PcmDecodeResult r = decoder->readFrames(buf.data(), 2048);
        ASSERT_TRUE(r.status == DecoderReadStatus::Ok || r.status == DecoderReadStatus::EndOfStream);
        if (r.frames_decoded > 0) {
            fullPcm.insert(fullPcm.end(), buf.data(), buf.data() + r.frames_decoded * 2);
        }
        if (r.status == DecoderReadStatus::EndOfStream) {
            break;
        }
    }
    const int64_t decodedFrames = static_cast<int64_t>(fullPcm.size() / 2);
    std::printf("  decodedFrames=%lld (expectedGranules=%lld)\n",
                static_cast<long long>(decodedFrames),
                static_cast<long long>(expectedTotalGranules));
    ASSERT_EQ(decodedFrames, expectedTotalGranules);

    // 3. Deferred remote open: verify open() reads ONLY Block 0 / Chunk 0 header pages (< 8 KiB)
    const std::vector<uint8_t> rawBytes = readWholeFile(path);
    ASSERT_TRUE(!rawBytes.empty());
    auto remoteMock = std::make_shared<MockRemoteOggByteStream>(rawBytes, 32768, true);
    musify::audio::OggVorbisStreamDecoder remoteDec(remoteMock);
    ASSERT_EQ(remoteDec.open(&openMsg), EngineStatus::Ok);
    ASSERT_TRUE(remoteMock->mMaxOffsetRead.load() <= 8192);
    ASSERT_EQ(remoteDec.audioDataStartOffset(), static_cast<int64_t>(4080));
    std::printf("  Chunk-0 open max offset read = %lld bytes (reads=%lld)\n",
                static_cast<long long>(remoteMock->mMaxOffsetRead.load()),
                static_cast<long long>(remoteMock->mReadCount.load()));

    // 4. Granule-position bisection seek checks across the entire track
    const int64_t durationMs = (expectedTotalGranules * 1000LL) / 44100LL;
    const int64_t seekTargetsMs[] = {0, 5000, 35000, 95000, 165000, durationMs - 5000};
    for (int64_t targetMs : seekTargetsMs) {
        remoteMock->resetStats();
        int64_t landedUs = -1;
        const auto t0 = std::chrono::steady_clock::now();
        ASSERT_EQ(remoteDec.seekUs(targetMs * 1000LL, &landedUs, &openMsg), EngineStatus::Ok);
        const auto elapsedUs = std::chrono::duration_cast<std::chrono::microseconds>(
            std::chrono::steady_clock::now() - t0).count();

        const int32_t probes = remoteDec.lastSeekProbeCount();
        const int64_t bytes = remoteDec.lastSeekBytesRead();
        std::printf("  seek(%lld ms) -> landed=%lld ms, probes=%d, bytes=%lld, time=%lld us\n",
                    static_cast<long long>(targetMs),
                    static_cast<long long>(landedUs / 1000LL),
                    probes,
                    static_cast<long long>(bytes),
                    static_cast<long long>(elapsedUs));

        ASSERT_TRUE(probes <= 9);
        ASSERT_TRUE(bytes <= 160 * 1024);
        ASSERT_TRUE(elapsedUs < 150000);

        // Decode 1024 frames after seek and verify sample-accurate match against fullPcm!
        std::vector<float> seekedPcm(1024 * 2);
        size_t got = 0;
        while (got < 1024) {
            const PcmDecodeResult pr = remoteDec.readFrames(seekedPcm.data() + got * 2, 1024 - got);
            ASSERT_EQ(pr.status, DecoderReadStatus::Ok);
            got += pr.frames_decoded;
        }
        const int64_t landedSample = (targetMs * 44100LL) / 1000LL;
        ASSERT_EQ(remoteDec.currentGranule() - 1024, landedSample);
        const int64_t exactSample = landedSample;
        double maxAbsDiff = 0.0;
        for (size_t i = 0; i < 1024 * 2; ++i) {
            const size_t refIdx = static_cast<size_t>(exactSample) * 2 + i;
            if (refIdx < fullPcm.size()) {
                maxAbsDiff = std::max(
                    maxAbsDiff,
                    static_cast<double>(std::abs(seekedPcm[i] - fullPcm[refIdx])));
            }
        }
        std::printf("    sample-accurate maxAbsDiff at sample %lld = %.6f\n",
                    static_cast<long long>(exactSample), maxAbsDiff);
        ASSERT_TRUE(maxAbsDiff < 1e-4);
    }
}

void testErrorVsEofClassification() {
    std::printf("[TEST] Stream I/O & Auth error propagation (never misclassified as EOS)...\n");
    const std::vector<uint8_t> rawBytes = readWholeFile(fixturePath("test_audio_decrypted.ogg"));
    ASSERT_TRUE(!rawBytes.empty());

    struct Case {
        AudioIoStatus ioErr;
        DecoderReadStatus expectedDec;
    };
    const Case cases[] = {
        {AudioIoStatus::ErrorAuth, DecoderReadStatus::ErrorAuth},
        {AudioIoStatus::ErrorTimeout, DecoderReadStatus::ErrorTimeout},
        {AudioIoStatus::ErrorOffline, DecoderReadStatus::ErrorOffline},
        {AudioIoStatus::ErrorIO, DecoderReadStatus::ErrorIO},
    };

    for (const auto& tc : cases) {
        auto stream = std::make_shared<MockRemoteOggByteStream>(rawBytes, 32768, false);
        musify::audio::OggVorbisStreamDecoder dec(stream);
        ASSERT_EQ(dec.open(), EngineStatus::Ok);
        stream->injectReadErrorAtOffset(128 * 1024, tc.ioErr, "Injected stream fault");

        std::vector<float> buf(2048 * 2);
        DecoderReadStatus finalStatus = DecoderReadStatus::Ok;
        while (true) {
            const PcmDecodeResult r = dec.readFrames(buf.data(), 2048);
            if (r.status != DecoderReadStatus::Ok) {
                finalStatus = r.status;
                break;
            }
        }
        ASSERT_EQ(static_cast<int>(finalStatus), static_cast<int>(tc.expectedDec));
    }
}

void testDecoderSlotRunnerEndToEnd() {
    std::printf("[TEST] DecoderSlotRunner + AudioResampler (44.1->48kHz) + RingBuffer + Seek...\n");
    auto stream = std::make_shared<LocalFileByteStream>(fixturePath("test_audio_accf82a2_decrypted.ogg").c_str());
    auto decoder = std::shared_ptr<IAudioStreamDecoder>(createAudioStreamDecoder(stream, true));
    ASSERT_TRUE(decoder != nullptr);
    ASSERT_EQ(decoder->open(), EngineStatus::Ok);

    RingBuffer ring;
    std::atomic<int> wakes{0};
    musify::audio::DecoderSlotRunner runner(
        ring, decoder, 48000, [&]() { wakes.fetch_add(1, std::memory_order_relaxed); });
    ASSERT_EQ(runner.start(), EngineStatus::Ok);

    // Wait for prebuffer fill
    const auto deadline = std::chrono::steady_clock::now() + std::chrono::seconds(2);
    while (ring.availableToRead() < 16384 && std::chrono::steady_clock::now() < deadline) {
        std::this_thread::sleep_for(std::chrono::milliseconds(5));
    }
    ASSERT_TRUE(ring.availableToRead() >= 16384);

    // Trigger seek to 60s and verify seek landing
    runner.requestSeek(60000000LL, 42);
    int64_t landedMs = -1;
    uint64_t landedGen = 0;
    const auto seekDeadline = std::chrono::steady_clock::now() + std::chrono::seconds(2);
    while (std::chrono::steady_clock::now() < seekDeadline) {
        if (runner.consumeActualSeekResult(&landedMs, &landedGen)) {
            break;
        }
        std::this_thread::sleep_for(std::chrono::milliseconds(2));
    }
    ASSERT_EQ(landedGen, static_cast<uint64_t>(42));
    ASSERT_TRUE(landedMs >= 59990 && landedMs <= 60010);

    // Drain some post-seek 48kHz frames
    const auto postSeekDeadline = std::chrono::steady_clock::now() + std::chrono::seconds(2);
    while (ring.availableToRead() < 4096 && std::chrono::steady_clock::now() < postSeekDeadline) {
        std::this_thread::sleep_for(std::chrono::milliseconds(5));
    }
    std::vector<float> out(4096 * 2);
    ASSERT_EQ(ring.read(out.data(), 4096), static_cast<size_t>(4096));
    ASSERT_TRUE(!runner.hasFatalError());

    runner.stop();
}

void testSplitChunk0AndBodyTransitionSeek() {
    std::printf("[TEST] Split Chunk-0 head + deferred body seek across Chunk-0 boundary...\n");
    const std::vector<uint8_t> rawBytes = readWholeFile(fixturePath("test_audio_decrypted.ogg"));
    ASSERT_TRUE(!rawBytes.empty());

    auto stream = std::make_shared<MockRemoteOggByteStream>(rawBytes, 32768, true);
    musify::audio::OggVorbisStreamDecoder dec(stream);
    ASSERT_EQ(dec.open(), EngineStatus::Ok);
    ASSERT_TRUE(!stream->isAuthorized());
    ASSERT_EQ(stream->getSize(), static_cast<int64_t>(-1));

    // Read first 100ms inside Chunk 0 while size is still deferred
    std::vector<float> buf(2048 * 2);
    size_t framesChunk0 = 0;
    while (framesChunk0 < 4410) {
        const PcmDecodeResult r = dec.readFrames(buf.data(), 1024);
        ASSERT_EQ(r.status, DecoderReadStatus::Ok);
        framesChunk0 += r.frames_decoded;
    }

    // Seek to 60s triggers ensureSizeKnown + body auth + granule bisection
    int64_t landedUs = -1;
    ASSERT_EQ(dec.seekUs(60000000LL, &landedUs), EngineStatus::Ok);
    ASSERT_TRUE(stream->isAuthorized());
    ASSERT_EQ(landedUs, static_cast<int64_t>(60000000LL));

    // Seek back inside Chunk 0 (200ms) cleanly without teardown
    ASSERT_EQ(dec.seekUs(200000LL, &landedUs), EngineStatus::Ok);
    ASSERT_EQ(landedUs, static_cast<int64_t>(200000LL));
    const PcmDecodeResult post = dec.readFrames(buf.data(), 1024);
    ASSERT_EQ(post.status, DecoderReadStatus::Ok);
    ASSERT_TRUE(post.frames_decoded > 0);
}

// Mirrors @network-cache's StreamErrorKind / StreamReadPriority contract to verify
// readCacheAdaptive/openCacheAdaptive & concurrent seek preemption end-to-end.
struct FakeNetworkCacheAdapter {
    enum class ErrorKind : int32_t {
        None = 0,
        Canceled = 1,
        PreemptedBySeek = 2,
        Offline = 3,
        Timeout = 4,
        TlsError = 5,
        NetworkError = 6,
        ExpiredOrForbidden = 7,
        RateLimited = 8,
        HttpError = 9,
        InvalidArgument = 10,
    };
    enum class ReadPriority : uint8_t {
        Auto = 0,
        InteractiveSeek = 1,
        ActiveStream = 2,
        BackgroundPrefetch = 3,
    };
    struct ErrorInfo {
        ErrorKind kind{ErrorKind::None};
        int32_t http_status{0};
        int32_t curl_code{0};
        std::string message;
    };
    struct ReadResult {
        ssize_t bytes_read{0};
        bool eof{false};
        ErrorInfo error;
    };

    std::vector<uint8_t> data;
    std::atomic<uint64_t> seekEpoch{1};
    std::atomic<bool> canceled{false};
    std::atomic<uint8_t> lastPrioritySeen{0};
    ErrorInfo injectedOpenErr{};
    ErrorInfo injectedReadErr{};

    ErrorInfo openWithStatus() {
        return injectedOpenErr;
    }

    bool open() { return injectedOpenErr.kind == ErrorKind::None; }

    ReadResult readAtResult(int64_t offset, void* buffer, size_t size, ReadPriority prio) {
        lastPrioritySeen.store(static_cast<uint8_t>(prio), std::memory_order_release);
        ReadResult r;
        if (injectedReadErr.kind != ErrorKind::None) {
            r.bytes_read = -1;
            r.error = injectedReadErr;
            return r;
        }
        if (offset < 0 || !buffer) {
            r.bytes_read = -1;
            r.error.kind = ErrorKind::InvalidArgument;
            return r;
        }
        if (static_cast<size_t>(offset) >= data.size()) {
            r.bytes_read = 0;
            r.eof = true;
            return r;
        }
        const size_t n = std::min(size, data.size() - static_cast<size_t>(offset));
        std::memcpy(buffer, data.data() + offset, n);
        r.bytes_read = static_cast<ssize_t>(n);
        return r;
    }

    ssize_t readAt(int64_t offset, void* buffer, size_t size) {
        return readAtResult(offset, buffer, size, ReadPriority::Auto).bytes_read;
    }

    ErrorInfo lastError() const { return injectedReadErr; }
    int64_t getSize() const { return static_cast<int64_t>(data.size()); }
    bool isCanceled() const { return canceled.load(std::memory_order_acquire); }
};

class ConcurrentSeekPreemptOggStream final : public IAudioByteStream {
public:
    explicit ConcurrentSeekPreemptOggStream(std::vector<uint8_t> data)
        : mData(std::move(data)) {}

    EngineStatus open(std::string* /*outError*/ = nullptr) override {
        mCanceled.store(false, std::memory_order_release);
        return EngineStatus::Ok;
    }

    AudioByteReadResult readAt(int64_t offset,
                               void* buffer,
                               size_t size,
                               ByteReadPriority /*priority*/) override {
        AudioByteReadResult out;
        if (mCanceled.load(std::memory_order_acquire)) {
            out.status = AudioIoStatus::Canceled;
            return out;
        }
        const uint64_t epochAtEntry = mSeekEpoch.load(std::memory_order_acquire);
        if (mPauseOnRead &&
            offset >= mPreemptAfterOffset &&
            !mFirstPauseTriggered.exchange(true, std::memory_order_acq_rel)) {
            mInFlightReadEntered.store(true, std::memory_order_release);
            // Wait up to 200ms for concurrent onSeek() preemption to bump mSeekEpoch.
            const auto deadline =
                std::chrono::steady_clock::now() + std::chrono::milliseconds(200);
            while (mSeekEpoch.load(std::memory_order_acquire) == epochAtEntry &&
                   !mCanceled.load(std::memory_order_acquire) &&
                   std::chrono::steady_clock::now() < deadline) {
                std::this_thread::sleep_for(std::chrono::milliseconds(1));
            }
            if (mSeekEpoch.load(std::memory_order_acquire) != epochAtEntry) {
                // Mirror HttpRangeStreamCache PreemptedBySeek -> AudioIoStatus::Canceled
                // without latching any sticky stream error.
                mPreemptedReadCount.fetch_add(1, std::memory_order_relaxed);
                out.status = AudioIoStatus::Canceled;
                out.message = "Preempted by seek";
                return out;
            }
        }
        if (offset < 0 || !buffer) {
            out.status = AudioIoStatus::ErrorIO;
            return out;
        }
        if (static_cast<size_t>(offset) >= mData.size()) {
            out.status = AudioIoStatus::Eof;
            return out;
        }
        const size_t n = std::min(size, mData.size() - static_cast<size_t>(offset));
        std::memcpy(buffer, mData.data() + offset, n);
        out.status = AudioIoStatus::Ok;
        out.bytes_read = n;
        return out;
    }

    int64_t getSize() const override { return static_cast<int64_t>(mData.size()); }
    EngineStatus ensureSizeKnown(int64_t* outSize, std::string*) override {
        if (outSize) *outSize = static_cast<int64_t>(mData.size());
        return EngineStatus::Ok;
    }
    AudioIoStatus getLastIoError(std::string* outMsg) const override {
        if (outMsg) *outMsg = mStickyErrorMsg;
        return mStickyError;
    }
    void cancel() override { mCanceled.store(true, std::memory_order_release); }
    void onSeek() override { mSeekEpoch.fetch_add(1, std::memory_order_acq_rel); }
    void close() override { mCanceled.store(true, std::memory_order_release); }

    std::atomic<bool> mPauseOnRead{false};
    int64_t mPreemptAfterOffset{65536};
    std::atomic<bool> mFirstPauseTriggered{false};
    std::atomic<bool> mInFlightReadEntered{false};
    std::atomic<int> mPreemptedReadCount{0};

private:
    std::vector<uint8_t> mData;
    std::atomic<uint64_t> mSeekEpoch{1};
    std::atomic<bool> mCanceled{false};
    AudioIoStatus mStickyError{AudioIoStatus::Ok};
    std::string mStickyErrorMsg;
};

void testPreemptedBySeekHandling() {
    std::printf("[TEST] StreamErrorKind::PreemptedBySeek mapping & concurrent seek preemption...\n");

    // 1. Verify readCacheAdaptive / openCacheAdaptive map @network-cache StreamErrorKind::PreemptedBySeek
    FakeNetworkCacheAdapter fakeCache;
    fakeCache.data = {1, 2, 3, 4};

    uint8_t byteBuf[4]{};
    fakeCache.injectedReadErr = {
        FakeNetworkCacheAdapter::ErrorKind::PreemptedBySeek, 0, 0, "Preempted by seek"};
    const AudioByteReadResult preemptRes = musify::audio::detail::readCacheAdaptive(
        fakeCache, 0, byteBuf, sizeof(byteBuf), ByteReadPriority::InteractiveSeek);
    ASSERT_EQ(static_cast<int>(preemptRes.status), static_cast<int>(AudioIoStatus::Canceled));
    ASSERT_EQ(fakeCache.lastPrioritySeen.load(std::memory_order_acquire),
              static_cast<uint8_t>(FakeNetworkCacheAdapter::ReadPriority::InteractiveSeek));

    fakeCache.injectedReadErr = {
        FakeNetworkCacheAdapter::ErrorKind::ExpiredOrForbidden, 403, 0, "Forbidden"};
    const AudioByteReadResult authRes = musify::audio::detail::readCacheAdaptive(
        fakeCache, 0, byteBuf, sizeof(byteBuf), ByteReadPriority::ActiveStream);
    ASSERT_EQ(static_cast<int>(authRes.status), static_cast<int>(AudioIoStatus::ErrorAuth));
    ASSERT_EQ(fakeCache.lastPrioritySeen.load(std::memory_order_acquire),
              static_cast<uint8_t>(FakeNetworkCacheAdapter::ReadPriority::ActiveStream));

    fakeCache.injectedReadErr = {
        FakeNetworkCacheAdapter::ErrorKind::Timeout, 0, 0, "Timed out"};
    const AudioByteReadResult toRes = musify::audio::detail::readCacheAdaptive(
        fakeCache, 0, byteBuf, sizeof(byteBuf), ByteReadPriority::BackgroundPrefetch);
    ASSERT_EQ(static_cast<int>(toRes.status), static_cast<int>(AudioIoStatus::ErrorTimeout));
    ASSERT_EQ(fakeCache.lastPrioritySeen.load(std::memory_order_acquire),
              static_cast<uint8_t>(FakeNetworkCacheAdapter::ReadPriority::BackgroundPrefetch));

    // Zero-size adaptive read should succeed without ErrorIO.
    fakeCache.injectedReadErr = {};
    const AudioByteReadResult zeroRes = musify::audio::detail::readCacheAdaptive(
        fakeCache, 0, byteBuf, 0, ByteReadPriority::ActiveStream);
    ASSERT_EQ(static_cast<int>(zeroRes.status), static_cast<int>(AudioIoStatus::Ok));
    ASSERT_EQ(zeroRes.bytes_read, static_cast<size_t>(0));

    // 2. Concurrent OggVorbisStreamDecoder + DecoderSlotRunner seek preemption end-to-end
    const std::vector<uint8_t> rawBytes = readWholeFile(fixturePath("test_audio_decrypted.ogg"));
    ASSERT_TRUE(!rawBytes.empty());

    auto stream = std::make_shared<ConcurrentSeekPreemptOggStream>(rawBytes);
    auto decoder = std::make_shared<musify::audio::OggVorbisStreamDecoder>(stream);
    ASSERT_EQ(decoder->open(), EngineStatus::Ok);

    RingBuffer ring;
    std::atomic<int> wakeCount{0};
    musify::audio::DecoderSlotRunner runner(ring, decoder, 48000, [&]() {
        wakeCount.fetch_add(1, std::memory_order_relaxed);
    });

    // Trigger in-flight read preemption while actively decoding past Chunk 0
    stream->mPreemptAfterOffset = 16384;
    stream->mPauseOnRead.store(true, std::memory_order_release);
    ASSERT_EQ(runner.start(), EngineStatus::Ok);

    const auto enterDeadline = std::chrono::steady_clock::now() + std::chrono::seconds(2);
    while (!stream->mInFlightReadEntered.load(std::memory_order_acquire) &&
           std::chrono::steady_clock::now() < enterDeadline) {
        std::this_thread::sleep_for(std::chrono::milliseconds(2));
    }
    ASSERT_TRUE(stream->mInFlightReadEntered.load(std::memory_order_acquire));

    // Seek #1 preempts the blocked read (simulating PreemptedBySeek), followed immediately
    // by a rapid Seek #2 preemption while seeking!
    runner.requestSeek(45000000LL, 11);
    std::this_thread::sleep_for(std::chrono::milliseconds(1));
    stream->mPauseOnRead.store(false, std::memory_order_release);
    runner.requestSeek(125000000LL, 22);

    int64_t landedMs = -1;
    uint64_t landedGen = 0;
    const auto seekDeadline = std::chrono::steady_clock::now() + std::chrono::seconds(2);
    while (std::chrono::steady_clock::now() < seekDeadline) {
        if (runner.consumeActualSeekResult(&landedMs, &landedGen) && landedGen == 22) {
            break;
        }
        std::this_thread::sleep_for(std::chrono::milliseconds(3));
    }
    ASSERT_EQ(landedGen, static_cast<uint64_t>(22));
    ASSERT_TRUE(landedMs >= 124990 && landedMs <= 125010);
    ASSERT_TRUE(stream->mPreemptedReadCount.load(std::memory_order_relaxed) >= 1);

    // Ensure post-seek PCM arrives and slot never faulted or falsely flagged EOS
    const auto pcmDeadline = std::chrono::steady_clock::now() + std::chrono::seconds(2);
    while (ring.availableToRead() < 2048 && std::chrono::steady_clock::now() < pcmDeadline) {
        std::this_thread::sleep_for(std::chrono::milliseconds(3));
    }
    std::vector<float> out(2048 * 2);
    ASSERT_EQ(ring.read(out.data(), 2048), static_cast<size_t>(2048));
    ASSERT_TRUE(!runner.hasFatalError());
    ASSERT_TRUE(!runner.isEndOfStream());
    ASSERT_EQ(static_cast<int>(stream->getLastIoError(nullptr)),
              static_cast<int>(AudioIoStatus::Ok));

    runner.stop();
}

} // namespace

int main() {
    testRingBufferSpscAndEpoch();
    testAudioResampler();
    testSonicTimeStretcher();
    verifyOggFixtureDecodeAndSeek("test_audio_decrypted.ogg", 12438144);
    verifyOggFixtureDecodeAndSeek("test_audio_accf82a2_decrypted.ogg", 9605552);
    testErrorVsEofClassification();
    testDecoderSlotRunnerEndToEnd();
    testSplitChunk0AndBodyTransitionSeek();
    testPreemptedBySeekHandling();

    if (gFailureCount == 0) {
        std::printf("[PASS] All audio_engine_host_tests passed cleanly!\n");
        return 0;
    }
    std::fprintf(stderr, "[FAILED] %d assertion(s) failed\n", gFailureCount);
    return 1;
}
