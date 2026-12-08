package android.media;

import android.content.Context;
import android.net.Uri;

public class MediaMetadataRetriever {
    public void setDataSource(Context context, Uri uri) {}
    public void setDataSource(String path) {}
    public byte[] embeddedPicture() { return null; }
    public byte[] getEmbeddedPicture() { return null; }
    public void release() {}
}
