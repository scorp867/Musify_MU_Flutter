package um.musify.mu.musify_mu.betamax

import android.animation.ValueAnimator
import android.content.Context
import android.text.Layout
import android.util.Log
import android.view.animation.LinearInterpolator
import androidx.annotation.OptIn
import androidx.media3.common.AudioAttributes
import androidx.media3.common.C
import androidx.media3.common.Format
import androidx.media3.common.PlaybackException
import androidx.media3.common.PlaybackParameters
import androidx.media3.common.Player
import androidx.media3.common.VideoSize
import androidx.media3.common.text.Cue
import androidx.media3.common.text.CueGroup
import androidx.media3.common.util.UnstableApi
import androidx.media3.datasource.HttpDataSource
import androidx.media3.exoplayer.DecoderReuseEvaluation
import androidx.media3.exoplayer.DefaultRenderersFactory
import androidx.media3.exoplayer.ExoPlayer
import androidx.media3.exoplayer.analytics.AnalyticsListener
import androidx.media3.exoplayer.trackselection.DefaultTrackSelector
import androidx.media3.exoplayer.upstream.DefaultBandwidthMeter
import io.flutter.view.TextureRegistry

/**
 * Owns ONE Media3 [ExoPlayer] + ONE Flutter [TextureRegistry.SurfaceProducer] slot,
 * configured with Spotify Betamax's exact Media3 parameters (`koz`, `hpz`, `jr81`, `b080`, `ksl1`):
 * - `AudioAttributes`: `USAGE_MEDIA`, `AUDIO_CONTENT_TYPE_UNKNOWN`, `ALLOW_CAPTURE_POLICY_ALL`,
 *   `handleAudioFocus = false`
 * - `VIDEO_SCALING_MODE_SCALE_TO_FIT`
 * - `detachSurfaceTimeoutMs = 2000L`, `releaseTimeoutMs = 500L`
 * - `seekBackIncrementMs = 5000L`, `seekForwardIncrementMs = 15000L`
 * - `DefaultRenderersFactory` with `allowedVideoJoiningTimeMs = 5000L`, `enableDecoderFallback = true`
 * - `DefaultBandwidthMeter` with `initialBitrateEstimate = 1_000_000L`
 * - Renderer-selective audio-only toggling (`C.TRACK_TYPE_VIDEO` + `C.TRACK_TYPE_CAMERA_MOTION` only)
 * - Live Surface attach/detach without stopping audio!
 */
@OptIn(UnstableApi::class)
class BetamaxExoSlot(
    val slotId: String,
    context: Context,
    textureRegistry: TextureRegistry,
    private val useSimpleCache: Boolean,
    isAudioOnlyBufferProfile: Boolean,
    private val emitEvent: (Map<String, Any?>) -> Unit
) {
    companion object {
        private const val TAG = "[BETAMAX-SLOT]"
        private const val INITIAL_BITRATE_ESTIMATE_BPS = 1_000_000L
        private const val ALLOWED_VIDEO_JOINING_TIME_MS = 5_000L
        private const val DETACH_SURFACE_TIMEOUT_MS = 2_000L
        private const val RELEASE_TIMEOUT_MS = 500L
        private const val SEEK_BACK_INCREMENT_MS = 5_000L
        private const val SEEK_FORWARD_INCREMENT_MS = 15_000L
        private const val MAX_AUDIO_FADE_MS = 6_000L
    }

    private val appContext: Context = context.applicationContext
    private val surfaceProducer: TextureRegistry.SurfaceProducer =
        textureRegistry.createSurfaceProducer()
    private val trackSelector: DefaultTrackSelector = DefaultTrackSelector(appContext)
    private val exoPlayer: ExoPlayer

    private var isDisposed: Boolean = false
    private var isSurfaceAttachedDesired: Boolean = !isAudioOnlyBufferProfile
    private var volumeFadeAnimator: ValueAnimator? = null
    private var reusableDrmHandle: BetamaxDrmBridge.ReusableDrmSessionHandle? = null

    val textureId: Long
        get() = surfaceProducer.id()

    private val surfaceCallback = object : TextureRegistry.SurfaceProducer.Callback {
        override fun onSurfaceAvailable() {
            if (!isDisposed && isSurfaceAttachedDesired) {
                attachProducerSurface()
            }
        }

        override fun onSurfaceCleanup() {
            if (!isDisposed) {
                exoPlayer.clearVideoSurface()
            }
        }
    }

    private val playerListener = object : Player.Listener {
        override fun onPlaybackStateChanged(playbackState: Int) {
            emitPlaybackState()
        }

        override fun onPlayWhenReadyChanged(playWhenReady: Boolean, reason: Int) {
            emitPlaybackState()
        }

        override fun onIsPlayingChanged(isPlaying: Boolean) {
            emitPlaybackState()
        }

        override fun onPlaybackParametersChanged(playbackParameters: PlaybackParameters) {
            emitPlaybackState()
        }

        override fun onVideoSizeChanged(videoSize: VideoSize) {
            if (!isDisposed && videoSize.width > 0 && videoSize.height > 0) {
                surfaceProducer.setSize(videoSize.width, videoSize.height)
            }
            emitEvent(
                mapOf(
                    "slotId" to slotId,
                    "event" to "videoSize",
                    "width" to videoSize.width,
                    "height" to videoSize.height,
                    "pixelWidthHeightRatio" to videoSize.pixelWidthHeightRatio.toDouble()
                )
            )
        }

        override fun onRenderedFirstFrame() {
            emitEvent(
                mapOf(
                    "slotId" to slotId,
                    "event" to "renderedFirstFrame",
                    "timestampMs" to System.currentTimeMillis()
                )
            )
        }

        override fun onCues(cueGroup: CueGroup) {
            val mappedCues = cueGroup.cues.map { cue ->
                mapOf(
                    "text" to (cue.text?.toString() ?: ""),
                    "line" to if (cue.line != Cue.DIMEN_UNSET) cue.line.toDouble() else null,
                    "position" to if (cue.position != Cue.DIMEN_UNSET) cue.position.toDouble() else null,
                    "size" to if (cue.size != Cue.DIMEN_UNSET) cue.size.toDouble() else null,
                    "alignment" to mapCueAlignment(cue.textAlignment)
                )
            }
            emitEvent(
                mapOf(
                    "slotId" to slotId,
                    "event" to "subtitleCues",
                    "cues" to mappedCues
                )
            )
        }

        override fun onPositionDiscontinuity(
            oldPosition: Player.PositionInfo,
            newPosition: Player.PositionInfo,
            reason: Int
        ) {
            emitEvent(
                mapOf(
                    "slotId" to slotId,
                    "event" to "positionDiscontinuity",
                    "formerPositionMs" to normalizeMs(oldPosition.positionMs),
                    "newPositionMs" to normalizeMs(newPosition.positionMs),
                    "reason" to reason,
                    "timestampMs" to System.currentTimeMillis()
                )
            )
        }

        override fun onPlayerError(error: PlaybackException) {
            val classified = BetamaxDrmBridge.classifyPlaybackError(error)
            if (classified.isDrmError) {
                reusableDrmHandle?.markSessionFailed()
            }
            val httpCause = findInvalidResponseCause(error)
            val detailSuffix = if (httpCause != null) {
                val u = httpCause.dataSpec.uri
                " [http=${httpCause.responseCode} uri=${u.scheme}://${u.host}${u.path}]"
            } else {
                ""
            }
            Log.e(
                TAG,
                "Slot '$slotId' playback error oky=${classified.okyCode} diag=${classified.diagnosticCode}: ${classified.message}$detailSuffix",
                error
            )
            emitEvent(
                mapOf(
                    "slotId" to slotId,
                    "event" to "error",
                    "okyCode" to classified.okyCode,
                    "diagnosticCode" to classified.diagnosticCode,
                    "message" to "${classified.message}$detailSuffix",
                    "isNetworkError" to classified.isNetworkError,
                    "isDrmError" to classified.isDrmError,
                    "isAudioOnlyNotAllowed" to classified.isAudioOnlyNotAllowed
                )
            )
        }

        private fun findInvalidResponseCause(root: Throwable): HttpDataSource.InvalidResponseCodeException? {
            var cur: Throwable? = root
            var depth = 0
            while (cur != null && depth < 12) {
                if (cur is HttpDataSource.InvalidResponseCodeException) {
                    return cur
                }
                val next = cur.cause
                if (next === cur) break
                cur = next
                depth += 1
            }
            return null
        }
    }

    private val analyticsListener = object : AnalyticsListener {
        override fun onVideoInputFormatChanged(
            eventTime: AnalyticsListener.EventTime,
            format: Format,
            decoderReuseEvaluation: DecoderReuseEvaluation?
        ) {
            emitEvent(
                mapOf(
                    "slotId" to slotId,
                    "event" to "videoFormat",
                    "bitrate" to if (format.bitrate != Format.NO_VALUE) format.bitrate else 0,
                    "width" to if (format.width != Format.NO_VALUE) format.width else 0,
                    "height" to if (format.height != Format.NO_VALUE) format.height else 0,
                    "frameRate" to if (format.frameRate != Format.NO_VALUE.toFloat()) {
                        format.frameRate.toDouble()
                    } else {
                        0.0
                    },
                    "codec" to format.codecs,
                    "positionMs" to normalizeMs(exoPlayer.currentPosition),
                    "timestampMs" to System.currentTimeMillis()
                )
            )
        }

        override fun onAudioInputFormatChanged(
            eventTime: AnalyticsListener.EventTime,
            format: Format,
            decoderReuseEvaluation: DecoderReuseEvaluation?
        ) {
            emitEvent(
                mapOf(
                    "slotId" to slotId,
                    "event" to "audioFormat",
                    "bitrate" to if (format.bitrate != Format.NO_VALUE) format.bitrate else 0,
                    "mimeType" to format.sampleMimeType,
                    "codec" to format.codecs,
                    "availableBitrates" to collectAvailableAudioBitrates(),
                    "positionMs" to normalizeMs(exoPlayer.currentPosition),
                    "timestampMs" to System.currentTimeMillis()
                )
            )
        }

        override fun onDroppedVideoFrames(
            eventTime: AnalyticsListener.EventTime,
            droppedFrames: Int,
            elapsedMs: Long
        ) {
            emitEvent(
                mapOf(
                    "slotId" to slotId,
                    "event" to "droppedFrames",
                    "count" to droppedFrames,
                    "elapsedMs" to elapsedMs
                )
            )
        }
    }

    init {
        val audioAttributes = AudioAttributes.Builder()
            .setUsage(C.USAGE_MEDIA)
            .setContentType(C.AUDIO_CONTENT_TYPE_UNKNOWN)
            .setAllowedCapturePolicy(C.ALLOW_CAPTURE_BY_ALL)
            .build()

        val renderersFactory = DefaultRenderersFactory(appContext)
            .setAllowedVideoJoiningTimeMs(ALLOWED_VIDEO_JOINING_TIME_MS)
            .setEnableDecoderFallback(true)

        val bandwidthMeter = DefaultBandwidthMeter.Builder(appContext)
            .setInitialBitrateEstimate(INITIAL_BITRATE_ESTIMATE_BPS)
            .build()

        val loadControl = BetamaxLoadControlFactory.create(isAudioOnlyBufferProfile)

        exoPlayer = ExoPlayer.Builder(appContext, renderersFactory)
            .setTrackSelector(trackSelector)
            .setLoadControl(loadControl)
            .setBandwidthMeter(bandwidthMeter)
            .setAudioAttributes(audioAttributes, /* handleAudioFocus= */ false)
            .setVideoScalingMode(C.VIDEO_SCALING_MODE_SCALE_TO_FIT)
            .setDetachSurfaceTimeoutMs(DETACH_SURFACE_TIMEOUT_MS)
            .setReleaseTimeoutMs(RELEASE_TIMEOUT_MS)
            .setSeekBackIncrementMs(SEEK_BACK_INCREMENT_MS)
            .setSeekForwardIncrementMs(SEEK_FORWARD_INCREMENT_MS)
            .build()

        exoPlayer.addListener(playerListener)
        exoPlayer.addAnalyticsListener(analyticsListener)

        surfaceProducer.setCallback(surfaceCallback)
        if (isSurfaceAttachedDesired) {
            attachProducerSurface()
        }
    }

    fun loadMedia(
        mediaPlan: Map<*, *>,
        startPositionMs: Long,
        endPositionMs: Long?,
        autoPlay: Boolean,
        repeatMode: Int,
        muted: Boolean,
        audioFadeDurationMs: Long
    ) {
        if (isDisposed) return
        cancelVolumeFade()

        val mediaSource = SpotifyDashManifestFactory.createMediaSource(
            context = appContext,
            mediaPlan = mediaPlan,
            useSimpleCache = useSimpleCache,
            endPositionMs = endPositionMs,
            reusableDrmProvider = { videoLicenseUrl, audioLicenseUrl, headers, forceL3, useAudioLicense ->
                acquireReusableDrmSessionManager(
                    videoLicenseUrl = videoLicenseUrl,
                    audioLicenseUrl = audioLicenseUrl,
                    headers = headers,
                    forceL3 = forceL3,
                    useAudioLicense = useAudioLicense
                )
            }
        )

        setRepeatMode(repeatMode)

        if (muted) {
            exoPlayer.volume = 0f
        } else {
            val clampedFadeMs = audioFadeDurationMs.coerceIn(0L, MAX_AUDIO_FADE_MS)
            if (clampedFadeMs > 0L) {
                startVolumeFadeIn(clampedFadeMs)
            } else {
                exoPlayer.volume = 1f
            }
        }

        if (isSurfaceAttachedDesired) {
            attachProducerSurface()
        }

        exoPlayer.playWhenReady = autoPlay
        exoPlayer.setMediaSource(mediaSource, startPositionMs.coerceAtLeast(0L))
        exoPlayer.prepare()
    }

    fun play() {
        if (isDisposed) return
        exoPlayer.play()
    }

    fun pause() {
        if (isDisposed) return
        exoPlayer.pause()
    }

    fun stop() {
        if (isDisposed) return
        cancelVolumeFade()
        exoPlayer.stop()
        exoPlayer.clearMediaItems()
    }

    fun retry() {
        if (isDisposed) return
        exoPlayer.prepare()
    }

    fun seekTo(positionMs: Long) {
        if (isDisposed) return
        exoPlayer.seekTo(positionMs.coerceAtLeast(0L))
    }

    fun setPlaybackSpeed(speed: Float) {
        if (isDisposed) return
        exoPlayer.setPlaybackSpeed(speed.coerceIn(0.25f, 4.0f))
    }

    fun setVolume(volume: Float) {
        if (isDisposed) return
        cancelVolumeFade()
        exoPlayer.volume = volume.coerceIn(0f, 1f)
    }

    fun setRepeatMode(repeatMode: Int) {
        if (isDisposed) return
        // Contract §2.1 #11: Spotify Canvas uses repeatMode=2 for single-item looping -> REPEAT_MODE_ONE.
        exoPlayer.repeatMode = when (repeatMode) {
            1, 2 -> Player.REPEAT_MODE_ONE
            else -> Player.REPEAT_MODE_OFF
        }
    }

    /**
     * Exact Spotify `b080.mo29097S` / `m29091F0` audio-only transition:
     * Disables/enables ONLY renderer types [C.TRACK_TYPE_VIDEO] (2) and
     * [C.TRACK_TYPE_CAMERA_MOTION] (5), leaving [C.TRACK_TYPE_AUDIO] (1) untouched!
     */
    fun setVideoDisabled(disabled: Boolean) {
        if (isDisposed) return
        val builder = trackSelector.buildUponParameters()
        for (i in 0 until exoPlayer.rendererCount) {
            val type = exoPlayer.getRendererType(i)
            if (type == C.TRACK_TYPE_VIDEO || type == C.TRACK_TYPE_CAMERA_MOTION) {
                builder.setRendererDisabled(i, disabled)
            }
        }
        trackSelector.setParameters(builder)
    }

    /**
     * Exact Spotify `b080.mo29110j0` subtitle renderer toggling:
     * Disables/enables ONLY renderer type [C.TRACK_TYPE_TEXT] (3).
     */
    fun setTextDisabled(disabled: Boolean) {
        if (isDisposed) return
        val builder = trackSelector.buildUponParameters()
        for (i in 0 until exoPlayer.rendererCount) {
            if (exoPlayer.getRendererType(i) == C.TRACK_TYPE_TEXT) {
                builder.setRendererDisabled(i, disabled)
            }
        }
        trackSelector.setParameters(builder)
    }

    fun selectSubtitle(languageCode: String?, closedCaption: Boolean) {
        if (isDisposed) return
        val builder = trackSelector.buildUponParameters()
        val normalizedLang = languageCode?.trim()
        if (normalizedLang.isNullOrEmpty()) {
            builder.setPreferredTextLanguage(null)
            builder.setPreferredTextRoleFlags(0)
            builder.setTrackTypeDisabled(C.TRACK_TYPE_TEXT, true)
            for (i in 0 until exoPlayer.rendererCount) {
                if (exoPlayer.getRendererType(i) == C.TRACK_TYPE_TEXT) {
                    builder.setRendererDisabled(i, true)
                }
            }
        } else {
            builder.setTrackTypeDisabled(C.TRACK_TYPE_TEXT, false)
            for (i in 0 until exoPlayer.rendererCount) {
                if (exoPlayer.getRendererType(i) == C.TRACK_TYPE_TEXT) {
                    builder.setRendererDisabled(i, false)
                }
            }
            builder.setPreferredTextLanguage(normalizedLang)
            builder.setPreferredTextRoleFlags(if (closedCaption) C.ROLE_FLAG_CAPTION else 0)
        }
        trackSelector.setParameters(builder)
    }

    fun setMaxVideoBitrate(maxBitrateBps: Int?, maxWidth: Int?, maxHeight: Int?) {
        if (isDisposed) return
        val builder = trackSelector.buildUponParameters()
        builder.setMaxVideoBitrate(maxBitrateBps ?: Int.MAX_VALUE)
        if (maxWidth == null && maxHeight == null) {
            builder.clearVideoSizeConstraints()
        } else {
            builder.setMaxVideoSize(
                maxWidth ?: Int.MAX_VALUE,
                maxHeight ?: Int.MAX_VALUE
            )
        }
        trackSelector.setParameters(builder)
    }

    /**
     * Binds or clears the slot's Flutter [TextureRegistry.SurfaceProducer] [android.view.Surface]
     * on the live [ExoPlayer] without stopping audio playback.
     */
    fun setSurfaceAttached(attached: Boolean) {
        if (isDisposed) return
        isSurfaceAttachedDesired = attached
        if (attached) {
            attachProducerSurface()
        } else {
            exoPlayer.clearVideoSurface()
        }
    }

    fun getPosition(): Map<String, Long> {
        if (isDisposed) {
            return mapOf(
                "positionMs" to 0L,
                "bufferedPositionMs" to 0L,
                "durationMs" to 0L
            )
        }
        return mapOf(
            "positionMs" to normalizeMs(exoPlayer.currentPosition),
            "bufferedPositionMs" to normalizeMs(exoPlayer.bufferedPosition),
            "durationMs" to normalizeMs(exoPlayer.duration)
        )
    }

    fun dispose() {
        if (isDisposed) return
        isDisposed = true
        cancelVolumeFade()
        try {
            exoPlayer.removeListener(playerListener)
            exoPlayer.removeAnalyticsListener(analyticsListener)
            exoPlayer.clearVideoSurface()
            exoPlayer.stop()
            exoPlayer.clearMediaItems()
            reusableDrmHandle?.releasePermanently(exoPlayer.playbackLooper, RELEASE_TIMEOUT_MS)
            reusableDrmHandle = null
            exoPlayer.release()
        } catch (e: Exception) {
            Log.w(TAG, "Error releasing ExoPlayer for slot '$slotId': ${e.message}")
        }
        try {
            surfaceProducer.setCallback(null)
            surfaceProducer.release()
        } catch (e: Exception) {
            Log.w(TAG, "Error releasing SurfaceProducer for slot '$slotId': ${e.message}")
        }
    }

    private fun acquireReusableDrmSessionManager(
        videoLicenseUrl: String?,
        audioLicenseUrl: String?,
        headers: Map<String, String>,
        forceL3: Boolean,
        useAudioLicense: Boolean
    ): androidx.media3.exoplayer.drm.DrmSessionManager {
        val existing = reusableDrmHandle
        if (existing != null && existing.forceL3 == forceL3) {
            existing.updateConfig(
                videoLicenseUrl = videoLicenseUrl,
                audioLicenseUrl = audioLicenseUrl,
                headers = headers,
                useAudioLicense = useAudioLicense
            )
            Log.i(TAG, "Slot '$slotId' reusing keepalive Widevine DrmSessionManager (forceL3=$forceL3)")
            return existing.sessionManager
        }
        if (existing != null) {
            exoPlayer.stop()
            exoPlayer.clearMediaItems()
            existing.releasePermanently(exoPlayer.playbackLooper, RELEASE_TIMEOUT_MS)
            reusableDrmHandle = null
        }
        val created = BetamaxDrmBridge.createReusableDrmSessionManager(
            videoLicenseUrl = videoLicenseUrl,
            audioLicenseUrl = audioLicenseUrl,
            headers = headers,
            forceL3 = forceL3,
            useAudioLicense = useAudioLicense
        )
        reusableDrmHandle = created
        Log.i(TAG, "Slot '$slotId' created keepalive Widevine DrmSessionManager (forceL3=$forceL3)")
        return created.sessionManager
    }

    private fun attachProducerSurface() {
        try {
            val surface = surfaceProducer.surface
            if (surface != null && surface.isValid) {
                exoPlayer.setVideoSurface(surface)
            }
        } catch (e: Exception) {
            Log.w(TAG, "Failed to attach SurfaceProducer surface for slot '$slotId': ${e.message}")
        }
    }

    private fun startVolumeFadeIn(durationMs: Long) {
        exoPlayer.volume = 0f
        volumeFadeAnimator = ValueAnimator.ofFloat(0f, 1f).apply {
            duration = durationMs
            interpolator = LinearInterpolator()
            addUpdateListener { anim ->
                if (!isDisposed) {
                    exoPlayer.volume = (anim.animatedValue as Float).coerceIn(0f, 1f)
                }
            }
            start()
        }
    }

    private fun cancelVolumeFade() {
        volumeFadeAnimator?.cancel()
        volumeFadeAnimator = null
    }

    private fun emitPlaybackState() {
        if (isDisposed) return
        emitEvent(
            mapOf(
                "slotId" to slotId,
                "event" to "playbackState",
                "state" to exoPlayer.playbackState,
                "playWhenReady" to exoPlayer.playWhenReady,
                "isPlaying" to exoPlayer.isPlaying,
                "positionMs" to normalizeMs(exoPlayer.currentPosition),
                "bufferedPositionMs" to normalizeMs(exoPlayer.bufferedPosition),
                "durationMs" to normalizeMs(exoPlayer.duration),
                "playbackSpeed" to exoPlayer.playbackParameters.speed.toDouble(),
                "timestampMs" to System.currentTimeMillis()
            )
        )
    }

    private fun collectAvailableAudioBitrates(): List<Int> {
        val bitrates = LinkedHashSet<Int>()
        for (group in exoPlayer.currentTracks.groups) {
            if (group.type != C.TRACK_TYPE_AUDIO) continue
            for (i in 0 until group.length) {
                val br = group.getTrackFormat(i).bitrate
                if (br != Format.NO_VALUE && br > 0) {
                    bitrates.add(br)
                }
            }
        }
        return bitrates.sorted()
    }

    private fun mapCueAlignment(alignment: Layout.Alignment?): String? {
        return when (alignment) {
            Layout.Alignment.ALIGN_NORMAL -> "left"
            Layout.Alignment.ALIGN_CENTER -> "center"
            Layout.Alignment.ALIGN_OPPOSITE -> "right"
            null -> null
        }
    }

    private fun normalizeMs(rawMs: Long): Long {
        return if (rawMs == C.TIME_UNSET || rawMs < 0L) 0L else rawMs
    }
}
