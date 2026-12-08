package android.graphics;

public class Bitmap {
    public enum Config { ARGB_8888 }
    private final int w;
    private final int h;
    public Bitmap() { this(64, 64); }
    public Bitmap(int w, int h) { this.w = w; this.h = h; }
    public int getWidth() { return w; }
    public int getHeight() { return h; }
    public int getAllocationByteCount() { return w * h * 4; }
    public boolean isRecycled() { return false; }
    public void recycle() {}
    public static Bitmap createScaledBitmap(Bitmap src, int dstWidth, int dstHeight, boolean filter) {
        return new Bitmap(dstWidth, dstHeight);
    }
}
