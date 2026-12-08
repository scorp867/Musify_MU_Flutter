package androidx.core.app;

import android.app.Notification;
import android.app.PendingIntent;
import android.content.Context;
import android.graphics.Bitmap;

public final class NotificationCompat {
    public static final int VISIBILITY_PUBLIC = 1;
    public static final String CATEGORY_TRANSPORT = "transport";
    public static final int PRIORITY_LOW = -1;

    public static abstract class Style {}

    public static class Action {
        public static class Builder {
            public Builder(int icon, CharSequence title, PendingIntent intent) {}
            public Action build() { return new Action(); }
        }
    }

    public static class Builder {
        public Builder(Context context, String channelId) {}
        public Builder setSmallIcon(int icon) { return this; }
        public Builder setContentTitle(CharSequence title) { return this; }
        public Builder setContentText(CharSequence text) { return this; }
        public Builder setSubText(CharSequence text) { return this; }
        public Builder setLargeIcon(Bitmap icon) { return this; }
        public Builder setContentIntent(PendingIntent intent) { return this; }
        public Builder setDeleteIntent(PendingIntent intent) { return this; }
        public Builder setVisibility(int visibility) { return this; }
        public Builder setCategory(String category) { return this; }
        public Builder setPriority(int pri) { return this; }
        public Builder setOnlyAlertOnce(boolean onlyAlertOnce) { return this; }
        public Builder setShowWhen(boolean show) { return this; }
        public Builder setSilent(boolean silent) { return this; }
        public Builder setOngoing(boolean ongoing) { return this; }
        public Builder setAutoCancel(boolean autoCancel) { return this; }
        public Builder addAction(Action action) { return this; }
        public Builder setStyle(Style style) { return this; }
        public Notification build() { return new Notification(); }
    }
}
