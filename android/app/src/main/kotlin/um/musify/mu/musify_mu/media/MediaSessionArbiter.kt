package um.musify.mu.musify_mu.media

import android.os.Handler
import android.os.Looper
import java.util.concurrent.CopyOnWriteArraySet

/**
 * Thread-safe mediator ensuring strict mutual exclusion between local playback's
 * [LocalMediaSessionManager] and Spotify Connect's remote [SystemVolumeBridge]
 * `VolumeProviderCompat` `MediaSessionCompat`, and routing `ACTION_AUDIO_BECOMING_NOISY`
 * without altering Connect's `audio_route_events` peripheral stream schema.
 *
 * Holds zero Android [android.content.Context] references so Activity/Service lifecycles
 * never leak through this singleton.
 */
object MediaSessionArbiter {
    interface LocalSessionArbitrationListener {
        fun onRemoteVolumeSessionChanged(isRemoteActive: Boolean)
    }

    interface BecomingNoisyListener {
        fun onAudioBecomingNoisy()
    }

    private val lock = Any()
    private val mainHandler: Handler? by lazy {
        try {
            Looper.getMainLooper()?.let(::Handler)
        } catch (_: RuntimeException) {
            null
        }
    }

    @Volatile
    private var remoteVolumeActive: Boolean = false

    @Volatile
    private var routeMonitorNoisyActive: Boolean = false

    private val localSessionListeners = CopyOnWriteArraySet<LocalSessionArbitrationListener>()
    private val becomingNoisyListeners = CopyOnWriteArraySet<BecomingNoisyListener>()

    fun isRemoteVolumeActive(): Boolean = remoteVolumeActive

    fun isRouteMonitorNoisyActive(): Boolean = routeMonitorNoisyActive

    fun setRouteMonitorNoisyActive(active: Boolean) {
        routeMonitorNoisyActive = active
    }

    fun setRemoteVolumeActive(active: Boolean) {
        val changed = synchronized(lock) {
            if (remoteVolumeActive == active) {
                false
            } else {
                remoteVolumeActive = active
                true
            }
        }
        if (!changed) {
            return
        }
        dispatchOnMainThread {
            for (listener in localSessionListeners) {
                listener.onRemoteVolumeSessionChanged(active)
            }
        }
    }

    fun registerLocalSessionListener(listener: LocalSessionArbitrationListener) {
        localSessionListeners.add(listener)
    }

    fun unregisterLocalSessionListener(listener: LocalSessionArbitrationListener) {
        localSessionListeners.remove(listener)
    }

    fun registerBecomingNoisyListener(listener: BecomingNoisyListener) {
        becomingNoisyListeners.add(listener)
    }

    fun unregisterBecomingNoisyListener(listener: BecomingNoisyListener) {
        becomingNoisyListeners.remove(listener)
    }

    fun notifyAudioBecomingNoisy() {
        dispatchOnMainThread {
            for (listener in becomingNoisyListeners) {
                listener.onAudioBecomingNoisy()
            }
        }
    }

    fun resetForTesting() {
        synchronized(lock) {
            remoteVolumeActive = false
            routeMonitorNoisyActive = false
        }
        localSessionListeners.clear()
        becomingNoisyListeners.clear()
    }

    private fun dispatchOnMainThread(block: () -> Unit) {
        val handler = mainHandler
        val mainLooper = handler?.looper
        if (handler == null || mainLooper == null || Looper.myLooper() == mainLooper) {
            block()
        } else {
            handler.post(block)
        }
    }
}
