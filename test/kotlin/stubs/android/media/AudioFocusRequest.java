package android.media;

import android.os.Handler;

public final class AudioFocusRequest {
    public static final class Builder {
        public Builder(int focusGain) {}
        public Builder setAudioAttributes(AudioAttributes attrs) { return this; }
        public Builder setAcceptsDelayedFocusGain(boolean accepts) { return this; }
        public Builder setWillPauseWhenDucked(boolean pause) { return this; }
        public Builder setOnAudioFocusChangeListener(
            AudioManager.OnAudioFocusChangeListener listener,
            Handler handler
        ) { return this; }
        public AudioFocusRequest build() { return new AudioFocusRequest(); }
    }
}
