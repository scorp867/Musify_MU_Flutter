package android.net.wifi;

public class WifiManager {
    public static final int WIFI_MODE_FULL_HIGH_PERF = 3;

    public static class WifiLock {
        private boolean held = false;
        public void setReferenceCounted(boolean value) {}
        public boolean isHeld() { return held; }
        public void acquire() { held = true; }
        public void release() { held = false; }
    }

    public WifiLock createWifiLock(int lockType, String tag) {
        return new WifiLock();
    }
}
