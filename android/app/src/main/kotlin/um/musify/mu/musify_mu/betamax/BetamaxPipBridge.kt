package um.musify.mu.musify_mu.betamax

import android.app.Activity
import android.app.PendingIntent
import android.app.PictureInPictureParams
import android.app.RemoteAction
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.content.pm.PackageManager
import android.graphics.drawable.Icon
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.util.Log
import android.util.Rational
import androidx.core.content.ContextCompat
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import kotlin.math.roundToInt

/**
 * Picture-in-Picture (PiP) platform bridge matching Spotify's `mfn0` / `ff7` / `NowPlayingActivity`.
 *
 * Contract (`master_video_contract.md` §2.2):
 * - MethodChannel: `um.musify.mu/betamax_pip`
 *   - `updateParams({"enabled": bool, "autoEnterEnabled": bool, "isPlaying": bool, "allowSeeking": bool, "aspectRatioNumerator": int, "aspectRatioDenominator": int})`
 *   - `enterPip()` -> `bool`
 * - EventChannel: `um.musify.mu/betamax_pip_events`
 *   - `{"event": "pipModeChanged", "isInPip": bool}`
 *   - `{"event": "remoteAction", "action": "play" | "pause" | "seek_back_15" | "seek_forward_15"}`
 *
 * RemoteActions:
 * - When `allowSeeking == true`: 3 actions (`seek_back_15`, `play`/`pause`, `seek_forward_15`).
 * - When `allowSeeking == false`: 1 action (`play`/`pause`).
 * - Aspect ratio clamped to Android's valid `[1/2.39, 2.39/1]` window.
 */
class BetamaxPipBridge(private val activity: Activity) :
    MethodChannel.MethodCallHandler,
    EventChannel.StreamHandler {

    companion object {
        private const val TAG = "[BETAMAX-PIP]"
        const val METHOD_CHANNEL_NAME = "um.musify.mu/betamax_pip"
        const val EVENT_CHANNEL_NAME = "um.musify.mu/betamax_pip_events"

        private const val ACTION_PIP_CONTROL = "um.musify.mu.action.BETAMAX_PIP_CONTROL"
        private const val EXTRA_ACTION_TYPE = "um.musify.mu.extra.BETAMAX_PIP_ACTION_TYPE"

        private const val ACTION_PLAY = "play"
        private const val ACTION_PAUSE = "pause"
        private const val ACTION_SEEK_BACK_15 = "seek_back_15"
        private const val ACTION_SEEK_FORWARD_15 = "seek_forward_15"

        private const val REQUEST_CODE_SEEK_BACK = 301
        private const val REQUEST_CODE_PLAY_PAUSE = 302
        private const val REQUEST_CODE_SEEK_FORWARD = 303

        // Android framework enforces [1 / 2.39, 2.39 / 1] on PictureInPictureParams aspectRatio.
        private const val MIN_ASPECT_RATIO = 1.0 / 2.39
        private const val MAX_ASPECT_RATIO = 2.39
    }

    private val mainHandler = Handler(Looper.getMainLooper())
    private var methodChannel: MethodChannel? = null
    private var eventChannel: EventChannel? = null
    private var eventSink: EventChannel.EventSink? = null
    private var receiverRegistered = false

    private var pipEnabled: Boolean = false
    private var autoEnterEnabled: Boolean = false
    private var isPlaying: Boolean = false
    private var allowSeeking: Boolean = true
    private var aspectRatioNumerator: Int = 16
    private var aspectRatioDenominator: Int = 9

    private val pipActionReceiver = object : BroadcastReceiver() {
        override fun onReceive(context: Context?, intent: Intent?) {
            if (intent == null || intent.action != ACTION_PIP_CONTROL) {
                return
            }
            val action = intent.getStringExtra(EXTRA_ACTION_TYPE) ?: return
            emitEvent(
                mapOf(
                    "event" to "remoteAction",
                    "action" to action
                )
            )
        }
    }

    fun register(messenger: BinaryMessenger) {
        methodChannel = MethodChannel(messenger, METHOD_CHANNEL_NAME).apply {
            setMethodCallHandler(this@BetamaxPipBridge)
        }
        eventChannel = EventChannel(messenger, EVENT_CHANNEL_NAME).apply {
            setStreamHandler(this@BetamaxPipBridge)
        }
        registerControlReceiver()
        Log.i(TAG, "Registered $METHOD_CHANNEL_NAME and $EVENT_CHANNEL_NAME")
    }

    fun detach() {
        unregisterControlReceiver()
        eventSink = null
        methodChannel?.setMethodCallHandler(null)
        methodChannel = null
        eventChannel?.setStreamHandler(null)
        eventChannel = null
        Log.i(TAG, "Detached BetamaxPipBridge")
    }

    fun onPictureInPictureModeChanged(isInPictureInPictureMode: Boolean) {
        emitEvent(
            mapOf(
                "event" to "pipModeChanged",
                "isInPip" to isInPictureInPictureMode
            )
        )
    }

    /**
     * Fallback auto-enter hook for Android API < 31 (`Build.VERSION_CODES.S`), where
     * `PictureInPictureParams.Builder.setAutoEnterEnabled` does not exist.
     */
    fun onUserLeaveHint() {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
            return
        }
        if (pipEnabled && autoEnterEnabled && !activity.isInPictureInPictureMode) {
            enterPipInternal()
        }
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "updateParams" -> {
                val enabled = call.argument<Boolean>("enabled")
                val autoEnter = call.argument<Boolean>("autoEnterEnabled")
                val playing = call.argument<Boolean>("isPlaying")
                val seeking = call.argument<Boolean>("allowSeeking")
                val rawNum = call.argument<Number>("aspectRatioNumerator")?.toInt()
                val rawDen = call.argument<Number>("aspectRatioDenominator")?.toInt()

                if (enabled == null || autoEnter == null || playing == null || seeking == null ||
                    rawNum == null || rawDen == null
                ) {
                    result.error(
                        "INVALID_ARGUMENT",
                        "updateParams requires enabled, autoEnterEnabled, isPlaying, allowSeeking, aspectRatioNumerator, aspectRatioDenominator",
                        null
                    )
                    return
                }

                pipEnabled = enabled
                autoEnterEnabled = autoEnter
                isPlaying = playing
                allowSeeking = seeking
                aspectRatioNumerator = rawNum
                aspectRatioDenominator = rawDen

                activity.runOnUiThread {
                    try {
                        applyPictureInPictureParams()
                        result.success(null)
                    } catch (e: Exception) {
                        Log.e(TAG, "Failed to update PiP params: ${e.message}", e)
                        result.error("PIP_UPDATE_ERROR", e.message, null)
                    }
                }
            }
            "enterPip" -> {
                activity.runOnUiThread {
                    val entered = enterPipInternal()
                    result.success(entered)
                }
            }
            else -> result.notImplemented()
        }
    }

    override fun onListen(arguments: Any?, events: EventChannel.EventSink?) {
        eventSink = events
        registerControlReceiver()
    }

    override fun onCancel(arguments: Any?) {
        eventSink = null
    }

    private fun isPipSupported(): Boolean {
        return activity.packageManager.hasSystemFeature(PackageManager.FEATURE_PICTURE_IN_PICTURE)
    }

    private fun applyPictureInPictureParams() {
        if (!isPipSupported() || activity.isFinishing || activity.isDestroyed) {
            return
        }
        val params = buildPictureInPictureParams()
        activity.setPictureInPictureParams(params)
    }

    private fun enterPipInternal(): Boolean {
        if (!isPipSupported() || !pipEnabled || activity.isFinishing || activity.isDestroyed) {
            return false
        }
        return try {
            val params = buildPictureInPictureParams()
            activity.enterPictureInPictureMode(params)
        } catch (e: Exception) {
            Log.e(TAG, "enterPictureInPictureMode failed: ${e.message}", e)
            false
        }
    }

    private fun buildPictureInPictureParams(): PictureInPictureParams {
        val builder = PictureInPictureParams.Builder()
            .setAspectRatio(clampAspectRatio(aspectRatioNumerator, aspectRatioDenominator))
            .setActions(buildRemoteActions())

        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
            builder.setAutoEnterEnabled(pipEnabled && autoEnterEnabled)
            builder.setSeamlessResizeEnabled(true)
        }
        return builder.build()
    }

    private fun buildRemoteActions(): List<RemoteAction> {
        val playPauseAction = if (isPlaying) {
            createRemoteAction(
                actionType = ACTION_PAUSE,
                requestCode = REQUEST_CODE_PLAY_PAUSE,
                iconResId = android.R.drawable.ic_media_pause,
                title = "Pause",
                contentDescription = "Pause video playback"
            )
        } else {
            createRemoteAction(
                actionType = ACTION_PLAY,
                requestCode = REQUEST_CODE_PLAY_PAUSE,
                iconResId = android.R.drawable.ic_media_play,
                title = "Play",
                contentDescription = "Resume video playback"
            )
        }

        if (!allowSeeking) {
            return listOf(playPauseAction)
        }

        val seekBackAction = createRemoteAction(
            actionType = ACTION_SEEK_BACK_15,
            requestCode = REQUEST_CODE_SEEK_BACK,
            iconResId = android.R.drawable.ic_media_rew,
            title = "Rewind 15s",
            contentDescription = "Seek backward 15 seconds"
        )
        val seekForwardAction = createRemoteAction(
            actionType = ACTION_SEEK_FORWARD_15,
            requestCode = REQUEST_CODE_SEEK_FORWARD,
            iconResId = android.R.drawable.ic_media_ff,
            title = "Forward 15s",
            contentDescription = "Seek forward 15 seconds"
        )
        return listOf(seekBackAction, playPauseAction, seekForwardAction)
    }

    private fun createRemoteAction(
        actionType: String,
        requestCode: Int,
        iconResId: Int,
        title: String,
        contentDescription: String
    ): RemoteAction {
        val intent = Intent(ACTION_PIP_CONTROL).apply {
            setPackage(activity.packageName)
            putExtra(EXTRA_ACTION_TYPE, actionType)
        }
        val flags = PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
        val pendingIntent = PendingIntent.getBroadcast(activity, requestCode, intent, flags)
        val icon = Icon.createWithResource(activity, iconResId)
        return RemoteAction(icon, title, contentDescription, pendingIntent)
    }

    private fun clampAspectRatio(numerator: Int, denominator: Int): Rational {
        if (numerator <= 0 || denominator <= 0) {
            return Rational(16, 9)
        }
        val ratio = numerator.toDouble() / denominator.toDouble()
        if (ratio in MIN_ASPECT_RATIO..MAX_ASPECT_RATIO) {
            return Rational(numerator, denominator)
        }
        val clamped = ratio.coerceIn(MIN_ASPECT_RATIO, MAX_ASPECT_RATIO)
        val scaledNum = (clamped * 1000.0).roundToInt().coerceAtLeast(419)
        return Rational(scaledNum, 1000)
    }

    private fun registerControlReceiver() {
        if (receiverRegistered) {
            return
        }
        try {
            val filter = IntentFilter(ACTION_PIP_CONTROL)
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                activity.registerReceiver(pipActionReceiver, filter, Context.RECEIVER_NOT_EXPORTED)
            } else {
                ContextCompat.registerReceiver(
                    activity,
                    pipActionReceiver,
                    filter,
                    ContextCompat.RECEIVER_NOT_EXPORTED
                )
            }
            receiverRegistered = true
        } catch (e: Exception) {
            Log.w(TAG, "Failed to register PiP action BroadcastReceiver: ${e.message}")
        }
    }

    private fun unregisterControlReceiver() {
        if (!receiverRegistered) {
            return
        }
        try {
            activity.unregisterReceiver(pipActionReceiver)
        } catch (e: Exception) {
            Log.w(TAG, "Failed to unregister PiP action BroadcastReceiver: ${e.message}")
        } finally {
            receiverRegistered = false
        }
    }

    private fun emitEvent(payload: Map<String, Any?>) {
        if (Looper.myLooper() == Looper.getMainLooper()) {
            eventSink?.success(payload)
        } else {
            mainHandler.post {
                eventSink?.success(payload)
            }
        }
    }
}
