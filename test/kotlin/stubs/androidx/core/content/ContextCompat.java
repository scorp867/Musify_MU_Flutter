package androidx.core.content;

import android.content.BroadcastReceiver;
import android.content.Context;
import android.content.Intent;
import android.content.IntentFilter;
import android.content.pm.PackageManager;

public final class ContextCompat {
    public static final int RECEIVER_NOT_EXPORTED = 4;

    public static int checkSelfPermission(Context context, String permission) {
        return PackageManager.PERMISSION_GRANTED;
    }

    public static Intent registerReceiver(
        Context context,
        BroadcastReceiver receiver,
        IntentFilter filter,
        int flags
    ) {
        return null;
    }

    public static void startForegroundService(Context context, Intent intent) {
        context.startForegroundService(intent);
    }
}
