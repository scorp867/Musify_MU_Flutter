package um.musify.mu.musify_mu.media

import android.content.Context
import android.os.Handler
import android.os.Looper

/**
 * Application-scoped coordinator owning [LocalMediaSessionManager] across Activity
 * configuration changes/re-attachments while holding NO [android.app.Activity] reference.
 */
class MediaPlaybackController private constructor(
    context: Context,
    internalSessionManager: LocalMediaSessionManager? = null,
) : MediaSessionEventListener {

    companion object {
        @Volatile
        private var instance: MediaPlaybackController? = null

        fun getInstance(context: Context): MediaPlaybackController {
            instance?.let { return it }
            return synchronized(this) {
                instance ?: MediaPlaybackController(context.applicationContext).also {
                    instance = it
                }
            }
        }

        internal fun createForTesting(
            context: Context,
            sessionManager: LocalMediaSessionManager,
        ): MediaPlaybackController = MediaPlaybackController(context, sessionManager)
    }

    private val appContext: Context = context.applicationContext
    private val mainHandler = Handler(Looper.getMainLooper())
    val sessionManager: LocalMediaSessionManager =
        internalSessionManager ?: LocalMediaSessionManager(appContext, mainHandler)

    private var activeServiceHost: MediaServiceHost? = null
    private var activePlatformListener: MediaSessionEventListener? = null

    init {
        sessionManager.setEventListener(this)
    }

    fun attachPlatformListener(listener: MediaSessionEventListener) {
        activePlatformListener = listener
    }

    fun detachPlatformListener(listener: MediaSessionEventListener) {
        if (activePlatformListener === listener) {
            activePlatformListener = null
        }
    }

    fun attachServiceHost(host: MediaServiceHost) {
        activeServiceHost = host
        sessionManager.setServiceHost(host)
    }

    fun detachServiceHost(host: MediaServiceHost) {
        if (activeServiceHost === host) {
            activeServiceHost = null
            sessionManager.setServiceHost(null)
        }
    }

    internal fun currentServiceHostForTesting(): MediaServiceHost? = activeServiceHost

    fun updatePlaybackState(snapshot: PlaybackSnapshot) {
        sessionManager.updatePlaybackState(snapshot)
    }

    fun updateMetadata(snapshot: TrackMetadataSnapshot) {
        sessionManager.updateMetadata(snapshot)
    }

    fun setRemoteSessionHint(isRemote: Boolean) {
        sessionManager.setRemoteSessionHint(isRemote)
    }

    fun requestAudioFocus(): AudioFocusGrantResult = sessionManager.requestAudioFocus()

    fun abandonAudioFocus() = sessionManager.abandonAudioFocus()

    fun stopAndDeactivate() {
        sessionManager.stopAndDeactivateLocally()
    }

    fun onTaskRemovedOrExit() {
        sessionManager.onTaskRemovedOrExit()
    }

    override fun onTransportAction(eventPayload: Map<String, Any?>) {
        activePlatformListener?.onTransportAction(eventPayload)
    }
}
