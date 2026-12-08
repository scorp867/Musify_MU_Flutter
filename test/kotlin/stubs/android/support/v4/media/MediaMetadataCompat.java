package android.support.v4.media;

import android.graphics.Bitmap;

public class MediaMetadataCompat {
    public static final String METADATA_KEY_MEDIA_ID = "media_id";
    public static final String METADATA_KEY_TITLE = "title";
    public static final String METADATA_KEY_DISPLAY_TITLE = "display_title";
    public static final String METADATA_KEY_ARTIST = "artist";
    public static final String METADATA_KEY_ALBUM = "album";
    public static final String METADATA_KEY_ALBUM_ARTIST = "album_artist";
    public static final String METADATA_KEY_DURATION = "duration";
    public static final String METADATA_KEY_ART_URI = "art_uri";
    public static final String METADATA_KEY_ALBUM_ART_URI = "album_art_uri";
    public static final String METADATA_KEY_ART = "art";
    public static final String METADATA_KEY_ALBUM_ART = "album_art";

    public static class Builder {
        public Builder putString(String key, String value) { return this; }
        public Builder putLong(String key, long value) { return this; }
        public Builder putBitmap(String key, Bitmap value) { return this; }
        public MediaMetadataCompat build() { return new MediaMetadataCompat(); }
    }
}
