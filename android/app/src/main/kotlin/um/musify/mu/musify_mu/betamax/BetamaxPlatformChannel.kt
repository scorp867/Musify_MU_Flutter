package um.musify.mu.musify_mu.betamax

import android.app.Activity
import android.os.Handler
import android.os.Looper
import android.util.Log
import android.view.WindowManager
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import io.flutter.view.TextureRegistry

/**
 * Multi-slot Media3 ExoPlayer & Flutter Texture platform bridge.
 *
 * Contract (`master_video_contract.md` §2.1):
 * - MethodChannel: `um.musify.mu/betamax_player`
 * - EventChannel: `um.musify.mu/betamax_events`
 *
 * Supports concurrent independent player slots (e.g. `"context-player"`,
 * `"context-player-ad"`, `"canvas-video"`) and window `FLAG_KEEP_SCREEN_ON`.
 */
class BetamaxPlatformChannel(
    private val activity: Activity,
    private val textureRegistry: TextureRegistry
) : MethodChannel.MethodCallHandler, EventChannel.StreamHandler {

    companion object {
        private const val TAG = "[BETAMAX-CHANNEL]"
        const val METHOD_CHANNEL_NAME = "um.musify.mu/betamax_player"
        const val EVENT_CHANNEL_NAME = "um.musify.mu/betamax_events"
    }

    private val mainHandler = Handler(Looper.getMainLooper())
    private val slots = LinkedHashMap<String, BetamaxExoSlot>()

    private var methodChannel: MethodChannel? = null
    private var eventChannel: EventChannel? = null
    private var eventSink: EventChannel.EventSink? = null
    private var keepScreenOnApplied: Boolean = false

    fun register(messenger: BinaryMessenger) {
        methodChannel = MethodChannel(messenger, METHOD_CHANNEL_NAME).apply {
            setMethodCallHandler(this@BetamaxPlatformChannel)
        }
        eventChannel = EventChannel(messenger, EVENT_CHANNEL_NAME).apply {
            setStreamHandler(this@BetamaxPlatformChannel)
        }
        Log.i(TAG, "Registered $METHOD_CHANNEL_NAME and $EVENT_CHANNEL_NAME")
    }

    fun detach() {
        runOnMainThread {
            disposeAllSlotsInternal()
            if (keepScreenOnApplied) {
                applyKeepScreenOnInternal(false)
            }
            eventSink = null
            methodChannel?.setMethodCallHandler(null)
            methodChannel = null
            eventChannel?.setStreamHandler(null)
            eventChannel = null
        }
        Log.i(TAG, "Detached BetamaxPlatformChannel")
    }

    override fun onListen(arguments: Any?, events: EventChannel.EventSink?) {
        eventSink = events
    }

    override fun onCancel(arguments: Any?) {
        eventSink = null
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        runOnMainThread {
            try {
                dispatchMethodCall(call, result)
            } catch (e: IllegalArgumentException) {
                Log.w(TAG, "Invalid argument in '${call.method}': ${e.message}")
                result.error("INVALID_ARGUMENT", e.message, null)
            } catch (e: Exception) {
                Log.e(TAG, "Error handling '${call.method}': ${e.message}", e)
                result.error("BETAMAX_ERROR", e.message ?: "Unexpected Betamax bridge error", null)
            }
        }
    }

    private fun dispatchMethodCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "createSlot" -> {
                val slotId = requireSlotId(call)
                val useSimpleCache = call.argument<Boolean>("useSimpleCache") ?: true
                val isAudioOnlyBufferProfile =
                    call.argument<Boolean>("isAudioOnlyBufferProfile") ?: false

                // Dispose any prior slot with the same ID cleanly (e.g., after Dart hot restart).
                slots.remove(slotId)?.dispose()

                val created = BetamaxExoSlot(
                    slotId = slotId,
                    context = activity.applicationContext,
                    textureRegistry = textureRegistry,
                    useSimpleCache = useSimpleCache,
                    isAudioOnlyBufferProfile = isAudioOnlyBufferProfile,
                    emitEvent = ::emitEvent
                )
                slots[slotId] = created
                result.success(mapOf("textureId" to created.textureId))
            }

            "disposeSlot" -> {
                val slotId = requireSlotId(call)
                slots.remove(slotId)?.dispose()
                result.success(null)
            }

            "loadMedia" -> {
                val slot = requireSlot(call)
                val mediaPlan = call.argument<Map<*, *>>("mediaPlan")
                    ?: throw IllegalArgumentException("loadMedia requires 'mediaPlan' map")
                val startPositionMs = call.argument<Number>("startPositionMs")?.toLong() ?: 0L
                val endPositionMs = call.argument<Number>("endPositionMs")?.toLong()
                val autoPlay = call.argument<Boolean>("autoPlay") ?: true
                val repeatMode = call.argument<Number>("repeatMode")?.toInt() ?: 0
                val muted = call.argument<Boolean>("muted") ?: false
                val audioFadeDurationMs =
                    call.argument<Number>("audioFadeDurationMs")?.toLong() ?: 0L

                slot.loadMedia(
                    mediaPlan = mediaPlan,
                    startPositionMs = startPositionMs,
                    endPositionMs = endPositionMs,
                    autoPlay = autoPlay,
                    repeatMode = repeatMode,
                    muted = muted,
                    audioFadeDurationMs = audioFadeDurationMs
                )
                result.success(null)
            }

            "play" -> {
                requireSlot(call).play()
                result.success(null)
            }

            "pause" -> {
                requireSlot(call).pause()
                result.success(null)
            }

            "stop" -> {
                requireSlot(call).stop()
                result.success(null)
            }

            "retry" -> {
                requireSlot(call).retry()
                result.success(null)
            }

            "seekTo" -> {
                val slot = requireSlot(call)
                val positionMs = call.argument<Number>("positionMs")?.toLong()
                    ?: throw IllegalArgumentException("seekTo requires 'positionMs'")
                slot.seekTo(positionMs)
                result.success(null)
            }

            "setPlaybackSpeed" -> {
                val slot = requireSlot(call)
                val speed = call.argument<Number>("speed")?.toFloat()
                    ?: throw IllegalArgumentException("setPlaybackSpeed requires 'speed'")
                slot.setPlaybackSpeed(speed)
                result.success(null)
            }

            "setVolume" -> {
                val slot = requireSlot(call)
                val volume = call.argument<Number>("volume")?.toFloat()
                    ?: throw IllegalArgumentException("setVolume requires 'volume'")
                slot.setVolume(volume)
                result.success(null)
            }

            "setRepeatMode" -> {
                val slot = requireSlot(call)
                val repeatMode = call.argument<Number>("repeatMode")?.toInt()
                    ?: throw IllegalArgumentException("setRepeatMode requires 'repeatMode'")
                slot.setRepeatMode(repeatMode)
                result.success(null)
            }

            "setVideoDisabled" -> {
                val slot = requireSlot(call)
                val disabled = call.argument<Boolean>("disabled")
                    ?: throw IllegalArgumentException("setVideoDisabled requires 'disabled'")
                slot.setVideoDisabled(disabled)
                result.success(null)
            }

            "setTextDisabled" -> {
                val slot = requireSlot(call)
                val disabled = call.argument<Boolean>("disabled")
                    ?: throw IllegalArgumentException("setTextDisabled requires 'disabled'")
                slot.setTextDisabled(disabled)
                result.success(null)
            }

            "selectSubtitle" -> {
                val slot = requireSlot(call)
                val languageCode = call.argument<String>("languageCode")
                val closedCaption = call.argument<Boolean>("closedCaption") ?: false
                slot.selectSubtitle(languageCode, closedCaption)
                result.success(null)
            }

            "setMaxVideoBitrate" -> {
                val slot = requireSlot(call)
                val maxBitrateBps = call.argument<Number>("maxBitrateBps")?.toInt()
                val maxWidth = call.argument<Number>("maxWidth")?.toInt()
                val maxHeight = call.argument<Number>("maxHeight")?.toInt()
                slot.setMaxVideoBitrate(maxBitrateBps, maxWidth, maxHeight)
                result.success(null)
            }

            "setSurfaceAttached" -> {
                val slot = requireSlot(call)
                val attached = call.argument<Boolean>("attached")
                    ?: throw IllegalArgumentException("setSurfaceAttached requires 'attached'")
                slot.setSurfaceAttached(attached)
                result.success(null)
            }

            "getPosition" -> {
                val slot = requireSlot(call)
                result.success(slot.getPosition())
            }

            "setKeepScreenOn" -> {
                val enabled = call.argument<Boolean>("enabled")
                    ?: throw IllegalArgumentException("setKeepScreenOn requires 'enabled'")
                applyKeepScreenOnInternal(enabled)
                result.success(null)
            }

            else -> result.notImplemented()
        }
    }

    private fun requireSlotId(call: MethodCall): String {
        val slotId = call.argument<String>("slotId")?.trim()
        if (slotId.isNullOrEmpty()) {
            throw IllegalArgumentException("${call.method} requires non-empty 'slotId'")
        }
        return slotId
    }

    private fun requireSlot(call: MethodCall): BetamaxExoSlot {
        val slotId = requireSlotId(call)
        return slots[slotId]
            ?: throw IllegalArgumentException("Unknown Betamax slotId: '$slotId'")
    }

    private fun applyKeepScreenOnInternal(enabled: Boolean) {
        if (activity.isFinishing || activity.isDestroyed) {
            return
        }
        val window = activity.window ?: return
        if (enabled) {
            window.addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
        } else {
            window.clearFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
        }
        keepScreenOnApplied = enabled
    }

    private fun disposeAllSlotsInternal() {
        val toDispose = slots.values.toList()
        slots.clear()
        for (slot in toDispose) {
            slot.dispose()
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

    private fun runOnMainThread(action: () -> Unit) {
        if (Looper.myLooper() == Looper.getMainLooper()) {
            action()
        } else {
            mainHandler.post(action)
        }
    }
}
