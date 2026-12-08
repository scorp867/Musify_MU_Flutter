package um.musify.mu.musify_mu.media

import java.io.ByteArrayOutputStream

/**
 * Canonical transport states published by the playback bridge to Android OS
 * [android.support.v4.media.session.MediaSessionCompat] and [MediaPlaybackService].
 */
enum class PlaybackTransportState(val wireName: String) {
    PLAYING("playing"),
    PAUSED("paused"),
    BUFFERING("buffering"),
    STOPPED("stopped");

    val isActiveAudio: Boolean
        get() = this == PLAYING || this == BUFFERING

    val isSessionAlive: Boolean
        get() = this != STOPPED

    companion object {
        fun fromWireName(raw: String?): PlaybackTransportState {
            return when (raw?.trim()?.lowercase()) {
                "playing" -> PLAYING
                "paused" -> PAUSED
                "buffering" -> BUFFERING
                else -> STOPPED
            }
        }
    }
}

/**
 * Immutable snapshot of playback transport, position anchor, capabilities, and routing.
 */
data class PlaybackSnapshot(
    val state: PlaybackTransportState = PlaybackTransportState.STOPPED,
    val positionMs: Long = 0L,
    val durationMs: Long = 0L,
    val playbackSpeed: Double = 1.0,
    val timestampMs: Long = 0L,
    val canPlay: Boolean = true,
    val canPause: Boolean = true,
    val canSkipNext: Boolean = true,
    val canSkipPrevious: Boolean = true,
    val canSeek: Boolean = true,
    val isRemoteSession: Boolean = false,
    val isLocalFile: Boolean = false,
)

/**
 * Immutable snapshot of track metadata displayed on lockscreen, notification,
 * Android Auto, and Bluetooth AVRCP.
 */
data class TrackMetadataSnapshot(
    val trackId: String = "",
    val title: String = "",
    val artist: String = "",
    val album: String = "",
    val durationMs: Long = 0L,
    val artworkUri: String? = null,
    val localFilePath: String? = null,
    val isVaultMasked: Boolean = false,
    val isVaultTrack: Boolean = false,
)

/**
 * Enforces defense-in-depth metadata sanitization so masked Secure Vault tracks
 * never leak real titles, artwork URIs, file paths, or track identifiers onto
 * Android OS public surfaces (lockscreen, notification shade, Android Auto, AVRCP).
 */
object MediaMetadataSanitizer {
    const val MASKED_TRACK_ID = "musify:vault:masked"
    const val DEFAULT_DECOY_TITLE = "System Audio"
    const val DEFAULT_DECOY_ARTIST = "Media Service"
    const val DEFAULT_DECOY_ALBUM = "Internal Playback"
    private const val VAULT_NOMEDIA_MARKER = "vault_media/.nomedia"

    fun sanitize(raw: TrackMetadataSnapshot): TrackMetadataSnapshot {
        val hasVaultPath = isVaultIsolatedPath(raw.localFilePath) ||
            isVaultIsolatedPath(raw.artworkUri) ||
            isVaultIsolatedPath(raw.trackId)

        if (raw.isVaultMasked) {
            return TrackMetadataSnapshot(
                trackId = MASKED_TRACK_ID,
                title = raw.title.trim().ifEmpty { DEFAULT_DECOY_TITLE },
                artist = raw.artist.trim().ifEmpty { DEFAULT_DECOY_ARTIST },
                album = raw.album.trim().ifEmpty { DEFAULT_DECOY_ALBUM },
                durationMs = raw.durationMs.coerceAtLeast(0L),
                artworkUri = null,
                localFilePath = null,
                isVaultMasked = true,
                isVaultTrack = true,
            )
        }

        val safeArtwork = normalizeArtworkUri(raw.artworkUri)?.takeUnless {
            raw.isVaultTrack && isVaultIsolatedPath(it)
        }
        val safeLocalPath = raw.localFilePath
            ?.trim()
            ?.takeIf { it.isNotEmpty() && !isVaultIsolatedPath(it) }

        val effectiveSafeArtwork = if (hasVaultPath && isVaultIsolatedPath(safeArtwork)) {
            null
        } else {
            safeArtwork
        }

        return raw.copy(
            trackId = if (hasVaultPath) MASKED_TRACK_ID else raw.trackId.trim(),
            title = raw.title.trim(),
            artist = raw.artist.trim(),
            album = raw.album.trim(),
            durationMs = raw.durationMs.coerceAtLeast(0L),
            artworkUri = effectiveSafeArtwork,
            localFilePath = safeLocalPath,
        )
    }

    fun isVaultIsolatedPath(value: String?): Boolean {
        if (value.isNullOrBlank()) return false
        val normalized = normalizePathForVaultCheck(value)
        return normalized.contains(VAULT_NOMEDIA_MARKER)
    }

    private fun normalizePathForVaultCheck(raw: String): String {
        var current = raw
        // Decode up to two percent-encoding passes (%2F / %252F) without touching '+'.
        repeat(2) {
            val decoded = percentDecodeUtf8PreservingPlus(current)
            if (decoded == current) return@repeat
            current = decoded
        }
        return current
            .replace('\\', '/')
            .replace(Regex("/+"), "/")
            .lowercase()
    }

    private fun percentDecodeUtf8PreservingPlus(input: String): String {
        if (!input.contains('%')) return input
        val out = ByteArrayOutputStream(input.length)
        var i = 0
        var changed = false
        while (i < input.length) {
            val ch = input[i]
            if (ch == '%' && i + 2 < input.length) {
                val hi = input[i + 1].digitToIntOrNull(16)
                val lo = input[i + 2].digitToIntOrNull(16)
                if (hi != null && lo != null) {
                    out.write((hi shl 4) or lo)
                    i += 3
                    changed = true
                    continue
                }
            }
            val charBytes = ch.toString().toByteArray(Charsets.UTF_8)
            out.write(charBytes, 0, charBytes.size)
            i++
        }
        return if (changed) String(out.toByteArray(), Charsets.UTF_8) else input
    }

    fun normalizeArtworkUri(rawUri: String?): String? {
        val trimmed = rawUri?.trim()?.takeIf { it.isNotEmpty() } ?: return null
        if (trimmed.startsWith("spotify:image:")) {
            val imageId = trimmed.substringAfterLast(':')
            if (imageId.isNotEmpty()) {
                return "https://i.scdn.co/image/$imageId"
            }
            return null
        }
        return trimmed
    }
}
