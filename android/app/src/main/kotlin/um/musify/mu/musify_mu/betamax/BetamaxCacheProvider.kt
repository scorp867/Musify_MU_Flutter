package um.musify.mu.musify_mu.betamax

import android.content.Context
import android.net.Uri
import android.util.Log
import androidx.annotation.OptIn
import androidx.media3.common.util.UnstableApi
import androidx.media3.database.StandaloneDatabaseProvider
import androidx.media3.datasource.DataSource
import androidx.media3.datasource.DataSpec
import androidx.media3.datasource.cache.CacheDataSource
import androidx.media3.datasource.cache.CacheKeyFactory
import androidx.media3.datasource.cache.LeastRecentlyUsedCacheEvictor
import androidx.media3.datasource.cache.SimpleCache
import java.io.File
import java.util.Locale

/**
 * Process-wide Media3 [SimpleCache] singleton and Spotify CDN [CacheKeyFactory].
 *
 * Replicates Spotify Betamax's video cache layer (`f3a`, `e3a`, `b6a`):
 * - Uses [LeastRecentlyUsedCacheEvictor] bounded to 200 MiB under
 *   `context.cacheDir/betamax_video_cache` backed by [StandaloneDatabaseProvider].
 * - [SpotifyCacheKeyFactory] strips volatile CDN authentication/expiry query
 *   parameters from signed segment URLs while preserving path and Media3's
 *   native `(key, position, length)` byte-range caching semantics.
 */
@OptIn(UnstableApi::class)
object BetamaxCacheProvider {
    private const val TAG = "[BETAMAX-CACHE]"
    private const val CACHE_DIR_NAME = "betamax_video_cache"
    private const val MAX_CACHE_BYTES: Long = 200L * 1024L * 1024L // 200 MiB

    private val lock = Any()
    @Volatile
    private var simpleCache: SimpleCache? = null
    @Volatile
    private var databaseProvider: StandaloneDatabaseProvider? = null

    /**
     * Exact Spotify `e3a`-equivalent [CacheKeyFactory] that normalizes signed CDN
     * URLs by stripping volatile auth/token/signature query parameters so segments
     * reuse cached spans across refreshed CDN tokens.
     */
    val cacheKeyFactory: CacheKeyFactory = SpotifyCacheKeyFactory

    fun getCache(context: Context): SimpleCache {
        simpleCache?.let { return it }
        synchronized(lock) {
            simpleCache?.let { return it }
            val appContext = context.applicationContext
            val cacheDir = File(appContext.cacheDir, CACHE_DIR_NAME)
            if (!cacheDir.exists()) {
                cacheDir.mkdirs()
            }
            val dbProvider = databaseProvider ?: StandaloneDatabaseProvider(appContext).also {
                databaseProvider = it
            }
            val evictor = LeastRecentlyUsedCacheEvictor(MAX_CACHE_BYTES)
            val created = SimpleCache(cacheDir, evictor, dbProvider)
            simpleCache = created
            Log.i(TAG, "Initialized Betamax SimpleCache (${MAX_CACHE_BYTES / (1024 * 1024)} MiB) at ${cacheDir.absolutePath}")
            return created
        }
    }

    /**
     * Wraps [upstreamFactory] in a [CacheDataSource.Factory] using the singleton
     * [SimpleCache] and [SpotifyCacheKeyFactory] when [useSimpleCache] is true.
     */
    fun wrapWithCache(
        context: Context,
        upstreamFactory: DataSource.Factory,
        useSimpleCache: Boolean
    ): DataSource.Factory {
        if (!useSimpleCache) {
            return upstreamFactory
        }
        return CacheDataSource.Factory()
            .setCache(getCache(context))
            .setUpstreamDataSourceFactory(upstreamFactory)
            .setCacheKeyFactory(SpotifyCacheKeyFactory)
            .setFlags(CacheDataSource.FLAG_IGNORE_CACHE_ON_ERROR)
    }

    /**
     * Releases the singleton cache only if explicitly requested during full process
     * teardown tests. In production Android processes, Media3 recommends keeping
     * [SimpleCache] open for the process lifetime because creating a second instance
     * against the same directory throws [IllegalStateException].
     */
    fun release() {
        synchronized(lock) {
            try {
                simpleCache?.release()
            } catch (e: Exception) {
                Log.w(TAG, "Error releasing Betamax SimpleCache: ${e.message}")
            } finally {
                simpleCache = null
            }
        }
    }
}

@OptIn(UnstableApi::class)
object SpotifyCacheKeyFactory : CacheKeyFactory {
    private val volatileQueryParamNames: Set<String> = setOf(
        "__token__",
        "token",
        "hdnts",
        "hdnea",
        "exp",
        "expires",
        "expiry",
        "signature",
        "sig",
        "key-pair-id",
        "policy",
        "hmac",
        "verify",
        "auth",
        "hash",
        "e",
        "t",
        "x-amz-signature",
        "x-amz-credential",
        "x-amz-date",
        "x-amz-expires",
        "x-amz-security-token",
        "x-amz-signedheaders",
        "x-amz-algorithm",
        "x-goog-signature",
        "x-goog-expires",
        "x-goog-date",
        "x-goog-credential",
        "x-goog-algorithm",
        "x-goog-signedheaders",
        "x-rid"
    )

    override fun buildCacheKey(dataSpec: DataSpec): String {
        val explicitKey = dataSpec.key
        if (!explicitKey.isNullOrEmpty()) {
            return explicitKey
        }
        return normalizeUriForCacheKey(dataSpec.uri)
    }

    internal fun normalizeUriForCacheKey(uri: Uri): String {
        if (!uri.isHierarchical) {
            return uri.toString()
        }
        val rawQuery = uri.encodedQuery
        if (rawQuery.isNullOrEmpty() && uri.fragment == null) {
            return uri.toString()
        }

        val retainedParams = mutableListOf<Pair<String, String>>()
        if (!rawQuery.isNullOrEmpty()) {
            val parts = rawQuery.split('&')
            for (part in parts) {
                if (part.isEmpty()) continue
                val eqIdx = part.indexOf('=')
                // Spotify/Fastly/Akamai signed URLs often append a bare unnamed token
                // (e.g., `?1730000000_abcdef...` with no '='). Strip bare tokens.
                if (eqIdx <= 0) continue
                val rawName = Uri.decode(part.substring(0, eqIdx))
                if (isVolatileParam(rawName)) continue
                val rawValue = part.substring(eqIdx + 1)
                retainedParams.add(rawName to rawValue)
            }
        }

        val builder = uri.buildUpon()
            .clearQuery()
            .fragment(null)

        if (retainedParams.isNotEmpty()) {
            retainedParams.sortBy { it.first }
            val queryString = retainedParams.joinToString("&") { (k, v) ->
                "${Uri.encode(k)}=$v"
            }
            builder.encodedQuery(queryString)
        }
        return builder.build().toString()
    }

    private fun isVolatileParam(name: String): Boolean {
        val lower = name.lowercase(Locale.ROOT)
        if (lower in volatileQueryParamNames) {
            return true
        }
        return lower.contains("token") ||
            lower.contains("signature") ||
            lower.contains("expires") ||
            lower.contains("hmac") ||
            lower.contains("verify") ||
            lower.startsWith("x-amz-") ||
            lower.startsWith("x-goog-")
    }
}
