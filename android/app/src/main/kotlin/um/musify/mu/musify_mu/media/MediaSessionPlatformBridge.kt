package um.musify.mu.musify_mu.media

import android.Manifest
import android.app.Activity
import android.content.Context
import android.content.pm.PackageManager
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.util.Log
import androidx.core.app.ActivityCompat
import androidx.core.content.ContextCompat
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel

/**
 * Flutter platform bridge exposing:
 * - MethodChannel `um.musify.mu/media_session_control`
 * - EventChannel `um.musify.mu/media_session_events`
 *
 * Also handles Android 13+ (`POST_NOTIFICATIONS`) permission checks & runtime requests
 * cleanly through the attached [Activity] without leaking [Activity] into [MediaPlaybackService].
 */
class MediaSessionPlatformBridge internal constructor(
    private val activity: Activity,
    private val controller: MediaPlaybackController = MediaPlaybackController.getInstance(activity.applicationContext),
    private val registerWithController: Boolean = true,
) : MethodChannel.MethodCallHandler,
    EventChannel.StreamHandler,
    MediaSessionEventListener {

    constructor(activity: Activity) : this(
        activity = activity,
        controller = MediaPlaybackController.getInstance(activity.applicationContext),
        registerWithController = true,
    )

    companion object {
        private const val TAG = "[MEDIA-BRIDGE]"
        const val CONTROL_CHANNEL_NAME = "um.musify.mu/media_session_control"
        const val EVENTS_CHANNEL_NAME = "um.musify.mu/media_session_events"
        const val NOTIFICATION_PERMISSION_REQUEST_CODE = 4209
    }

    private val appContext: Context = activity.applicationContext
    private val mainHandler = Handler(Looper.getMainLooper())

    private var controlChannel: MethodChannel? = null
    private var eventsChannel: EventChannel? = null
    private var eventSink: EventChannel.EventSink? = null
    private var pendingPermissionResult: MethodChannel.Result? = null
    private var isDetached = false

    fun register(messenger: BinaryMessenger) {
        isDetached = false
        controlChannel = MethodChannel(messenger, CONTROL_CHANNEL_NAME).apply {
            setMethodCallHandler(this@MediaSessionPlatformBridge)
        }
        eventsChannel = EventChannel(messenger, EVENTS_CHANNEL_NAME).apply {
            setStreamHandler(this@MediaSessionPlatformBridge)
        }
        if (registerWithController) {
            controller.attachPlatformListener(this)
        }
        Log.i(TAG, "Registered $CONTROL_CHANNEL_NAME and $EVENTS_CHANNEL_NAME")
    }

    internal fun attachPlatformListenerForTesting() {
        isDetached = false
        controller.attachPlatformListener(this)
    }

    fun detach(shutdownPlayback: Boolean = false) {
        if (shutdownPlayback) {
            // Emit "stop" to Dart before closing EventSink / setting isDetached = true.
            controller.onTaskRemovedOrExit()
        }
        isDetached = true
        pendingPermissionResult?.let { pending ->
            pendingPermissionResult = null
            try {
                pending.success(hasNotificationPermission())
            } catch (_: Exception) {
            }
        }
        controller.detachPlatformListener(this)
        eventSink = null
        controlChannel?.setMethodCallHandler(null)
        controlChannel = null
        eventsChannel?.setStreamHandler(null)
        eventsChannel = null
        Log.i(TAG, "Detached MediaSessionPlatformBridge (shutdownPlayback=$shutdownPlayback)")
    }

    fun onRequestPermissionsResult(
        requestCode: Int,
        permissions: Array<out String>,
        grantResults: IntArray,
    ): Boolean {
        if (requestCode != NOTIFICATION_PERMISSION_REQUEST_CODE) {
            return false
        }
        val granted = grantResults.isNotEmpty() &&
            grantResults[0] == PackageManager.PERMISSION_GRANTED
        pendingPermissionResult?.let { result ->
            pendingPermissionResult = null
            result.success(granted)
        }
        return true
    }

    override fun onListen(arguments: Any?, events: EventChannel.EventSink?) {
        eventSink = events
    }

    override fun onCancel(arguments: Any?) {
        eventSink = null
    }

    override fun onTransportAction(eventPayload: Map<String, Any?>) {
        if (isDetached) return
        val sink = eventSink ?: return
        if (Looper.myLooper() == Looper.getMainLooper()) {
            sink.success(eventPayload)
        } else {
            mainHandler.post {
                if (!isDetached) {
                    eventSink?.success(eventPayload)
                }
            }
        }
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        try {
            when (call.method) {
                "updatePlaybackState" -> {
                    val snapshot = parsePlaybackSnapshot(call)
                    controller.updatePlaybackState(snapshot)
                    result.success(true)
                }
                "updateMetadata" -> {
                    val metadata = parseTrackMetadataSnapshot(call)
                    controller.updateMetadata(metadata)
                    result.success(true)
                }
                "setRemoteSessionActive" -> {
                    val active = call.argument<Boolean>("active") ?: false
                    controller.setRemoteSessionHint(active)
                    result.success(true)
                }
                "requestAudioFocus" -> {
                    val grant = controller.requestAudioFocus()
                    result.success(grant.name.lowercase())
                }
                "abandonAudioFocus" -> {
                    controller.abandonAudioFocus()
                    result.success(true)
                }
                "stop" -> {
                    controller.stopAndDeactivate()
                    result.success(true)
                }
                "hasNotificationPermission" -> {
                    result.success(hasNotificationPermission())
                }
                "requestNotificationPermission" -> {
                    requestNotificationPermission(result)
                }
                else -> result.notImplemented()
            }
        } catch (e: IllegalArgumentException) {
            Log.w(TAG, "Invalid argument in '${call.method}': ${e.message}")
            result.error("INVALID_ARGUMENT", e.message, null)
        } catch (e: Exception) {
            Log.e(TAG, "Error handling '${call.method}': ${e.message}", e)
            result.error("MEDIA_SESSION_ERROR", e.message ?: "Unexpected error", null)
        }
    }

    private fun hasNotificationPermission(): Boolean {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.TIRAMISU) {
            return true
        }
        return ContextCompat.checkSelfPermission(
            appContext,
            Manifest.permission.POST_NOTIFICATIONS,
        ) == PackageManager.PERMISSION_GRANTED
    }

    private fun requestNotificationPermission(result: MethodChannel.Result) {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.TIRAMISU || hasNotificationPermission()) {
            result.success(true)
            return
        }
        if (activity.isFinishing || activity.isDestroyed) {
            result.success(false)
            return
        }
        if (pendingPermissionResult != null) {
            result.success(false)
            return
        }
        pendingPermissionResult = result
        activity.runOnUiThread {
            if (activity.isFinishing || activity.isDestroyed) {
                pendingPermissionResult?.success(false)
                pendingPermissionResult = null
                return@runOnUiThread
            }
            ActivityCompat.requestPermissions(
                activity,
                arrayOf(Manifest.permission.POST_NOTIFICATIONS),
                NOTIFICATION_PERMISSION_REQUEST_CODE,
            )
        }
    }

    private fun parsePlaybackSnapshot(call: MethodCall): PlaybackSnapshot {
        val rawState = call.argument<String>("playbackState")
            ?: throw IllegalArgumentException("updatePlaybackState requires 'playbackState'")
        return PlaybackSnapshot(
            state = PlaybackTransportState.fromWireName(rawState),
            positionMs = call.argument<Number>("positionMs")?.toLong()?.coerceAtLeast(0L) ?: 0L,
            durationMs = call.argument<Number>("durationMs")?.toLong()?.coerceAtLeast(0L) ?: 0L,
            playbackSpeed = call.argument<Number>("playbackSpeed")?.toDouble() ?: 1.0,
            timestampMs = call.argument<Number>("timestampMs")?.toLong() ?: 0L,
            canPlay = call.argument<Boolean>("canPlay") ?: true,
            canPause = call.argument<Boolean>("canPause") ?: true,
            canSkipNext = call.argument<Boolean>("canSkipNext") ?: true,
            canSkipPrevious = call.argument<Boolean>("canSkipPrevious") ?: true,
            canSeek = call.argument<Boolean>("canSeek") ?: true,
            isRemoteSession = call.argument<Boolean>("isRemoteSession") ?: false,
            isLocalFile = call.argument<Boolean>("isLocalFile") ?: false,
        )
    }

    private fun parseTrackMetadataSnapshot(call: MethodCall): TrackMetadataSnapshot {
        return TrackMetadataSnapshot(
            trackId = call.argument<String>("trackId") ?: "",
            title = call.argument<String>("title") ?: "",
            artist = call.argument<String>("artist") ?: "",
            album = call.argument<String>("album") ?: "",
            durationMs = call.argument<Number>("durationMs")?.toLong()?.coerceAtLeast(0L) ?: 0L,
            artworkUri = call.argument<String>("artworkUri"),
            localFilePath = call.argument<String>("localFilePath"),
            isVaultMasked = call.argument<Boolean>("isVaultMasked") ?: false,
            isVaultTrack = call.argument<Boolean>("isVaultTrack") ?: false,
        )
    }
}
