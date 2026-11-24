package um.musify.mu.musify_mu.betamax

import androidx.annotation.OptIn
import androidx.media3.common.C
import androidx.media3.common.util.UnstableApi
import androidx.media3.exoplayer.DefaultLoadControl
import androidx.media3.exoplayer.LoadControl
import androidx.media3.exoplayer.upstream.DefaultAllocator

/**
 * Media3 [LoadControl] factory matching Spotify Betamax's exact buffer constants
 * (`yp81`, `gn81`, `w5g0`, `tzz0`):
 *
 * - Target buffer bytes: `13_107_200` (12.5 MiB)
 * - Video profile: `minBufferMs = 5_000`, `maxBufferMs = 20_000`,
 *   `bufferForPlaybackMs = 1_500`, `bufferForPlaybackAfterRebufferMs = 2_000`,
 *   `backBufferDurationMs = 5_000`, `retainBackBufferFromKeyframe = true`.
 * - Audio-only profile: `minBufferMs = 420_000` (7 min), `maxBufferMs = 900_000` (15 min),
 *   `bufferForPlaybackMs = 1_500`, `bufferForPlaybackAfterRebufferMs = 2_000`.
 */
@OptIn(UnstableApi::class)
object BetamaxLoadControlFactory {
    const val TARGET_BUFFER_BYTES: Int = 13_107_200 // 12.5 MiB (`yp81.f288594w`)

    const val VIDEO_MIN_BUFFER_MS: Int = 5_000
    const val VIDEO_MAX_BUFFER_MS: Int = 20_000
    const val VIDEO_BACK_BUFFER_DURATION_MS: Int = 5_000

    const val AUDIO_ONLY_MIN_BUFFER_MS: Int = 420_000 // 7 minutes
    const val AUDIO_ONLY_MAX_BUFFER_MS: Int = 900_000 // 15 minutes
    const val AUDIO_ONLY_BACK_BUFFER_DURATION_MS: Int = 5_000

    const val BUFFER_FOR_PLAYBACK_MS: Int = 1_500
    const val BUFFER_FOR_PLAYBACK_AFTER_REBUFFER_MS: Int = 2_000
    const val RETAIN_BACK_BUFFER_FROM_KEYFRAME: Boolean = true

    fun create(isAudioOnlyBufferProfile: Boolean): LoadControl {
        val minBufferMs = if (isAudioOnlyBufferProfile) AUDIO_ONLY_MIN_BUFFER_MS else VIDEO_MIN_BUFFER_MS
        val maxBufferMs = if (isAudioOnlyBufferProfile) AUDIO_ONLY_MAX_BUFFER_MS else VIDEO_MAX_BUFFER_MS
        val backBufferMs = if (isAudioOnlyBufferProfile) {
            AUDIO_ONLY_BACK_BUFFER_DURATION_MS
        } else {
            VIDEO_BACK_BUFFER_DURATION_MS
        }

        return DefaultLoadControl.Builder()
            .setAllocator(DefaultAllocator(true, C.DEFAULT_BUFFER_SEGMENT_SIZE))
            .setBufferDurationsMs(
                minBufferMs,
                maxBufferMs,
                BUFFER_FOR_PLAYBACK_MS,
                BUFFER_FOR_PLAYBACK_AFTER_REBUFFER_MS
            )
            .setTargetBufferBytes(TARGET_BUFFER_BYTES)
            .setPrioritizeTimeOverSizeThresholds(true)
            .setBackBuffer(backBufferMs, RETAIN_BACK_BUFFER_FROM_KEYFRAME)
            .build()
    }
}
