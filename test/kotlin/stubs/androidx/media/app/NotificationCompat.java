package androidx.media.app;

import android.app.PendingIntent;
import android.support.v4.media.session.MediaSessionCompat;

public final class NotificationCompat {
    public static class MediaStyle extends androidx.core.app.NotificationCompat.Style {
        public MediaStyle setMediaSession(MediaSessionCompat.Token token) { return this; }
        public MediaStyle setShowActionsInCompactView(int... actions) { return this; }
        public MediaStyle setShowCancelButton(boolean show) { return this; }
        public MediaStyle setCancelButtonIntent(PendingIntent pendingIntent) { return this; }
    }
}
