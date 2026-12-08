package android.content;

import java.util.HashMap;
import java.util.Map;

public class Intent {
    public static final String ACTION_MAIN = "android.intent.action.MAIN";
    public static final String ACTION_MEDIA_BUTTON = "android.intent.action.MEDIA_BUTTON";
    public static final String CATEGORY_LAUNCHER = "android.intent.category.LAUNCHER";
    public static final int FLAG_ACTIVITY_SINGLE_TOP = 1 << 29;
    public static final int FLAG_ACTIVITY_CLEAR_TOP = 1 << 26;

    private String action;
    private int flags;
    private final Map<String, Object> extras = new HashMap<>();

    public Intent() {}
    public Intent(String action) { this.action = action; }
    public Intent(Context context, Class<?> cls) {}

    public String getAction() { return action; }
    public Intent setAction(String action) { this.action = action; return this; }
    public Intent addCategory(String category) { return this; }
    public int getFlags() { return flags; }
    public Intent setFlags(int flags) { this.flags = flags; return this; }
    public Intent setPackage(String packageName) { return this; }
    public Intent putExtra(String name, boolean value) { extras.put(name, value); return this; }
    public boolean getBooleanExtra(String name, boolean defaultValue) {
        Object val = extras.get(name);
        return val instanceof Boolean ? (Boolean) val : defaultValue;
    }
}
