package android.util;

import java.util.LinkedHashMap;
import java.util.Map;

public class LruCache<K, V> {
    private final Map<K, V> map = new LinkedHashMap<>();
    public LruCache(int maxSize) {}
    protected int sizeOf(K key, V value) { return 1; }
    public V get(K key) { return map.get(key); }
    public V put(K key, V value) { return map.put(key, value); }
    public void evictAll() { map.clear(); }
}
