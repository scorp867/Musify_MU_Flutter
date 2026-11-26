package um.musify.mu.musify_mu.betamax

import android.media.DeniedByServerException
import android.media.MediaDrm
import android.media.MediaDrmResetException
import android.media.NotProvisionedException
import android.net.Uri
import android.util.Log
import androidx.annotation.OptIn
import androidx.media3.common.C
import androidx.media3.common.PlaybackException
import androidx.media3.common.util.UnstableApi
import androidx.media3.common.util.Util
import androidx.media3.datasource.DataSpec
import androidx.media3.datasource.HttpDataSource
import androidx.media3.exoplayer.ExoTimeoutException
import androidx.media3.exoplayer.drm.DefaultDrmSessionManager
import androidx.media3.exoplayer.drm.DrmSession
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
import java.io.IOException
import java.net.ConnectException
import java.net.HttpURLConnection
import java.net.SocketTimeoutException
import java.net.URL
import java.net.UnknownHostException
import java.util.UUID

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

    private const val MAX_MEDIA_DRM_RETRIES = 2
    private const val HTTP_CONNECT_TIMEOUT_MS = 15_000
    private const val HTTP_READ_TIMEOUT_MS = 15_000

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
     * Exact Spotify `DefaultDrmSessionManager` builder (`a0f1.java:161-178`, `oj81.java`):
     * - `C.WIDEVINE_UUID` + [ForcedL3MediaDrmProvider]
     * - `playClearSamplesWithoutKeys = true`
     * - `useDrmSessionsForClearContent = []`
     * - `DefaultLoadErrorHandlingPolicy(-1)`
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
            .setPlayClearSamplesWithoutKeys(true)
            .setUseDrmSessionsForClearContent()
            .setLoadErrorHandlingPolicy(DefaultLoadErrorHandlingPolicy(-1))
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
     *   plus auth headers (`Authorization`, `client-token`, `X-rid`) to video or audio license URL.
     * - Provisioning requests POST `"signedRequest=" + utf8(request.data)` with
     *   `Content-Type: application/x-www-form-urlencoded` to `request.defaultUrl`.
     */
    class SpotifyWidevineMediaDrmCallback(
        private val videoLicenseUrl: String?,
        private val audioLicenseUrl: String?,
        private val headers: Map<String, String>,
        private val useAudioLicense: Boolean
    ) : MediaDrmCallback {

        override fun executeKeyRequest(
            uuid: UUID,
            request: ExoMediaDrm.KeyRequest
        ): ByteArray {
            if (uuid != WIDEVINE_UUID) {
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

            val resolvedUrl = resolveLicenseUrl(request.licenseServerUrl)
            if (resolvedUrl.isNullOrBlank()) {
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
                includeAuthHeaders = true
            )
        }

        override fun executeProvisionRequest(
            uuid: UUID,
            request: ExoMediaDrm.ProvisionRequest
        ): ByteArray {
            val provisionUrl = request.defaultUrl
            if (provisionUrl.isBlank()) {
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

            val formBody = "signedRequest=${String(request.data, Charsets.UTF_8)}"
            return executeHttpPost(
                urlString = provisionUrl,
                contentType = "application/x-www-form-urlencoded",
                bodyBytes = formBody.toByteArray(Charsets.UTF_8),
                includeAuthHeaders = false
            )
        }

        private fun resolveLicenseUrl(requestUrl: String?): String? {
            val trimmedRequestUrl = requestUrl?.trim().orEmpty()
            if (trimmedRequestUrl.isNotEmpty()) {
                return normalizeSpotifyUrl(trimmedRequestUrl)
            }
            val preferred = if (useAudioLicense) audioLicenseUrl else videoLicenseUrl
            val fallback = if (useAudioLicense) videoLicenseUrl else audioLicenseUrl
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
                    if (includeAuthHeaders) {
                        for ((key, value) in headers) {
                            if (key.equals("Content-Type", ignoreCase = true)) {
                                continue
                            }
                            if (key.equals("X-rid", ignoreCase = true)) {
                                hasXRid = true
                            }
                            setRequestProperty(key, value)
                        }
                    }
                    if (!hasXRid) {
                        setRequestProperty("X-rid", UUID.randomUUID().toString().replace("-", ""))
                    }
                    setFixedLengthStreamingMode(bodyBytes.size)
                }

                connection.outputStream.use { out ->
                    out.write(bodyBytes)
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

                val errorBody = try {
                    connection.errorStream?.use { it.readBytes() }?.toString(Charsets.UTF_8)
                } catch (_: Exception) {
                    null
                }
                Log.e(
                    TAG,
                    "Widevine KeyResponse FAILED status=$statusCode url=$finalUri " +
                        "challengeBytes=${bodyBytes.size} body='${errorBody?.take(256)}'"
                )
                val ioError = HttpDataSource.InvalidResponseCodeException(
                    statusCode,
                    connection.responseMessage,
                    IOException("Widevine HTTP $statusCode: ${errorBody ?: connection.responseMessage}"),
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
                throw e
            } catch (e: Exception) {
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
