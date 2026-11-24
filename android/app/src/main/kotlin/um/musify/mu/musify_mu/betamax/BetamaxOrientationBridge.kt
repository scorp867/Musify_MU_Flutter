package um.musify.mu.musify_mu.betamax

import android.app.Activity
import android.content.pm.ActivityInfo
import android.util.Log
import android.view.WindowManager
import androidx.core.view.WindowCompat
import androidx.core.view.WindowInsetsCompat
import androidx.core.view.WindowInsetsControllerCompat
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel

/**
 * Orientation Lock & Immersive System UI Bridge replicating Spotify's
 * `jw10.java`, `oln0.java`, `NowPlayingActivity.java`, and `mx60.java`.
 *
 * Contract (`master_video_contract.md` §2.3):
 * - MethodChannel: `um.musify.mu/betamax_orientation`
 *   - `setOrientation({"mode": "portrait" | "landscape" | "sensor_landscape" | "sensor_portrait" | "locked" | "unspecified"})` -> `bool`
 *     Enforced strictly for phones (`smallestScreenWidthDp < 600`); tablets return `false` and retain free rotation.
 *   - `setImmersiveMode({"overlayVisible": bool, "immersive": bool})` -> `null`
 *     Configures `LAYOUT_IN_DISPLAY_CUTOUT_MODE_SHORT_EDGES`, edge-to-edge decor, and
 *     [WindowInsetsControllerCompat] (`BEHAVIOR_SHOW_TRANSIENT_BARS_BY_SWIPE`, `hide(systemBars())`
 *     when hidden, `hide(statusBars())` + `show(navigationBars())` when visible per `mx60.java`).
 */
class BetamaxOrientationBridge(private val activity: Activity) : MethodChannel.MethodCallHandler {
    companion object {
        private const val TAG = "[BETAMAX-ORIENTATION]"
        const val METHOD_CHANNEL_NAME = "um.musify.mu/betamax_orientation"
        private const val TABLET_SMALLEST_WIDTH_DP = 600
    }

    private var methodChannel: MethodChannel? = null

    fun register(messenger: BinaryMessenger) {
        methodChannel = MethodChannel(messenger, METHOD_CHANNEL_NAME).apply {
            setMethodCallHandler(this@BetamaxOrientationBridge)
        }
        Log.i(TAG, "Registered $METHOD_CHANNEL_NAME")
    }

    fun detach() {
        methodChannel?.setMethodCallHandler(null)
        methodChannel = null
        Log.i(TAG, "Detached BetamaxOrientationBridge")
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "setOrientation" -> handleSetOrientation(call, result)
            "setImmersiveMode" -> handleSetImmersiveMode(call, result)
            else -> result.notImplemented()
        }
    }

    private fun handleSetOrientation(call: MethodCall, result: MethodChannel.Result) {
        val mode = call.argument<String>("mode")
        if (mode == null) {
            result.error("INVALID_ARGUMENT", "Missing required 'mode' string argument", null)
            return
        }

        val targetOrientation = when (mode) {
            "portrait" -> ActivityInfo.SCREEN_ORIENTATION_PORTRAIT // 1
            "landscape" -> ActivityInfo.SCREEN_ORIENTATION_LANDSCAPE // 0
            "sensor_landscape" -> ActivityInfo.SCREEN_ORIENTATION_SENSOR_LANDSCAPE // 11
            "sensor_portrait" -> ActivityInfo.SCREEN_ORIENTATION_SENSOR_PORTRAIT // 12
            "locked" -> ActivityInfo.SCREEN_ORIENTATION_LOCKED // 14
            "unspecified" -> ActivityInfo.SCREEN_ORIENTATION_UNSPECIFIED // -1
            else -> {
                result.error("INVALID_ORIENTATION_MODE", "Unsupported orientation mode: $mode", null)
                return
            }
        }

        activity.runOnUiThread {
            if (activity.isFinishing || activity.isDestroyed) {
                result.success(false)
                return@runOnUiThread
            }
            val smallestWidthDp = activity.resources.configuration.smallestScreenWidthDp
            if (smallestWidthDp >= TABLET_SMALLEST_WIDTH_DP) {
                // Exact jw10.java rule: orientation locking applies strictly on phones (< 600dp).
                result.success(false)
                return@runOnUiThread
            }
            try {
                activity.requestedOrientation = targetOrientation
                result.success(true)
            } catch (e: Exception) {
                Log.e(TAG, "Failed to apply requestedOrientation=$targetOrientation: ${e.message}", e)
                result.error("ORIENTATION_ERROR", e.message, null)
            }
        }
    }

    private fun handleSetImmersiveMode(call: MethodCall, result: MethodChannel.Result) {
        val overlayVisible = call.argument<Boolean>("overlayVisible")
        val immersive = call.argument<Boolean>("immersive")
        if (overlayVisible == null || immersive == null) {
            result.error(
                "INVALID_ARGUMENT",
                "setImmersiveMode requires boolean 'overlayVisible' and 'immersive' arguments",
                null
            )
            return
        }

        activity.runOnUiThread {
            if (activity.isFinishing || activity.isDestroyed) {
                result.success(null)
                return@runOnUiThread
            }
            val window = activity.window
            if (window == null) {
                result.error("WINDOW_NULL", "Activity window is null", null)
                return@runOnUiThread
            }
            try {
                WindowCompat.setDecorFitsSystemWindows(window, false)
                val layoutParams = window.attributes
                if (layoutParams.layoutInDisplayCutoutMode !=
                    WindowManager.LayoutParams.LAYOUT_IN_DISPLAY_CUTOUT_MODE_SHORT_EDGES
                ) {
                    layoutParams.layoutInDisplayCutoutMode =
                        WindowManager.LayoutParams.LAYOUT_IN_DISPLAY_CUTOUT_MODE_SHORT_EDGES
                    window.attributes = layoutParams
                }

                val insetsController = WindowInsetsControllerCompat(window, window.decorView)
                if (immersive) {
                    if (!overlayVisible) {
                        // Exact mx60.java (`nx60.f166984c`): transient swipe behavior + hide all system bars (519).
                        insetsController.systemBarsBehavior =
                            WindowInsetsControllerCompat.BEHAVIOR_SHOW_TRANSIENT_BARS_BY_SWIPE
                        insetsController.hide(WindowInsetsCompat.Type.systemBars())
                    } else {
                        // Exact mx60.java (`nx60.f166983b`): hide status bars, reveal navigation bars with overlay.
                        insetsController.systemBarsBehavior =
                            WindowInsetsControllerCompat.BEHAVIOR_DEFAULT
                        insetsController.hide(WindowInsetsCompat.Type.statusBars())
                        insetsController.show(WindowInsetsCompat.Type.navigationBars())
                    }
                } else {
                    insetsController.systemBarsBehavior =
                        WindowInsetsControllerCompat.BEHAVIOR_DEFAULT
                    insetsController.show(WindowInsetsCompat.Type.systemBars())
                }
                result.success(null)
            } catch (e: Exception) {
                Log.e(TAG, "Failed to update immersive system UI: ${e.message}", e)
                result.error("IMMERSIVE_MODE_ERROR", e.message, null)
            }
        }
    }
}
