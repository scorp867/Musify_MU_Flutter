package um.musify.mu.musify_mu.betamax

import android.content.Context
import android.net.Uri
import android.util.Base64
import android.util.Log
import androidx.annotation.OptIn
import androidx.media3.common.C
import androidx.media3.common.DrmInitData
import androidx.media3.common.Format
import androidx.media3.common.MediaItem
import androidx.media3.common.MimeTypes
import androidx.media3.common.util.UnstableApi
import androidx.media3.common.util.Util
import androidx.media3.datasource.DataSource
import androidx.media3.datasource.DataSpec
import androidx.media3.datasource.DefaultHttpDataSource
import androidx.media3.datasource.HttpDataSource
import androidx.media3.datasource.TransferListener
import androidx.media3.exoplayer.dash.DashMediaSource
import androidx.media3.exoplayer.dash.manifest.AdaptationSet
import androidx.media3.exoplayer.dash.manifest.BaseUrl
import androidx.media3.exoplayer.dash.manifest.DashManifest
import androidx.media3.exoplayer.dash.manifest.Period
import androidx.media3.exoplayer.dash.manifest.RangedUri
import androidx.media3.exoplayer.dash.manifest.Representation
import androidx.media3.exoplayer.dash.manifest.SegmentBase
import androidx.media3.exoplayer.dash.manifest.UrlTemplate
import androidx.media3.exoplayer.drm.DrmSessionManager
import androidx.media3.exoplayer.hls.HlsMediaSource
import androidx.media3.exoplayer.source.ClippingMediaSource
import androidx.media3.exoplayer.source.MediaSource
import androidx.media3.exoplayer.source.MergingMediaSource
import androidx.media3.exoplayer.source.ProgressiveMediaSource
import androidx.media3.exoplayer.source.SingleSampleMediaSource
import androidx.media3.extractor.mp4.PsshAtomUtil
import java.nio.ByteBuffer
import java.util.UUID

/**
 * Translates the Dart `mediaPlan` map (`master_video_contract.md` §2.1) into a Media3
 * [MediaSource] supporting:
 * - `"spotify_adaptive"`: Synthetic Media3 [DashManifest] with [SegmentBase.SegmentTemplate]
 *   (`timescale = 1`, `duration = segmentLengthSec`, `startNumber = 0`, `{{segment_timestamp}}`
 *   -> `$Time$`), multi-CDN [BaseUrl]s, Widevine [DrmInitData] (from `psshBase64` or synthesized
 *   via [PsshAtomUtil.buildPsshAtom]), and [BetamaxDrmBridge] forced-L3 DRM.
 * - `"hls"`: [HlsMediaSource.Factory] + [BetamaxCacheProvider] + optional DRM & subtitles.
 * - `"progressive"`: [ProgressiveMediaSource.Factory] + [BetamaxCacheProvider] + optional DRM & subtitles.
 *
 * Injects per-request `X-rid` UUID headers on all upstream HTTP requests matching `k4g.java`.
 */
@OptIn(UnstableApi::class)
object SpotifyDashManifestFactory {
    private const val TAG = "[BETAMAX-DASH]"
    private const val HTTP_CONNECT_TIMEOUT_MS = 15_000
    private const val HTTP_READ_TIMEOUT_MS = 15_000
    private val EXCLUDED_ADAPTIVE_MIME_TYPES = setOf("video/mp2t", "audio/mp2t")

    fun createMediaSource(
        context: Context,
        mediaPlan: Map<*, *>,
        useSimpleCache: Boolean,
        endPositionMs: Long?,
        reusableDrmProvider: ((
            videoLicenseUrl: String?,
            audioLicenseUrl: String?,
            headers: Map<String, String>,
            forceL3: Boolean,
            useAudioLicense: Boolean
        ) -> DrmSessionManager)? = null
    ): MediaSource {
        val sourceType = (mediaPlan["sourceType"] as? String)?.trim()
            ?: throw IllegalArgumentException("mediaPlan missing required 'sourceType'")

        val planHeaders = extractStringMap(mediaPlan["headers"])
        val drmMap = mediaPlan["drm"] as? Map<*, *>
        val subtitlesList = extractMapList(mediaPlan["subtitles"])

        val httpFactory = createXRidHttpDataSourceFactory(planHeaders)
        val cachedDataSourceFactory = BetamaxCacheProvider.wrapWithCache(
            context = context,
            upstreamFactory = httpFactory,
            useSimpleCache = useSimpleCache
        )

        val primarySource: MediaSource
        val durationMsForSubtitles: Long

        when (sourceType) {
            "spotify_adaptive" -> {
                val durationMs = extractLong(mediaPlan["durationMs"]) ?: 0L
                val segmentLengthSec = (extractLong(mediaPlan["segmentLengthSec"]) ?: 4L)
                    .coerceAtLeast(1L)
                val baseUrls = extractStringList(mediaPlan["baseUrls"])
                val videoProfiles = extractMapList(mediaPlan["videoProfiles"])
                val audioProfiles = extractMapList(mediaPlan["audioProfiles"])

                val useAudioLicense = videoProfiles.isEmpty() && audioProfiles.isNotEmpty()
                val drmSessionManager = buildDrmSessionManager(
                    drmMap = drmMap,
                    fallbackHeaders = planHeaders,
                    useAudioLicense = useAudioLicense,
                    reusableDrmProvider = reusableDrmProvider
                )

                val dashManifest = buildDashManifest(
                    durationMs = durationMs,
                    segmentLengthSec = segmentLengthSec,
                    baseUrls = baseUrls,
                    videoProfiles = videoProfiles,
                    audioProfiles = audioProfiles
                )

                val dashFactory = DashMediaSource.Factory(cachedDataSourceFactory)
                if (drmSessionManager != null) {
                    dashFactory.setDrmSessionManagerProvider { drmSessionManager }
                }
                primarySource = dashFactory.createMediaSource(dashManifest)
                durationMsForSubtitles = durationMs
            }

            "hls" -> {
                val url = (mediaPlan["url"] as? String)?.trim()
                if (url.isNullOrEmpty()) {
                    throw IllegalArgumentException("HLS mediaPlan missing required 'url'")
                }
                val drmSessionManager = buildDrmSessionManager(
                    drmMap = drmMap,
                    fallbackHeaders = planHeaders,
                    useAudioLicense = false,
                    reusableDrmProvider = reusableDrmProvider
                )
                val hlsFactory = HlsMediaSource.Factory(cachedDataSourceFactory)
                if (drmSessionManager != null) {
                    hlsFactory.setDrmSessionManagerProvider { drmSessionManager }
                }
                val mediaItem = MediaItem.Builder()
                    .setUri(Uri.parse(url))
                    .setMimeType(MimeTypes.APPLICATION_M3U8)
                    .build()
                primarySource = hlsFactory.createMediaSource(mediaItem)
                durationMsForSubtitles = extractLong(mediaPlan["durationMs"]) ?: 0L
            }

            "progressive" -> {
                val url = (mediaPlan["url"] as? String)?.trim()
                if (url.isNullOrEmpty()) {
                    throw IllegalArgumentException("Progressive mediaPlan missing required 'url'")
                }
                val drmSessionManager = buildDrmSessionManager(
                    drmMap = drmMap,
                    fallbackHeaders = planHeaders,
                    useAudioLicense = false,
                    reusableDrmProvider = reusableDrmProvider
                )
                val progressiveFactory = ProgressiveMediaSource.Factory(cachedDataSourceFactory)
                if (drmSessionManager != null) {
                    progressiveFactory.setDrmSessionManagerProvider { drmSessionManager }
                }
                val mediaItem = MediaItem.Builder()
                    .setUri(Uri.parse(url))
                    .build()
                primarySource = progressiveFactory.createMediaSource(mediaItem)
                durationMsForSubtitles = extractLong(mediaPlan["durationMs"]) ?: 0L
            }

            else -> throw IllegalArgumentException("Unsupported mediaPlan sourceType: $sourceType")
        }

        val mergedSource = mergeSubtitlesIfPresent(
            primarySource = primarySource,
            subtitles = subtitlesList,
            dataSourceFactory = cachedDataSourceFactory,
            durationMs = durationMsForSubtitles
        )

        return if (endPositionMs != null && endPositionMs > 0L) {
            ClippingMediaSource(mergedSource, 0L, Util.msToUs(endPositionMs))
        } else {
            mergedSource
        }
    }

    private fun buildDashManifest(
        durationMs: Long,
        segmentLengthSec: Long,
        baseUrls: List<String>,
        videoProfiles: List<Map<*, *>>,
        audioProfiles: List<Map<*, *>>
    ): DashManifest {
        val baseUrlObjects = if (baseUrls.isNotEmpty()) {
            baseUrls.map { BaseUrl(it) }
        } else {
            listOf(BaseUrl(""))
        }

        val filteredVideoProfiles = videoProfiles.filterNot { isExcludedAdaptiveProfile(it) }
        val filteredAudioProfiles = audioProfiles.filterNot { isExcludedAdaptiveProfile(it) }

        val adaptationSets = mutableListOf<AdaptationSet>()
        var nextAdaptationSetId = 0L

        if (filteredVideoProfiles.isNotEmpty()) {
            // Group video representations by codec family (matching lq81.m60980e) so
            // Media3 never mixes incompatible codecs (e.g. av01/vp09/avc1/hev1) inside
            // a single adaptive switching set.
            val groupedVideo = LinkedHashMap<String, MutableList<Representation>>()
            for (profile in filteredVideoProfiles) {
                val rep = buildVideoRepresentation(profile, segmentLengthSec, baseUrlObjects)
                val groupKey = resolveVideoAdaptationGroupKey(rep.format)
                groupedVideo.getOrPut(groupKey) { mutableListOf() }.add(rep)
            }
            for ((_, reps) in groupedVideo) {
                adaptationSets.add(
                    AdaptationSet(
                        /* id= */ nextAdaptationSetId++,
                        /* type= */ C.TRACK_TYPE_VIDEO,
                        /* representations= */ reps,
                        /* accessibilityDescriptors= */ emptyList(),
                        /* essentialProperties= */ emptyList(),
                        /* supplementalProperties= */ emptyList()
                    )
                )
            }
        }

        if (filteredAudioProfiles.isNotEmpty()) {
            // Mirror g121.java:900-915, 1038-1040: group audio representations into
            // separate AdaptationSets per (language, sampleMimeType).
            val groupedAudio = LinkedHashMap<String, MutableList<Representation>>()
            for (profile in filteredAudioProfiles) {
                val rep = buildAudioRepresentation(profile, segmentLengthSec, baseUrlObjects)
                val langKey = rep.format.language?.lowercase().orEmpty()
                val mimeKey = rep.format.sampleMimeType.orEmpty()
                val groupKey = "$langKey|$mimeKey"
                groupedAudio.getOrPut(groupKey) { mutableListOf() }.add(rep)
            }
            for ((_, reps) in groupedAudio) {
                adaptationSets.add(
                    AdaptationSet(
                        /* id= */ nextAdaptationSetId++,
                        /* type= */ C.TRACK_TYPE_AUDIO,
                        /* representations= */ reps,
                        /* accessibilityDescriptors= */ emptyList(),
                        /* essentialProperties= */ emptyList(),
                        /* supplementalProperties= */ emptyList()
                    )
                )
            }
        }

        if (adaptationSets.isEmpty()) {
            throw IllegalArgumentException(
                "spotify_adaptive mediaPlan requires at least one supported videoProfile or audioProfile"
            )
        }

        val sampleVideo = filteredVideoProfiles.firstOrNull()
        val sampleAudio = filteredAudioProfiles.firstOrNull()
        Log.i(
            TAG,
            "Built DashManifest durationMs=$durationMs segLenSec=$segmentLengthSec " +
                "baseUrls=${baseUrls.size} videoSets=${adaptationSets.count { it.type == C.TRACK_TYPE_VIDEO }} " +
                "videoProfiles=${filteredVideoProfiles.size}/${videoProfiles.size} " +
                "audioSets=${adaptationSets.count { it.type == C.TRACK_TYPE_AUDIO }} " +
                "audioProfiles=${filteredAudioProfiles.size}/${audioProfiles.size} " +
                "sampleVideo=(mime=${sampleVideo?.get("mimeType")} codec=${sampleVideo?.get("codec")} " +
                "enc=${sampleVideo?.get("encryptionScheme")} lic=${sampleVideo?.get("licenseServerUrl")} " +
                "psshB64Len=${(sampleVideo?.get("psshBase64") as? String)?.length ?: 0}) " +
                "sampleAudio=(mime=${sampleAudio?.get("mimeType")} codec=${sampleAudio?.get("codec")} " +
                "enc=${sampleAudio?.get("encryptionScheme")} lic=${sampleAudio?.get("licenseServerUrl")} " +
                "psshB64Len=${(sampleAudio?.get("psshBase64") as? String)?.length ?: 0})"
        )

        val period = Period("0", 0L, adaptationSets)
        val manifestDurationMs = if (durationMs > 0L) durationMs else C.TIME_UNSET
        return DashManifest(
            /* availabilityStartTimeMs= */ C.TIME_UNSET,
            /* durationMs= */ manifestDurationMs,
            /* minBufferTimeMs= */ BetamaxLoadControlFactory.BUFFER_FOR_PLAYBACK_MS.toLong(),
            /* dynamic= */ false,
            /* minUpdatePeriodMs= */ C.TIME_UNSET,
            /* timeShiftBufferDepthMs= */ C.TIME_UNSET,
            /* suggestedPresentationDelayMs= */ C.TIME_UNSET,
            /* publishTimeMs= */ C.TIME_UNSET,
            /* programInformation= */ null,
            /* utcTiming= */ null,
            /* serviceDescription= */ null,
            /* location= */ null,
            /* periods= */ listOf(period)
        )
    }

    private fun isExcludedAdaptiveProfile(profile: Map<*, *>): Boolean {
        val mime = (profile["mimeType"] as? String)?.trim()?.lowercase().orEmpty()
        return mime in EXCLUDED_ADAPTIVE_MIME_TYPES
    }

    private fun resolveVideoAdaptationGroupKey(format: Format): String {
        val codec = format.codecs?.trim()?.lowercase().orEmpty()
        return when {
            codec.startsWith("av01") -> "av1"
            codec.startsWith("hev1") || codec.startsWith("hvc1") -> "h265"
            codec.startsWith("vp09") || codec.startsWith("vp9") -> "vp9"
            codec.startsWith("avc1") || codec.startsWith("avc3") -> "h264"
            else -> format.sampleMimeType ?: format.containerMimeType ?: "video"
        }
    }

    private fun buildVideoRepresentation(
        profile: Map<*, *>,
        segmentLengthSec: Long,
        baseUrls: List<BaseUrl>
    ): Representation {
        val id = extractInt(profile["id"])
            ?: throw IllegalArgumentException("videoProfile missing 'id'")
        val bitrate = extractInt(profile["bitrate"]) ?: Format.NO_VALUE
        val maxBitrate = extractInt(profile["maxBitrate"]) ?: bitrate
        val codec = (profile["codec"] as? String)?.trim().orEmpty()
        val width = extractInt(profile["width"]) ?: Format.NO_VALUE
        val height = extractInt(profile["height"]) ?: Format.NO_VALUE
        val containerMime = (profile["mimeType"] as? String)?.trim()?.takeIf { it.isNotEmpty() }
            ?: MimeTypes.VIDEO_MP4
        val initUrl = (profile["initUrl"] as? String)?.trim()
            ?: throw IllegalArgumentException("videoProfile($id) missing 'initUrl'")
        val segmentTemplateUrl = (profile["segmentTemplateUrl"] as? String)?.trim()
            ?: throw IllegalArgumentException("videoProfile($id) missing 'segmentTemplateUrl'")

        val sampleMime = resolveSampleMimeType(codec, containerMime)
        val drmInitData = buildDrmInitData(
            psshBase64 = profile["psshBase64"] as? String,
            keyIdBase64 = profile["keyIdBase64"] as? String,
            encryptionScheme = profile["encryptionScheme"] as? String,
            licenseServerUrl = profile["licenseServerUrl"] as? String
        )

        val formatBuilder = Format.Builder()
            .setId(id.toString())
            .setContainerMimeType(containerMime)
            .setSampleMimeType(sampleMime)
            .setAverageBitrate(bitrate)
            .setPeakBitrate(maxBitrate)
            .setWidth(width)
            .setHeight(height)

        if (codec.isNotEmpty()) {
            formatBuilder.setCodecs(codec)
        }
        if (drmInitData != null) {
            formatBuilder.setDrmInitData(drmInitData)
        }

        val segmentTemplate = buildSegmentTemplate(
            profileId = id,
            initUrl = initUrl,
            segmentTemplateUrl = segmentTemplateUrl,
            segmentLengthSec = segmentLengthSec
        )
        return Representation.newInstance(
            Representation.REVISION_ID_DEFAULT,
            formatBuilder.build(),
            baseUrls,
            segmentTemplate
        )
    }

    private fun buildAudioRepresentation(
        profile: Map<*, *>,
        segmentLengthSec: Long,
        baseUrls: List<BaseUrl>
    ): Representation {
        val id = extractInt(profile["id"])
            ?: throw IllegalArgumentException("audioProfile missing 'id'")
        val bitrate = extractInt(profile["bitrate"]) ?: Format.NO_VALUE
        val maxBitrate = extractInt(profile["maxBitrate"]) ?: bitrate
        val codec = (profile["codec"] as? String)?.trim().orEmpty()
        val language = (profile["language"] as? String)?.trim()?.takeIf { it.isNotEmpty() }
        val originalLanguage = (profile["originalLanguage"] as? Boolean) ?: false
        val containerMime = (profile["mimeType"] as? String)?.trim()?.takeIf { it.isNotEmpty() }
            ?: MimeTypes.AUDIO_MP4
        val initUrl = (profile["initUrl"] as? String)?.trim()
            ?: throw IllegalArgumentException("audioProfile($id) missing 'initUrl'")
        val segmentTemplateUrl = (profile["segmentTemplateUrl"] as? String)?.trim()
            ?: throw IllegalArgumentException("audioProfile($id) missing 'segmentTemplateUrl'")

        val sampleMime = resolveSampleMimeType(codec, containerMime)
        val drmInitData = buildDrmInitData(
            psshBase64 = profile["psshBase64"] as? String,
            keyIdBase64 = profile["keyIdBase64"] as? String,
            encryptionScheme = profile["encryptionScheme"] as? String,
            licenseServerUrl = profile["licenseServerUrl"] as? String
        )

        val formatBuilder = Format.Builder()
            .setId(id.toString())
            .setContainerMimeType(containerMime)
            .setSampleMimeType(sampleMime)
            .setAverageBitrate(bitrate)
            .setPeakBitrate(maxBitrate)
            // Mirror g121.java:953-959: ROLE_FLAG_MAIN (1) for original_language,
            // ROLE_FLAG_DUB (16) for dubbed alternates, plus SELECTION_FLAG_DEFAULT.
            .setRoleFlags(if (originalLanguage) C.ROLE_FLAG_MAIN else C.ROLE_FLAG_DUB)
            .setSelectionFlags(if (originalLanguage) C.SELECTION_FLAG_DEFAULT else 0)

        if (codec.isNotEmpty()) {
            formatBuilder.setCodecs(codec)
        }
        if (language != null) {
            formatBuilder.setLanguage(language)
        }
        if (drmInitData != null) {
            formatBuilder.setDrmInitData(drmInitData)
        }

        val segmentTemplate = buildSegmentTemplate(
            profileId = id,
            initUrl = initUrl,
            segmentTemplateUrl = segmentTemplateUrl,
            segmentLengthSec = segmentLengthSec
        )
        return Representation.newInstance(
            Representation.REVISION_ID_DEFAULT,
            formatBuilder.build(),
            baseUrls,
            segmentTemplate
        )
    }

    private fun buildSegmentTemplate(
        profileId: Int,
        initUrl: String,
        segmentTemplateUrl: String,
        segmentLengthSec: Long
    ): SegmentBase.SegmentTemplate {
        val resolvedInitUrl = initUrl.replace("{{profile_id}}", profileId.toString())
        // Escape any literal '$' in signed CDN URLs before introducing DASH `$Time$` placeholder.
        val compiledInit = UrlTemplate.compile(resolvedInitUrl.replace("$", "$$"))
        val compiledMedia = UrlTemplate.compile(
            segmentTemplateUrl
                .replace("$", "$$")
                .replace("{{profile_id}}", profileId.toString())
                .replace("{{segment_timestamp}}", "\$Time\$")
        )
        return SegmentBase.SegmentTemplate(
            /* initialization= */ RangedUri(resolvedInitUrl, 0L, C.LENGTH_UNSET.toLong()),
            /* timescale= */ 1L,
            /* presentationTimeOffset= */ 0L,
            /* startNumber= */ 0L,
            /* endNumber= */ C.INDEX_UNSET.toLong(),
            /* duration= */ segmentLengthSec,
            /* segmentTimeline= */ null,
            /* availabilityTimeOffsetUs= */ C.TIME_UNSET,
            /* initializationTemplate= */ compiledInit,
            /* mediaTemplate= */ compiledMedia,
            /* timeShiftBufferDepthUs= */ C.TIME_UNSET,
            /* periodStartUnixTimeMs= */ C.TIME_UNSET
        )
    }

    private fun buildDrmInitData(
        psshBase64: String?,
        keyIdBase64: String?,
        encryptionScheme: String?,
        licenseServerUrl: String?
    ): DrmInitData? {
        val psshBytes: ByteArray = when {
            !psshBase64.isNullOrBlank() -> {
                val decoded = Base64.decode(psshBase64.trim(), Base64.DEFAULT)
                if (PsshAtomUtil.parsePsshAtom(decoded) != null) {
                    decoded
                } else {
                    PsshAtomUtil.buildPsshAtom(BetamaxDrmBridge.WIDEVINE_UUID, decoded)
                }
            }
            !keyIdBase64.isNullOrBlank() -> {
                val rawKeyId = Base64.decode(keyIdBase64.trim(), Base64.DEFAULT)
                if (rawKeyId.size != 16) {
                    return null
                }
                val bb = ByteBuffer.wrap(rawKeyId)
                val keyUuid = UUID(bb.long, bb.long)
                // WidevinePsshData proto: field 2 (key_id, length-delimited 16 bytes) = 0x12 0x10 <keyId>
                val widevinePsshData = ByteArray(18).apply {
                    this[0] = 0x12
                    this[1] = 0x10
                    System.arraycopy(rawKeyId, 0, this, 2, 16)
                }
                PsshAtomUtil.buildPsshAtom(
                    BetamaxDrmBridge.WIDEVINE_UUID,
                    arrayOf(keyUuid),
                    widevinePsshData
                )
            }
            else -> return null
        }

        val schemeType = when (encryptionScheme?.trim()?.lowercase()) {
            "cenc/cbcs", "cbcs" -> C.CENC_TYPE_cbcs
            else -> C.CENC_TYPE_cenc
        }
        val normalizedLicenseUrl = licenseServerUrl?.trim()?.takeIf { it.isNotEmpty() }
        // Mirror Spotify g121.java:494 (`new vau(gbu.f81757a, licenseUrl, "video/mp4", psshBytes)`):
        // ALWAYS use "video/mp4" (CENC PSSH format), never "video/webm" / "audio/webm", so
        // FrameworkMediaDrm parses the PSSH atom cleanly instead of treating it as a raw WebM keyId.
        val schemeData = DrmInitData.SchemeData(
            BetamaxDrmBridge.WIDEVINE_UUID,
            normalizedLicenseUrl,
            MimeTypes.VIDEO_MP4,
            psshBytes
        )
        return DrmInitData(schemeType, schemeData)
    }

    private fun buildDrmSessionManager(
        drmMap: Map<*, *>?,
        fallbackHeaders: Map<String, String>,
        useAudioLicense: Boolean,
        reusableDrmProvider: ((
            videoLicenseUrl: String?,
            audioLicenseUrl: String?,
            headers: Map<String, String>,
            forceL3: Boolean,
            useAudioLicense: Boolean
        ) -> DrmSessionManager)?
    ): DrmSessionManager? {
        if (drmMap == null) {
            return null
        }
        val videoLicenseUrl = drmMap["videoLicenseUrl"] as? String
        val audioLicenseUrl = drmMap["audioLicenseUrl"] as? String
        val drmHeaders = extractStringMap(drmMap["headers"])
        val mergedHeaders = LinkedHashMap<String, String>(fallbackHeaders.size + drmHeaders.size)
        mergedHeaders.putAll(fallbackHeaders)
        mergedHeaders.putAll(drmHeaders)
        val forceL3 = (drmMap["forceL3"] as? Boolean) ?: true

        if (reusableDrmProvider != null) {
            return reusableDrmProvider(
                videoLicenseUrl,
                audioLicenseUrl,
                mergedHeaders,
                forceL3,
                useAudioLicense
            )
        }

        return BetamaxDrmBridge.createDrmSessionManager(
            videoLicenseUrl = videoLicenseUrl,
            audioLicenseUrl = audioLicenseUrl,
            headers = mergedHeaders,
            forceL3 = forceL3,
            useAudioLicense = useAudioLicense
        )
    }

    private fun mergeSubtitlesIfPresent(
        primarySource: MediaSource,
        subtitles: List<Map<*, *>>,
        dataSourceFactory: DataSource.Factory,
        durationMs: Long
    ): MediaSource {
        if (subtitles.isEmpty()) {
            return primarySource
        }
        val durationUs = if (durationMs > 0L) Util.msToUs(durationMs) else C.TIME_UNSET
        val sources = ArrayList<MediaSource>(subtitles.size + 1)
        sources.add(primarySource)

        val singleSampleFactory = SingleSampleMediaSource.Factory(dataSourceFactory)
        for (sub in subtitles) {
            val url = (sub["url"] as? String)?.trim()
            if (url.isNullOrEmpty()) continue
            val languageCode = (sub["languageCode"] as? String)?.trim().orEmpty()
            val rawMime = (sub["mimeType"] as? String)?.trim().orEmpty()
            val closedCaption = (sub["closedCaption"] as? Boolean) ?: false

            val config = MediaItem.SubtitleConfiguration.Builder(Uri.parse(url))
                .setMimeType(normalizeSubtitleMimeType(rawMime))
                .setLanguage(languageCode.takeIf { it.isNotEmpty() })
                .setRoleFlags(if (closedCaption) C.ROLE_FLAG_CAPTION else C.ROLE_FLAG_SUBTITLE)
                .setSelectionFlags(0)
                .build()
            sources.add(singleSampleFactory.createMediaSource(config, durationUs))
        }

        return if (sources.size == 1) {
            primarySource
        } else {
            MergingMediaSource(*sources.toTypedArray())
        }
    }

    private fun resolveSampleMimeType(codec: String, containerMime: String): String {
        if (codec.isNotEmpty()) {
            val inferred = MimeTypes.getMediaMimeType(codec)
            if (!inferred.isNullOrEmpty()) {
                return inferred
            }
        }
        return containerMime
    }

    private fun normalizeSubtitleMimeType(rawMime: String): String {
        return when (rawMime.lowercase()) {
            "wvtt" -> MimeTypes.APPLICATION_MP4VTT
            "vtt", "webvtt", "text/vtt" -> MimeTypes.TEXT_VTT
            "ttml", "application/ttml+xml" -> MimeTypes.APPLICATION_TTML
            "application/x-rawcc", "cea-708" -> MimeTypes.APPLICATION_CEA708
            "cea-608" -> MimeTypes.APPLICATION_CEA608
            "" -> MimeTypes.TEXT_VTT
            else -> rawMime
        }
    }

    private fun createXRidHttpDataSourceFactory(headers: Map<String, String>): DataSource.Factory {
        val baseHttpFactory = DefaultHttpDataSource.Factory()
            .setAllowCrossProtocolRedirects(true)
            .setConnectTimeoutMs(HTTP_CONNECT_TIMEOUT_MS)
            .setReadTimeoutMs(HTTP_READ_TIMEOUT_MS)
        if (headers.isNotEmpty()) {
            baseHttpFactory.setDefaultRequestProperties(headers)
        }
        return DataSource.Factory {
            XRidInjectingDataSource(baseHttpFactory.createDataSource())
        }
    }

    /**
     * Decorator injecting a fresh `X-rid` UUID header on every HTTP request,
     * replicating Spotify's `k4g.java:27-30` OkHttp interceptor.
     */
    private class XRidInjectingDataSource(private val upstream: DataSource) : DataSource {
        override fun addTransferListener(transferListener: TransferListener) {
            upstream.addTransferListener(transferListener)
        }

        override fun open(dataSpec: DataSpec): Long {
            val existingHeaders = dataSpec.httpRequestHeaders
            val hasXRid = existingHeaders.keys.any { it.equals("X-rid", ignoreCase = true) }
            val updatedSpec = if (hasXRid) {
                dataSpec
            } else {
                val merged = HashMap<String, String>(existingHeaders.size + 1)
                merged.putAll(existingHeaders)
                merged["X-rid"] = UUID.randomUUID().toString().replace("-", "")
                dataSpec.buildUpon()
                    .setHttpRequestHeaders(merged)
                    .build()
            }
            return try {
                upstream.open(updatedSpec)
            } catch (e: HttpDataSource.InvalidResponseCodeException) {
                Log.e(
                    TAG,
                    "Media HTTP ${e.responseCode} for uri=${e.dataSpec.uri.scheme}://" +
                        "${e.dataSpec.uri.host}${e.dataSpec.uri.path}"
                )
                throw e
            }
        }

        override fun read(buffer: ByteArray, offset: Int, length: Int): Int {
            return upstream.read(buffer, offset, length)
        }

        override fun getUri(): Uri? = upstream.uri

        override fun getResponseHeaders(): Map<String, List<String>> = upstream.responseHeaders

        override fun close() {
            upstream.close()
        }
    }

    private fun extractStringMap(raw: Any?): Map<String, String> {
        val map = raw as? Map<*, *> ?: return emptyMap()
        val out = LinkedHashMap<String, String>(map.size)
        for ((k, v) in map) {
            if (k is String && v is String) {
                out[k] = v
            }
        }
        return out
    }

    private fun extractStringList(raw: Any?): List<String> {
        val list = raw as? List<*> ?: return emptyList()
        return list.mapNotNull { (it as? String)?.trim()?.takeIf { s -> s.isNotEmpty() } }
    }

    private fun extractMapList(raw: Any?): List<Map<*, *>> {
        val list = raw as? List<*> ?: return emptyList()
        return list.mapNotNull { it as? Map<*, *> }
    }

    private fun extractInt(raw: Any?): Int? = (raw as? Number)?.toInt()

    private fun extractLong(raw: Any?): Long? = (raw as? Number)?.toLong()
}
