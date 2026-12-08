package um.musify.mu.musify_mu.media

import android.app.Notification
import android.app.NotificationManager
import android.app.Service
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.content.pm.ServiceInfo
import android.media.AudioManager
import android.net.wifi.WifiManager
import android.os.Build
import android.os.IBinder
import android.os.PowerManager
import android.util.Log
import androidx.core.app.ServiceCompat
import androidx.core.content.ContextCompat

/**
 * Foreground media playback [Service] (`android:foregroundServiceType="mediaPlayback"`).
 *
 * Responsibilities:
 * - Promotes to foreground with [MediaNotificationFactory] MediaStyle notification during
 *   active local `Playing` / `Buffering` states, holding non-reference-counted
 *   `PARTIAL_WAKE_LOCK` and `WIFI_MODE_FULL_HIGH_PERF` [WifiManager.WifiLock].
 * - Detaches foreground status cleanly (`STOP_FOREGROUND_DETACH`) and releases locks on
 *   `Paused` so the notification becomes dismissible with zero background power drain.
 * - Cleans up deterministically (`STOP_FOREGROUND_REMOVE`, cancels notification, releases
 *   locks, abandons AudioFocus, deactivates session) on `Stopped`, remote Connect handoff,
 *   `onTaskRemoved`, and `onDestroy`.
 */
open class MediaPlaybackService : Service(), MediaServiceHost {

    companion object {
        private const val TAG = "[MEDIA-SERVICE]"
        const val ACTION_START_FOREGROUND = "um.musify.mu.media.START_FOREGROUND"
        private const val EXTRA_EXPECTS_FOREGROUND = "expects_foreground"
        private const val WAKE_LOCK_TAG = "MusifyMU:MediaPlaybackWakeLock"
        private const val WIFI_LOCK_TAG = "MusifyMU:MediaPlaybackWifiLock"

        fun startForegroundPlayback(context: Context) {
            val appContext = context.applicationContext
            val intent = Intent(appContext, MediaPlaybackService::class.java).apply {
                action = ACTION_START_FOREGROUND
                putExtra(EXTRA_EXPECTS_FOREGROUND, true)
            }
            try {
                ContextCompat.startForegroundService(appContext, intent)
            } catch (e: Exception) {
                Log.w(TAG, "startForegroundService skipped/blocked by OS policy: ${e.message}")
            }
        }
    }

    private var wakeLock: PowerManager.WakeLock? = null
    private var wifiLock: WifiManager.WifiLock? = null
    private var notificationManager: NotificationManager? = null
    private var isInForeground: Boolean = false
    private var isHostAttached: Boolean = false
    private var latestStartId: Int? = null
    private var fallbackNoisyReceiverRegistered: Boolean = false

    internal var controllerResolver: (Context) -> MediaPlaybackController =
        { ctx -> MediaPlaybackController.getInstance(ctx) }

    private val fallbackNoisyReceiver = object : BroadcastReceiver() {
        override fun onReceive(context: Context?, intent: Intent?) {
            if (intent?.action != AudioManager.ACTION_AUDIO_BECOMING_NOISY) return
            if (!MediaSessionArbiter.isRouteMonitorNoisyActive()) {
                MediaSessionArbiter.notifyAudioBecomingNoisy()
            }
        }
    }

    override fun onCreate() {
        super.onCreate()
        notificationManager = getSystemService(Context.NOTIFICATION_SERVICE) as? NotificationManager
        initLocks()
        registerFallbackNoisyReceiver()
        ensureHostAttached(controllerResolver(applicationContext))
        Log.i(TAG, "MediaPlaybackService created")
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        latestStartId = startId
        val controller = controllerResolver(applicationContext)
        val sessionManager = controller.sessionManager
        val expectsForeground = intent?.getBooleanExtra(EXTRA_EXPECTS_FOREGROUND, false) == true ||
            intent?.action == ACTION_START_FOREGROUND ||
            intent?.action == Intent.ACTION_MEDIA_BUTTON

        if (expectsForeground) {
            sessionManager.buildCurrentNotification()?.let(::promoteToForeground)
        }

        if (intent == null) {
            val current = sessionManager.currentPlaybackSnapshot()
            if (!current.state.isActiveAudio ||
                current.isRemoteSession ||
                MediaSessionArbiter.isRemoteVolumeActive()
            ) {
                cleanupAndStopSelf()
            } else {
                ensureHostAttached(controller)
            }
            return START_NOT_STICKY
        }

        if (intent.action == Intent.ACTION_MEDIA_BUTTON) {
            sessionManager.handleMediaButtonIntent(intent)
        }

        val current = sessionManager.currentPlaybackSnapshot()
        val remoteActive = MediaSessionArbiter.isRemoteVolumeActive()
        if (remoteActive || current.isRemoteSession || !current.state.isSessionAlive) {
            cleanupAndStopSelf()
            return START_NOT_STICKY
        }

        val wasAttached = isHostAttached
        ensureHostAttached(controller)
        if (wasAttached) {
            updateServiceLifecycle(
                playback = current,
                notification = sessionManager.buildCurrentNotification(),
                remoteVolumeActive = remoteActive,
            )
        }
        return START_NOT_STICKY
    }

    override fun onBind(intent: Intent?): IBinder? = null

    override fun updateServiceLifecycle(
        playback: PlaybackSnapshot,
        notification: Notification?,
        remoteVolumeActive: Boolean,
    ) {
        if (remoteVolumeActive || playback.isRemoteSession || !playback.state.isSessionAlive) {
            cleanupAndStopSelf()
            return
        }

        if (playback.state.isActiveAudio) {
            acquireLocksForPlayback(playback)
            val notif = notification ?: controllerResolver(applicationContext)
                .sessionManager
                .buildCurrentNotification()
            if (notif != null) {
                promoteToForeground(notif)
            }
        } else {
            // Paused state: release power/wifi locks immediately and allow notification dismissal.
            releaseLocks()
            if (isInForeground) {
                ServiceCompat.stopForeground(this, ServiceCompat.STOP_FOREGROUND_DETACH)
                isInForeground = false
            }
            if (notification != null) {
                try {
                    notificationManager?.notify(MediaNotificationFactory.NOTIFICATION_ID, notification)
                } catch (_: SecurityException) {
                }
            }
        }
    }

    override fun onTaskRemoved(rootIntent: Intent?) {
        Log.i(TAG, "onTaskRemoved -> deterministic playback/lock/notification cleanup")
        controllerResolver(applicationContext).onTaskRemovedOrExit()
        cleanupAndStopSelf()
        super.onTaskRemoved(rootIntent)
    }

    override fun onDestroy() {
        isHostAttached = false
        controllerResolver(applicationContext).detachServiceHost(this)
        unregisterFallbackNoisyReceiver()
        releaseLocks()
        if (isInForeground) {
            ServiceCompat.stopForeground(this, ServiceCompat.STOP_FOREGROUND_REMOVE)
            isInForeground = false
        }
        Log.i(TAG, "MediaPlaybackService destroyed")
        super.onDestroy()
    }

    private fun promoteToForeground(notification: Notification) {
        try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                ServiceCompat.startForeground(
                    this,
                    MediaNotificationFactory.NOTIFICATION_ID,
                    notification,
                    ServiceInfo.FOREGROUND_SERVICE_TYPE_MEDIA_PLAYBACK,
                )
            } else {
                startForeground(MediaNotificationFactory.NOTIFICATION_ID, notification)
            }
            isInForeground = true
        } catch (e: Exception) {
            Log.e(TAG, "startForeground(mediaPlayback) failed: ${e.message}", e)
            isInForeground = false
            releaseLocks()
        }
    }

    private fun ensureHostAttached(controller: MediaPlaybackController) {
        if (isHostAttached) return
        isHostAttached = true
        controller.attachServiceHost(this)
    }

    internal fun cleanupAndStopSelf() {
        // Detach serviceHost synchronously before stopSelfResult so a rapid Remote->Local
        // handoff or Stop->Play starts a fresh foreground command immediately rather than
        // skipping startForegroundPlayback while waiting for async onDestroy().
        isHostAttached = false
        controllerResolver(applicationContext).detachServiceHost(this)
        releaseLocks()
        if (isInForeground) {
            ServiceCompat.stopForeground(this, ServiceCompat.STOP_FOREGROUND_REMOVE)
            isInForeground = false
        }
        try {
            notificationManager?.cancel(MediaNotificationFactory.NOTIFICATION_ID)
        } catch (_: Exception) {
        }
        val sid = latestStartId
        if (sid != null) {
            stopSelfResult(sid)
        } else {
            stopSelf()
        }
    }

    @Suppress("DEPRECATION")
    private fun initLocks() {
        val powerManager = getSystemService(Context.POWER_SERVICE) as? PowerManager
        wakeLock = powerManager?.newWakeLock(PowerManager.PARTIAL_WAKE_LOCK, WAKE_LOCK_TAG)?.apply {
            setReferenceCounted(false)
        }

        val wifiManager = applicationContext.getSystemService(Context.WIFI_SERVICE) as? WifiManager
        wifiLock = wifiManager?.createWifiLock(WifiManager.WIFI_MODE_FULL_HIGH_PERF, WIFI_LOCK_TAG)?.apply {
            setReferenceCounted(false)
        }
    }

    private fun acquireLocksForPlayback(playback: PlaybackSnapshot) {
        try {
            val wl = wakeLock
            if (wl != null && !wl.isHeld) {
                wl.acquire()
            }
        } catch (e: Exception) {
            Log.w(TAG, "Failed to acquire WakeLock: ${e.message}")
        }
        val needsWifiLock = !playback.isLocalFile
        try {
            val wifi = wifiLock
            if (wifi != null) {
                if (needsWifiLock && !wifi.isHeld) {
                    wifi.acquire()
                } else if (!needsWifiLock && wifi.isHeld) {
                    wifi.release()
                }
            }
        } catch (e: Exception) {
            Log.w(TAG, "Failed to update WifiLock: ${e.message}")
        }
    }

    private fun releaseLocks() {
        try {
            val wl = wakeLock
            if (wl != null && wl.isHeld) {
                wl.release()
            }
        } catch (e: Exception) {
            Log.w(TAG, "Failed to release WakeLock: ${e.message}")
        }
        try {
            val wifi = wifiLock
            if (wifi != null && wifi.isHeld) {
                wifi.release()
            }
        } catch (e: Exception) {
            Log.w(TAG, "Failed to release WifiLock: ${e.message}")
        }
    }

    private fun registerFallbackNoisyReceiver() {
        if (fallbackNoisyReceiverRegistered) return
        try {
            val filter = IntentFilter(AudioManager.ACTION_AUDIO_BECOMING_NOISY)
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                registerReceiver(fallbackNoisyReceiver, filter, Context.RECEIVER_NOT_EXPORTED)
            } else {
                ContextCompat.registerReceiver(
                    this,
                    fallbackNoisyReceiver,
                    filter,
                    ContextCompat.RECEIVER_NOT_EXPORTED,
                )
            }
            fallbackNoisyReceiverRegistered = true
        } catch (e: Exception) {
            Log.w(TAG, "Failed to register fallback ACTION_AUDIO_BECOMING_NOISY receiver: ${e.message}")
        }
    }

    private fun unregisterFallbackNoisyReceiver() {
        if (!fallbackNoisyReceiverRegistered) return
        try {
            unregisterReceiver(fallbackNoisyReceiver)
        } catch (_: Exception) {
        } finally {
            fallbackNoisyReceiverRegistered = false
        }
    }
}
