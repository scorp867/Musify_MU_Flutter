package um.musify.mu.musify_mu.betamax

import android.media.DeniedByServerException
import android.media.MediaDrm
import android.media.MediaDrmResetException
import android.media.NotProvisionedException
import android.net.Uri
import android.os.Handler
import android.os.Looper
import android.util.Log
import androidx.annotation.OptIn
import androidx.media3.common.C
import androidx.media3.common.Format
import androidx.media3.common.PlaybackException
import androidx.media3.common.util.UnstableApi
import androidx.media3.common.util.Util
import androidx.media3.datasource.DataSpec
import androidx.media3.datasource.HttpDataSource
import androidx.media3.exoplayer.ExoTimeoutException
import androidx.media3.exoplayer.analytics.PlayerId
import androidx.media3.exoplayer.drm.DefaultDrmSessionManager
import androidx.media3.exoplayer.drm.DrmSession
import androidx.media3.exoplayer.drm.DrmSessionEventListener
import androidx.media3.exoplayer.drm.DrmSessionManager
import androidx.media3.exoplayer.drm.DummyExoMediaDrm
import androidx.media3.exoplayer.drm.ExoMediaDrm
import androidx.media3.exoplayer.drm.FrameworkMediaDrm
import androidx.media3.exoplayer.drm.MediaDrmCallback
import androidx.media3.exoplayer.drm.MediaDrmCallbackException
import androidx.media3.exoplayer.drm.UnsupportedDrmException
import androidx.media3.exoplayer.mediacodec.MediaCodecDecoderException
import androidx.media3.exoplayer.mediacodec.MediaCodecRenderer
import androidx.media3.exoplayer.upstream.DefaultLoadErrorHandlingPolicy
import androidx.media3.exoplayer.upstream.LoadErrorHandlingPolicy
import java.io.IOException
import java.net.ConnectException
import java.net.HttpURLConnection
import java.net.SocketTimeoutException
import java.net.URL
import java.net.UnknownHostException
import java.util.UUID
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicReference

/**
 * 1:1 Spotify Widevine DRM pipeline and Media3 error classifier
 * (`gbu`, `hbu`, `a0f1`, `oj81`, `sy61`, `tq81`, `rdg0`, `oky`).
 */
@OptIn(UnstableApi::class)
object BetamaxDrmBridge {
    private const val TAG = "[BETAMAX-DRM]"

    // Exact UUIDs (`gbu.java:21-24`)
    val WIDEVINE_UUID: UUID = C.WIDEVINE_UUID // edef8ba9-79d6-4ace-a3c8-27dcd51d21ed
    val COMMON_PSSH_UUID: UUID = UUID.fromString("d4a32b78-46e3-4a7b-9f2c-7e1b5c8d0e9a")

    // Exact default Widevine license endpoints (`iya0`, `tzz0.java:62`)
    const val SPOTIFY_SPCLIENT_HOST = "https://spclient.wg.spotify.com"
    const val DEFAULT_AUDIO_LICENSE_URL =
        "https://spclient.wg.spotify.com/widevine-license/v1/audio/license"
    const val DEFAULT_VIDEO_LICENSE_URL =
        "https://spclient.wg.spotify.com/widevine-license/v1/video/license"

    // Exact Spotify `oky` error codes (`research_02_betamax_core.md` §1.4)
    const val OKY_ERROR_UNKNOWN = 0
    const val OKY_ERROR_GEORESTRICTED = 1
    const val OKY_ERROR_UNSUPPORTED_PLATFORM_VERSION = 2
    const val OKY_ERROR_UNSUPPORTED_CLIENT_VERSION = 3
    const val OKY_ERROR_IN_OFFLINE_MODE = 4
    const val OKY_ERROR_MANIFEST_DELETED = 5
    const val OKY_ERROR_COUNTRY_RESTRICTED = 6
    const val OKY_ERROR_UNAVAILABLE = 7
    const val OKY_ERROR_CATALOGUE_RESTRICTED = 8
    const val OKY_ERROR_PLAYBACK_STUCK = 11
    const val OKY_ERROR_ROYALTY_MEDIA_UNSUPPORTED = 12
    const val OKY_ERROR_AUDIO_ONLY_NOT_ALLOWED = 13
    const val OKY_ERROR_DRM_UNSUPPORTED_OS_VERSION = 14
    const val OKY_ERROR_DRM_UNSUPPORTED_SCHEME = 15
    const val OKY_ERROR_DRM_NO_LICENSE_SERVER = 16
    const val OKY_ERROR_NETWORK_CONNECTION_FAILED = 18
    const val OKY_ERROR_GONE = 19
    const val OKY_ERROR_NETWORK_CONNECTION_TIMEOUT = 20
    const val OKY_ERROR_PLAYBACK_KILLED = 21
    const val OKY_ERROR_VIDEO_DECODER_FAILED = 28
    const val OKY_ERROR_VIDEO_SURFACE_DETACH_TIMEOUT = 29
    const val OKY_ERROR_VIDEO_CODEC_ILLEGAL_STATE = 30
    const val OKY_ERROR_VIDEO_DECODER_INIT_FAILED = 31

    // Exact Spotify `rdg0` (`sl9`) diagnostic codes (`rdg0.java:605-637`)
    const val DIAG_DRM_UNSUPPORTED = 23
    const val DIAG_DRM_PROVISIONING = 24
    const val DIAG_DRM_LICENSE_ACQUISITION = 25
    const val DIAG_DRM_DISALLOWED_OPERATION = 26
    const val DIAG_DRM_MEDIA_RESET = 27
    const val DIAG_DRM_CONTENT_OR_SCHEME_MISSING = 28
    const val DIAG_DRM_DENIED_BY_SERVER = 29
    const val DIAG_DRM_OTHER = 30

    // Exact Spotify `DefaultDrmSessionManager` session keepalive window (`n0r.java:111`: 300_000 ms)
    const val SESSION_KEEPALIVE_MS = 300_000L

    private const val MAX_MEDIA_DRM_RETRIES = 2
    private const val MAX_TRANSIENT_DRM_LOAD_RETRIES = 2
    private const val HTTP_CONNECT_TIMEOUT_MS = 15_000
    private const val HTTP_READ_TIMEOUT_MS = 15_000

    data class DrmRequestConfig(
        val videoLicenseUrl: String?,
        val audioLicenseUrl: String?,
        val headers: Map<String, String>,
        val useAudioLicense: Boolean
    )

    class ReusableDrmSessionHandle(
        val sessionManager: KeepAliveDrmSessionManager,
        val callback: SpotifyWidevineMediaDrmCallback,
        val forceL3: Boolean
    ) {
        fun updateConfig(
            videoLicenseUrl: String?,
            audioLicenseUrl: String?,
            headers: Map<String, String>,
            useAudioLicense: Boolean
        ) {
            callback.updateConfig(
                videoLicenseUrl = videoLicenseUrl,
                audioLicenseUrl = audioLicenseUrl,
                headers = headers,
                useAudioLicense = useAudioLicense
            )
        }

        fun markSessionFailed() {
            sessionManager.markSessionFailed()
        }

        fun releasePermanently(playbackLooper: Looper, timeoutMs: Long = 500L) {
            sessionManager.releasePermanently(playbackLooper, timeoutMs)
        }
    }

    data class ClassifiedBetamaxError(
        val okyCode: Int,
        val diagnosticCode: Int,
        val message: String,
        val isNetworkError: Boolean,
        val isDrmError: Boolean,
        val isAudioOnlyNotAllowed: Boolean = false
    )

    class BetamaxDrmErrorException(
        val okyCode: Int,
        val diagnosticCode: Int,
        message: String,
        cause: Throwable? = null
    ) : Exception(message, cause)

    /**
     * Load error policy for Widevine license/provisioning HTTP calls:
     * - Returns [C.TIME_UNSET] (0 retries) on HTTP 429 (rate limit), non-408 4xx client errors
     *   (400/401/403/404), and deterministic [BetamaxDrmErrorException]s so a rate-limited or
     *   rejected request never storms Spotify's Widevine server with 4 back-to-back POSTs.
     * - Allows up to [MAX_TRANSIENT_DRM_LOAD_RETRIES] retries for transient 5xx/socket failures.
     */
    class BetamaxDrmLoadErrorHandlingPolicy :
        DefaultLoadErrorHandlingPolicy(MAX_TRANSIENT_DRM_LOAD_RETRIES) {

        override fun getRetryDelayMsFor(
            loadErrorInfo: LoadErrorHandlingPolicy.LoadErrorInfo
        ): Long {
            var current: Throwable? = loadErrorInfo.exception
            var depth = 0
            while (current != null && depth < 12) {
                if (current is BetamaxDrmErrorException) {
                    return C.TIME_UNSET
                }
                if (current is HttpDataSource.InvalidResponseCodeException) {
                    val code = current.responseCode
                    if (code == 429 || (code in 400..499 && code != 408)) {
                        Log.w(
                            TAG,
                            "Aborting Widevine DRM retry for non-retryable HTTP $code"
                        )
                        return C.TIME_UNSET
                    }
                    break
                }
                val next = current.cause
                if (next === current) break
                current = next
                depth += 1
            }
            return super.getRetryDelayMsFor(loadErrorInfo)
        }
    }

    /**
     * Keeps a slot-scoped [DefaultDrmSessionManager] prepared across MediaSource swaps and
     * `stop()` calls so Media3's 5-minute [SESSION_KEEPALIVE_MS] cache (`n0r.java:111`) survives
     * track replays and `A -> B -> A` switches with zero redundant Widevine HTTP requests.
     *
     * Whenever a DRM request fails, [markSessionFailed] flags the manager to flush its delegate on
     * the next playback-looper `release()`/`prepare()` so errored sessions are never served stale.
     */
    class KeepAliveDrmSessionManager(
        private val delegate: DefaultDrmSessionManager
    ) : DrmSessionManager {
        private val flushPending = AtomicBoolean(false)
        private val isPermanentlyReleased = AtomicBoolean(false)
        private var isPrepared = false

        fun markSessionFailed() {
            flushPending.set(true)
        }

        override fun setPlayer(playbackLooper: Looper, playerId: PlayerId) {
            delegate.setPlayer(playbackLooper, playerId)
        }

        override fun prepare() {
            if (isPermanentlyReleased.get()) {
                return
            }
            if (isPrepared && flushPending.compareAndSet(true, false)) {
                Log.i(TAG, "Flushing failed DRM session cache before prepare")
                delegate.release()
                isPrepared = false
            }
            if (!isPrepared) {
                delegate.prepare()
                isPrepared = true
            }
        }

        override fun release() {
            if (isPermanentlyReleased.get()) {
                if (isPrepared) {
                    delegate.release()
                    isPrepared = false
                }
                return
            }
            if (isPrepared && flushPending.compareAndSet(true, false)) {
                Log.i(TAG, "Flushing failed DRM session cache on source release")
                delegate.release()
                isPrepared = false
            }
        }

        override fun preacquireSession(
            eventDispatcher: DrmSessionEventListener.EventDispatcher?,
            format: Format
        ): DrmSessionManager.DrmSessionReference {
            return delegate.preacquireSession(eventDispatcher, format)
        }

        override fun acquireSession(
            eventDispatcher: DrmSessionEventListener.EventDispatcher?,
            format: Format
        ): DrmSession? {
            return delegate.acquireSession(eventDispatcher, format)
        }

        override fun getCryptoType(format: Format): Int {
            return delegate.getCryptoType(format)
        }

        fun releasePermanently(playbackLooper: Looper, timeoutMs: Long = 500L) {
            if (!isPermanentlyReleased.compareAndSet(false, true)) {
                return
            }
            val releaseAction = Runnable {
                if (isPrepared) {
                    try {
                        delegate.release()
                    } catch (e: Exception) {
                        Log.w(TAG, "Error releasing KeepAliveDrmSessionManager: ${e.message}")
                    } finally {
                        isPrepared = false
                    }
                }
            }
            if (Looper.myLooper() == playbackLooper) {
                releaseAction.run()
            } else {
                val latch = CountDownLatch(1)
                val posted = Handler(playbackLooper).post {
                    try {
                        releaseAction.run()
                    } finally {
                        latch.countDown()
                    }
                }
                if (posted) {
                    try {
                        latch.await(timeoutMs, TimeUnit.MILLISECONDS)
                    } catch (_: InterruptedException) {
                        Thread.currentThread().interrupt()
                    }
                }
            }
        }
    }

    /**
     * Builds a slot-reusable Widevine [ReusableDrmSessionHandle] matching Spotify's
     * `DefaultDrmSessionManager` (`a0f1.java:161-178`, `n0r.java:111`):
     * - `C.WIDEVINE_UUID` + [ForcedL3MediaDrmProvider]
     * - `multiSession = true` + `sessionKeepaliveMs = 300_000L` (5-minute session cache)
     * - `playClearSamplesWithoutKeys = true`, `useDrmSessionsForClearContent = []`
     * - [BetamaxDrmLoadErrorHandlingPolicy] (zero retries on HTTP 429 and non-408 4xx)
     */
    fun createReusableDrmSessionManager(
        videoLicenseUrl: String?,
        audioLicenseUrl: String?,
        headers: Map<String, String>,
        forceL3: Boolean,
        useAudioLicense: Boolean
    ): ReusableDrmSessionHandle {
        var keepAliveManager: KeepAliveDrmSessionManager? = null
        val callback = SpotifyWidevineMediaDrmCallback(
            videoLicenseUrl = videoLicenseUrl,
            audioLicenseUrl = audioLicenseUrl,
            headers = headers,
            useAudioLicense = useAudioLicense,
            onRequestFailure = { keepAliveManager?.markSessionFailed() }
        )
        val delegate = DefaultDrmSessionManager.Builder()
            .setUuidAndExoMediaDrmProvider(WIDEVINE_UUID, ForcedL3MediaDrmProvider(forceL3))
            .setMultiSession(true)
            .setSessionKeepaliveMs(SESSION_KEEPALIVE_MS)
            .setPlayClearSamplesWithoutKeys(true)
            .setUseDrmSessionsForClearContent()
            .setLoadErrorHandlingPolicy(BetamaxDrmLoadErrorHandlingPolicy())
            .build(callback)
        val wrapped = KeepAliveDrmSessionManager(delegate)
        keepAliveManager = wrapped
        return ReusableDrmSessionHandle(
            sessionManager = wrapped,
            callback = callback,
            forceL3 = forceL3
        )
    }

    /**
     * One-shot Spotify `DefaultDrmSessionManager` builder (`a0f1.java:161-178`, `oj81.java`)
     * used when a caller does not supply a slot-scoped reusable manager.
     */
    fun createDrmSessionManager(
        videoLicenseUrl: String?,
        audioLicenseUrl: String?,
        headers: Map<String, String>,
        forceL3: Boolean,
        useAudioLicense: Boolean
    ): DrmSessionManager {
        val callback = SpotifyWidevineMediaDrmCallback(
            videoLicenseUrl = videoLicenseUrl,
            audioLicenseUrl = audioLicenseUrl,
            headers = headers,
            useAudioLicense = useAudioLicense
        )
        return DefaultDrmSessionManager.Builder()
            .setUuidAndExoMediaDrmProvider(WIDEVINE_UUID, ForcedL3MediaDrmProvider(forceL3))
            .setMultiSession(true)
            .setSessionKeepaliveMs(SESSION_KEEPALIVE_MS)
            .setPlayClearSamplesWithoutKeys(true)
            .setUseDrmSessionsForClearContent()
            .setLoadErrorHandlingPolicy(BetamaxDrmLoadErrorHandlingPolicy())
            .build(callback)
    }

    /**
     * Forced Widevine L3 [ExoMediaDrm.Provider] (`gbu.java:53-66`, `hbu.java:18-25`):
     * - Calls `FrameworkMediaDrm.newInstance(uuid)`.
     * - Forces `securityLevel = "L3"` whenever not already `"L3"`.
     * - Retries up to 2 times on `MediaDrmStateException` / `MediaDrmResetException`.
     * - Falls back to [DummyExoMediaDrm] on unsupported DRM or exhausted retries.
     */
    class ForcedL3MediaDrmProvider(private val forceL3: Boolean = true) : ExoMediaDrm.Provider {
        override fun acquireExoMediaDrm(uuid: UUID): ExoMediaDrm {
            var attempt = 0
            while (true) {
                var drm: FrameworkMediaDrm? = null
                try {
                    drm = FrameworkMediaDrm.newInstance(uuid)
                    if (forceL3 && uuid == WIDEVINE_UUID) {
                        val currentLevel = drm.getPropertyString("securityLevel")
                        if (currentLevel != "L3") {
                            drm.setPropertyString("securityLevel", "L3")
                        }
                    }
                    return drm
                } catch (e: Exception) {
                    try {
                        drm?.release()
                    } catch (releaseErr: Exception) {
                        Log.w(TAG, "Error releasing failed FrameworkMediaDrm: ${releaseErr.message}")
                    }

                    if (isRetryableMediaDrmError(e) && attempt < MAX_MEDIA_DRM_RETRIES) {
                        attempt += 1
                        Log.w(
                            TAG,
                            "Retryable MediaDrm error (attempt $attempt/$MAX_MEDIA_DRM_RETRIES): ${e.message}"
                        )
                        continue
                    }

                    Log.e(
                        TAG,
                        "Failed to acquire FrameworkMediaDrm for $uuid; falling back to DummyExoMediaDrm: ${e.message}",
                        e
                    )
                    return DummyExoMediaDrm()
                }
            }
        }

        private fun isRetryableMediaDrmError(error: Throwable): Boolean {
            var current: Throwable? = error
            var depth = 0
            while (current != null && depth < 8) {
                if (current is MediaDrm.MediaDrmStateException || current is MediaDrmResetException) {
                    return true
                }
                current = current.cause
                depth += 1
            }
            return false
        }
    }

    /**
     * Exact Spotify Widevine [MediaDrmCallback] (`sy61.java:719-757,964-990`, `tq81.java`):
     * - Key requests POST raw challenge bytes with `Content-Type: application/octet-stream`
     *   plus live auth/profile headers (`Authorization`, `client-token`, `Accept`, `X-rid`) to
     *   video or audio license URL.
     * - Provisioning requests append `signedRequest=<utf8>` as a URL query parameter and POST an
     *   empty body with `Content-Type: application/x-www-form-urlencoded` (`sy61.java:968-975`).
     * - Thread-safe live config updates via [AtomicReference] allow reusing a single callback and
     *   [DefaultDrmSessionManager] across track switches while always picking up refreshed tokens.
     */
    class SpotifyWidevineMediaDrmCallback(
        videoLicenseUrl: String?,
        audioLicenseUrl: String?,
        headers: Map<String, String>,
        useAudioLicense: Boolean,
        private val onRequestFailure: (() -> Unit)? = null
    ) : MediaDrmCallback {

        private val configRef = AtomicReference(
            DrmRequestConfig(
                videoLicenseUrl = videoLicenseUrl,
                audioLicenseUrl = audioLicenseUrl,
                headers = LinkedHashMap(headers),
                useAudioLicense = useAudioLicense
            )
        )

        fun updateConfig(
            videoLicenseUrl: String?,
            audioLicenseUrl: String?,
            headers: Map<String, String>,
            useAudioLicense: Boolean
        ) {
            configRef.set(
                DrmRequestConfig(
                    videoLicenseUrl = videoLicenseUrl,
                    audioLicenseUrl = audioLicenseUrl,
                    headers = LinkedHashMap(headers),
                    useAudioLicense = useAudioLicense
                )
            )
        }

        override fun executeKeyRequest(
            uuid: UUID,
            request: ExoMediaDrm.KeyRequest
        ): ByteArray {
            if (uuid != WIDEVINE_UUID) {
                onRequestFailure?.invoke()
                val err = BetamaxDrmErrorException(
                    okyCode = OKY_ERROR_DRM_UNSUPPORTED_SCHEME,
                    diagnosticCode = DIAG_DRM_UNSUPPORTED,
                    message = "Unsupported DRM scheme: $uuid"
                )
                throw MediaDrmCallbackException(
                    DataSpec(Uri.EMPTY),
                    Uri.EMPTY,
                    emptyMap(),
                    0L,
                    err
                )
            }

            val config = configRef.get()
            val resolvedUrl = resolveLicenseUrl(request.licenseServerUrl, config)
            if (resolvedUrl.isNullOrBlank()) {
                onRequestFailure?.invoke()
                val err = BetamaxDrmErrorException(
                    okyCode = OKY_ERROR_DRM_NO_LICENSE_SERVER,
                    diagnosticCode = DIAG_DRM_CONTENT_OR_SCHEME_MISSING,
                    message = "No Widevine license server URL configured"
                )
                throw MediaDrmCallbackException(
                    DataSpec(Uri.EMPTY),
                    Uri.EMPTY,
                    emptyMap(),
                    0L,
                    err
                )
            }

            Log.i(
                TAG,
                "Executing Widevine KeyRequest url=$resolvedUrl " +
                    "requestDefaultUrl='${request.licenseServerUrl}' " +
                    "challengeBytes=${request.data.size}"
            )
            return executeHttpPost(
                urlString = resolvedUrl,
                contentType = "application/octet-stream",
                bodyBytes = request.data,
                requestHeaders = config.headers,
                includeAuthHeaders = true
            )
        }

        override fun executeProvisionRequest(
            uuid: UUID,
            request: ExoMediaDrm.ProvisionRequest
        ): ByteArray {
            if (uuid != WIDEVINE_UUID) {
                onRequestFailure?.invoke()
                throw MediaDrmCallbackException(
                    DataSpec(Uri.EMPTY),
                    Uri.EMPTY,
                    emptyMap(),
                    0L,
                    BetamaxDrmErrorException(
                        okyCode = OKY_ERROR_DRM_UNSUPPORTED_SCHEME,
                        diagnosticCode = DIAG_DRM_UNSUPPORTED,
                        message = "Unsupported DRM scheme: $uuid"
                    )
                )
            }

            val provisionUrl = request.defaultUrl
            if (provisionUrl.isBlank()) {
                onRequestFailure?.invoke()
                throw MediaDrmCallbackException(
                    DataSpec(Uri.EMPTY),
                    Uri.EMPTY,
                    emptyMap(),
                    0L,
                    BetamaxDrmErrorException(
                        okyCode = OKY_ERROR_DRM_NO_LICENSE_SERVER,
                        diagnosticCode = DIAG_DRM_PROVISIONING,
                        message = "Empty Widevine provisioning URL"
                    )
                )
            }

            // Mirror Spotify sy61.java:968-975: append signedRequest as URL query parameter
            // and POST an empty body.
            val separator = if (provisionUrl.contains("?")) "&" else "?"
            val signedRequest = String(request.data, Charsets.UTF_8)
            val fullProvisionUrl = "${provisionUrl}${separator}signedRequest=$signedRequest"
            Log.i(TAG, "Executing Widevine ProvisionRequest url=$provisionUrl signedBytes=${request.data.size}")
            return executeHttpPost(
                urlString = fullProvisionUrl,
                contentType = "application/x-www-form-urlencoded",
                bodyBytes = ByteArray(0),
                requestHeaders = emptyMap(),
                includeAuthHeaders = false
            )
        }

        private fun resolveLicenseUrl(
            requestUrl: String?,
            config: DrmRequestConfig
        ): String? {
            val trimmedRequestUrl = requestUrl?.trim().orEmpty()
            if (trimmedRequestUrl.isNotEmpty()) {
                return normalizeSpotifyUrl(trimmedRequestUrl)
            }
            val preferred = if (config.useAudioLicense) {
                config.audioLicenseUrl
            } else {
                config.videoLicenseUrl
            }
            val fallback = if (config.useAudioLicense) {
                config.videoLicenseUrl
            } else {
                config.audioLicenseUrl
            }
            val candidate = preferred?.trim()?.takeIf { it.isNotEmpty() }
                ?: fallback?.trim()?.takeIf { it.isNotEmpty() }
                ?: return null
            return normalizeSpotifyUrl(candidate)
        }

        private fun normalizeSpotifyUrl(url: String): String {
            return if (url.startsWith("/")) {
                "$SPOTIFY_SPCLIENT_HOST$url"
            } else {
                url
            }
        }

        private fun executeHttpPost(
            urlString: String,
            contentType: String,
            bodyBytes: ByteArray,
            requestHeaders: Map<String, String>,
            includeAuthHeaders: Boolean
        ): ByteArray {
            val uri = Uri.parse(urlString)
            val dataSpec = DataSpec.Builder()
                .setUri(uri)
                .setHttpMethod(DataSpec.HTTP_METHOD_POST)
                .setHttpBody(bodyBytes)
                .build()

            var connection: HttpURLConnection? = null
            var responseHeaders: Map<String, List<String>> = emptyMap()
            var finalUri: Uri = uri
            try {
                val url = URL(urlString)
                connection = (url.openConnection() as HttpURLConnection).apply {
                    requestMethod = "POST"
                    doInput = true
                    doOutput = true
                    connectTimeout = HTTP_CONNECT_TIMEOUT_MS
                    readTimeout = HTTP_READ_TIMEOUT_MS
                    instanceFollowRedirects = true
                    setRequestProperty("Content-Type", contentType)

                    var hasXRid = false
                    var hasAccept = false
                    if (includeAuthHeaders) {
                        for ((key, value) in requestHeaders) {
                            if (key.equals("Content-Type", ignoreCase = true)) {
                                continue
                            }
                            if (key.equals("X-rid", ignoreCase = true)) {
                                hasXRid = true
                            }
                            if (key.equals("Accept", ignoreCase = true)) {
                                hasAccept = true
                            }
                            setRequestProperty(key, value)
                        }
                    }
                    if (!hasAccept) {
                        setRequestProperty("Accept", "*/*")
                    }
                    if (!hasXRid) {
                        setRequestProperty("X-rid", UUID.randomUUID().toString().replace("-", ""))
                    }
                    setFixedLengthStreamingMode(bodyBytes.size)
                }

                connection.outputStream.use { out ->
                    if (bodyBytes.isNotEmpty()) {
                        out.write(bodyBytes)
                    }
                    out.flush()
                }

                val statusCode = connection.responseCode
                finalUri = connection.url?.toString()?.let { Uri.parse(it) } ?: uri
                val rawHeaders = connection.headerFields
                if (rawHeaders != null) {
                    val filtered = LinkedHashMap<String, List<String>>(rawHeaders.size)
                    for (entry in rawHeaders.entries) {
                        val headerName: String? = entry.key
                        val headerValues: List<String>? = entry.value
                        if (headerName != null && headerValues != null) {
                            filtered[headerName] = headerValues
                        }
                    }
                    responseHeaders = filtered
                }

                if (statusCode in 200..299) {
                    val responseBytes = connection.inputStream.use { it.readBytes() }
                    Log.i(
                        TAG,
                        "Widevine KeyResponse status=$statusCode url=$finalUri licenseBytes=${responseBytes.size}"
                    )
                    return responseBytes
                }

                val retryAfter = connection.getHeaderField("Retry-After")
                val errorBody = try {
                    connection.errorStream?.use { it.readBytes() }?.toString(Charsets.UTF_8)
                } catch (_: Exception) {
                    null
                }
                Log.e(
                    TAG,
                    "Widevine KeyResponse FAILED status=$statusCode url=$finalUri " +
                        "retryAfter=$retryAfter challengeBytes=${bodyBytes.size} " +
                        "body='${errorBody?.take(256)}'"
                )
                onRequestFailure?.invoke()
                val retryAfterSuffix = if (!retryAfter.isNullOrBlank()) {
                    " (Retry-After: $retryAfter)"
                } else {
                    ""
                }
                val ioError = HttpDataSource.InvalidResponseCodeException(
                    statusCode,
                    connection.responseMessage,
                    IOException(
                        "Widevine HTTP $statusCode$retryAfterSuffix: " +
                            "${errorBody ?: connection.responseMessage}"
                    ),
                    responseHeaders,
                    dataSpec,
                    Util.EMPTY_BYTE_ARRAY
                )
                throw MediaDrmCallbackException(
                    dataSpec,
                    finalUri,
                    responseHeaders,
                    bodyBytes.size.toLong(),
                    ioError
                )
            } catch (e: MediaDrmCallbackException) {
                onRequestFailure?.invoke()
                throw e
            } catch (e: Exception) {
                onRequestFailure?.invoke()
                throw MediaDrmCallbackException(
                    dataSpec,
                    finalUri,
                    responseHeaders,
                    bodyBytes.size.toLong(),
                    e
                )
            } finally {
                connection?.disconnect()
            }
        }
    }

    /**
     * Maps Media3 [PlaybackException] causes to exact Spotify `oky` codes and `rdg0` (`sl9`)
     * diagnostic codes (`research_02_betamax_core.md` §1.4 & §3.3).
     */
    fun classifyPlaybackError(error: PlaybackException): ClassifiedBetamaxError {
        val causeChain = collectCauseChain(error)
        val message = error.message
            ?: causeChain.firstNotNullOfOrNull { it.message }
            ?: PlaybackException.getErrorCodeName(error.errorCode)

        // 1. Explicit Betamax DRM error thrown by SpotifyWidevineMediaDrmCallback
        val explicitDrm = causeChain.filterIsInstance<BetamaxDrmErrorException>().firstOrNull()
        if (explicitDrm != null) {
            return ClassifiedBetamaxError(
                okyCode = explicitDrm.okyCode,
                diagnosticCode = explicitDrm.diagnosticCode,
                message = explicitDrm.message ?: message,
                isNetworkError = false,
                isDrmError = true
            )
        }

        // 2. DRM session / MediaDrm errors (`rdg0.java:605-637`)
        val isDrmCode = error.errorCode in
            PlaybackException.ERROR_CODE_DRM_UNSPECIFIED..PlaybackException.ERROR_CODE_DRM_LICENSE_EXPIRED
        val hasDrmCause = causeChain.any {
            it is DrmSession.DrmSessionException ||
                it is MediaDrm.MediaDrmStateException ||
                it is MediaDrmResetException ||
                it is NotProvisionedException ||
                it is DeniedByServerException ||
                it is UnsupportedDrmException ||
                it is DefaultDrmSessionManager.MissingSchemeDataException ||
                it is MediaDrmCallbackException
        }
        if (isDrmCode || hasDrmCause) {
            return classifyDrmError(error, causeChain, message)
        }

        // 3. Surface detach timeout (`ERROR_VIDEO_SURFACE_DETACH_TIMEOUT = 29`)
        val timeoutEx = causeChain.filterIsInstance<ExoTimeoutException>().firstOrNull()
        if (timeoutEx != null &&
            timeoutEx.timeoutOperation == ExoTimeoutException.TIMEOUT_OPERATION_DETACH_SURFACE
        ) {
            return ClassifiedBetamaxError(
                okyCode = OKY_ERROR_VIDEO_SURFACE_DETACH_TIMEOUT,
                diagnosticCode = error.errorCode,
                message = message,
                isNetworkError = false,
                isDrmError = false
            )
        }

        // 4. Video / MediaCodec decoder initialization and runtime failures
        if (error.errorCode == PlaybackException.ERROR_CODE_DECODER_INIT_FAILED ||
            causeChain.any { it is MediaCodecRenderer.DecoderInitializationException }
        ) {
            return ClassifiedBetamaxError(
                okyCode = OKY_ERROR_VIDEO_DECODER_INIT_FAILED,
                diagnosticCode = error.errorCode,
                message = message,
                isNetworkError = false,
                isDrmError = false
            )
        }

        if (error.errorCode == PlaybackException.ERROR_CODE_DECODING_FAILED ||
            causeChain.any { it is MediaCodecDecoderException }
        ) {
            val isIllegalState = causeChain.any { it is IllegalStateException }
            return ClassifiedBetamaxError(
                okyCode = if (isIllegalState) {
                    OKY_ERROR_VIDEO_CODEC_ILLEGAL_STATE
                } else {
                    OKY_ERROR_VIDEO_DECODER_FAILED
                },
                diagnosticCode = error.errorCode,
                message = message,
                isNetworkError = false,
                isDrmError = false
            )
        }

        // 5. HTTP response code errors
        val invalidHttp = causeChain.filterIsInstance<HttpDataSource.InvalidResponseCodeException>()
            .firstOrNull()
        if (invalidHttp != null) {
            val okyCode = when (invalidHttp.responseCode) {
                410 -> OKY_ERROR_GONE
                451 -> OKY_ERROR_GEORESTRICTED
                404 -> OKY_ERROR_MANIFEST_DELETED
                403 -> OKY_ERROR_UNAVAILABLE
                else -> OKY_ERROR_NETWORK_CONNECTION_FAILED
            }
            val isNetwork = invalidHttp.responseCode !in setOf(403, 404, 451)
            return ClassifiedBetamaxError(
                okyCode = okyCode,
                diagnosticCode = invalidHttp.responseCode,
                message = message,
                isNetworkError = isNetwork,
                isDrmError = false
            )
        }

        // 6. Network timeouts & IO connection failures
        if (error.errorCode == PlaybackException.ERROR_CODE_IO_NETWORK_CONNECTION_TIMEOUT ||
            causeChain.any { it is SocketTimeoutException }
        ) {
            return ClassifiedBetamaxError(
                okyCode = OKY_ERROR_NETWORK_CONNECTION_TIMEOUT,
                diagnosticCode = error.errorCode,
                message = message,
                isNetworkError = true,
                isDrmError = false
            )
        }

        if (error.errorCode == PlaybackException.ERROR_CODE_IO_NETWORK_CONNECTION_FAILED ||
            error.errorCode == PlaybackException.ERROR_CODE_IO_UNSPECIFIED ||
            causeChain.any {
                it is HttpDataSource.HttpDataSourceException ||
                    it is UnknownHostException ||
                    it is ConnectException
            }
        ) {
            return ClassifiedBetamaxError(
                okyCode = OKY_ERROR_NETWORK_CONNECTION_FAILED,
                diagnosticCode = error.errorCode,
                message = message,
                isNetworkError = true,
                isDrmError = false
            )
        }

        if (error.errorCode == PlaybackException.ERROR_CODE_TIMEOUT) {
            return ClassifiedBetamaxError(
                okyCode = OKY_ERROR_PLAYBACK_STUCK,
                diagnosticCode = error.errorCode,
                message = message,
                isNetworkError = false,
                isDrmError = false
            )
        }

        return ClassifiedBetamaxError(
            okyCode = OKY_ERROR_UNKNOWN,
            diagnosticCode = error.errorCode,
            message = message,
            isNetworkError = false,
            isDrmError = false
        )
    }

    private fun classifyDrmError(
        error: PlaybackException,
        causeChain: List<Throwable>,
        message: String
    ): ClassifiedBetamaxError {
        val stateEx = causeChain.filterIsInstance<MediaDrm.MediaDrmStateException>().firstOrNull()
        if (stateEx != null) {
            val platformCode = Util.getErrorCodeFromPlatformDiagnosticsInfo(stateEx.diagnosticInfo)
            val mappedMedia3Code = Util.getErrorCodeForMediaDrmErrorCode(platformCode)
            val diagnosticCode = when (mappedMedia3Code) {
                PlaybackException.ERROR_CODE_DRM_PROVISIONING_FAILED -> DIAG_DRM_PROVISIONING // 6002 -> 24
                PlaybackException.ERROR_CODE_DRM_CONTENT_ERROR -> DIAG_DRM_CONTENT_OR_SCHEME_MISSING // 6003 -> 28
                PlaybackException.ERROR_CODE_DRM_LICENSE_ACQUISITION_FAILED -> DIAG_DRM_LICENSE_ACQUISITION // 6004 -> 25
                PlaybackException.ERROR_CODE_DRM_DISALLOWED_OPERATION -> DIAG_DRM_DISALLOWED_OPERATION // 6005 -> 26
                else -> DIAG_DRM_OTHER // 30
            }
            return ClassifiedBetamaxError(
                okyCode = OKY_ERROR_UNKNOWN,
                diagnosticCode = diagnosticCode,
                message = message,
                isNetworkError = false,
                isDrmError = true
            )
        }

        if (causeChain.any { it is MediaDrmResetException }) {
            return ClassifiedBetamaxError(
                okyCode = OKY_ERROR_UNKNOWN,
                diagnosticCode = DIAG_DRM_MEDIA_RESET, // 27
                message = message,
                isNetworkError = false,
                isDrmError = true
            )
        }

        if (causeChain.any { it is NotProvisionedException }) {
            return ClassifiedBetamaxError(
                okyCode = OKY_ERROR_UNKNOWN,
                diagnosticCode = DIAG_DRM_PROVISIONING, // 24
                message = message,
                isNetworkError = false,
                isDrmError = true
            )
        }

        if (causeChain.any { it is DeniedByServerException }) {
            return ClassifiedBetamaxError(
                okyCode = OKY_ERROR_UNKNOWN,
                diagnosticCode = DIAG_DRM_DENIED_BY_SERVER, // 29
                message = message,
                isNetworkError = false,
                isDrmError = true
            )
        }

        if (causeChain.any { it is UnsupportedDrmException } ||
            error.errorCode == PlaybackException.ERROR_CODE_DRM_SCHEME_UNSUPPORTED
        ) {
            return ClassifiedBetamaxError(
                okyCode = OKY_ERROR_DRM_UNSUPPORTED_SCHEME, // 15
                diagnosticCode = DIAG_DRM_UNSUPPORTED, // 23
                message = message,
                isNetworkError = false,
                isDrmError = true
            )
        }

        if (causeChain.any { it is DefaultDrmSessionManager.MissingSchemeDataException }) {
            return ClassifiedBetamaxError(
                okyCode = OKY_ERROR_UNKNOWN,
                diagnosticCode = DIAG_DRM_CONTENT_OR_SCHEME_MISSING, // 28
                message = message,
                isNetworkError = false,
                isDrmError = true
            )
        }

        if (causeChain.any { it is MediaDrmCallbackException }) {
            val invalidHttp = causeChain
                .filterIsInstance<HttpDataSource.InvalidResponseCodeException>()
                .firstOrNull()
            if (invalidHttp != null &&
                invalidHttp.responseCode in 400..499 &&
                invalidHttp.responseCode != 408
            ) {
                val okyCode = when (invalidHttp.responseCode) {
                    403 -> OKY_ERROR_UNAVAILABLE
                    else -> OKY_ERROR_UNKNOWN
                }
                val diagCode = when (invalidHttp.responseCode) {
                    403 -> DIAG_DRM_DENIED_BY_SERVER
                    else -> DIAG_DRM_LICENSE_ACQUISITION
                }
                return ClassifiedBetamaxError(
                    okyCode = okyCode,
                    diagnosticCode = diagCode,
                    message = message,
                    isNetworkError = false,
                    isDrmError = true
                )
            }

            val isTimeout = causeChain.any { it is SocketTimeoutException }
            val isNet = isTimeout || causeChain.any {
                it is UnknownHostException ||
                    it is ConnectException ||
                    it is HttpDataSource.HttpDataSourceException
            }
            val okyCode = when {
                isTimeout -> OKY_ERROR_NETWORK_CONNECTION_TIMEOUT
                isNet -> OKY_ERROR_NETWORK_CONNECTION_FAILED
                else -> OKY_ERROR_UNKNOWN
            }
            return ClassifiedBetamaxError(
                okyCode = okyCode,
                diagnosticCode = DIAG_DRM_LICENSE_ACQUISITION, // 25
                message = message,
                isNetworkError = isNet,
                isDrmError = true
            )
        }

        val fallbackDiag = when (error.errorCode) {
            PlaybackException.ERROR_CODE_DRM_PROVISIONING_FAILED -> DIAG_DRM_PROVISIONING
            PlaybackException.ERROR_CODE_DRM_CONTENT_ERROR -> DIAG_DRM_CONTENT_OR_SCHEME_MISSING
            PlaybackException.ERROR_CODE_DRM_LICENSE_ACQUISITION_FAILED -> DIAG_DRM_LICENSE_ACQUISITION
            PlaybackException.ERROR_CODE_DRM_DISALLOWED_OPERATION -> DIAG_DRM_DISALLOWED_OPERATION
            else -> DIAG_DRM_OTHER
        }
        return ClassifiedBetamaxError(
            okyCode = OKY_ERROR_UNKNOWN,
            diagnosticCode = fallbackDiag,
            message = message,
            isNetworkError = false,
            isDrmError = true
        )
    }

    private fun collectCauseChain(root: Throwable): List<Throwable> {
        val chain = ArrayList<Throwable>(6)
        var current: Throwable? = root
        var depth = 0
        while (current != null && depth < 12) {
            chain.add(current)
            val next = current.cause
            if (next === current) break
            current = next
            depth += 1
        }
        return chain
    }
}
