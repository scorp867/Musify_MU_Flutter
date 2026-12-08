package android.os;

public class PowerManager {
    public static final int PARTIAL_WAKE_LOCK = 1;

    public static class WakeLock {
        private boolean held = false;
        public void setReferenceCounted(boolean value) {}
        public boolean isHeld() { return held; }
        public void acquire() { held = true; }
        public void release() { held = false; }
    }

    public WakeLock newWakeLock(int levelAndFlags, String tag) {
        return new WakeLock();
    }
}
