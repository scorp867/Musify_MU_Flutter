package um.musify.mu.musify_mu.media

import android.content.ContentResolver
import android.content.Context
import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.media.MediaMetadataRetriever
import android.net.Uri
import android.os.Handler
import android.os.Looper
import android.util.Log
import android.util.LruCache
import java.io.ByteArrayOutputStream
import java.io.File
import java.io.InputStream
import java.net.HttpURLConnection
import java.net.URL
import java.util.concurrent.ExecutorService
import java.util.concurrent.Executors
import java.util.concurrent.RejectedExecutionException
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicLong

/**
 * Bounded, generation-token-safe asynchronous artwork loader for local media
 * notifications and [android.support.v4.media.MediaMetadataCompat].
 *
 * Security & Lifecycle Invariants:
 * - Refuses to load or return artwork when [TrackMetadataSnapshot.isVaultMasked] is true
 *   or when any URI/path references `vault_media/.nomedia`.
 * - Downsamples decoded bitmaps to at most [MAX_ARTWORK_DIMENSION] px.
 * - Never calls `Bitmap.recycle()` on cached or emitted bitmaps, avoiding
 *   `Can't parcel a recycled bitmap` Binder crashes in SystemUI/NotificationManager.
 */
internal interface ContentArtworkSource {
    fun openStream(uri: Uri): InputStream?
    fun extractEmbeddedPicture(uri: Uri): ByteArray?
}

private class AndroidContentArtworkSource(
    private val appContext: Context,
) : ContentArtworkSource {
    override fun openStream(uri: Uri): InputStream? =
        appContext.contentResolver.openInputStream(uri)

    override fun extractEmbeddedPicture(uri: Uri): ByteArray? {
        val retriever = MediaMetadataRetriever()
        return try {
            retriever.setDataSource(appContext, uri)
            retriever.embeddedPicture
        } finally {
            try {
                retriever.release()
            } catch (_: Exception) {
            }
        }
    }
}

class MediaArtworkLoader internal constructor(
    context: Context,
    private val mainHandler: Handler = Handler(Looper.getMainLooper()),
    private val contentSource: ContentArtworkSource = AndroidContentArtworkSource(context.applicationContext),
    private val customBitmapDecoder: ((ByteArray) -> Bitmap?)? = null,
) {
    constructor(
        context: Context,
        mainHandler: Handler = Handler(Looper.getMainLooper()),
    ) : this(
        context = context,
        mainHandler = mainHandler,
        contentSource = AndroidContentArtworkSource(context.applicationContext),
        customBitmapDecoder = null,
    )
    companion object {
        private const val TAG = "[MEDIA-ARTWORK]"
        private const val MAX_ARTWORK_DIMENSION = 512
        private const val MAX_CACHE_BYTES = 4 * 1024 * 1024
        private const val MAX_NETWORK_IMAGE_BYTES = 4 * 1024 * 1024
        private const val CONNECT_TIMEOUT_MS = 5_000
        private const val READ_TIMEOUT_MS = 5_000
    }

    private val appContext: Context = context.applicationContext
    private val executor: ExecutorService = Executors.newFixedThreadPool(2)
    private val generation = AtomicLong(0L)
    private val isShutdown = AtomicBoolean(false)
    private val cacheLock = Any()

    private val bitmapCache = object : LruCache<String, Bitmap>(MAX_CACHE_BYTES) {
        override fun sizeOf(key: String, value: Bitmap): Int {
            return value.allocationByteCount.coerceAtLeast(1)
        }
    }

    fun cancelPending() {
        generation.incrementAndGet()
    }

    fun clearCache() {
        cancelPending()
        synchronized(cacheLock) {
            bitmapCache.evictAll()
        }
    }

    fun getCachedIfSafe(metadata: TrackMetadataSnapshot): Bitmap? {
        if (metadata.isVaultMasked || isShutdown.get()) {
            return null
        }
        val key = resolveArtworkSourceKey(metadata) ?: return null
        return synchronized(cacheLock) {
            bitmapCache.get(key)
        }
    }

    fun loadArtworkAsync(
        metadata: TrackMetadataSnapshot,
        onLoaded: (generationToken: Long, bitmap: Bitmap?) -> Unit,
    ): Long {
        val token = generation.incrementAndGet()
        if (isShutdown.get() || metadata.isVaultMasked) {
            mainHandler.post {
                if (generation.get() == token) {
                    onLoaded(token, null)
                }
            }
            return token
        }

        val sourceKey = resolveArtworkSourceKey(metadata)
        if (sourceKey == null) {
            mainHandler.post {
                if (generation.get() == token) {
                    onLoaded(token, null)
                }
            }
            return token
        }

        val cached = synchronized(cacheLock) { bitmapCache.get(sourceKey) }
        if (cached != null && !cached.isRecycled) {
            mainHandler.post {
                if (!isShutdown.get() && generation.get() == token) {
                    onLoaded(token, cached)
                }
            }
            return token
        }

        val artworkUri = metadata.artworkUri?.takeUnless { MediaMetadataSanitizer.isVaultIsolatedPath(it) }
        val localPath = metadata.localFilePath?.takeUnless { MediaMetadataSanitizer.isVaultIsolatedPath(it) }

        try {
            executor.submit {
                if (isShutdown.get() || generation.get() != token) {
                    return@submit
                }
                val loaded = loadBitmapInternal(artworkUri, localPath)
                if (isShutdown.get() || generation.get() != token) {
                    return@submit
                }
                if (loaded != null && !loaded.isRecycled) {
                    synchronized(cacheLock) {
                        bitmapCache.put(sourceKey, loaded)
                    }
                }
                mainHandler.post {
                    if (!isShutdown.get() && generation.get() == token) {
                        onLoaded(token, loaded)
                    }
                }
            }
        } catch (e: RejectedExecutionException) {
            Log.w(TAG, "Artwork executor rejected task: ${e.message}")
        }

        return token
    }

    fun currentGeneration(): Long = generation.get()

    fun shutdown() {
        if (!isShutdown.compareAndSet(false, true)) {
            return
        }
        cancelPending()
        synchronized(cacheLock) {
            bitmapCache.evictAll()
        }
        executor.shutdownNow()
    }

    private fun resolveArtworkSourceKey(metadata: TrackMetadataSnapshot): String? {
        val safeArtUri = metadata.artworkUri
            ?.trim()
            ?.takeIf { it.isNotEmpty() && !MediaMetadataSanitizer.isVaultIsolatedPath(it) }
        if (safeArtUri != null) {
            return "uri:$safeArtUri"
        }
        val safeLocalPath = metadata.localFilePath
            ?.trim()
            ?.takeIf { it.isNotEmpty() && !MediaMetadataSanitizer.isVaultIsolatedPath(it) }
        if (safeLocalPath != null) {
            return "file:$safeLocalPath"
        }
        return null
    }

    private fun loadBitmapInternal(artworkUri: String?, localFilePath: String?): Bitmap? {
        if (!artworkUri.isNullOrBlank() && !MediaMetadataSanitizer.isVaultIsolatedPath(artworkUri)) {
            when {
                artworkUri.startsWith("https://", ignoreCase = true) ||
                    artworkUri.startsWith("http://", ignoreCase = true) -> {
                    fetchHttpBitmap(artworkUri)?.let { return it }
                }
                artworkUri.startsWith(ContentResolver.SCHEME_CONTENT + "://", ignoreCase = true) -> {
                    loadContentUriBitmap(Uri.parse(artworkUri))?.let { return it }
                }
                artworkUri.startsWith("file://", ignoreCase = true) -> {
                    val path = Uri.parse(artworkUri).path ?: artworkUri.removePrefix("file://")
                    if (!MediaMetadataSanitizer.isVaultIsolatedPath(path)) {
                        extractEmbeddedBitmapFromFile(path)?.let { return it }
                    }
                }
                artworkUri.startsWith("/") -> {
                    if (!MediaMetadataSanitizer.isVaultIsolatedPath(artworkUri)) {
                        extractEmbeddedBitmapFromFile(artworkUri)?.let { return it }
                    }
                }
            }
        }

        if (!localFilePath.isNullOrBlank() && !MediaMetadataSanitizer.isVaultIsolatedPath(localFilePath)) {
            val resolvedPath = if (localFilePath.startsWith("file://", ignoreCase = true)) {
                Uri.parse(localFilePath).path ?: localFilePath.removePrefix("file://")
            } else {
                localFilePath
            }
            if (!MediaMetadataSanitizer.isVaultIsolatedPath(resolvedPath)) {
                return extractEmbeddedBitmapFromFile(resolvedPath)
            }
        }
        return null
    }

    private fun fetchHttpBitmap(urlString: String): Bitmap? {
        var connection: HttpURLConnection? = null
        return try {
            val url = URL(urlString)
            connection = (url.openConnection() as? HttpURLConnection)?.apply {
                instanceFollowRedirects = true
                connectTimeout = CONNECT_TIMEOUT_MS
                readTimeout = READ_TIMEOUT_MS
                doInput = true
            } ?: return null

            val status = connection.responseCode
            if (status !in 200..299) {
                return null
            }

            val rawBytes = connection.inputStream.use { input ->
                readBoundedBytes(input, MAX_NETWORK_IMAGE_BYTES)
            } ?: return null
            decodeBitmapBytes(rawBytes)
        } catch (e: Exception) {
            Log.w(TAG, "Failed to download artwork from $urlString: ${e.message}")
            null
        } finally {
            connection?.disconnect()
        }
    }

    internal fun loadContentUriBitmap(uri: Uri): Bitmap? {
        if (MediaMetadataSanitizer.isVaultIsolatedPath(uri.toString())) {
            return null
        }
        val streamBitmap = try {
            contentSource.openStream(uri)?.use { stream ->
                readBoundedBytes(stream, MAX_NETWORK_IMAGE_BYTES)?.let(::decodeBitmapBytes)
            }
        } catch (e: Exception) {
            Log.w(TAG, "Stream open failed for content URI $uri: ${e.message}")
            null
        }
        if (streamBitmap != null) {
            return streamBitmap
        }

        return try {
            val embedded = contentSource.extractEmbeddedPicture(uri) ?: return null
            if (embedded.size <= MAX_NETWORK_IMAGE_BYTES) {
                decodeBitmapBytes(embedded)
            } else {
                null
            }
        } catch (e: Exception) {
            Log.w(TAG, "Failed to extract artwork from content URI $uri: ${e.message}")
            null
        }
    }

    private fun extractEmbeddedBitmapFromFile(path: String): Bitmap? {
        if (MediaMetadataSanitizer.isVaultIsolatedPath(path)) {
            return null
        }
        val file = File(path)
        if (!file.exists() || !file.isFile) {
            return null
        }
        val lower = path.lowercase()
        if (lower.endsWith(".jpg") || lower.endsWith(".jpeg") || lower.endsWith(".png") || lower.endsWith(".webp")) {
            return try {
                val bytes = file.inputStream().use { input ->
                    readBoundedBytes(input, MAX_NETWORK_IMAGE_BYTES)
                } ?: return null
                decodeBitmapBytes(bytes)
            } catch (e: Exception) {
                Log.w(TAG, "Failed to read image file $path: ${e.message}")
                null
            }
        }
        val retriever = MediaMetadataRetriever()
        return try {
            retriever.setDataSource(path)
            val embedded = retriever.embeddedPicture ?: return null
            if (embedded.size <= MAX_NETWORK_IMAGE_BYTES) decodeBitmapBytes(embedded) else null
        } catch (e: Exception) {
            Log.w(TAG, "Failed to extract embedded artwork for $path: ${e.message}")
            null
        } finally {
            try {
                retriever.release()
            } catch (_: Exception) {
            }
        }
    }

    private fun readBoundedBytes(input: InputStream, maxBytes: Int): ByteArray? {
        val buffer = ByteArrayOutputStream()
        val chunk = ByteArray(8 * 1024)
        var totalRead = 0
        while (true) {
            val n = input.read(chunk)
            if (n <= 0) break
            totalRead += n
            if (totalRead > maxBytes) {
                return null
            }
            buffer.write(chunk, 0, n)
        }
        return buffer.toByteArray()
    }

    private fun decodeBitmapBytes(rawBytes: ByteArray): Bitmap? {
        customBitmapDecoder?.let { return it(rawBytes) }
        return decodeSampledBitmap(rawBytes)
    }

    private fun decodeSampledBitmap(rawBytes: ByteArray): Bitmap? {
        if (rawBytes.isEmpty()) return null
        val bounds = BitmapFactory.Options().apply {
            inJustDecodeBounds = true
        }
        BitmapFactory.decodeByteArray(rawBytes, 0, rawBytes.size, bounds)
        val srcW = bounds.outWidth
        val srcH = bounds.outHeight
        if (srcW <= 0 || srcH <= 0) {
            return null
        }

        var inSampleSize = 1
        while ((srcW / inSampleSize) >= MAX_ARTWORK_DIMENSION * 2 &&
            (srcH / inSampleSize) >= MAX_ARTWORK_DIMENSION * 2
        ) {
            inSampleSize *= 2
        }

        val decodeOpts = BitmapFactory.Options().apply {
            this.inSampleSize = inSampleSize
            inPreferredConfig = Bitmap.Config.ARGB_8888
        }
        val sampled = BitmapFactory.decodeByteArray(rawBytes, 0, rawBytes.size, decodeOpts)
            ?: return null

        val currentMax = maxOf(sampled.width, sampled.height)
        if (currentMax <= MAX_ARTWORK_DIMENSION) {
            return sampled
        }

        val scale = MAX_ARTWORK_DIMENSION.toFloat() / currentMax.toFloat()
        val targetW = maxOf(1, (sampled.width * scale).toInt())
        val targetH = maxOf(1, (sampled.height * scale).toInt())
        return Bitmap.createScaledBitmap(sampled, targetW, targetH, true).also { scaled ->
            if (scaled !== sampled) {
                sampled.recycle()
            }
        }
    }
}
