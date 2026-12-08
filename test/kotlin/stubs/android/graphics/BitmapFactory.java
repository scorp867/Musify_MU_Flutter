package android.graphics;

public class BitmapFactory {
    public static class Options {
        public boolean inJustDecodeBounds = false;
        public int outWidth = 0;
        public int outHeight = 0;
        public int inSampleSize = 1;
        public Bitmap.Config inPreferredConfig = Bitmap.Config.ARGB_8888;
    }

    public static Bitmap decodeByteArray(byte[] data, int offset, int length, Options opts) {
        if (opts != null && opts.inJustDecodeBounds) {
            opts.outWidth = 0;
            opts.outHeight = 0;
            return null;
        }
        return null;
    }
}
