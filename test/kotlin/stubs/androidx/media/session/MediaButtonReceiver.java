package androidx.media.session;

import android.app.PendingIntent;
import android.content.Context;
import android.content.Intent;
import android.support.v4.media.session.MediaSessionCompat;

public class MediaButtonReceiver {
    public static PendingIntent buildMediaButtonPendingIntent(Context context, long action) {
        return new PendingIntent();
    }

    public static Object handleIntent(MediaSessionCompat mediaSessionCompat, Intent intent) {
        return null;
    }
}
