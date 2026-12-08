package android.app;

import android.content.Context;
import android.content.Intent;

public class PendingIntent {
    public static final int FLAG_UPDATE_CURRENT = 1 << 27;
    public static final int FLAG_IMMUTABLE = 1 << 26;

    public static PendingIntent getActivity(Context ctx, int requestCode, Intent intent, int flags) {
        return new PendingIntent();
    }

    public static PendingIntent getBroadcast(Context ctx, int requestCode, Intent intent, int flags) {
        return new PendingIntent();
    }
}
