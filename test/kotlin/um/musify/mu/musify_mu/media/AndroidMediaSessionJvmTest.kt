package um.musify.mu.musify_mu.media

import android.app.Activity
import android.app.Notification
import android.content.Context
import android.content.Intent
import android.graphics.Bitmap
import android.media.AudioManager
import android.net.Uri
import android.os.Handler
import android.os.Looper
import android.support.v4.media.session.MediaSessionCompat
import io.flutter.plugin.common.EventChannel
import java.io.ByteArrayInputStream
import java.io.InputStream

private fun checkTrue(condition: Boolean, message: String) {
    if (!condition) {
        throw AssertionError("Assertion failed: $message")
    }
}

private fun <T> checkEquals(expected: T, actual: T, message: String) {
    if (expected != actual) {
        throw AssertionError("$message: expected=<$expected>, actual=<$actual>")
    }
}

private class FakeAppContext : Context() {
    override fun getApplicationContext(): Context = this
    override fun getSystemService(name: String?): Any? = null
}

private class FakeAudioFocusBackend : AudioFocusBackend {
    var nextGrantResult: AudioFocusGrantResult = AudioFocusGrantResult.GRANTED
    var requestCalls: Int = 0
    var abandonCalls: Int = 0
    var activeListener: AudioManager.OnAudioFocusChangeListener? = null

    override fun requestAudioFocus(
        listener: AudioManager.OnAudioFocusChangeListener,
    ): AudioFocusGrantResult {
        requestCalls += 1
        activeListener = listener
        return nextGrantResult
    }

    override fun abandonAudioFocus(): Boolean {
        abandonCalls += 1
        activeListener = null
        return true
    }

    fun emitFocusChange(focusChange: Int) {
        activeListener?.onAudioFocusChange(focusChange)
    }
}

private class RecordingFocusCallbacks : AudioFocusCallbacks {
    var activePlayback: Boolean = true
    val events = mutableListOf<String>()

    override fun isPlaybackActiveForTransientFocus(): Boolean = activePlayback

    override fun onPauseFromAudioFocus(isTransient: Boolean) {
        events += "pause:$isTransient"
    }

    override fun onResumeFromAudioFocus() {
        events += "resume"
    }

    override fun onDuckGainChanged(targetGain: Float, isDucked: Boolean) {
        events += "duck:$targetGain:$isDucked"
    }
}

private class FakeMediaSessionGateway : LocalMediaSessionGateway {
    override val sessionToken: MediaSessionCompat.Token = MediaSessionCompat.Token()
    override var isActive: Boolean = false
    var lastCompatState: Int? = null
    var releaseCalls: Int = 0

    override fun setPlaybackToLocal(streamType: Int) {}

    override fun publishPlaybackState(
        playback: PlaybackSnapshot,
        compatState: Int,
        positionMs: Long,
        speed: Float,
        actions: Long,
    ) {
        lastCompatState = compatState
    }

    override fun publishMetadata(
        metadata: TrackMetadataSnapshot,
        durationMs: Long,
        artworkBitmap: Bitmap?,
    ) {}

    override fun applyStoppedState() {
        isActive = false
    }

    override fun handleMediaButtonIntent(intent: Intent): Boolean = false

    override fun release() {
        isActive = false
        releaseCalls += 1
    }
}

private class FakeNotificationGateway : MediaNotificationGateway {
    var notifyCount = 0
    var cancelCount = 0

    override fun buildCurrentNotification(
        sessionToken: MediaSessionCompat.Token?,
        playback: PlaybackSnapshot,
        metadata: TrackMetadataSnapshot,
        artworkBitmap: Bitmap?,
    ): Notification = Notification()

    override fun notify(notification: Notification?) {
        notifyCount += 1
    }

    override fun cancel() {
        cancelCount += 1
    }
}

private fun testTransportStates() {
    checkEquals(PlaybackTransportState.PLAYING, PlaybackTransportState.fromWireName(" PLAYING "), "wire playing")
    checkEquals(PlaybackTransportState.PAUSED, PlaybackTransportState.fromWireName("paused"), "wire paused")
    checkEquals(PlaybackTransportState.BUFFERING, PlaybackTransportState.fromWireName("Buffering"), "wire buffering")
    checkEquals(PlaybackTransportState.STOPPED, PlaybackTransportState.fromWireName("unknown"), "wire unknown")
    checkEquals(PlaybackTransportState.STOPPED, PlaybackTransportState.fromWireName(null), "wire null")
    checkTrue(PlaybackTransportState.PLAYING.isActiveAudio, "PLAYING active")
    checkTrue(PlaybackTransportState.BUFFERING.isActiveAudio, "BUFFERING active")
    checkTrue(!PlaybackTransportState.PAUSED.isActiveAudio, "PAUSED not active")
    checkTrue(PlaybackTransportState.PAUSED.isSessionAlive, "PAUSED alive")
    checkTrue(!PlaybackTransportState.STOPPED.isSessionAlive, "STOPPED not alive")
}

private fun testMetadataSanitizerAndMultiByteUtf8() {
    checkEquals(
        "https://i.scdn.co/image/abc123",
        MediaMetadataSanitizer.normalizeArtworkUri(" spotify:image:abc123 "),
        "normalize spotify image URI",
    )
    checkEquals(null, MediaMetadataSanitizer.normalizeArtworkUri("   "), "blank artwork URI")

    checkTrue(
        MediaMetadataSanitizer.isVaultIsolatedPath("file:///data/user/0/app/files/vault_media%2F.nomedia/secret.ogg"),
        "%2F encoded vault_media/.nomedia detected",
    )
    checkTrue(
        MediaMetadataSanitizer.isVaultIsolatedPath("content://doc/vault_media%252F.nomedia%252Ftrack"),
        "double-encoded %252F detected",
    )
    // Non-ASCII multi-byte UTF-8 + %2F where UTF-8 byte count > String.length (#30 #1)
    checkTrue(
        MediaMetadataSanitizer.isVaultIsolatedPath("日本語/vault_media%2F.nomedia"),
        "multi-byte UTF-8 prefix must not truncate %2F Vault .nomedia detection",
    )
    checkTrue(
        MediaMetadataSanitizer.isVaultIsolatedPath("file:///🎵/音楽フォルダー/vault_media%252F.nomedia%252Ftrack.enc"),
        "emoji + Japanese + double-encoded Vault path must be detected cleanly",
    )
    checkTrue(
        MediaMetadataSanitizer.isVaultIsolatedPath("C:\\data\\VAULT_MEDIA\\.NOMEDIA\\track.ogg"),
        "backslash uppercase detected",
    )
    checkTrue(
        !MediaMetadataSanitizer.isVaultIsolatedPath("/storage/music/my+track+name.ogg"),
        "plus character does not misdecode or match",
    )

    val multiByteSanitized = MediaMetadataSanitizer.sanitize(
        TrackMetadataSnapshot(
            trackId = "日本語/vault_media%2F.nomedia/track.ogg",
            title = "Secret",
            artist = "Artist",
            album = "Album",
            durationMs = 1000L,
            artworkUri = "file:///日本語/vault_media%2F.nomedia/cover.jpg",
            localFilePath = "/data/日本語/vault_media%2F.nomedia/track.ogg",
            isVaultMasked = false,
            isVaultTrack = true,
        ),
    )
    checkEquals(MediaMetadataSanitizer.MASKED_TRACK_ID, multiByteSanitized.trackId, "multi-byte vault path masked")
    checkEquals(null, multiByteSanitized.artworkUri, "multi-byte vault artwork stripped")
    checkEquals(null, multiByteSanitized.localFilePath, "multi-byte vault file path stripped")

    val masked = MediaMetadataSanitizer.sanitize(
        TrackMetadataSnapshot(
            trackId = "spotify:track:secret999",
            title = "",
            artist = "   ",
            album = "",
            durationMs = -42L,
            artworkUri = "https://cdn.example/secret-cover.jpg",
            localFilePath = "/data/user/0/app/files/vault_media%2F.nomedia/secret.enc",
            isVaultMasked = true,
            isVaultTrack = false,
        ),
    )
    checkEquals(MediaMetadataSanitizer.MASKED_TRACK_ID, masked.trackId, "masked trackId")
    checkEquals(MediaMetadataSanitizer.DEFAULT_DECOY_TITLE, masked.title, "decoy title fallback")
    checkEquals(MediaMetadataSanitizer.DEFAULT_DECOY_ARTIST, masked.artist, "decoy artist fallback")
    checkEquals(MediaMetadataSanitizer.DEFAULT_DECOY_ALBUM, masked.album, "decoy album fallback")
    checkEquals(0L, masked.durationMs, "clamped duration")
    checkEquals(null, masked.artworkUri, "masked strips artworkUri")
    checkEquals(null, masked.localFilePath, "masked strips localFilePath")
    checkTrue(masked.isVaultTrack, "masked forces isVaultTrack=true")
}

private fun testAudioFocusCoordinator() {
    val backend = FakeAudioFocusBackend()
    val callbacks = RecordingFocusCallbacks()
    val coordinator = AudioFocusCoordinator(backend, callbacks)

    checkEquals(AudioFocusGrantResult.GRANTED, coordinator.requestFocus(), "initial grant")
    checkEquals(AudioFocusState.GRANTED, coordinator.focusState, "state granted")
    checkEquals(1, backend.requestCalls, "backend requested once")
    checkEquals(AudioFocusGrantResult.GRANTED, coordinator.requestFocus(), "idempotent grant")
    checkEquals(1, backend.requestCalls, "no duplicate backend request")

    backend.emitFocusChange(AudioManager.AUDIOFOCUS_LOSS_TRANSIENT_CAN_DUCK)
    checkTrue(coordinator.isDucked, "ducked state true")
    checkEquals(listOf("duck:0.25:true"), callbacks.events.toList(), "duck gain lowered")

    backend.emitFocusChange(AudioManager.AUDIOFOCUS_GAIN)
    checkTrue(!coordinator.isDucked, "duck cleared on regain")
    checkEquals(listOf("duck:0.25:true", "duck:1.0:false"), callbacks.events.toList(), "duck restored only")

    callbacks.events.clear()
    callbacks.activePlayback = true
    backend.emitFocusChange(AudioManager.AUDIOFOCUS_LOSS_TRANSIENT)
    checkEquals(AudioFocusState.LOST_TRANSIENT, coordinator.focusState, "lost transient state")
    checkTrue(coordinator.resumeOnFocusGain, "will resume on gain")
    backend.emitFocusChange(AudioManager.AUDIOFOCUS_GAIN)
    checkEquals(listOf("pause:true", "resume"), callbacks.events.toList(), "resumed cleanly")

    callbacks.events.clear()
    backend.emitFocusChange(AudioManager.AUDIOFOCUS_LOSS_TRANSIENT_CAN_DUCK)
    backend.emitFocusChange(AudioManager.AUDIOFOCUS_LOSS)
    checkEquals(AudioFocusState.NONE, coordinator.focusState, "focus NONE on permanent loss")
    checkEquals(1, backend.abandonCalls, "backend focus abandoned")
    checkEquals(listOf("duck:0.25:true", "duck:1.0:false", "pause:false"), callbacks.events.toList(), "permanent loss sequence")
    coordinator.release()
}

private fun testRemoteToLocalHandoffRestoresFocusAndForegroundService() {
    MediaSessionArbiter.resetForTesting()
    val ctx = FakeAppContext()
    val focusBackend = FakeAudioFocusBackend()
    val sessionGateway = FakeMediaSessionGateway()
    val notifGateway = FakeNotificationGateway()
    var foregroundStarts = 0

    val manager = LocalMediaSessionManager(
        context = ctx,
        mainHandler = Handler(Looper.getMainLooper()),
        focusBackend = focusBackend,
        foregroundStarter = { foregroundStarts += 1 },
        sessionGatewayOverride = sessionGateway,
        notificationGatewayOverride = notifGateway,
        registerSystemReceivers = false,
    )
    val fakeHost = object : MediaServiceHost {
        override fun updateServiceLifecycle(
            playback: PlaybackSnapshot,
            notification: Notification?,
            remoteVolumeActive: Boolean,
        ) {
            if (remoteVolumeActive) {
                manager.setServiceHost(null)
            }
        }
    }

    manager.updatePlaybackState(
        PlaybackSnapshot(state = PlaybackTransportState.PLAYING, positionMs = 1000L, durationMs = 10000L),
    )
    checkEquals(1, focusBackend.requestCalls, "initial local play requests focus")
    checkEquals(1, foregroundStarts, "initial local play starts FGS")
    checkTrue(sessionGateway.isActive, "local media session active")
    manager.setServiceHost(fakeHost)

    MediaSessionArbiter.setRemoteVolumeActive(true)
    checkEquals(1, focusBackend.abandonCalls, "remote active abandons local focus")
    checkTrue(!sessionGateway.isActive, "local media session deactivated for remote")

    manager.updatePlaybackState(
        PlaybackSnapshot(state = PlaybackTransportState.PLAYING, isRemoteSession = false),
    )
    checkEquals(1, focusBackend.requestCalls, "no focus while remoteVolumeActive=true")
    checkEquals(1, foregroundStarts, "no FGS while remoteVolumeActive=true")

    MediaSessionArbiter.setRemoteVolumeActive(false)
    checkEquals(2, focusBackend.requestCalls, "remote->local handoff re-requests audio focus")
    checkEquals(2, foregroundStarts, "remote->local handoff starts ForegroundService")
    checkTrue(sessionGateway.isActive, "local media session reactivated on handoff")

    manager.release()
    MediaSessionArbiter.resetForTesting()
}

private fun testMediaPlaybackServiceCleanupDetachesServiceHostImmediatelyBeforeStopSelfResult() {
    MediaSessionArbiter.resetForTesting()
    val ctx = FakeAppContext()
    val focusBackend = FakeAudioFocusBackend()
    val sessionGateway = FakeMediaSessionGateway()
    val notifGateway = FakeNotificationGateway()
    var foregroundStarts = 0

    val manager = LocalMediaSessionManager(
        context = ctx,
        mainHandler = Handler(Looper.getMainLooper()),
        focusBackend = focusBackend,
        foregroundStarter = { foregroundStarts += 1 },
        sessionGatewayOverride = sessionGateway,
        notificationGatewayOverride = notifGateway,
        registerSystemReceivers = false,
    )
    val controller = MediaPlaybackController.createForTesting(ctx, manager)
    val lifecycleEvents = mutableListOf<String>()

    val service = object : MediaPlaybackService() {
        var foregroundCalls = 0
        val stopSelfStartIds = mutableListOf<Int>()

        override fun startForeground(id: Int, notification: Notification) {
            foregroundCalls += 1
            lifecycleEvents += "startForeground:$id"
        }

        override fun stopSelfResult(startId: Int): Boolean {
            // Assert serviceHost is ALREADY detached on controller BEFORE stopSelfResult executes!
            val hostDetached = controller.currentServiceHostForTesting() == null
            lifecycleEvents += "stopSelfResult:$startId:hostDetached=$hostDetached"
            stopSelfStartIds += startId
            return true
        }
    }
    service.attachTestBaseContext(ctx)
    service.controllerResolver = { controller }

    // 1. Start local playback and attach service host with startId = 7
    manager.updatePlaybackState(PlaybackSnapshot(state = PlaybackTransportState.PLAYING))
    checkEquals(1, foregroundStarts, "initial foregroundStarter fired")
    service.onCreate()
    service.onStartCommand(
        Intent(MediaPlaybackService.ACTION_START_FOREGROUND),
        0,
        7,
    )
    checkTrue(controller.currentServiceHostForTesting() === service, "service attached as active host")
    checkTrue(service.foregroundCalls >= 1, "service promoted to foreground")

    // 2. Stand down for remote Connect session BEFORE OS dispatches onDestroy() (#30 #2)
    lifecycleEvents.clear()
    MediaSessionArbiter.setRemoteVolumeActive(true)
    checkTrue(
        controller.currentServiceHostForTesting() == null,
        "cleanupAndStopSelf must detach serviceHost synchronously before async onDestroy",
    )
    checkEquals(listOf(7), service.stopSelfStartIds, "stopSelfResult called with latest startId 7")
    checkTrue(
        lifecycleEvents.contains("stopSelfResult:7:hostDetached=true"),
        "serviceHost must already be null when stopSelfResult(7) executes",
    )

    // 3. Rapid Remote->Local handoff BEFORE async onDestroy() runs -> must fire foregroundStarter & re-attach! (#30 #2)
    MediaSessionArbiter.setRemoteVolumeActive(false)
    checkEquals(2, foregroundStarts, "rapid handoff before onDestroy still fires foregroundStarter")
    service.onStartCommand(
        Intent(MediaPlaybackService.ACTION_START_FOREGROUND),
        0,
        8,
    )
    checkTrue(
        controller.currentServiceHostForTesting() === service,
        "new startId=8 re-attaches existing Service as active host",
    )

    service.onDestroy()
    checkTrue(controller.currentServiceHostForTesting() == null, "onDestroy detaches serviceHost")
    manager.release()
    MediaSessionArbiter.resetForTesting()
}

private fun testDelayedFocusAndDuckProtection() {
    MediaSessionArbiter.resetForTesting()
    val ctx = FakeAppContext()
    val focusBackend = FakeAudioFocusBackend()
    val sessionGateway = FakeMediaSessionGateway()
    val notifGateway = FakeNotificationGateway()
    val emittedEvents = mutableListOf<Map<String, Any?>>()
    var foregroundStarts = 0

    val manager = LocalMediaSessionManager(
        context = ctx,
        mainHandler = Handler(Looper.getMainLooper()),
        focusBackend = focusBackend,
        foregroundStarter = { foregroundStarts += 1 },
        sessionGatewayOverride = sessionGateway,
        notificationGatewayOverride = notifGateway,
        registerSystemReceivers = false,
    )
    manager.setEventListener(
        object : MediaSessionEventListener {
            override fun onTransportAction(eventPayload: Map<String, Any?>) {
                emittedEvents += eventPayload
            }
        },
    )

    focusBackend.nextGrantResult = AudioFocusGrantResult.DELAYED
    manager.updatePlaybackState(PlaybackSnapshot(state = PlaybackTransportState.PLAYING))
    checkEquals(AudioFocusState.DELAYED, manager.currentFocusState, "focusState DELAYED")
    checkTrue(manager.willResumeOnFocusGain, "resumeOnFocusGain armed on DELAYED")
    checkEquals(0, foregroundStarts, "no FGS launched when focus DELAYED")
    checkEquals("pause", emittedEvents.last()["action"], "delayed pause emitted")
    checkEquals("audio_focus_delayed", emittedEvents.last()["source"], "delayed source")

    manager.updatePlaybackState(PlaybackSnapshot(state = PlaybackTransportState.PLAYING, positionMs = 200L))
    checkEquals(1, focusBackend.requestCalls, "stale PLAYING tick during DELAYED does not re-request")

    manager.updatePlaybackState(PlaybackSnapshot(state = PlaybackTransportState.PAUSED, positionMs = 200L))
    checkEquals(0, focusBackend.abandonCalls, "PAUSED echo after DELAYED must NOT abandon focus")
    checkEquals(AudioFocusState.DELAYED, manager.currentFocusState, "focus remains DELAYED after PAUSED echo")
    checkTrue(manager.willResumeOnFocusGain, "resumeOnFocusGain preserved after PAUSED echo")

    emittedEvents.clear()
    focusBackend.emitFocusChange(AudioManager.AUDIOFOCUS_GAIN)
    checkEquals(AudioFocusState.GRANTED, manager.currentFocusState, "GRANTED on delayed regain")
    checkEquals("play", emittedEvents.single()["action"], "resume emitted on delayed gain")
    checkEquals("audio_focus_gain", emittedEvents.single()["source"], "resume source audio_focus_gain")

    manager.updatePlaybackState(PlaybackSnapshot(state = PlaybackTransportState.PLAYING))
    val reqsBeforeDuck = focusBackend.requestCalls
    focusBackend.emitFocusChange(AudioManager.AUDIOFOCUS_LOSS_TRANSIENT_CAN_DUCK)
    checkEquals(AudioFocusState.DUCKED, manager.currentFocusState, "focus DUCKED")
    manager.updatePlaybackState(PlaybackSnapshot(state = PlaybackTransportState.BUFFERING, positionMs = 500L))
    manager.updatePlaybackState(PlaybackSnapshot(state = PlaybackTransportState.PLAYING, positionMs = 900L))
    checkEquals(reqsBeforeDuck, focusBackend.requestCalls, "DUCKED active ticks must not re-request focus")
    checkEquals(AudioFocusState.DUCKED, manager.currentFocusState, "remains DUCKED across ticks")

    manager.release()
    MediaSessionArbiter.resetForTesting()
}

private fun testPlatformBridgeDetachDeliversStopBeforeClosingSink() {
    MediaSessionArbiter.resetForTesting()
    val ctx = FakeAppContext()
    val activity = Activity(ctx)
    val focusBackend = FakeAudioFocusBackend()
    val sessionGateway = FakeMediaSessionGateway()
    val notifGateway = FakeNotificationGateway()

    val manager = LocalMediaSessionManager(
        context = ctx,
        mainHandler = Handler(Looper.getMainLooper()),
        focusBackend = focusBackend,
        foregroundStarter = {},
        sessionGatewayOverride = sessionGateway,
        notificationGatewayOverride = notifGateway,
        registerSystemReceivers = false,
    )
    val controller = MediaPlaybackController.createForTesting(ctx, manager)
    val bridge = MediaSessionPlatformBridge(
        activity = activity,
        controller = controller,
        registerWithController = false,
    )
    bridge.attachPlatformListenerForTesting()

    val deliveredEvents = mutableListOf<Any?>()
    bridge.onListen(
        null,
        object : EventChannel.EventSink {
            override fun success(event: Any?) {
                deliveredEvents += event
            }
            override fun error(errorCode: String?, errorMessage: String?, errorDetails: Any?) {}
            override fun endOfStream() {}
        },
    )

    controller.updatePlaybackState(PlaybackSnapshot(state = PlaybackTransportState.PLAYING))
    bridge.detach(shutdownPlayback = true)

    checkEquals(1, deliveredEvents.size, "detach(shutdownPlayback=true) delivers stop event before closing sink")
    @Suppress("UNCHECKED_CAST")
    val payload = deliveredEvents.single() as Map<String, Any?>
    checkEquals("stop", payload["action"], "stop action delivered")
    checkEquals("task_removed", payload["source"], "task_removed source delivered")
    checkEquals(true, payload["systemInitiated"], "systemInitiated true")
    checkTrue(!sessionGateway.isActive, "local session deactivated on detach")

    manager.release()
    MediaSessionArbiter.resetForTesting()
}

private fun testContentUriArtworkBoundedAndEmbeddedFallback() {
    val ctx = FakeAppContext()
    val expectedEmbeddedBitmap = Bitmap(128, 128)
    val expectedEmbeddedBytes = byteArrayOf(0x89.toByte(), 0x50, 0x4E, 0x47)

    val audioBytes = byteArrayOf(0x4F, 0x67, 0x67, 0x53)
    var embeddedCalls1 = 0
    val loader1 = MediaArtworkLoader(
        context = ctx,
        mainHandler = Handler(Looper.getMainLooper()),
        contentSource = object : ContentArtworkSource {
            override fun openStream(uri: Uri): InputStream = ByteArrayInputStream(audioBytes)
            override fun extractEmbeddedPicture(uri: Uri): ByteArray {
                embeddedCalls1 += 1
                return expectedEmbeddedBytes
            }
        },
        customBitmapDecoder = { bytes ->
            if (bytes.contentEquals(expectedEmbeddedBytes)) expectedEmbeddedBitmap else null
        },
    )
    val res1 = loader1.loadContentUriBitmap(Uri.parse("content://media/external/audio/media/42"))
    checkEquals(1, embeddedCalls1, "falls back to embedded extractor when stream decode returns null")
    checkTrue(res1 === expectedEmbeddedBitmap, "embedded artwork bitmap returned")
    loader1.shutdown()

    var totalStreamBytesRead = 0
    var embeddedCalls2 = 0
    val oversizedStream = object : InputStream() {
        private var remaining = 12 * 1024 * 1024
        override fun read(): Int = if (remaining-- > 0) 0 else -1
        override fun read(b: ByteArray, off: Int, len: Int): Int {
            if (remaining <= 0) return -1
            val toRead = minOf(len, remaining)
            remaining -= toRead
            totalStreamBytesRead += toRead
            return toRead
        }
    }
    val loader2 = MediaArtworkLoader(
        context = ctx,
        mainHandler = Handler(Looper.getMainLooper()),
        contentSource = object : ContentArtworkSource {
            override fun openStream(uri: Uri): InputStream = oversizedStream
            override fun extractEmbeddedPicture(uri: Uri): ByteArray {
                embeddedCalls2 += 1
                return expectedEmbeddedBytes
            }
        },
        customBitmapDecoder = { bytes ->
            if (bytes.contentEquals(expectedEmbeddedBytes)) expectedEmbeddedBitmap else null
        },
    )
    val res2 = loader2.loadContentUriBitmap(Uri.parse("content://media/external/audio/media/99"))
    checkTrue(
        totalStreamBytesRead <= (4 * 1024 * 1024) + (8 * 1024),
        "oversized content stream stopped reading near 4 MiB limit (read=$totalStreamBytesRead)",
    )
    checkEquals(1, embeddedCalls2, "falls back to embedded extractor after oversized stream abort")
    checkTrue(res2 === expectedEmbeddedBitmap, "returns embedded bitmap after stream cap")
    loader2.shutdown()

    val loader3 = MediaArtworkLoader(
        context = ctx,
        mainHandler = Handler(Looper.getMainLooper()),
        contentSource = object : ContentArtworkSource {
            override fun openStream(uri: Uri): InputStream {
                throw AssertionError("Should never open stream for vault_media/.nomedia URI")
            }
            override fun extractEmbeddedPicture(uri: Uri): ByteArray {
                throw AssertionError("Should never extract embedded picture for vault_media/.nomedia URI")
            }
        },
        customBitmapDecoder = { expectedEmbeddedBitmap },
    )
    checkEquals(
        null,
        loader3.loadContentUriBitmap(Uri.parse("content://provider/files/vault_media%2F.nomedia/secret.mp3")),
        "encoded vault content URI returns null without opening stream",
    )
    loader3.shutdown()
}

fun main() {
    testTransportStates()
    testMetadataSanitizerAndMultiByteUtf8()
    testAudioFocusCoordinator()
    testRemoteToLocalHandoffRestoresFocusAndForegroundService()
    testMediaPlaybackServiceCleanupDetachesServiceHostImmediatelyBeforeStopSelfResult()
    testDelayedFocusAndDuckProtection()
    testPlatformBridgeDetachDeliversStopBeforeClosingSink()
    testContentUriArtworkBoundedAndEmbeddedFallback()
    println("KOTLIN_MEDIA_JVM_TESTS_PASSED=8")
}
