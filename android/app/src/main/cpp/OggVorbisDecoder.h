#pragma once

#include "DataSource.h"

#include <ogg/ogg.h>
#include <vorbis/codec.h>

#include <atomic>
#include <cstdint>
#include <memory>
#include <string>

namespace musify::audio {

/// In-process Ogg Vorbis demuxer + decoder powered by `libogg` and `libvorbis`.
///
/// Key properties:
/// - Parses `OggS` pages directly over any `IAudioByteStream` (local file, clear HTTP, or hybrid PlayPlay).
/// - Skips Spotify's leading non-Vorbis BOS wrapper page (`~167 B`) cleanly without byte-offset hacks.
/// - `open()` reads ONLY Block 0 / Chunk 0 header pages (3 Vorbis header packets).
/// - `seekUs()` performs direct Ogg granule-position interpolation/bisection (`~5-8` small reads,
///   ZERO extractor/codec teardown) with Vorbis MDCT pre-roll priming for click-free sample accuracy.
/// - Explicitly propagates `ErrorAuth`, `ErrorTimeout`, `ErrorOffline`, and `ErrorIO` without ever
///   misclassifying read failures as normal End-Of-Stream.
class OggVorbisStreamDecoder final : public IAudioStreamDecoder {
public:
    explicit OggVorbisStreamDecoder(std::shared_ptr<IAudioByteStream> stream);
    ~OggVorbisStreamDecoder() override;

    OggVorbisStreamDecoder(const OggVorbisStreamDecoder&) = delete;
    OggVorbisStreamDecoder& operator=(const OggVorbisStreamDecoder&) = delete;

    EngineStatus open(std::string* outError = nullptr) override;
    void startBackgroundSetup() override;
    void cancel() override;
    void onSeek() override;

    [[nodiscard]] int32_t getSampleRate() const noexcept override { return mSampleRate; }
    [[nodiscard]] int32_t getChannelCount() const noexcept override { return mChannelCount; }
    [[nodiscard]] int64_t getDurationUs() const noexcept override { return mDurationUs; }
    [[nodiscard]] bool hasAuthoritativeDuration() const noexcept override {
        return mHasAuthoritativeDuration;
    }
    [[nodiscard]] const char* getCodecName() const noexcept override { return "audio/vorbis"; }

    PcmDecodeResult readFrames(float* outStereoFloat, size_t maxFrames) override;

    EngineStatus seekUs(int64_t targetUs,
                        int64_t* outLandedUs = nullptr,
                        std::string* outError = nullptr) override;

    [[nodiscard]] std::shared_ptr<IAudioByteStream> byteStream() const noexcept override {
        return mByteStream;
    }

    void close() override;

    // Diagnostic telemetry for unit tests and benchmarking
    [[nodiscard]] int64_t audioDataStartOffset() const noexcept { return mAudioDataStartOffset; }
    [[nodiscard]] int64_t vorbisStreamOffset() const noexcept { return mVorbisBosOffset; }
    [[nodiscard]] int64_t totalGranules() const noexcept { return mTotalGranules; }
    [[nodiscard]] int64_t currentGranule() const noexcept { return mCurrentGranule; }
    [[nodiscard]] int32_t lastSeekProbeCount() const noexcept { return mLastSeekProbeCount; }
    [[nodiscard]] int64_t lastSeekBytesRead() const noexcept { return mLastSeekBytesRead; }

private:
    struct ProbedPage {
        int64_t offset{0};
        int64_t length{0};
        int64_t granule{0};
        bool eos{false};
    };

    EngineStatus probeLastGranule(int64_t streamSize,
                                  int64_t* outGranule,
                                  ByteReadPriority priority,
                                  int32_t* ioProbes,
                                  int64_t* ioBytes,
                                  std::string* outError);

    EngineStatus probePageAt(int64_t probeOffset,
                             int64_t streamSize,
                             ByteReadPriority priority,
                             bool* outFound,
                             ProbedPage* outPage,
                             int32_t* ioProbes,
                             int64_t* ioBytes,
                             std::string* outError);

    AudioIoStatus feedMoreBytes(ByteReadPriority priority, std::string* outError);
    void copyPlanarToStereoInterleaved(float** pcm,
                                        int offset,
                                        int frames,
                                        float* outStereo) const noexcept;
    void cleanupCodecState() noexcept;

    std::shared_ptr<IAudioByteStream> mByteStream;
    std::atomic<bool> mCanceled{false};
    bool mOpened{false};

    // Ogg / Vorbis codec state
    ogg_sync_state mSync{};
    bool mSyncInit{false};
    ogg_stream_state mOs{};
    bool mStreamInit{false};
    vorbis_info mVi{};
    vorbis_comment mVc{};
    bool mInfoInit{false};
    vorbis_dsp_state mVd{};
    vorbis_block mVb{};
    bool mDspInit{false};

    int mSerialNo{0};
    int64_t mVorbisBosOffset{0};
    int64_t mAudioDataStartOffset{0};
    int64_t mFileCursor{0};

    int32_t mSampleRate{0};
    int32_t mChannelCount{0};
    int64_t mDurationUs{0};
    int64_t mTotalGranules{0};
    bool mHasAuthoritativeDuration{false};

    // Streaming decode & seek alignment state
    bool mSeenPageEos{false};
    bool mStreamEofReached{false};
    bool mGranuleAnchored{true};
    int64_t mCurrentGranule{0};
    int64_t mSkipUntilGranule{0};
    int64_t mActivePacketGranule{-1};
    bool mActivePacketEos{false};
    int64_t mActivePacketEndGranule{-1};

    // Seek metrics
    int32_t mLastSeekProbeCount{0};
    int64_t mLastSeekBytesRead{0};
};

} // namespace musify::audio
