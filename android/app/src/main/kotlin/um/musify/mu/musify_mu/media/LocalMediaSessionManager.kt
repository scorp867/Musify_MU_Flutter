package um.musify.mu.musify_mu.media

import android.app.Notification
import android.content.BroadcastReceiver
import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.graphics.Bitmap
import android.media.AudioManager
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.os.SystemClock
import android.support.v4.media.MediaMetadataCompat
import android.support.v4.media.session.MediaSessionCompat
import android.support.v4.media.session.PlaybackStateCompat
import android.util.Log
import androidx.core.content.ContextCompat
import androidx.media.session.MediaButtonReceiver

/**
 * Callback interface separating OS media/focus events emitted to Dart from
 * Android foreground service lifecycle management.
 */
interface MediaSessionEventListener {
    fun onTransportAction(eventPayload: Map<String, Any?>)
}

interface MediaServiceHost {
    fun updateServiceLifecycle(
        playback: PlaybackSnapshot,
        notification: Notification?,
        remoteVolumeActive: Boolean,
    )
}

internal interface LocalMediaSessionGateway {
    val sessionToken: MediaSessionCompat.Token?
    var isActive: Boolean
    fun setPlaybackToLocal(streamType: Int)
    fun publishPlaybackState(
        playback: PlaybackSnapshot,
        compatState: Int,
        positionMs: Long,
        speed: Float,
        actions: Long,
    )
    fun publishMetadata(metadata: TrackMetadataSnapshot, durationMs: Long, artworkBitmap: Bitmap?)
    fun applyStoppedState()
    fun handleMediaButtonIntent(intent: Intent): Boolean
    fun release()
}

internal interface MediaNotificationGateway {
    fun buildCurrentNotification(
        sessionToken: MediaSessionCompat.Token?,
        playback: PlaybackSnapshot,
        metadata: TrackMetadataSnapshot,
        artworkBitmap: Bitmap?,
    ): Notification?
    fun notify(notification: Notification?)
    fun cancel()
}

private class AndroidMediaSessionGateway(
    appContext: Context,
    tag: String,
    callback: MediaSessionCompat.Callback,
    mainHandler: Handler,
) : LocalMediaSessionGateway {
    private val mediaSession: MediaSessionCompat

    init {
        val mediaButtonComponent = ComponentName(appContext, MediaButtonReceiver::class.java)
        val mediaButtonPendingIntent = MediaButtonReceiver.buildMediaButtonPendingIntent(
            appContext,
            PlaybackStateCompat.ACTION_PLAY_PAUSE,
        )
        mediaSession = MediaSessionCompat(
            appContext,
            tag,
            mediaButtonComponent,
            mediaButtonPendingIntent,
        ).apply {
            setPlaybackToLocal(AudioManager.STREAM_MUSIC)
            setCallback(callback, mainHandler)
            isActive = false
        }
    }

    override val sessionToken: MediaSessionCompat.Token?
        get() = mediaSession.sessionToken

    override var isActive: Boolean
        get() = mediaSession.isActive
        set(value) {
            mediaSession.isActive = value
        }

    override fun setPlaybackToLocal(streamType: Int) {
        mediaSession.setPlaybackToLocal(streamType)
    }

    override fun publishPlaybackState(
        playback: PlaybackSnapshot,
        compatState: Int,
        positionMs: Long,
        speed: Float,
        actions: Long,
    ) {
        val stateCompat = PlaybackStateCompat.Builder()
            .setActions(actions)
            .setState(compatState, positionMs, speed, SystemClock.elapsedRealtime())
            .build()
        mediaSession.setPlaybackState(stateCompat)
    }

    override fun publishMetadata(
        metadata: TrackMetadataSnapshot,
        durationMs: Long,
        artworkBitmap: Bitmap?,
    ) {
        val builder = MediaMetadataCompat.Builder()
            .putString(MediaMetadataCompat.METADATA_KEY_MEDIA_ID, metadata.trackId.ifEmpty { "musify:track" })
            .putString(MediaMetadataCompat.METADATA_KEY_TITLE, metadata.title.ifEmpty { "Musify MU" })
            .putString(MediaMetadataCompat.METADATA_KEY_DISPLAY_TITLE, metadata.title.ifEmpty { "Musify MU" })
            .putString(MediaMetadataCompat.METADATA_KEY_ARTIST, metadata.artist)
            .putString(MediaMetadataCompat.METADATA_KEY_ALBUM, metadata.album)
            .putString(MediaMetadataCompat.METADATA_KEY_ALBUM_ARTIST, metadata.artist)

        if (durationMs >= 0L) {
            builder.putLong(MediaMetadataCompat.METADATA_KEY_DURATION, durationMs)
        }

        if (!metadata.isVaultMasked) {
            val safeArtUri = metadata.artworkUri
            if (!safeArtUri.isNullOrEmpty()) {
                builder.putString(MediaMetadataCompat.METADATA_KEY_ART_URI, safeArtUri)
                builder.putString(MediaMetadataCompat.METADATA_KEY_ALBUM_ART_URI, safeArtUri)
            }
            val safeBitmap = artworkBitmap?.takeUnless { it.isRecycled }
            if (safeBitmap != null) {
                builder.putBitmap(MediaMetadataCompat.METADATA_KEY_ART, safeBitmap)
                builder.putBitmap(MediaMetadataCompat.METADATA_KEY_ALBUM_ART, safeBitmap)
            }
        }

        mediaSession.setMetadata(builder.build())
    }

    override fun applyStoppedState() {
        val stoppedState = PlaybackStateCompat.Builder()
            .setActions(PlaybackStateCompat.ACTION_PLAY or PlaybackStateCompat.ACTION_PLAY_PAUSE)
            .setState(
                PlaybackStateCompat.STATE_STOPPED,
                PlaybackStateCompat.PLAYBACK_POSITION_UNKNOWN,
                0f,
                SystemClock.elapsedRealtime(),
            )
            .build()
        mediaSession.setPlaybackState(stoppedState)
        mediaSession.isActive = false
    }

    override fun handleMediaButtonIntent(intent: Intent): Boolean {
        return MediaButtonReceiver.handleIntent(mediaSession, intent) != null
    }

    override fun release() {
        mediaSession.isActive = false
        mediaSession.setCallback(null)
        mediaSession.release()
    }
}

private class AndroidMediaNotificationGateway(
    private val factory: MediaNotificationFactory,
) : MediaNotificationGateway {
    override fun buildCurrentNotification(
        sessionToken: MediaSessionCompat.Token?,
        playback: PlaybackSnapshot,
        metadata: TrackMetadataSnapshot,
        artworkBitmap: Bitmap?,
    ): Notification? {
        val token = sessionToken ?: return null
        if (metadata.title.isEmpty() && !playback.state.isSessionAlive) {
            return factory.buildMinimalForegroundPlaceholder(token)
        }
        return factory.buildNotification(
            sessionToken = token,
            playback = playback,
            metadata = metadata,
            artworkBitmap = artworkBitmap,
        )
    }

    override fun notify(notification: Notification?) {
        if (notification != null) {
            factory.notify(notification)
        }
    }

    override fun cancel() {
        factory.cancelNotification()
    }
}

/**
 * Owns the local [MediaSessionCompat], [PlaybackStateCompat], [MediaMetadataCompat],
 * [MediaStyle] notification updates, [AudioFocusCoordinator], and arbitration with
 * [SystemVolumeBridge]'s remote Connect `VolumeProviderCompat` session.
 */
class LocalMediaSessionManager internal constructor(
    context: Context,
    private val mainHandler: Handler = Handler(Looper.getMainLooper()),
    focusBackend: AudioFocusBackend? = null,
    private val foregroundStarter: (() -> Unit)? = null,
    sessionGatewayOverride: LocalMediaSessionGateway? = null,
    notificationGatewayOverride: MediaNotificationGateway? = null,
    artworkLoaderOverride: MediaArtworkLoader? = null,
    private val registerSystemReceivers: Boolean = true,
) : MediaSessionArbiter.LocalSessionArbitrationListener,
    MediaSessionArbiter.BecomingNoisyListener,
    AudioFocusCallbacks {

    constructor(
        context: Context,
        mainHandler: Handler = Handler(Looper.getMainLooper()),
    ) : this(
        context = context,
        mainHandler = mainHandler,
        focusBackend = null,
        foregroundStarter = null,
        sessionGatewayOverride = null,
        notificationGatewayOverride = null,
        artworkLoaderOverride = null,
        registerSystemReceivers = true,
    )

    companion object {
        private const val TAG = "[MEDIA-SESSION]"
        private const val LOCAL_MEDIA_SESSION_TAG = "MusifyLocalMediaSession"
    }

    private val appContext: Context = context.applicationContext
    private val artworkLoader: MediaArtworkLoader? = artworkLoaderOverride
        ?: if (registerSystemReceivers) MediaArtworkLoader(appContext, mainHandler) else null
    private val notificationGateway: MediaNotificationGateway = notificationGatewayOverride
        ?: AndroidMediaNotificationGateway(MediaNotificationFactory(appContext))
    private val audioFocusCoordinator = AudioFocusCoordinator(
        backend = focusBackend ?: AndroidAudioFocusBackend(appContext, mainHandler),
        callbacks = this,
    )
    private val startForegroundCallback: () -> Unit = foregroundStarter
        ?: { MediaPlaybackService.startForegroundPlayback(appContext) }

    private val sessionGateway: LocalMediaSessionGateway
    private var serviceHost: MediaServiceHost? = null
    private var eventListener: MediaSessionEventListener? = null

    private var latestPlayback = PlaybackSnapshot()
    private var latestMetadata = TrackMetadataSnapshot()
    private var currentArtworkBitmap: Bitmap? = null
    private var suppressNextPauseFocusAbandon = false
    private var isActionReceiverRegistered = false
    private var isReleased = false

    private val mediaSessionCallback = object : MediaSessionCompat.Callback() {
        override fun onPlay() {
            if (isReleased || isRemoteArbitrated()) return
            emitTransportEvent(action = "play", source = "media_session")
        }

        override fun onPause() {
            if (isReleased || isRemoteArbitrated()) return
            emitTransportEvent(
                action = "pause",
                source = "media_session",
                systemInitiated = false,
            )
        }

        override fun onSkipToNext() {
            if (isReleased || isRemoteArbitrated()) return
            emitTransportEvent(action = "skipToNext", source = "media_session")
        }

        override fun onSkipToPrevious() {
            if (isReleased || isRemoteArbitrated()) return
            emitTransportEvent(action = "skipToPrevious", source = "media_session")
        }

        override fun onSeekTo(pos: Long) {
            if (isReleased || isRemoteArbitrated()) return
            emitTransportEvent(
                action = "seekTo",
                source = "media_session",
                extra = mapOf("positionMs" to pos.coerceAtLeast(0L)),
            )
        }

        override fun onStop() {
            if (isReleased || isRemoteArbitrated()) return
            emitTransportEvent(action = "stop", source = "media_session")
        }

        override fun onMediaButtonEvent(mediaButtonEvent: Intent?): Boolean {
            if (isReleased || isRemoteArbitrated() || mediaButtonEvent == null) {
                return false
            }
            return super.onMediaButtonEvent(mediaButtonEvent)
        }
    }

    private val notificationActionReceiver = object : BroadcastReceiver() {
        override fun onReceive(ctx: Context?, intent: Intent?) {
            val action = intent?.action ?: return
            runOnMainThread {
                if (isReleased) return@runOnMainThread
                when (action) {
                    MediaNotificationFactory.ACTION_PLAY -> {
                        if (!isRemoteArbitrated()) {
                            emitTransportEvent(action = "play", source = "notification")
                        }
                    }
                    MediaNotificationFactory.ACTION_PAUSE -> {
                        if (!isRemoteArbitrated()) {
                            emitTransportEvent(
                                action = "pause",
                                source = "notification",
                                systemInitiated = false,
                            )
                        }
                    }
                    MediaNotificationFactory.ACTION_NEXT -> {
                        if (!isRemoteArbitrated()) {
                            emitTransportEvent(action = "skipToNext", source = "notification")
                        }
                    }
                    MediaNotificationFactory.ACTION_PREVIOUS -> {
                        if (!isRemoteArbitrated()) {
                            emitTransportEvent(action = "skipToPrevious", source = "notification")
                        }
                    }
                    MediaNotificationFactory.ACTION_STOP,
                    MediaNotificationFactory.ACTION_DISMISS -> {
                        if (!isRemoteArbitrated()) {
                            emitTransportEvent(action = "stop", source = "notification")
                        }
                        if (action == MediaNotificationFactory.ACTION_DISMISS ||
                            action == MediaNotificationFactory.ACTION_STOP
                        ) {
                            stopAndDeactivateLocally()
                        }
                    }
                }
            }
        }
    }

    init {
        sessionGateway = sessionGatewayOverride ?: AndroidMediaSessionGateway(
            appContext = appContext,
            tag = LOCAL_MEDIA_SESSION_TAG,
            callback = mediaSessionCallback,
            mainHandler = mainHandler,
        )

        if (registerSystemReceivers) {
            registerNotificationActionReceiver()
        }
        MediaSessionArbiter.registerLocalSessionListener(this)
        MediaSessionArbiter.registerBecomingNoisyListener(this)
    }

    val sessionToken: MediaSessionCompat.Token?
        get() = sessionGateway.sessionToken

    internal val currentFocusState: AudioFocusState
        get() = audioFocusCoordinator.focusState

    internal val willResumeOnFocusGain: Boolean
        get() = audioFocusCoordinator.resumeOnFocusGain

    fun setServiceHost(host: MediaServiceHost?) {
        runOnMainThread {
            serviceHost = host
            if (host != null && !isReleased) {
                syncPlaybackAndNotificationState(allowForegroundStart = false)
            }
        }
    }

    fun setEventListener(listener: MediaSessionEventListener?) {
        eventListener = listener
    }

    fun handleMediaButtonIntent(intent: Intent?): Boolean {
        if (isReleased || intent == null || isRemoteArbitrated()) {
            return false
        }
        return sessionGateway.handleMediaButtonIntent(intent)
    }

    fun updatePlaybackState(snapshot: PlaybackSnapshot) {
        runOnMainThread {
            if (isReleased) return@runOnMainThread
            val prevState = latestPlayback.state
            latestPlayback = snapshot

            if (isRemoteArbitrated()) {
                suppressNextPauseFocusAbandon = false
                standDownForRemoteSession()
                return@runOnMainThread
            }

            val allowForegroundStart = when (snapshot.state) {
                PlaybackTransportState.PLAYING,
                PlaybackTransportState.BUFFERING -> {
                    ensureAudioFocusForActivePlayback(prevStateIsActive = prevState.isActiveAudio)
                }
                PlaybackTransportState.PAUSED -> {
                    if (suppressNextPauseFocusAbandon) {
                        suppressNextPauseFocusAbandon = false
                    } else if (prevState.isActiveAudio) {
                        audioFocusCoordinator.onPlaybackPausedByUserOrApp()
                    }
                    false
                }
                PlaybackTransportState.STOPPED -> {
                    suppressNextPauseFocusAbandon = false
                    audioFocusCoordinator.onPlaybackStopped()
                    false
                }
            }

            syncPlaybackAndNotificationState(allowForegroundStart = allowForegroundStart)
        }
    }

    fun updateMetadata(rawSnapshot: TrackMetadataSnapshot) {
        runOnMainThread {
            if (isReleased) return@runOnMainThread
            val sanitized = MediaMetadataSanitizer.sanitize(rawSnapshot)
            val prevMetadata = latestMetadata
            latestMetadata = sanitized

            if (sanitized.isVaultMasked) {
                currentArtworkBitmap = null
                if (!prevMetadata.isVaultMasked) {
                    artworkLoader?.clearCache()
                } else {
                    artworkLoader?.cancelPending()
                }
                publishMediaMetadata()
                refreshNotificationOnly()
                return@runOnMainThread
            }

            val sameArtSource =
                prevMetadata.artworkUri == sanitized.artworkUri &&
                    prevMetadata.localFilePath == sanitized.localFilePath &&
                    !prevMetadata.isVaultMasked

            val cachedBitmap = artworkLoader?.getCachedIfSafe(sanitized)
            if (cachedBitmap != null) {
                currentArtworkBitmap = cachedBitmap
                publishMediaMetadata()
                refreshNotificationOnly()
                return@runOnMainThread
            }

            if (!sameArtSource || currentArtworkBitmap == null) {
                currentArtworkBitmap = null
            }
            publishMediaMetadata()
            refreshNotificationOnly()

            val loader = artworkLoader
            if (loader != null && (sanitized.artworkUri != null || sanitized.localFilePath != null)) {
                loader.loadArtworkAsync(sanitized) { token, loadedBitmap ->
                    if (isReleased ||
                        token != loader.currentGeneration() ||
                        latestMetadata.isVaultMasked
                    ) {
                        return@loadArtworkAsync
                    }
                    currentArtworkBitmap = loadedBitmap
                    publishMediaMetadata()
                    refreshNotificationOnly()
                }
            } else {
                loader?.cancelPending()
            }
        }
    }

    fun setRemoteSessionHint(isRemote: Boolean) {
        runOnMainThread {
            if (isReleased) return@runOnMainThread
            if (latestPlayback.isRemoteSession == isRemote) {
                return@runOnMainThread
            }
            latestPlayback = latestPlayback.copy(isRemoteSession = isRemote)
            reconcileAfterRemoteArbitrationChanged()
        }
    }

    fun requestAudioFocus(): AudioFocusGrantResult {
        if (isReleased || isRemoteArbitrated()) {
            return AudioFocusGrantResult.FAILED
        }
        return audioFocusCoordinator.requestFocus()
    }

    fun abandonAudioFocus() {
        audioFocusCoordinator.abandonFocus()
    }

    fun buildCurrentNotification(): Notification? {
        return notificationGateway.buildCurrentNotification(
            sessionToken = sessionGateway.sessionToken,
            playback = latestPlayback,
            metadata = latestMetadata,
            artworkBitmap = currentArtworkBitmap,
        )
    }

    fun currentPlaybackSnapshot(): PlaybackSnapshot = latestPlayback

    fun stopAndDeactivateLocally() {
        runOnMainThread {
            if (isReleased) return@runOnMainThread
            suppressNextPauseFocusAbandon = false
            latestPlayback = latestPlayback.copy(
                state = PlaybackTransportState.STOPPED,
                playbackSpeed = 0.0,
            )
            audioFocusCoordinator.abandonFocus()
            artworkLoader?.cancelPending()
            currentArtworkBitmap = null
            applyStoppedMediaSessionState()
            notifyServiceHost(notification = null, remoteActive = MediaSessionArbiter.isRemoteVolumeActive())
            notificationGateway.cancel()
        }
    }

    fun onTaskRemovedOrExit() {
        runOnMainThread {
            if (isReleased) return@runOnMainThread
            if (latestPlayback.state.isActiveAudio && !isRemoteArbitrated()) {
                emitTransportEvent(
                    action = "stop",
                    source = "task_removed",
                    systemInitiated = true,
                )
            }
            stopAndDeactivateLocally()
        }
    }

    override fun onRemoteVolumeSessionChanged(isRemoteActive: Boolean) {
        runOnMainThread {
            if (isReleased) return@runOnMainThread
            reconcileAfterRemoteArbitrationChanged()
        }
    }

    override fun onAudioBecomingNoisy() {
        runOnMainThread {
            if (isReleased || isRemoteArbitrated()) return@runOnMainThread
            if (!latestPlayback.state.isActiveAudio) {
                return@runOnMainThread
            }
            audioFocusCoordinator.onPlaybackPausedByUserOrApp()
            emitTransportEvent(
                action = "pause",
                source = "becoming_noisy",
                systemInitiated = true,
            )
        }
    }

    override fun isPlaybackActiveForTransientFocus(): Boolean {
        return !isReleased && !isRemoteArbitrated() && latestPlayback.state.isActiveAudio
    }

    override fun onPauseFromAudioFocus(isTransient: Boolean) {
        runOnMainThread {
            if (isReleased || isRemoteArbitrated()) return@runOnMainThread
            if (isTransient && latestPlayback.state.isActiveAudio) {
                suppressNextPauseFocusAbandon = true
            }
            emitTransportEvent(
                action = "pause",
                source = if (isTransient) "audio_focus_loss_transient" else "audio_focus_loss",
                systemInitiated = true,
            )
        }
    }

    override fun onResumeFromAudioFocus() {
        runOnMainThread {
            if (isReleased || isRemoteArbitrated()) return@runOnMainThread
            emitTransportEvent(
                action = "play",
                source = "audio_focus_gain",
                systemInitiated = true,
            )
        }
    }

    override fun onDuckGainChanged(targetGain: Float, isDucked: Boolean) {
        runOnMainThread {
            if (isReleased || isRemoteArbitrated()) return@runOnMainThread
            emitTransportEvent(
                action = "duckVolume",
                source = "audio_focus_duck",
                extra = mapOf(
                    "gain" to targetGain.toDouble(),
                    "isDucked" to isDucked,
                ),
            )
        }
    }

    fun release() {
        runOnMainThread {
            if (isReleased) return@runOnMainThread
            isReleased = true
            MediaSessionArbiter.unregisterLocalSessionListener(this)
            MediaSessionArbiter.unregisterBecomingNoisyListener(this)
            unregisterNotificationActionReceiver()
            audioFocusCoordinator.release()
            artworkLoader?.shutdown()
            currentArtworkBitmap = null
            try {
                sessionGateway.release()
            } catch (e: Exception) {
                Log.w(TAG, "Failed to release MediaSessionCompat cleanly: ${e.message}")
            }
            notificationGateway.cancel()
            serviceHost = null
            eventListener = null
        }
    }

    private fun ensureAudioFocusForActivePlayback(prevStateIsActive: Boolean): Boolean {
        return when (audioFocusCoordinator.focusState) {
            AudioFocusState.GRANTED,
            AudioFocusState.DUCKED -> {
                suppressNextPauseFocusAbandon = false
                true
            }
            AudioFocusState.DELAYED,
            AudioFocusState.LOST_TRANSIENT -> {
                if (prevStateIsActive) {
                    // Preserve suppressNextPauseFocusAbandon while Dart's PAUSED echo is in flight.
                    false
                } else {
                    requestFocusAndHandleDenial()
                }
            }
            AudioFocusState.NONE -> requestFocusAndHandleDenial()
        }
    }

    private fun requestFocusAndHandleDenial(): Boolean {
        return when (audioFocusCoordinator.requestFocus()) {
            AudioFocusGrantResult.GRANTED -> {
                suppressNextPauseFocusAbandon = false
                true
            }
            AudioFocusGrantResult.DELAYED -> {
                suppressNextPauseFocusAbandon = true
                emitTransportEvent(
                    action = "pause",
                    source = "audio_focus_delayed",
                    systemInitiated = true,
                )
                false
            }
            AudioFocusGrantResult.FAILED -> {
                suppressNextPauseFocusAbandon = false
                emitTransportEvent(
                    action = "pause",
                    source = "audio_focus_failed",
                    systemInitiated = true,
                )
                false
            }
        }
    }

    private fun reconcileAfterRemoteArbitrationChanged() {
        if (isRemoteArbitrated()) {
            suppressNextPauseFocusAbandon = false
            standDownForRemoteSession()
            return
        }
        val playback = latestPlayback
        if (!playback.state.isSessionAlive) {
            return
        }
        val allowForegroundStart = if (playback.state.isActiveAudio) {
            ensureAudioFocusForActivePlayback(prevStateIsActive = false)
        } else {
            false
        }
        syncPlaybackAndNotificationState(allowForegroundStart = allowForegroundStart)
    }

    private fun isRemoteArbitrated(): Boolean {
        return latestPlayback.isRemoteSession || MediaSessionArbiter.isRemoteVolumeActive()
    }

    private fun standDownForRemoteSession() {
        audioFocusCoordinator.abandonFocus()
        applyStoppedMediaSessionState()
        notifyServiceHost(notification = null, remoteActive = true)
        notificationGateway.cancel()
    }

    private fun syncPlaybackAndNotificationState(allowForegroundStart: Boolean) {
        if (isRemoteArbitrated()) {
            standDownForRemoteSession()
            return
        }

        val playback = latestPlayback
        if (!playback.state.isSessionAlive) {
            applyStoppedMediaSessionState()
            notifyServiceHost(notification = null, remoteActive = false)
            notificationGateway.cancel()
            return
        }

        publishPlaybackState(playback)
        publishMediaMetadata()

        if (!sessionGateway.isActive) {
            sessionGateway.setPlaybackToLocal(AudioManager.STREAM_MUSIC)
            sessionGateway.isActive = true
        }

        val notification = buildCurrentNotification()
        notifyServiceHost(notification = notification, remoteActive = false)
        if (allowForegroundStart && playback.state.isActiveAudio && serviceHost == null) {
            startForegroundCallback()
        }
    }

    private fun refreshNotificationOnly() {
        if (isRemoteArbitrated() || !latestPlayback.state.isSessionAlive) {
            return
        }
        val notification = buildCurrentNotification()
        if (serviceHost != null) {
            notifyServiceHost(notification = notification, remoteActive = false)
        } else {
            notificationGateway.notify(notification)
        }
    }

    private fun notifyServiceHost(notification: Notification?, remoteActive: Boolean) {
        val host = serviceHost
        if (host != null) {
            host.updateServiceLifecycle(latestPlayback, notification, remoteActive)
        } else if (notification != null && !remoteActive && latestPlayback.state == PlaybackTransportState.PAUSED) {
            notificationGateway.notify(notification)
        }
    }

    private fun applyStoppedMediaSessionState() {
        try {
            sessionGateway.applyStoppedState()
        } catch (e: Exception) {
            Log.w(TAG, "Error setting stopped state on MediaSessionCompat: ${e.message}")
        }
    }

    private fun publishPlaybackState(playback: PlaybackSnapshot) {
        val compatState = when (playback.state) {
            PlaybackTransportState.PLAYING -> PlaybackStateCompat.STATE_PLAYING
            PlaybackTransportState.PAUSED -> PlaybackStateCompat.STATE_PAUSED
            PlaybackTransportState.BUFFERING -> PlaybackStateCompat.STATE_BUFFERING
            PlaybackTransportState.STOPPED -> PlaybackStateCompat.STATE_STOPPED
        }

        val position = if (playback.state == PlaybackTransportState.STOPPED) {
            PlaybackStateCompat.PLAYBACK_POSITION_UNKNOWN
        } else {
            val nonNegative = playback.positionMs.coerceAtLeast(0L)
            if (playback.durationMs > 0L) {
                nonNegative.coerceAtMost(playback.durationMs)
            } else {
                nonNegative
            }
        }

        val speed = if (playback.state == PlaybackTransportState.PLAYING) {
            playback.playbackSpeed.toFloat().coerceIn(0.25f, 4.0f)
        } else {
            0f
        }

        var actions = PlaybackStateCompat.ACTION_PLAY_PAUSE or PlaybackStateCompat.ACTION_STOP
        if (playback.canPlay) {
            actions = actions or PlaybackStateCompat.ACTION_PLAY
        }
        if (playback.canPause) {
            actions = actions or PlaybackStateCompat.ACTION_PAUSE
        }
        if (playback.canSkipNext) {
            actions = actions or PlaybackStateCompat.ACTION_SKIP_TO_NEXT
        }
        if (playback.canSkipPrevious) {
            actions = actions or PlaybackStateCompat.ACTION_SKIP_TO_PREVIOUS
        }
        if (playback.canSeek && playback.durationMs > 0L) {
            actions = actions or PlaybackStateCompat.ACTION_SEEK_TO
        }

        sessionGateway.publishPlaybackState(
            playback = playback,
            compatState = compatState,
            positionMs = position,
            speed = speed,
            actions = actions,
        )
    }

    private fun publishMediaMetadata() {
        val metadata = MediaMetadataSanitizer.sanitize(latestMetadata)
        val duration = if (metadata.durationMs > 0L) {
            metadata.durationMs
        } else if (latestPlayback.durationMs > 0L) {
            latestPlayback.durationMs
        } else {
            -1L
        }

        sessionGateway.publishMetadata(
            metadata = metadata,
            durationMs = duration,
            artworkBitmap = currentArtworkBitmap,
        )
    }

    private fun emitTransportEvent(
        action: String,
        source: String,
        systemInitiated: Boolean? = null,
        extra: Map<String, Any?> = emptyMap(),
    ) {
        val payload = LinkedHashMap<String, Any?>(extra.size + 3)
        payload["action"] = action
        payload["source"] = source
        if (systemInitiated != null) {
            payload["systemInitiated"] = systemInitiated
        }
        payload.putAll(extra)
        eventListener?.onTransportAction(payload)
    }

    private fun registerNotificationActionReceiver() {
        if (isActionReceiverRegistered) return
        try {
            val filter = IntentFilter().apply {
                addAction(MediaNotificationFactory.ACTION_PLAY)
                addAction(MediaNotificationFactory.ACTION_PAUSE)
                addAction(MediaNotificationFactory.ACTION_NEXT)
                addAction(MediaNotificationFactory.ACTION_PREVIOUS)
                addAction(MediaNotificationFactory.ACTION_STOP)
                addAction(MediaNotificationFactory.ACTION_DISMISS)
            }
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                appContext.registerReceiver(
                    notificationActionReceiver,
                    filter,
                    Context.RECEIVER_NOT_EXPORTED,
                )
            } else {
                ContextCompat.registerReceiver(
                    appContext,
                    notificationActionReceiver,
                    filter,
                    ContextCompat.RECEIVER_NOT_EXPORTED,
                )
            }
            isActionReceiverRegistered = true
        } catch (e: Exception) {
            Log.w(TAG, "Failed to register notification action receiver: ${e.message}")
        }
    }

    private fun unregisterNotificationActionReceiver() {
        if (!isActionReceiverRegistered) return
        try {
            appContext.unregisterReceiver(notificationActionReceiver)
        } catch (_: Exception) {
        } finally {
            isActionReceiverRegistered = false
        }
    }

    private fun runOnMainThread(block: () -> Unit) {
        val mainLooper = Looper.getMainLooper()
        if (mainLooper == null || Looper.myLooper() == mainLooper) {
            block()
        } else {
            mainHandler.post(block)
        }
    }
}
