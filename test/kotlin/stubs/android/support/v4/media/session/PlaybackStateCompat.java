package android.support.v4.media.session;

public class PlaybackStateCompat {
    public static final int STATE_STOPPED = 1;
    public static final int STATE_PAUSED = 2;
    public static final int STATE_PLAYING = 3;
    public static final int STATE_BUFFERING = 6;
    public static final long PLAYBACK_POSITION_UNKNOWN = -1L;

    public static final long ACTION_STOP = 1L;
    public static final long ACTION_PAUSE = 2L;
    public static final long ACTION_PLAY = 4L;
    public static final long ACTION_SKIP_TO_PREVIOUS = 16L;
    public static final long ACTION_SKIP_TO_NEXT = 32L;
    public static final long ACTION_SEEK_TO = 256L;
    public static final long ACTION_PLAY_PAUSE = 512L;

    public static class Builder {
        public Builder setActions(long capabilities) { return this; }
        public Builder setState(int state, long position, float playbackSpeed, long updateTime) { return this; }
        public PlaybackStateCompat build() { return new PlaybackStateCompat(); }
    }
}
