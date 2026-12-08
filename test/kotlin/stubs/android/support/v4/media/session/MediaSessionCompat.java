package android.support.v4.media.session;

import android.app.PendingIntent;
import android.content.ComponentName;
import android.content.Context;
import android.content.Intent;
import android.os.Handler;
import android.support.v4.media.MediaMetadataCompat;

public class MediaSessionCompat {
    public static class Token {}
    public static abstract class Callback {
        public void onPlay() {}
        public void onPause() {}
        public void onSkipToNext() {}
        public void onSkipToPrevious() {}
        public void onSeekTo(long pos) {}
        public void onStop() {}
        public boolean onMediaButtonEvent(Intent mediaButtonEvent) { return false; }
    }

    private boolean active = false;
    private final Token token = new Token();

    public MediaSessionCompat(Context ctx, String tag, ComponentName mbrComponent, PendingIntent mbrIntent) {}
    public Token getSessionToken() { return token; }
    public boolean isActive() { return active; }
    public void setActive(boolean active) { this.active = active; }
    public void setPlaybackToLocal(int stream) {}
    public void setCallback(Callback callback, Handler handler) {}
    public void setCallback(Callback callback) {}
    public void setPlaybackState(PlaybackStateCompat state) {}
    public void setMetadata(MediaMetadataCompat metadata) {}
    public void release() {}
}
