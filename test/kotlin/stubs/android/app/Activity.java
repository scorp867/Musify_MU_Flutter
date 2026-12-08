package android.app;

import android.content.Context;
import android.content.pm.PackageManager;

public class Activity extends Context {
    private final Context appContext;
    public Activity(Context appContext) { this.appContext = appContext; }
    public Activity() { this.appContext = null; }
    @Override public Context getApplicationContext() { return appContext != null ? appContext : this; }
    @Override public Object getSystemService(String name) { return appContext != null ? appContext.getSystemService(name) : null; }
    public boolean isFinishing() { return false; }
    public boolean isDestroyed() { return false; }
    public void runOnUiThread(Runnable r) { r.run(); }
}
