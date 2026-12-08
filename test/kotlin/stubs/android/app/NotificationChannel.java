package android.app;

import android.net.Uri;

public class NotificationChannel {
    private String description;
    private int lockscreenVisibility;
    public NotificationChannel(String id, CharSequence name, int importance) {}
    public String getDescription() { return description; }
    public void setDescription(String description) { this.description = description; }
    public void setShowBadge(boolean showBadge) {}
    public void enableLights(boolean lights) {}
    public void enableVibration(boolean vibration) {}
    public void setSound(Uri sound, Object audioAttributes) {}
    public int getLockscreenVisibility() { return lockscreenVisibility; }
    public void setLockscreenVisibility(int lockscreenVisibility) { this.lockscreenVisibility = lockscreenVisibility; }
}
