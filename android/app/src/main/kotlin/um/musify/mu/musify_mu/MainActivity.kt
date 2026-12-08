package um.musify.mu.musify_mu

import android.content.res.Configuration
import android.database.ContentObserver
import android.net.Uri
import android.os.Handler
import android.os.Looper
import android.provider.MediaStore
import android.webkit.CookieManager
import android.webkit.WebStorage
import io.flutter.embedding.android.FlutterFragmentActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodChannel
import io.flutter.plugins.webviewflutter.WebViewFlutterAndroidExternalApi
import um.musify.mu.musify_mu.betamax.BetamaxOrientationBridge
import um.musify.mu.musify_mu.betamax.BetamaxPipBridge
import um.musify.mu.musify_mu.betamax.BetamaxPlatformChannel
import um.musify.mu.musify_mu.connect.AudioRouteMonitor
import um.musify.mu.musify_mu.connect.ConnectNsdDiscovery
import um.musify.mu.musify_mu.connect.DeviceEnvironmentBridge
import um.musify.mu.musify_mu.connect.SystemVolumeBridge
import um.musify.mu.musify_mu.media.MediaSessionPlatformBridge
import um.musify.mu.musify_mu.vault.VaultHardwareKeyStoreBridge
import java.util.concurrent.Executors
import java.util.concurrent.atomic.AtomicBoolean

class MainActivity : FlutterFragmentActivity() {
    private var vaultBridge: VaultHardwareKeyStoreBridge? = null
    private var deviceEnvironmentBridge: DeviceEnvironmentBridge? = null
    private var audioRouteMonitor: AudioRouteMonitor? = null
    private var systemVolumeBridge: SystemVolumeBridge? = null
    private var connectNsdDiscovery: ConnectNsdDiscovery? = null
    private var betamaxPlatformChannel: BetamaxPlatformChannel? = null
    private var betamaxPipBridge: BetamaxPipBridge? = null
    private var betamaxOrientationBridge: BetamaxOrientationBridge? = null
    private var mediaSessionBridge: MediaSessionPlatformBridge? = null

    private var cookieChannel: MethodChannel? = null
    private var screenPrivacyChannel: MethodChannel? = null
    private var localArtworkChannel: MethodChannel? = null
    private val artworkExecutor = Executors.newFixedThreadPool(2)
    private val artworkCacheLock = Any()
    private val artworkInFlight = mutableMapOf<String, MutableList<MethodChannel.Result>>()
    private val artworkCache = object : android.util.LruCache<String, ByteArray>(8 * 1024 * 1024) {
        override fun sizeOf(key: String, value: ByteArray): Int = value.size.coerceAtLeast(1)
    }

    companion object {
        init {
            try {
                System.loadLibrary("musify_audio")
                android.util.Log.i("MainActivity", "Successfully loaded libmusify_audio.so via System.loadLibrary")
            } catch (e: UnsatisfiedLinkError) {
                android.util.Log.e("MainActivity", "Failed to load libmusify_audio.so", e)
            }
        }
    }

    private val OBSERVER_CHANNEL = "musify_mu/mediastore_observer"
    private val COOKIE_CHANNEL = "com.musify.mu/cookies"
    private val SCREEN_PRIVACY_CHANNEL = "um.musify.mu/screen_privacy"
    private val LOCAL_ARTWORK_CHANNEL = "um.musify.mu/local_artwork"

    private var eventSink: EventChannel.EventSink? = null
    private var observer: ContentObserver? = null

    override fun onCreate(savedInstanceState: android.os.Bundle?) {
        super.onCreate(savedInstanceState)
        androidx.core.view.WindowCompat.setDecorFitsSystemWindows(window, false)
        window.statusBarColor = android.graphics.Color.TRANSPARENT
        window.navigationBarColor = android.graphics.Color.TRANSPARENT
        if (android.os.Build.VERSION.SDK_INT >= android.os.Build.VERSION_CODES.Q) {
            window.isNavigationBarContrastEnforced = false
            window.isStatusBarContrastEnforced = false
        }
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        try {
            System.loadLibrary("musify_audio")
        } catch (e: Throwable) {
            android.util.Log.w("MainActivity", "System.loadLibrary(musify_audio) check in configureFlutterEngine: ${e.message}")
        }
        super.configureFlutterEngine(flutterEngine)

        val messenger = flutterEngine.dartExecutor.binaryMessenger

        // Register Vault Hardware KeyStore Bridge
        vaultBridge?.detach()
        val bridge = VaultHardwareKeyStoreBridge(this)
        bridge.register(messenger)
        vaultBridge = bridge

        // Register Spotify Connect Platform Bridges
        detachConnectBridges()

        val envBridge = DeviceEnvironmentBridge(applicationContext)
        envBridge.register(messenger)
        deviceEnvironmentBridge = envBridge

        val routeMonitor = AudioRouteMonitor(applicationContext)
        routeMonitor.register(messenger)
        audioRouteMonitor = routeMonitor

        val volumeBridge = SystemVolumeBridge(applicationContext)
        volumeBridge.register(messenger)
        systemVolumeBridge = volumeBridge

        val nsdBridge = ConnectNsdDiscovery(applicationContext)
        nsdBridge.register(messenger)
        connectNsdDiscovery = nsdBridge

        // Register Betamax Media3 Video, PiP & Orientation Platform Bridges
        detachBetamaxBridges()

        val videoChannel = BetamaxPlatformChannel(this, flutterEngine.renderer)
        videoChannel.register(messenger)
        betamaxPlatformChannel = videoChannel

        val pipBridge = BetamaxPipBridge(this)
        pipBridge.register(messenger)
        betamaxPipBridge = pipBridge

        val orientationBridge = BetamaxOrientationBridge(this)
        orientationBridge.register(messenger)
        betamaxOrientationBridge = orientationBridge

        // Register Android OS MediaSession, MediaPlaybackService & AudioFocus Bridge
        mediaSessionBridge?.detach()
        val osMediaBridge = MediaSessionPlatformBridge(this)
        osMediaBridge.register(messenger)
        mediaSessionBridge = osMediaBridge

        // Cookie method channel - reads HttpOnly cookies, clears WebView sessions,
        // and configures native WebView cookie/viewport/window settings for Spotify login.
        cookieChannel?.setMethodCallHandler(null)
        val cookiesChannel = MethodChannel(messenger, COOKIE_CHANNEL)
        cookiesChannel.setMethodCallHandler { call, result ->
            when (call.method) {
                "getCookies" -> {
                    val url = call.arguments as? String
                    if (url != null) {
                        try {
                            val cookieManager = CookieManager.getInstance()
                            cookieManager.setAcceptCookie(true)
                            val cookies = cookieManager.getCookie(url)
                            result.success(cookies)
                        } catch (e: Exception) {
                            result.error("COOKIE_ERROR", e.message, null)
                        }
                    } else {
                        result.error("INVALID_URL", "URL argument is required", null)
                    }
                }
                "clearWebSession" -> clearWebSessionOnUiThread(result)
                "configureLoginWebView" -> {
                    val rawWebViewId = call.argument<Number>("webViewId")
                    if (rawWebViewId != null) {
                        configureLoginWebViewOnUiThread(
                            flutterEngine,
                            rawWebViewId.toLong(),
                            result
                        )
                    } else {
                        result.error("INVALID_WEBVIEW_ID", "webViewId argument is required", null)
                    }
                }
                else -> result.notImplemented()
            }
        }
        cookieChannel = cookiesChannel

        // Register Screen Privacy Method Channel
        val privacyChannel = MethodChannel(messenger, SCREEN_PRIVACY_CHANNEL)
        privacyChannel.setMethodCallHandler { call, result ->
            when (call.method) {
                "enableSecureFlag" -> setWindowSecureFlag(true, result)
                "disableSecureFlag" -> setWindowSecureFlag(false, result)
                "setSecureFlag" -> {
                    val enabled = call.argument<Boolean>("enabled")
                    if (enabled != null) {
                        setWindowSecureFlag(enabled, result)
                    } else {
                        result.error("INVALID_ARGUMENT", "Missing 'enabled' parameter in setSecureFlag", null)
                    }
                }
                "isSecureFlagEngaged" -> {
                    runOnUiThread {
                        try {
                            if (isFinishing || isDestroyed) {
                                result.error("ACTIVITY_DESTROYED", "Cannot inspect window on finishing/destroyed Activity", null)
                                return@runOnUiThread
                            }
                            val win = window
                            if (win == null) {
                                result.error("WINDOW_NULL", "Window reference is null", null)
                                return@runOnUiThread
                            }
                            val flags = win.attributes.flags
                            val isSecure = (flags and android.view.WindowManager.LayoutParams.FLAG_SECURE) != 0
                            result.success(isSecure)
                        } catch (e: Exception) {
                            result.error("QUERY_ERROR", "Failed to query FLAG_SECURE: ${e.message}", null)
                        }
                    }
                }
                else -> result.notImplemented()
            }
        }
        screenPrivacyChannel = privacyChannel

        val artworkChannel = MethodChannel(messenger, LOCAL_ARTWORK_CHANNEL)
        artworkChannel.setMethodCallHandler { call, result ->
            when (call.method) {
                "extractEmbeddedArtwork" -> {
                    val rawPath = call.argument<String>("filePath")?.trim()
                    if (rawPath.isNullOrEmpty()) {
                        result.error("INVALID_ARGUMENT", "Missing 'filePath' parameter", null)
                        return@setMethodCallHandler
                    }
                    val rawMaxDim = call.argument<Int>("maxDimension")
                    val maxDimension = (if (rawMaxDim != null) rawMaxDim else 720).coerceIn(64, 1024)
                    val resolvedPath = if (rawPath.startsWith("file://")) {
                        val parsedPath = Uri.parse(rawPath).path
                        if (parsedPath != null) parsedPath else rawPath.removePrefix("file://")
                    } else {
                        rawPath
                    }
                    val cacheKey = "$resolvedPath#$maxDimension"
                    val cachedBytes: ByteArray?
                    val isLeader: Boolean
                    synchronized(artworkCacheLock) {
                        cachedBytes = artworkCache.get(cacheKey)
                        if (cachedBytes != null) {
                            isLeader = false
                        } else {
                            val existingWaiters = artworkInFlight[cacheKey]
                            if (existingWaiters != null) {
                                existingWaiters.add(result)
                                isLeader = false
                            } else {
                                artworkInFlight[cacheKey] = mutableListOf(result)
                                isLeader = true
                            }
                        }
                    }
                    if (cachedBytes != null) {
                        result.success(cachedBytes)
                        return@setMethodCallHandler
                    }
                    if (!isLeader) {
                        return@setMethodCallHandler
                    }
                    try {
                        artworkExecutor.submit {
                            val retriever = android.media.MediaMetadataRetriever()
                            val mainHandler = Handler(Looper.getMainLooper())
                            var outBytes: ByteArray? = null
                            var errorMessage: String? = null
                            try {
                                val file = java.io.File(resolvedPath)
                                if (file.exists() && file.isFile) {
                                    retriever.setDataSource(resolvedPath)
                                    val rawPicture = retriever.embeddedPicture
                                    if (rawPicture != null && rawPicture.isNotEmpty()) {
                                        val processed = downsampleArtwork(rawPicture, maxDimension)
                                        synchronized(artworkCacheLock) {
                                            artworkCache.put(cacheKey, processed)
                                        }
                                        outBytes = processed
                                    }
                                }
                            } catch (e: Exception) {
                                android.util.Log.w("MainActivity", "Failed to extract embedded artwork for $resolvedPath: ${e.message}")
                                errorMessage = if (e.message != null) e.message else "Artwork extraction error"
                            } finally {
                                try {
                                    retriever.release()
                                } catch (e: Exception) {
                                    android.util.Log.w("MainActivity", "MediaMetadataRetriever.release error: ${e.message}")
                                }
                            }
                            val waiters: List<MethodChannel.Result> = synchronized(artworkCacheLock) {
                                val removed = artworkInFlight.remove(cacheKey)
                                if (removed != null) removed.toList() else emptyList()
                            }
                            mainHandler.post {
                                for (waiter in waiters) {
                                    if (errorMessage != null) {
                                        waiter.error("ARTWORK_EXTRACT_ERROR", errorMessage, null)
                                    } else {
                                        waiter.success(outBytes)
                                    }
                                }
                            }
                        }
                    } catch (e: java.util.concurrent.RejectedExecutionException) {
                        val waiters: List<MethodChannel.Result> = synchronized(artworkCacheLock) {
                            val removed = artworkInFlight.remove(cacheKey)
                            if (removed != null) removed.toList() else emptyList()
                        }
                        for (waiter in waiters) {
                            waiter.success(null)
                        }
                    }
                }
                else -> result.notImplemented()
            }
        }
        localArtworkChannel = artworkChannel

        EventChannel(messenger, OBSERVER_CHANNEL).setStreamHandler(
            object : EventChannel.StreamHandler {
                override fun onListen(arguments: Any?, events: EventChannel.EventSink?) {
                    eventSink = events
                    registerObserver()
                }

                override fun onCancel(arguments: Any?) {
                    eventSink = null
                    unregisterObserver()
                }
            }
        )
    }

    override fun cleanUpFlutterEngine(flutterEngine: FlutterEngine) {
        mediaSessionBridge?.detach(shutdownPlayback = !isChangingConfigurations && isFinishing)
        mediaSessionBridge = null
        detachBetamaxBridges()
        detachConnectBridges()
        vaultBridge?.detach()
        vaultBridge = null
        cookieChannel?.setMethodCallHandler(null)
        cookieChannel = null
        screenPrivacyChannel?.setMethodCallHandler(null)
        screenPrivacyChannel = null
        localArtworkChannel?.setMethodCallHandler(null)
        localArtworkChannel = null
        unregisterObserver()
        super.cleanUpFlutterEngine(flutterEngine)
    }

    override fun onPictureInPictureModeChanged(
        isInPictureInPictureMode: Boolean,
        newConfig: Configuration
    ) {
        super.onPictureInPictureModeChanged(isInPictureInPictureMode, newConfig)
        betamaxPipBridge?.onPictureInPictureModeChanged(isInPictureInPictureMode)
    }

    override fun onUserLeaveHint() {
        super.onUserLeaveHint()
        betamaxPipBridge?.onUserLeaveHint()
    }

    override fun onRequestPermissionsResult(
        requestCode: Int,
        permissions: Array<out String>,
        grantResults: IntArray
    ) {
        if (mediaSessionBridge?.onRequestPermissionsResult(requestCode, permissions, grantResults) == true) {
            return
        }
        super.onRequestPermissionsResult(requestCode, permissions, grantResults)
    }

    @Suppress("DEPRECATION")
    private fun configureLoginWebViewOnUiThread(
        flutterEngine: FlutterEngine,
        webViewId: Long,
        result: MethodChannel.Result
    ) {
        runOnUiThread {
            try {
                val cookieManager = CookieManager.getInstance()
                cookieManager.setAcceptCookie(true)
                val webView = WebViewFlutterAndroidExternalApi.getWebView(flutterEngine, webViewId)
                if (webView == null) {
                    result.success(false)
                    return@runOnUiThread
                }
                cookieManager.setAcceptThirdPartyCookies(webView, true)
                webView.settings.apply {
                    domStorageEnabled = true
                    useWideViewPort = true
                    loadWithOverviewMode = true
                    // webview_flutter_android sets supportMultipleWindows=true without
                    // implementing onCreateWindow, which silently drops challenge/auth
                    // window.open navigations. Keeping single-window routing ensures
                    // challenges always render inside the visible WebView.
                    setSupportMultipleWindows(false)
                }
                result.success(true)
            } catch (e: Exception) {
                android.util.Log.e(
                    "MainActivity",
                    "Failed to configure login WebView: ${e.message}",
                    e
                )
                result.error(
                    "CONFIGURE_WEBVIEW_ERROR",
                    if (e.message != null) e.message else "Failed to configure login WebView",
                    null
                )
            }
        }
    }

    private fun clearWebSessionOnUiThread(result: MethodChannel.Result) {
        val replied = AtomicBoolean(false)
        val mainHandler = Handler(Looper.getMainLooper())
        runOnUiThread {
            try {
                val cookieManager = CookieManager.getInstance()
                cookieManager.setAcceptCookie(true)
                cookieManager.removeAllCookies { _ ->
                    val finalizeClear = Runnable {
                        if (!replied.compareAndSet(false, true)) {
                            return@Runnable
                        }
                        try {
                            cookieManager.flush()
                            WebStorage.getInstance().deleteAllData()
                            result.success(true)
                        } catch (e: Exception) {
                            android.util.Log.e(
                                "MainActivity",
                                "Failed to finalize clearWebSession: ${e.message}",
                                e
                            )
                            result.error(
                                "CLEAR_WEB_SESSION_ERROR",
                                if (e.message != null) e.message else "Failed to clear WebView session",
                                null
                            )
                        }
                    }
                    if (Looper.myLooper() == Looper.getMainLooper()) {
                        finalizeClear.run()
                    } else {
                        mainHandler.post(finalizeClear)
                    }
                }
            } catch (e: Exception) {
                if (replied.compareAndSet(false, true)) {
                    android.util.Log.e(
                        "MainActivity",
                        "Failed to start clearWebSession: ${e.message}",
                        e
                    )
                    result.error(
                        "CLEAR_WEB_SESSION_ERROR",
                        if (e.message != null) e.message else "Failed to clear WebView session",
                        null
                    )
                }
            }
        }
    }

    private fun detachConnectBridges() {
        deviceEnvironmentBridge?.detach()
        deviceEnvironmentBridge = null

        audioRouteMonitor?.detach()
        audioRouteMonitor = null

        systemVolumeBridge?.detach()
        systemVolumeBridge = null

        connectNsdDiscovery?.detach()
        connectNsdDiscovery = null
    }

    private fun detachBetamaxBridges() {
        betamaxPlatformChannel?.detach()
        betamaxPlatformChannel = null

        betamaxPipBridge?.detach()
        betamaxPipBridge = null

        betamaxOrientationBridge?.detach()
        betamaxOrientationBridge = null
    }

    private fun setWindowSecureFlag(enable: Boolean, result: MethodChannel.Result) {
        runOnUiThread {
            try {
                if (isFinishing || isDestroyed) {
                    result.error("ACTIVITY_DESTROYED", "Cannot mutate window flags on finishing/destroyed Activity", null)
                    return@runOnUiThread
                }
                val win = window
                if (win == null) {
                    result.error("WINDOW_NULL", "Window reference is null on current Activity", null)
                    return@runOnUiThread
                }
                if (enable) {
                    win.addFlags(android.view.WindowManager.LayoutParams.FLAG_SECURE)
                    android.util.Log.i("MainActivity", "Engaged WindowManager.LayoutParams.FLAG_SECURE")
                } else {
                    win.clearFlags(android.view.WindowManager.LayoutParams.FLAG_SECURE)
                    android.util.Log.i("MainActivity", "Released WindowManager.LayoutParams.FLAG_SECURE")
                }
                result.success(true)
            } catch (e: Exception) {
                android.util.Log.e("MainActivity", "Failed to mutate FLAG_SECURE: ${e.message}", e)
                result.error("WINDOW_FLAG_ERROR", "Failed to update FLAG_SECURE: ${e.message}", null)
            }
        }
    }

    override fun onTrimMemory(level: Int) {
        super.onTrimMemory(level)
        if (level >= android.content.ComponentCallbacks2.TRIM_MEMORY_RUNNING_LOW) {
            synchronized(artworkCacheLock) {
                artworkCache.evictAll()
            }
        }
    }

    private fun downsampleArtwork(rawBytes: ByteArray, maxDimension: Int): ByteArray {
        val bounds = android.graphics.BitmapFactory.Options().apply {
            inJustDecodeBounds = true
        }
        android.graphics.BitmapFactory.decodeByteArray(rawBytes, 0, rawBytes.size, bounds)
        val srcW = bounds.outWidth
        val srcH = bounds.outHeight
        if (srcW <= 0 || srcH <= 0) {
            return rawBytes
        }
        val largestDim = maxOf(srcW, srcH)
        if (largestDim <= maxDimension && rawBytes.size <= 256 * 1024) {
            return rawBytes
        }
        var inSampleSize = 1
        while ((srcW / inSampleSize) >= maxDimension * 2 && (srcH / inSampleSize) >= maxDimension * 2) {
            inSampleSize *= 2
        }
        val decodeOpts = android.graphics.BitmapFactory.Options().apply {
            this.inSampleSize = inSampleSize
            inPreferredConfig = android.graphics.Bitmap.Config.ARGB_8888
        }
        val sampled = android.graphics.BitmapFactory.decodeByteArray(rawBytes, 0, rawBytes.size, decodeOpts)
        if (sampled == null) {
            return rawBytes
        }
        val currentMax = maxOf(sampled.width, sampled.height)
        val finalBitmap = if (currentMax > maxDimension) {
            val scale = maxDimension.toFloat() / currentMax.toFloat()
            val targetW = maxOf(1, (sampled.width * scale).toInt())
            val targetH = maxOf(1, (sampled.height * scale).toInt())
            android.graphics.Bitmap.createScaledBitmap(sampled, targetW, targetH, true).also {
                if (it !== sampled) sampled.recycle()
            }
        } else {
            sampled
        }
        return try {
            val out = java.io.ByteArrayOutputStream()
            val format = if (finalBitmap.hasAlpha()) {
                android.graphics.Bitmap.CompressFormat.PNG
            } else {
                android.graphics.Bitmap.CompressFormat.JPEG
            }
            finalBitmap.compress(format, 88, out)
            out.toByteArray()
        } finally {
            finalBitmap.recycle()
        }
    }

    override fun onDestroy() {
        mediaSessionBridge?.detach(shutdownPlayback = !isChangingConfigurations && isFinishing)
        mediaSessionBridge = null
        detachBetamaxBridges()
        detachConnectBridges()
        localArtworkChannel?.setMethodCallHandler(null)
        localArtworkChannel = null
        synchronized(artworkCacheLock) {
            artworkInFlight.clear()
            artworkCache.evictAll()
        }
        artworkExecutor.shutdownNow()
        cookieChannel?.setMethodCallHandler(null)
        cookieChannel = null
        screenPrivacyChannel?.setMethodCallHandler(null)
        screenPrivacyChannel = null
        vaultBridge?.detach()
        vaultBridge = null
        unregisterObserver()
        super.onDestroy()
    }

    private fun registerObserver() {
        if (observer == null) {
            val newObserver = object : ContentObserver(Handler(Looper.getMainLooper())) {
                override fun onChange(selfChange: Boolean, uri: Uri?) {
                    super.onChange(selfChange, uri)
                    eventSink?.success("changed")
                }
            }
            observer = newObserver
            contentResolver.registerContentObserver(
                MediaStore.Audio.Media.EXTERNAL_CONTENT_URI,
                true,
                newObserver
            )
        }
    }

    private fun unregisterObserver() {
        observer?.let {
            contentResolver.unregisterContentObserver(it)
            observer = null
        }
    }
}
