package android.content;

import android.content.pm.PackageManager;

public abstract class Context {
    public static final String AUDIO_SERVICE = "audio";
    public static final String NOTIFICATION_SERVICE = "notification";
    public static final String POWER_SERVICE = "power";
    public static final String WIFI_SERVICE = "wifi";
    public static final int RECEIVER_NOT_EXPORTED = 4;

    public abstract Context getApplicationContext();
    public abstract Object getSystemService(String name);
    public String getPackageName() { return "um.musify.mu.musify_mu"; }
    public ContentResolver getContentResolver() { return null; }
    public Intent registerReceiver(BroadcastReceiver receiver, IntentFilter filter) { return null; }
    public Intent registerReceiver(BroadcastReceiver receiver, IntentFilter filter, int flags) { return null; }
    public void unregisterReceiver(BroadcastReceiver receiver) {}
    public int checkSelfPermission(String permission) { return PackageManager.PERMISSION_GRANTED; }
    public void startForegroundService(Intent intent) {}
}
