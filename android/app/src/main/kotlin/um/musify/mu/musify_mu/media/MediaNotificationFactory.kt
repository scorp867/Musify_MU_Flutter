package um.musify.mu.musify_mu.media

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.Context
import android.content.Intent
import android.graphics.Bitmap
import android.support.v4.media.session.MediaSessionCompat
import androidx.core.app.NotificationCompat
import androidx.media.app.NotificationCompat.MediaStyle
import um.musify.mu.musify_mu.MainActivity
import um.musify.mu.musify_mu.R

/**
 * Builds Android O+ `NotificationChannel` and [MediaStyle] notifications linked to
 * [LocalMediaSessionManager]'s [MediaSessionCompat.Token].
 *
 * Uses targeted package-scoped broadcast [PendingIntent]s for transport actions so
 * tapping Play/Pause/Skip/Stop/Dismiss on a paused & detached notification never
 * triggers Android 12+/14+ `ForegroundServiceStartNotAllowedException`.
 */
class MediaNotificationFactory(context: Context) {

    companion object {
        const val CHANNEL_ID = "musify_playback"
        const val CHANNEL_NAME = "Media Playback"
        const val NOTIFICATION_ID = 4201

        const val ACTION_PLAY = "um.musify.mu.media.ACTION_PLAY"
        const val ACTION_PAUSE = "um.musify.mu.media.ACTION_PAUSE"
        const val ACTION_NEXT = "um.musify.mu.media.ACTION_NEXT"
        const val ACTION_PREVIOUS = "um.musify.mu.media.ACTION_PREVIOUS"
        const val ACTION_STOP = "um.musify.mu.media.ACTION_STOP"
        const val ACTION_DISMISS = "um.musify.mu.media.ACTION_DISMISS"

        private const val REQUEST_CODE_CONTENT = 4100
        private const val REQUEST_CODE_PREVIOUS = 4101
        private const val REQUEST_CODE_PLAY_PAUSE = 4102
        private const val REQUEST_CODE_NEXT = 4103
        private const val REQUEST_CODE_STOP = 4104
        private const val REQUEST_CODE_DISMISS = 4105
    }

    private val appContext: Context = context.applicationContext
    private val notificationManager: NotificationManager? =
        appContext.getSystemService(Context.NOTIFICATION_SERVICE) as? NotificationManager

    @Volatile
    private var channelCreated = false

    fun ensureNotificationChannel() {
        if (channelCreated) return
        val manager = notificationManager ?: return
        val channel = NotificationChannel(
            CHANNEL_ID,
            CHANNEL_NAME,
            NotificationManager.IMPORTANCE_LOW,
        ).apply {
            description = "Active audio playback controls"
            setShowBadge(false)
            enableLights(false)
            enableVibration(false)
            setSound(null, null)
            lockscreenVisibility = Notification.VISIBILITY_PUBLIC
        }
        manager.createNotificationChannel(channel)
        channelCreated = true
    }

    fun buildNotification(
        sessionToken: MediaSessionCompat.Token,
        playback: PlaybackSnapshot,
        metadata: TrackMetadataSnapshot,
        artworkBitmap: Bitmap?,
    ): Notification {
        ensureNotificationChannel()

        val safeMetadata = MediaMetadataSanitizer.sanitize(metadata)
        val safeBitmap = if (safeMetadata.isVaultMasked) {
            null
        } else {
            artworkBitmap?.takeUnless { it.isRecycled }
        }

        val title = safeMetadata.title.ifEmpty { "Musify MU" }
        val artist = safeMetadata.artist
        val album = safeMetadata.album

        val builder = NotificationCompat.Builder(appContext, CHANNEL_ID)
            .setSmallIcon(R.drawable.ic_notification_music)
            .setContentTitle(title)
            .setContentText(artist)
            .setSubText(album.takeIf { it.isNotEmpty() })
            .setLargeIcon(safeBitmap)
            .setContentIntent(createContentPendingIntent())
            .setDeleteIntent(createActionPendingIntent(ACTION_DISMISS, REQUEST_CODE_DISMISS))
            .setVisibility(NotificationCompat.VISIBILITY_PUBLIC)
            .setCategory(NotificationCompat.CATEGORY_TRANSPORT)
            .setPriority(NotificationCompat.PRIORITY_LOW)
            .setOnlyAlertOnce(true)
            .setShowWhen(false)
            .setSilent(true)
            .setOngoing(playback.state.isActiveAudio)
            .setAutoCancel(false)

        val compactIndices = ArrayList<Int>(3)
        var actionIndex = 0

        if (playback.canSkipPrevious) {
            builder.addAction(
                NotificationCompat.Action.Builder(
                    android.R.drawable.ic_media_previous,
                    "Previous",
                    createActionPendingIntent(ACTION_PREVIOUS, REQUEST_CODE_PREVIOUS),
                ).build(),
            )
            compactIndices.add(actionIndex++)
        }

        val isPlayingOrBuffering = playback.state.isActiveAudio
        if (isPlayingOrBuffering) {
            builder.addAction(
                NotificationCompat.Action.Builder(
                    android.R.drawable.ic_media_pause,
                    "Pause",
                    createActionPendingIntent(ACTION_PAUSE, REQUEST_CODE_PLAY_PAUSE),
                ).build(),
            )
        } else {
            builder.addAction(
                NotificationCompat.Action.Builder(
                    android.R.drawable.ic_media_play,
                    "Play",
                    createActionPendingIntent(ACTION_PLAY, REQUEST_CODE_PLAY_PAUSE),
                ).build(),
            )
        }
        compactIndices.add(actionIndex++)

        if (playback.canSkipNext) {
            builder.addAction(
                NotificationCompat.Action.Builder(
                    android.R.drawable.ic_media_next,
                    "Next",
                    createActionPendingIntent(ACTION_NEXT, REQUEST_CODE_NEXT),
                ).build(),
            )
            compactIndices.add(actionIndex++)
        }

        val stopPendingIntent = createActionPendingIntent(ACTION_STOP, REQUEST_CODE_STOP)
        val style = MediaStyle()
            .setMediaSession(sessionToken)
            .setShowActionsInCompactView(*compactIndices.toIntArray())
            .setShowCancelButton(true)
            .setCancelButtonIntent(stopPendingIntent)

        builder.setStyle(style)
        return builder.build()
    }

    fun buildMinimalForegroundPlaceholder(sessionToken: MediaSessionCompat.Token): Notification {
        ensureNotificationChannel()
        val stopPendingIntent = createActionPendingIntent(ACTION_STOP, REQUEST_CODE_STOP)
        return NotificationCompat.Builder(appContext, CHANNEL_ID)
            .setSmallIcon(R.drawable.ic_notification_music)
            .setContentTitle("Musify MU")
            .setContentText("Preparing playback")
            .setContentIntent(createContentPendingIntent())
            .setVisibility(NotificationCompat.VISIBILITY_PUBLIC)
            .setCategory(NotificationCompat.CATEGORY_TRANSPORT)
            .setPriority(NotificationCompat.PRIORITY_LOW)
            .setOnlyAlertOnce(true)
            .setShowWhen(false)
            .setSilent(true)
            .setOngoing(true)
            .setStyle(
                MediaStyle()
                    .setMediaSession(sessionToken)
                    .setShowCancelButton(true)
                    .setCancelButtonIntent(stopPendingIntent),
            )
            .build()
    }

    fun notify(notification: Notification) {
        try {
            notificationManager?.notify(NOTIFICATION_ID, notification)
        } catch (_: SecurityException) {
            // POST_NOTIFICATIONS denied on Android 13+; MediaSession still updates system media controls.
        }
    }

    fun cancelNotification() {
        try {
            notificationManager?.cancel(NOTIFICATION_ID)
        } catch (_: Exception) {
        }
    }

    private fun createContentPendingIntent(): PendingIntent {
        val launchIntent = Intent(appContext, MainActivity::class.java).apply {
            action = Intent.ACTION_MAIN
            addCategory(Intent.CATEGORY_LAUNCHER)
            flags = Intent.FLAG_ACTIVITY_SINGLE_TOP or Intent.FLAG_ACTIVITY_CLEAR_TOP
        }
        return PendingIntent.getActivity(
            appContext,
            REQUEST_CODE_CONTENT,
            launchIntent,
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
        )
    }

    private fun createActionPendingIntent(action: String, requestCode: Int): PendingIntent {
        val intent = Intent(action).apply {
            setPackage(appContext.packageName)
        }
        return PendingIntent.getBroadcast(
            appContext,
            requestCode,
            intent,
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
        )
    }
}
