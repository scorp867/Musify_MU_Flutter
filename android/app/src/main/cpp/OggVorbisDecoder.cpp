#include "OggVorbisDecoder.h"

#include <algorithm>
#include <array>
#include <cstring>
#include <limits>
#include <vector>

namespace musify::audio {

namespace {

constexpr size_t kStereoChannels = 2;
constexpr size_t kHeaderChunkBytes = 4096;
constexpr size_t kMaxHeaderScanBytes = 512 * 1024;
constexpr size_t kSeekProbeWindowBytes = 8192;
constexpr size_t kMaxPageSearchBytes = 72 * 1024;
constexpr size_t kTailProbeWindowBytes = 16384;
constexpr size_t kMaxTailSearchBytes = 72 * 1024;
constexpr int64_t kLinearScanThresholdBytes = 16384;
constexpr int64_t kMdctPrerollSamples = 2048;

DecoderReadStatus mapIoToDecoderStatus(AudioIoStatus st) noexcept {
    switch (st) {
        case AudioIoStatus::Ok:
            return DecoderReadStatus::Ok;
        case AudioIoStatus::Eof:
            return DecoderReadStatus::EndOfStream;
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

} // namespace

OggVorbisStreamDecoder::OggVorbisStreamDecoder(std::shared_ptr<IAudioByteStream> stream)
    : mByteStream(std::move(stream)) {}

OggVorbisStreamDecoder::~OggVorbisStreamDecoder() {
    close();
}

void OggVorbisStreamDecoder::cleanupCodecState() noexcept {
    if (mDspInit) {
        vorbis_block_clear(&mVb);
        vorbis_dsp_clear(&mVd);
        mDspInit = false;
    }
    if (mInfoInit) {
        vorbis_comment_clear(&mVc);
        vorbis_info_clear(&mVi);
        mInfoInit = false;
    }
    if (mStreamInit) {
        ogg_stream_clear(&mOs);
        mStreamInit = false;
    }
    if (mSyncInit) {
        ogg_sync_clear(&mSync);
        mSyncInit = false;
    }
    mOpened = false;
}

void OggVorbisStreamDecoder::cancel() {
    mCanceled.store(true, std::memory_order_release);
    if (mByteStream) {
        mByteStream->cancel();
    }
}

void OggVorbisStreamDecoder::onSeek() {
    if (mByteStream) {
        mByteStream->onSeek();
    }
}

void OggVorbisStreamDecoder::startBackgroundSetup() {
    if (mByteStream) {
        mByteStream->startBackgroundSetup();
    }
}

void OggVorbisStreamDecoder::close() {
    cancel();
    cleanupCodecState();
    if (mByteStream) {
        mByteStream->close();
    }
    mSampleRate = 0;
    mChannelCount = 0;
    mDurationUs = 0;
    mTotalGranules = 0;
    mHasAuthoritativeDuration = false;
    mVorbisBosOffset = 0;
    mAudioDataStartOffset = 0;
    mFileCursor = 0;
}

AudioIoStatus OggVorbisStreamDecoder::feedMoreBytes(ByteReadPriority priority, std::string* outError) {
    if (mCanceled.load(std::memory_order_acquire)) {
        return AudioIoStatus::Canceled;
    }
    char* syncBuf = ogg_sync_buffer(&mSync, static_cast<long>(kHeaderChunkBytes));
    if (!syncBuf) {
        if (outError) *outError = "ogg_sync_buffer allocation failed";
        return AudioIoStatus::ErrorIO;
    }

    const AudioByteReadResult r =
        mByteStream->readAt(mFileCursor, syncBuf, kHeaderChunkBytes, priority);
    if (r.status == AudioIoStatus::Ok && r.bytes_read > 0) {
        ogg_sync_wrote(&mSync, static_cast<long>(r.bytes_read));
        mFileCursor += static_cast<int64_t>(r.bytes_read);
        return AudioIoStatus::Ok;
    }
    if (r.status == AudioIoStatus::Eof || (r.status == AudioIoStatus::Ok && r.bytes_read == 0)) {
        return AudioIoStatus::Eof;
    }
    if (outError && !r.message.empty()) {
        *outError = r.message;
    }
    return r.status;
}

EngineStatus OggVorbisStreamDecoder::open(std::string* outError) {
    cleanupCodecState();
    mCanceled.store(false, std::memory_order_release);

    if (!mByteStream) {
        if (outError) *outError = "Null byte stream";
        return EngineStatus::ErrorInvalidArg;
    }

    const EngineStatus bsStatus = mByteStream->open(outError);
    if (bsStatus != EngineStatus::Ok) {
        return bsStatus;
    }

    ogg_sync_init(&mSync);
    mSyncInit = true;
    vorbis_info_init(&mVi);
    vorbis_comment_init(&mVc);
    mInfoInit = true;

    mFileCursor = 0;
    mVorbisBosOffset = 0;
    mAudioDataStartOffset = 0;
    mSeenPageEos = false;
    mStreamEofReached = false;
    mGranuleAnchored = true;
    mCurrentGranule = 0;
    mSkipUntilGranule = 0;
    mActivePacketGranule = -1;
    mActivePacketEos = false;
    mActivePacketEndGranule = -1;

    bool foundVorbisBos = false;
    int headersParsed = 0;
    ogg_page og{};
    ogg_packet op{};

    // Read strictly forward through the 3 Vorbis header packets (Block 0 / Chunk 0).
    // Never seeks to EOF on open so HTTP/PlayPlay TTFA avoids trailing range fetches.
    while (headersParsed < 3) {
        if (mCanceled.load(std::memory_order_acquire)) {
            cleanupCodecState();
            return EngineStatus::ErrorInvalidState;
        }

        const int pageRes = ogg_sync_pageout(&mSync, &og);
        if (pageRes < 0) {
            // Corrupt/unsynced bytes (e.g., if stream didn't start exactly at OggS); keep scanning
            continue;
        }
        if (pageRes == 0) {
            if (mFileCursor >= static_cast<int64_t>(kMaxHeaderScanBytes)) {
                if (outError) *outError = "Exceeded header scan limit without finding Vorbis headers";
                cleanupCodecState();
                return EngineStatus::ErrorCodec;
            }
            std::string ioErr;
            const AudioIoStatus ioSt = feedMoreBytes(ByteReadPriority::ActiveStream, &ioErr);
            if (ioSt != AudioIoStatus::Ok) {
                if (outError && !ioErr.empty()) *outError = ioErr;
                cleanupCodecState();
                return (ioSt == AudioIoStatus::Eof)
                           ? EngineStatus::ErrorCodec
                           : mapIoStatusToEngineStatus(ioSt);
            }
            continue;
        }

        const int64_t unconsumed = static_cast<int64_t>(mSync.fill - mSync.returned);
        const int64_t pageEndOffset = mFileCursor - unconsumed;
        const int64_t pageTotalLen = static_cast<int64_t>(og.header_len + og.body_len);
        const int64_t pageStartOffset = pageEndOffset - pageTotalLen;

        if (!foundVorbisBos) {
            if (!ogg_page_bos(&og)) {
                continue;
            }

            const int candidateSerial = ogg_page_serialno(&og);
            ogg_stream_init(&mOs, candidateSerial);
            mStreamInit = true;
            ogg_stream_pagein(&mOs, &og);

            if (ogg_stream_packetout(&mOs, &op) != 1 || vorbis_synthesis_idheader(&op) == 0) {
                // Non-Vorbis BOS page (e.g. Spotify's 167-byte header packet or Ogg Skeleton):
                // discard and continue to the canonical \x01vorbis BOS page.
                ogg_stream_clear(&mOs);
                mStreamInit = false;
                continue;
            }

            if (vorbis_synthesis_headerin(&mVi, &mVc, &op) < 0) {
                if (outError) *outError = "Invalid Vorbis identification header";
                cleanupCodecState();
                return EngineStatus::ErrorCodec;
            }

            mSerialNo = candidateSerial;
            mVorbisBosOffset = pageStartOffset;
            foundVorbisBos = true;
            headersParsed = 1;
        } else {
            if (ogg_page_serialno(&og) != mSerialNo) {
                continue;
            }
            ogg_stream_pagein(&mOs, &og);
        }

        while (headersParsed < 3) {
            const int pktRes = ogg_stream_packetout(&mOs, &op);
            if (pktRes == 0) {
                break;
            }
            if (pktRes < 0) {
                if (outError) *outError = "Corrupt Ogg stream while parsing Vorbis headers";
                cleanupCodecState();
                return EngineStatus::ErrorCodec;
            }
            if (vorbis_synthesis_headerin(&mVi, &mVc, &op) < 0) {
                if (outError) *outError = "Corrupt Vorbis comment/setup header";
                cleanupCodecState();
                return EngineStatus::ErrorCodec;
            }
            ++headersParsed;
            if (headersParsed == 3) {
                mAudioDataStartOffset = pageEndOffset;
                break;
            }
        }
    }

    if (mVi.rate <= 0 || mVi.channels <= 0) {
        if (outError) *outError = "Vorbis header reported invalid sample rate or channel count";
        cleanupCodecState();
        return EngineStatus::ErrorCodec;
    }

    if (vorbis_synthesis_init(&mVd, &mVi) != 0) {
        if (outError) *outError = "vorbis_synthesis_init failed";
        cleanupCodecState();
        return EngineStatus::ErrorCodec;
    }
    if (vorbis_block_init(&mVd, &mVb) != 0) {
        vorbis_dsp_clear(&mVd);
        if (outError) *outError = "vorbis_block_init failed";
        cleanupCodecState();
        return EngineStatus::ErrorCodec;
    }
    mDspInit = true;
    mOpened = true;

    mSampleRate = static_cast<int32_t>(mVi.rate);
    mChannelCount = static_cast<int32_t>(mVi.channels);
    mDurationUs = std::max<int64_t>(0, mByteStream->getKnownDurationUs());
    mTotalGranules = 0;
    mHasAuthoritativeDuration = false;

    // For zero-latency local files, read the final page once to obtain exact container duration.
    // Remote PlayPlay/HTTP streams defer tail probing until first seek so initial open touches
    // strictly Block 0 / Chunk 0.
    if (mByteStream->isLocalFile()) {
        const int64_t totalBytes = mByteStream->getSize();
        if (totalBytes > mAudioDataStartOffset) {
            int64_t lastGranule = 0;
            int32_t dummyProbes = 0;
            int64_t dummyRead = 0;
            if (probeLastGranule(totalBytes, &lastGranule, ByteReadPriority::ActiveStream,
                                 &dummyProbes, &dummyRead, nullptr) == EngineStatus::Ok &&
                lastGranule > 0) {
                mTotalGranules = lastGranule;
                mDurationUs = (mTotalGranules * 1000000LL) / mSampleRate;
                mHasAuthoritativeDuration = true;
            }
        }
    }

    return EngineStatus::Ok;
}

EngineStatus OggVorbisStreamDecoder::probeLastGranule(int64_t streamSize,
                                                      int64_t* outGranule,
                                                      ByteReadPriority priority,
                                                      int32_t* ioProbes,
                                                      int64_t* ioBytes,
                                                      std::string* outError) {
    if (streamSize <= mAudioDataStartOffset) {
        if (outError) *outError = "Empty Ogg audio data region";
        return EngineStatus::ErrorStream;
    }

    const int64_t maxLookback = std::min<int64_t>(
        streamSize - mAudioDataStartOffset, static_cast<int64_t>(kMaxTailSearchBytes));

    for (size_t win = kTailProbeWindowBytes; ; win = std::min<size_t>(win * 2, static_cast<size_t>(maxLookback))) {
        const int64_t readStart = std::max(mAudioDataStartOffset, streamSize - static_cast<int64_t>(win));
        const size_t readLen = static_cast<size_t>(streamSize - readStart);

        std::vector<uint8_t> buf(readLen);
        size_t totalCopied = 0;
        while (totalCopied < readLen) {
            const AudioByteReadResult r = mByteStream->readAt(
                readStart + static_cast<int64_t>(totalCopied),
                buf.data() + totalCopied,
                readLen - totalCopied,
                priority);
            if (r.status == AudioIoStatus::Ok && r.bytes_read > 0) {
                totalCopied += r.bytes_read;
                if (ioBytes) *ioBytes += static_cast<int64_t>(r.bytes_read);
                continue;
            }
            if (r.status == AudioIoStatus::Eof || (r.status == AudioIoStatus::Ok && r.bytes_read == 0)) {
                break;
            }
            if (outError && !r.message.empty()) *outError = r.message;
            return mapIoStatusToEngineStatus(r.status);
        }
        if (ioProbes) *ioProbes += 1;

        ogg_sync_state tmpSync{};
        ogg_sync_init(&tmpSync);
        char* dst = ogg_sync_buffer(&tmpSync, static_cast<long>(totalCopied));
        if (dst && totalCopied > 0) {
            std::memcpy(dst, buf.data(), totalCopied);
            ogg_sync_wrote(&tmpSync, static_cast<long>(totalCopied));
        }

        int64_t bestGranule = -1;
        ogg_page og{};
        while (true) {
            const long res = ogg_sync_pageseek(&tmpSync, &og);
            if (res == 0) {
                break;
            }
            if (res < 0) {
                continue;
            }
            if (ogg_page_serialno(&og) == mSerialNo) {
                const int64_t gp = static_cast<int64_t>(ogg_page_granulepos(&og));
                if (gp > bestGranule) {
                    bestGranule = gp;
                }
            }
        }
        ogg_sync_clear(&tmpSync);

        if (bestGranule > 0) {
            *outGranule = bestGranule;
            return EngineStatus::Ok;
        }
        if (static_cast<int64_t>(win) >= maxLookback) {
            break;
        }
    }

    if (outError) *outError = "Could not locate terminal Ogg granule position";
    return EngineStatus::ErrorStream;
}

EngineStatus OggVorbisStreamDecoder::probePageAt(int64_t probeOffset,
                                                 int64_t streamSize,
                                                 ByteReadPriority priority,
                                                 bool* outFound,
                                                 ProbedPage* outPage,
                                                 int32_t* ioProbes,
                                                 int64_t* ioBytes,
                                                 std::string* outError) {
    *outFound = false;
    if (probeOffset >= streamSize) {
        return EngineStatus::Ok;
    }

    ogg_sync_state tmpSync{};
    ogg_sync_init(&tmpSync);

    int64_t cursor = std::max(mAudioDataStartOffset, probeOffset);
    const int64_t limit = std::min(streamSize, cursor + static_cast<int64_t>(kMaxPageSearchBytes));

    while (cursor < limit) {
        if (mCanceled.load(std::memory_order_acquire)) {
            ogg_sync_clear(&tmpSync);
            return EngineStatus::ErrorInvalidState;
        }

        const size_t want = static_cast<size_t>(std::min<int64_t>(kSeekProbeWindowBytes, limit - cursor));
        char* syncDst = ogg_sync_buffer(&tmpSync, static_cast<long>(want));
        if (!syncDst) {
            ogg_sync_clear(&tmpSync);
            return EngineStatus::ErrorIO;
        }

        const AudioByteReadResult r = mByteStream->readAt(cursor, syncDst, want, priority);
        if (ioProbes) *ioProbes += 1;

        if (r.status == AudioIoStatus::Ok && r.bytes_read > 0) {
            ogg_sync_wrote(&tmpSync, static_cast<long>(r.bytes_read));
            cursor += static_cast<int64_t>(r.bytes_read);
            if (ioBytes) *ioBytes += static_cast<int64_t>(r.bytes_read);
        } else if (r.status == AudioIoStatus::Eof || (r.status == AudioIoStatus::Ok && r.bytes_read == 0)) {
            break;
        } else {
            if (outError && !r.message.empty()) *outError = r.message;
            ogg_sync_clear(&tmpSync);
            return mapIoStatusToEngineStatus(r.status);
        }

        ogg_page og{};
        while (true) {
            const long res = ogg_sync_pageseek(&tmpSync, &og);
            if (res == 0) {
                break;
            }
            if (res < 0) {
                continue;
            }
            if (ogg_page_serialno(&og) != mSerialNo) {
                continue;
            }
            const int64_t gp = static_cast<int64_t>(ogg_page_granulepos(&og));
            if (gp < 0) {
                continue;
            }
            const int64_t unconsumed = static_cast<int64_t>(tmpSync.fill - tmpSync.returned);
            const int64_t pageLen = static_cast<int64_t>(og.header_len + og.body_len);
            const int64_t pageEnd = cursor - unconsumed;
            outPage->offset = pageEnd - pageLen;
            outPage->length = pageLen;
            outPage->granule = gp;
            outPage->eos = (ogg_page_eos(&og) != 0);
            *outFound = true;
            ogg_sync_clear(&tmpSync);
            return EngineStatus::Ok;
        }
    }

    ogg_sync_clear(&tmpSync);
    return EngineStatus::Ok;
}

EngineStatus OggVorbisStreamDecoder::seekUs(int64_t targetUs,
                                            int64_t* outLandedUs,
                                            std::string* outError) {
    if (!mOpened || !mDspInit || !mByteStream) {
        return EngineStatus::ErrorInvalidState;
    }

    mLastSeekProbeCount = 0;
    mLastSeekBytesRead = 0;

    mByteStream->onSeek();

    const int64_t clampedUs = std::max<int64_t>(0, targetUs);
    if (clampedUs == 0) {
        ogg_sync_reset(&mSync);
        ogg_stream_reset_serialno(&mOs, mSerialNo);
        vorbis_synthesis_restart(&mVd);
        mFileCursor = mAudioDataStartOffset;
        mSeenPageEos = false;
        mStreamEofReached = false;
        mGranuleAnchored = true;
        mCurrentGranule = 0;
        mSkipUntilGranule = 0;
        mActivePacketGranule = -1;
        mActivePacketEos = false;
        mActivePacketEndGranule = -1;
        if (outLandedUs) *outLandedUs = 0;
        return EngineStatus::Ok;
    }

    int64_t totalSize = 0;
    const EngineStatus sizeSt = mByteStream->ensureSizeKnown(&totalSize, outError);
    if (sizeSt != EngineStatus::Ok) {
        return sizeSt;
    }
    if (totalSize <= mAudioDataStartOffset) {
        if (outError) *outError = "Stream too short to seek";
        return EngineStatus::ErrorStream;
    }

    if (mTotalGranules <= 0) {
        const EngineStatus tailSt = probeLastGranule(
            totalSize,
            &mTotalGranules,
            ByteReadPriority::InteractiveSeek,
            &mLastSeekProbeCount,
            &mLastSeekBytesRead,
            outError);
        if (tailSt != EngineStatus::Ok) {
            return tailSt;
        }
        if (mSampleRate > 0 && mTotalGranules > 0) {
            mDurationUs = (mTotalGranules * 1000000LL) / mSampleRate;
            mHasAuthoritativeDuration = true;
        }
    }

    const int64_t requestedGranule =
        (clampedUs * static_cast<int64_t>(mSampleRate)) / 1000000LL;
    const int64_t targetGranule = std::clamp<int64_t>(requestedGranule, 0, mTotalGranules);
    const int64_t searchGranule = std::max<int64_t>(0, targetGranule - kMdctPrerollSamples);

    int64_t lowByte = mAudioDataStartOffset;
    int64_t lowGranule = 0;
    int64_t highByte = totalSize;
    int64_t highGranule = mTotalGranules;
    int64_t bestByte = mAudioDataStartOffset;
    int64_t bestGranule = 0;

    bool forceMidpoint = false;
    for (int iter = 0; iter < 16; ++iter) {
        if (mCanceled.load(std::memory_order_acquire)) {
            return EngineStatus::ErrorInvalidState;
        }
        const int64_t spanBytes = highByte - lowByte;
        if (spanBytes <= kLinearScanThresholdBytes) {
            break;
        }

        int64_t probeByte = lowByte + spanBytes / 2;
        if (!forceMidpoint && highGranule > lowGranule &&
            searchGranule > lowGranule && searchGranule < highGranule) {
            const long double ratio =
                static_cast<long double>(searchGranule - lowGranule) /
                static_cast<long double>(highGranule - lowGranule);
            const int64_t interp = lowByte + static_cast<int64_t>(ratio * static_cast<long double>(spanBytes));
            // Slight bias left so we tend to land on a page <= searchGranule
            probeByte = std::clamp<int64_t>(interp - 4096, lowByte, highByte - 4096);
        } else {
            probeByte = std::clamp<int64_t>(lowByte + spanBytes / 2, lowByte, highByte - 1);
        }

        bool found = false;
        ProbedPage page{};
        const EngineStatus probeSt = probePageAt(
            probeByte,
            totalSize,
            ByteReadPriority::InteractiveSeek,
            &found,
            &page,
            &mLastSeekProbeCount,
            &mLastSeekBytesRead,
            outError);
        if (probeSt != EngineStatus::Ok) {
            return probeSt;
        }

        const int64_t prevSpan = spanBytes;
        if (!found || page.offset >= highByte) {
            if (probeByte <= lowByte) {
                break;
            }
            highByte = probeByte;
            forceMidpoint = false;
            continue;
        }

        if (page.granule <= searchGranule) {
            bestByte = page.offset;
            bestGranule = page.granule;
            lowByte = std::min(highByte, page.offset + page.length);
            lowGranule = page.granule;
        } else {
            highByte = page.offset;
            highGranule = page.granule;
        }

        const int64_t newSpan = highByte - lowByte;
        forceMidpoint = (newSpan > (prevSpan * 3) / 4);
    }

    ogg_sync_reset(&mSync);
    ogg_stream_reset_serialno(&mOs, mSerialNo);
    vorbis_synthesis_restart(&mVd);

    mFileCursor = bestByte;
    mSeenPageEos = false;
    mStreamEofReached = false;
    mGranuleAnchored = (bestByte == mAudioDataStartOffset);
    mCurrentGranule = bestGranule;
    mSkipUntilGranule = targetGranule;
    mActivePacketGranule = -1;
    mActivePacketEos = false;
    mActivePacketEndGranule = -1;

    if (outLandedUs) {
        *outLandedUs = (mSampleRate > 0)
                           ? ((targetGranule * 1000000LL) / static_cast<int64_t>(mSampleRate))
                           : clampedUs;
    }
    return EngineStatus::Ok;
}

void OggVorbisStreamDecoder::copyPlanarToStereoInterleaved(float** pcm,
                                                          int offset,
                                                          int frames,
                                                          float* outStereo) const noexcept {
    if (mChannelCount == 1) {
        const float* mono = pcm[0] + offset;
        for (int i = 0; i < frames; ++i) {
            const float s = mono[i];
            outStereo[i * 2] = s;
            outStereo[i * 2 + 1] = s;
        }
    } else {
        const float* left = pcm[0] + offset;
        const float* right = pcm[1] + offset;
        for (int i = 0; i < frames; ++i) {
            outStereo[i * 2] = left[i];
            outStereo[i * 2 + 1] = right[i];
        }
    }
}

PcmDecodeResult OggVorbisStreamDecoder::readFrames(float* outStereoFloat, size_t maxFrames) {
    PcmDecodeResult result;
    if (!mOpened || !mDspInit || !mByteStream) {
        result.status = DecoderReadStatus::ErrorCodec;
        result.error_message = "Decoder is not open";
        return result;
    }
    if (!outStereoFloat || maxFrames == 0) {
        result.status = DecoderReadStatus::Ok;
        result.frames_decoded = 0;
        return result;
    }

    size_t framesEmitted = 0;
    bool setPts = false;

    while (framesEmitted < maxFrames) {
        if (mCanceled.load(std::memory_order_acquire)) {
            result.status = DecoderReadStatus::Canceled;
            result.frames_decoded = framesEmitted;
            return result;
        }

        float** pcm = nullptr;
        int avail = vorbis_synthesis_pcmout(&mVd, &pcm);
        if (avail > 0) {
            if (!mGranuleAnchored) {
                // Before post-seek granule anchor is synced from an explicit packet granulepos:
                // discard pre-roll samples if packet has no granule, or anchor using op.granulepos.
                if (mActivePacketGranule >= 0) {
                    const int64_t blockStart = mActivePacketGranule - avail;
                    if (mActivePacketGranule <= mSkipUntilGranule) {
                        vorbis_synthesis_read(&mVd, avail);
                        mCurrentGranule = mActivePacketGranule;
                        mGranuleAnchored = true;
                        continue;
                    }
                    // Straddling packet: sync granule anchor and let normal trim emit from mSkipUntilGranule
                    mCurrentGranule = std::max<int64_t>(0, blockStart);
                    mGranuleAnchored = true;
                } else {
                    vorbis_synthesis_read(&mVd, avail);
                    continue;
                }
            }

            // Clamp EOS padding samples if the terminal packet specifies an exact granulepos.
            int usable = avail;
            if (mActivePacketEos && mActivePacketEndGranule >= 0) {
                const int64_t remainingValid = mActivePacketEndGranule - mCurrentGranule;
                if (remainingValid <= 0) {
                    vorbis_synthesis_read(&mVd, avail);
                    continue;
                }
                if (remainingValid < usable) {
                    usable = static_cast<int>(remainingValid);
                }
            }

            // Skip any post-seek samples strictly prior to target sample index
            if (mCurrentGranule < mSkipUntilGranule) {
                const int64_t toSkip = std::min<int64_t>(usable, mSkipUntilGranule - mCurrentGranule);
                vorbis_synthesis_read(&mVd, static_cast<int>(toSkip));
                mCurrentGranule += toSkip;
                if (toSkip == usable && usable < avail) {
                    vorbis_synthesis_read(&mVd, avail - usable);
                }
                continue;
            }

            if (!setPts) {
                result.pts_us = (mSampleRate > 0)
                                    ? ((mCurrentGranule * 1000000LL) / static_cast<int64_t>(mSampleRate))
                                    : 0;
                setPts = true;
            }

            const size_t want = std::min(maxFrames - framesEmitted, static_cast<size_t>(usable));
            copyPlanarToStereoInterleaved(
                pcm, 0, static_cast<int>(want), outStereoFloat + framesEmitted * kStereoChannels);
            vorbis_synthesis_read(&mVd, static_cast<int>(want));
            mCurrentGranule += static_cast<int64_t>(want);
            framesEmitted += want;

            // If we consumed all `usable` frames and trimmed trailing EOS padding, consume the rest.
            if (want == static_cast<size_t>(usable) && usable < avail) {
                vorbis_synthesis_read(&mVd, avail - usable);
            }
            continue;
        }

        // Need next Vorbis packet from Ogg stream
        ogg_packet op{};
        const int pktRes = ogg_stream_packetout(&mOs, &op);
        if (pktRes == 1) {
            if (vorbis_synthesis(&mVb, &op) == 0) {
                vorbis_synthesis_blockin(&mVd, &mVb);
            }
            mActivePacketGranule = static_cast<int64_t>(op.granulepos);
            mActivePacketEos = (op.e_o_s != 0);
            mActivePacketEndGranule = mActivePacketEos ? static_cast<int64_t>(op.granulepos) : -1;

            // If this is the very first packet after seek and it produced 0 samples (priming MDCT),
            // its granulepos still marks the exact starting sample index for the next packet!
            if (!mGranuleAnchored && mActivePacketGranule >= 0) {
                float** checkPcm = nullptr;
                const int checkAvail = vorbis_synthesis_pcmout(&mVd, &checkPcm);
                if (checkAvail == 0) {
                    mCurrentGranule = mActivePacketGranule;
                    mGranuleAnchored = true;
                }
            }
            continue;
        }
        if (pktRes < 0) {
            // Corrupt/out-of-sync packet gap (e.g., mid-stream discontinuity); libogg skips to next packet
            continue;
        }

        // Need next Ogg page from ogg_sync
        if (mSeenPageEos || mStreamEofReached) {
            result.status = (framesEmitted > 0)
                                ? DecoderReadStatus::Ok
                                : DecoderReadStatus::EndOfStream;
            result.frames_decoded = framesEmitted;
            return result;
        }

        ogg_page og{};
        const int pageRes = ogg_sync_pageout(&mSync, &og);
        if (pageRes > 0) {
            if (ogg_page_serialno(&og) == mSerialNo) {
                ogg_stream_pagein(&mOs, &og);
                if (ogg_page_eos(&og)) {
                    mSeenPageEos = true;
                }
            }
            continue;
        }
        if (pageRes < 0) {
            // Sync gap (or trailing zero-padding bytes at EOF); check if more data exists
            continue;
        }

        // Feed more bytes from IAudioByteStream
        std::string ioErr;
        const AudioIoStatus ioSt = feedMoreBytes(ByteReadPriority::ActiveStream, &ioErr);
        if (ioSt == AudioIoStatus::Ok) {
            continue;
        }
        if (ioSt == AudioIoStatus::Eof) {
            mStreamEofReached = true;
            // Drain any final complete packet already inside mOs before signaling EOS
            if (framesEmitted > 0) {
                result.status = DecoderReadStatus::Ok;
                result.frames_decoded = framesEmitted;
                return result;
            }
            result.status = DecoderReadStatus::EndOfStream;
            result.frames_decoded = 0;
            return result;
        }

        // Explicit I/O / Auth / Timeout / Offline / Cancel error: NEVER misclassify as EOS!
        result.status = mapIoToDecoderStatus(ioSt);
        result.frames_decoded = framesEmitted;
        result.error_message = std::move(ioErr);
        return result;
    }

    result.status = DecoderReadStatus::Ok;
    result.frames_decoded = framesEmitted;
    return result;
}

} // namespace musify::audio
