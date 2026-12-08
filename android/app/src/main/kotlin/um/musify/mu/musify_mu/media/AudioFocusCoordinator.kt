package um.musify.mu.musify_mu.media

import android.content.Context
import android.media.AudioAttributes
import android.media.AudioFocusRequest
import android.media.AudioManager
import android.os.Handler
import android.os.Looper
import android.util.Log

enum class AudioFocusGrantResult {
    GRANTED,
    DELAYED,
    FAILED,
}

enum class AudioFocusState {
    NONE,
    GRANTED,
    DELAYED,
    LOST_TRANSIENT,
    DUCKED,
}

/**
 * Platform abstraction around Android [AudioManager] `AudioFocusRequest` so
 * [AudioFocusCoordinator] state transitions can be tested deterministically.
 */
interface AudioFocusBackend {
    fun requestAudioFocus(listener: AudioManager.OnAudioFocusChangeListener): AudioFocusGrantResult
    fun abandonAudioFocus(): Boolean
}

/**
 * Callbacks invoked by [AudioFocusCoordinator] when OS focus changes require
 * pausing, resuming on delayed/transient regain, or smooth volume ducking.
 */
interface AudioFocusCallbacks {
    fun isPlaybackActiveForTransientFocus(): Boolean
    fun onPauseFromAudioFocus(isTransient: Boolean)
    fun onResumeFromAudioFocus()
    fun onDuckGainChanged(targetGain: Float, isDucked: Boolean)
}

/**
 * Concrete Android O+ (minSdk 28) [AudioFocusBackend] configured with
 * `AUDIOFOCUS_GAIN`, `USAGE_MEDIA`, `CONTENT_TYPE_MUSIC`, delayed focus acceptance,
 * and explicit duck handling (`setWillPauseWhenDucked(false)`).
 */
class AndroidAudioFocusBackend(
    context: Context,
    private val callbackHandler: Handler = Handler(Looper.getMainLooper()),
) : AudioFocusBackend {

    companion object {
        private const val TAG = "[MEDIA-FOCUS]"
    }

    private val audioManager: AudioManager? =
        context.applicationContext.getSystemService(Context.AUDIO_SERVICE) as? AudioManager

    private val mediaAttributes: AudioAttributes = AudioAttributes.Builder()
        .setUsage(AudioAttributes.USAGE_MEDIA)
        .setContentType(AudioAttributes.CONTENT_TYPE_MUSIC)
        .build()

    private var activeFocusRequest: AudioFocusRequest? = null

    override fun requestAudioFocus(
        listener: AudioManager.OnAudioFocusChangeListener,
    ): AudioFocusGrantResult {
        val manager = audioManager ?: return AudioFocusGrantResult.FAILED

        val request = AudioFocusRequest.Builder(AudioManager.AUDIOFOCUS_GAIN)
            .setAudioAttributes(mediaAttributes)
            .setAcceptsDelayedFocusGain(true)
            .setWillPauseWhenDucked(false)
            .setOnAudioFocusChangeListener(listener, callbackHandler)
            .build()

        val result = try {
            manager.requestAudioFocus(request)
        } catch (e: Exception) {
            Log.w(TAG, "requestAudioFocus failed: ${e.message}")
            return AudioFocusGrantResult.FAILED
        }

        return when (result) {
            AudioManager.AUDIOFOCUS_REQUEST_GRANTED -> {
                activeFocusRequest = request
                AudioFocusGrantResult.GRANTED
            }
            AudioManager.AUDIOFOCUS_REQUEST_DELAYED -> {
                activeFocusRequest = request
                AudioFocusGrantResult.DELAYED
            }
            else -> {
                activeFocusRequest = null
                AudioFocusGrantResult.FAILED
            }
        }
    }

    override fun abandonAudioFocus(): Boolean {
        val manager = audioManager ?: return false
        val request = activeFocusRequest ?: return false
        activeFocusRequest = null
        return try {
            manager.abandonAudioFocusRequest(request) == AudioManager.AUDIOFOCUS_REQUEST_GRANTED
        } catch (e: Exception) {
            Log.w(TAG, "abandonAudioFocusRequest failed: ${e.message}")
            false
        }
    }
}

/**
 * Deterministic state machine coordinating `AUDIOFOCUS_GAIN`, `AUDIOFOCUS_LOSS`,
 * `AUDIOFOCUS_LOSS_TRANSIENT`, and `AUDIOFOCUS_LOSS_TRANSIENT_CAN_DUCK`.
 */
class AudioFocusCoordinator(
    private val backend: AudioFocusBackend,
    private val callbacks: AudioFocusCallbacks,
    private val duckGain: Float = DEFAULT_DUCK_GAIN,
) {
    companion object {
        const val DEFAULT_DUCK_GAIN = 0.25f
        const val FULL_GAIN = 1.0f
    }

    private val stateLock = Any()

    var focusState: AudioFocusState = AudioFocusState.NONE
        private set

    var isDucked: Boolean = false
        private set

    var resumeOnFocusGain: Boolean = false
        private set

    private var isReleased: Boolean = false

    private val focusChangeListener = AudioManager.OnAudioFocusChangeListener { focusChange ->
        onAudioFocusChange(focusChange)
    }

    fun requestFocus(): AudioFocusGrantResult {
        var restoreDuck = false
        val grantResult = synchronized(stateLock) {
            if (isReleased) {
                return AudioFocusGrantResult.FAILED
            }
            if (focusState == AudioFocusState.GRANTED) {
                if (isDucked) {
                    isDucked = false
                    restoreDuck = true
                }
                resumeOnFocusGain = false
                AudioFocusGrantResult.GRANTED
            } else {
                val result = backend.requestAudioFocus(focusChangeListener)
                when (result) {
                    AudioFocusGrantResult.GRANTED -> {
                        focusState = AudioFocusState.GRANTED
                        resumeOnFocusGain = false
                        if (isDucked) {
                            isDucked = false
                            restoreDuck = true
                        }
                    }
                    AudioFocusGrantResult.DELAYED -> {
                        focusState = AudioFocusState.DELAYED
                        resumeOnFocusGain = true
                    }
                    AudioFocusGrantResult.FAILED -> {
                        focusState = AudioFocusState.NONE
                        resumeOnFocusGain = false
                    }
                }
                result
            }
        }
        if (restoreDuck) {
            callbacks.onDuckGainChanged(FULL_GAIN, isDucked = false)
        }
        return grantResult
    }

    fun abandonFocus() {
        var restoreDuck = false
        var shouldAbandonBackend = false
        synchronized(stateLock) {
            if (focusState == AudioFocusState.NONE && !resumeOnFocusGain && !isDucked) {
                return
            }
            resumeOnFocusGain = false
            if (isDucked) {
                isDucked = false
                restoreDuck = true
            }
            if (focusState != AudioFocusState.NONE) {
                shouldAbandonBackend = true
            }
            focusState = AudioFocusState.NONE
        }
        if (restoreDuck) {
            callbacks.onDuckGainChanged(FULL_GAIN, isDucked = false)
        }
        if (shouldAbandonBackend) {
            backend.abandonAudioFocus()
        }
    }

    fun onPlaybackPausedByUserOrApp() {
        abandonFocus()
    }

    fun onPlaybackStopped() {
        abandonFocus()
    }

    fun onAudioFocusChange(focusChange: Int) {
        var emitDuckGain: Pair<Float, Boolean>? = null
        var pauseTransient: Boolean? = null
        var shouldResume = false
        var shouldAbandonBackend = false

        synchronized(stateLock) {
            if (isReleased) {
                return
            }
            when (focusChange) {
                AudioManager.AUDIOFOCUS_LOSS -> {
                    resumeOnFocusGain = false
                    if (isDucked) {
                        isDucked = false
                        emitDuckGain = FULL_GAIN to false
                    }
                    focusState = AudioFocusState.NONE
                    shouldAbandonBackend = true
                    pauseTransient = false
                }
                AudioManager.AUDIOFOCUS_LOSS_TRANSIENT -> {
                    val activePlayback = callbacks.isPlaybackActiveForTransientFocus()
                    resumeOnFocusGain = resumeOnFocusGain || activePlayback
                    if (isDucked) {
                        isDucked = false
                        emitDuckGain = FULL_GAIN to false
                    }
                    focusState = AudioFocusState.LOST_TRANSIENT
                    pauseTransient = true
                }
                AudioManager.AUDIOFOCUS_LOSS_TRANSIENT_CAN_DUCK -> {
                    focusState = AudioFocusState.DUCKED
                    if (!isDucked) {
                        isDucked = true
                        emitDuckGain = duckGain to true
                    }
                }
                AudioManager.AUDIOFOCUS_GAIN -> {
                    focusState = AudioFocusState.GRANTED
                    if (isDucked) {
                        isDucked = false
                        emitDuckGain = FULL_GAIN to false
                    }
                    shouldResume = resumeOnFocusGain
                    resumeOnFocusGain = false
                }
            }
        }

        if (shouldAbandonBackend) {
            backend.abandonAudioFocus()
        }
        emitDuckGain?.let { (gain, ducked) ->
            callbacks.onDuckGainChanged(gain, ducked)
        }
        pauseTransient?.let { isTransient ->
            callbacks.onPauseFromAudioFocus(isTransient)
        }
        if (shouldResume) {
            callbacks.onResumeFromAudioFocus()
        }
    }

    fun release() {
        synchronized(stateLock) {
            if (isReleased) return
            isReleased = true
        }
        abandonFocus()
    }
}
