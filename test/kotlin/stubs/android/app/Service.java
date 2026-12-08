package android.app;

import android.content.Context;
import android.content.Intent;
import android.os.IBinder;

public abstract class Service extends Context {
    public static final int START_NOT_STICKY = 2;

    private Context baseContext;

    public void attachTestBaseContext(Context ctx) {
        this.baseContext = ctx;
    }

    @Override
    public Context getApplicationContext() {
        return baseContext != null ? baseContext.getApplicationContext() : this;
    }

    @Override
    public Object getSystemService(String name) {
        return baseContext != null ? baseContext.getSystemService(name) : null;
    }

    @Override
    public String getPackageName() {
        return baseContext != null ? baseContext.getPackageName() : "um.musify.mu.musify_mu";
    }

    public void onCreate() {}
    public int onStartCommand(Intent intent, int flags, int startId) { return START_NOT_STICKY; }
    public IBinder onBind(Intent intent) { return null; }
    public void onTaskRemoved(Intent rootIntent) {}
    public void onDestroy() {}
    public void startForeground(int id, Notification notification) {}
    public void stopSelf() {}
    public boolean stopSelfResult(int startId) { return true; }
}
