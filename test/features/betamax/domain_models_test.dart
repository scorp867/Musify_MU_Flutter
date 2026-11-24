import 'package:flutter_test/flutter_test.dart';
import 'package:musify_mu/features/betamax/betamax.dart';

void main() {
  group('BetamaxErrorCode & BetamaxException', () {
    test('defines all 27 exact oky error codes and parses via fromCode', () {
      expect(BetamaxErrorCode.values.length, 27);
      for (final code in BetamaxErrorCode.values) {
        expect(BetamaxErrorCode.fromCode(code.code), code);
        expect(BetamaxErrorCode.tryFromCode(code.code), code);
      }
      expect(BetamaxErrorCode.errorAudioOnlyNotAllowed.code, 13);
      expect(BetamaxErrorCode.errorPlaybackStuck.code, 11);
      expect(BetamaxErrorCode.errorNetworkConnectionFailed.code, 18);
      expect(BetamaxErrorCode.errorNetworkConnectionTimeout.code, 20);
      expect(BetamaxErrorCode.errorVideoDecoderInitFailed.code, 31);
      expect(BetamaxErrorCode.tryFromCode(999), isNull);
      expect(() => BetamaxErrorCode.fromCode(999), throwsFormatException);
    });

    test('sealed BetamaxException hierarchy supports exhaustive switching', () {
      const List<BetamaxException> exceptions = <BetamaxException>[
        DrmException(
          errorCode: BetamaxErrorCode.errorDrmUnsupportedScheme,
          message: 'drm',
        ),
        BetamaxPlaybackException(
          errorCode: BetamaxErrorCode.errorVideoDecoderFailed,
          message: 'playback',
        ),
        ManifestLoadException(
          errorCode: BetamaxErrorCode.errorGeorestricted,
          message: 'manifest',
          httpStatusCode: 451,
          reasonCode: 'GEO_RESTRICTED',
        ),
        PlaybackKilledException(message: 'killed'),
        UnplayablePlaybackException(
          errorCode: BetamaxErrorCode.errorUnavailable,
          message: 'unplayable',
        ),
        BetamaxTranscoderException(
          errorCode: BetamaxErrorCode.errorTranscoderBatchFailed,
          message: 'transcoder',
        ),
      ];

      final labels = exceptions.map((ex) {
        return switch (ex) {
          DrmException() => 'drm',
          BetamaxPlaybackException() => 'playback',
          ManifestLoadException() => 'manifest',
          PlaybackKilledException() => 'killed',
          UnplayablePlaybackException() => 'unplayable',
          BetamaxTranscoderException() => 'transcoder',
        };
      }).toList();

      expect(labels, <String>[
        'drm',
        'playback',
        'manifest',
        'killed',
        'unplayable',
        'transcoder',
      ]);
    });
  });

  group('Domain models', () {
    test('PlayableMedia and Playable preserve deep immutability', () {
      final rawMeta = <String, String>{
        'playback_id': 'pb-1',
        'endvideo_track_uri': 'spotify:track:123',
      };
      final media = PlayableMedia(
        uri: 'spotify-video://abc',
        isAudioOnlyAllowed: true,
        isRoyaltyMedia: true,
        metadata: rawMeta,
      );
      rawMeta['playback_id'] = 'mutated';

      expect(media.contextPlaybackId, 'pb-1');
      expect(() => media.metadata['extra'] = 'nope', throwsUnsupportedError);

      final playable = Playable.create(
        media: media,
        featureOrigin: 'context-player',
      );
      expect(playable.playbackId, isNotEmpty);
      expect(playable.resolvedTrackUri, 'spotify:track:123');
    });

    test('AudioFadeConfig validates [0, 6000] bounds without clamping', () {
      final valid = AudioFadeConfig(
        fadeInDurationMs: 0,
        fadeOutDurationMs: 6000,
      );
      expect(valid.fadeInDurationMs, 0);
      expect(valid.fadeOutDurationMs, 6000);

      expect(
        () => AudioFadeConfig(fadeInDurationMs: -1),
        throwsArgumentError,
      );
      expect(
        () => AudioFadeConfig(fadeInDurationMs: 6001),
        throwsArgumentError,
      );
      expect(
        () => AudioFadeConfig(fadeOutDurationMs: 7000),
        throwsArgumentError,
      );
    });

    test('PlayOptions validates positions and supports unpaused()', () {
      final opts = PlayOptions(
        startPositionMs: 12000,
        endPositionMs: 45000,
        autoPlay: false,
        repeatMode: BetamaxRepeatMode.all,
      );
      expect(opts.unpaused().autoPlay, isTrue);
      expect(opts.unpaused().startPositionMs, 12000);
      expect(() => PlayOptions(startPositionMs: -5), throwsArgumentError);
    });

    test('Subtitle parses -x-cc suffix and formats telemetryTag', () {
      final cc = Subtitle.fromLanguageTag('en-x-cc');
      expect(cc.languageCode, 'en');
      expect(cc.isClosedCaption, isTrue);
      expect(cc.telemetryTag, 'en-x-cc');

      final standard = Subtitle.fromLanguageTag('es');
      expect(standard.languageCode, 'es');
      expect(standard.isClosedCaption, isFalse);
      expect(standard.telemetryTag, 'es');

      expect(() => Subtitle.fromLanguageTag(''), throwsFormatException);
      expect(() => Subtitle.fromLanguageTag('-x-cc'), throwsFormatException);
    });

    test('VideoBitrate compares bitrates and rejects non-positive inputs', () {
      final low = VideoBitrate(maxBitrateBps: 500000, maxWidth: 640, maxHeight: 360);
      final high = VideoBitrate(maxBitrateBps: 2000000, maxWidth: 1920, maxHeight: 1080);
      expect(low.compareTo(high), lessThan(0));
      expect(() => VideoBitrate(maxBitrateBps: 0), throwsArgumentError);
    });

    test('BetamaxConfig preserves exact Spotify URL templates & defaults', () {
      const config = BetamaxConfig();
      expect(
        config.buildManifestUri('spotify-video://source123').toString(),
        'https://spclient.wg.spotify.com/manifests/v9/json/sources/source123/options/gzip+no_h264_high+supports_drm',
      );
      expect(
        config.buildHlsSneaktablesUri('audio999').toString(),
        'https://spclient.wg.spotify.com/sneaktables/v2/hls/1/audio999/master.m3u8',
      );
      expect(
        config.widevineAudioLicenseUrl,
        'https://spclient.wg.spotify.com/widevine-license/v1/audio/license',
      );
      expect(
        config.widevineVideoLicenseUrl,
        'https://spclient.wg.spotify.com/widevine-license/v1/video/license',
      );
      expect(config.targetBufferBytes, 13107200);
      expect(config.allowedVideoJoiningTimeMs, 5000);
      expect(config.detachSurfaceTimeoutMs, 2000);
      expect(config.throbberDelayMs, 800);
      expect(config.qosHeartbeatIntervalMs, 5000);
      expect(config.seekFrameDebounceMs, 50);
      expect(config.audioOnlyMinBufferMs, 420000);
      expect(config.audioOnlyMaxBufferMs, 900000);
    });

    test('VideoSurfaceConfiguration matches all 7 Spotify identifiers & subtitle flags', () {
      expect(VideoSurfaceConfiguration.values.length, 7);
      expect(VideoSurfaceConfiguration.nowPlayingBar.identifier, 'now-playing-bar');
      expect(VideoSurfaceConfiguration.nowPlayingBar.supportsSubtitles, isFalse);
      expect(VideoSurfaceConfiguration.nowPlayingSidebar.identifier, 'now-playing-sidebar');
      expect(VideoSurfaceConfiguration.nowPlayingSidebar.supportsSubtitles, isFalse);
      expect(VideoSurfaceConfiguration.fullscreen.identifier, 'fullscreen');
      expect(VideoSurfaceConfiguration.fullscreen.supportsSubtitles, isTrue);
      expect(VideoSurfaceConfiguration.nowPlayingView.identifier, 'now-playing-view');
      expect(VideoSurfaceConfiguration.nowPlayingView.supportsSubtitles, isTrue);
      expect(
        VideoSurfaceConfiguration.nowPlayingViewVerticalPortrait.identifier,
        'now-playing-view-vertical-portrait',
      );
      expect(
        VideoSurfaceConfiguration.nowPlayingViewVerticalPortrait.supportsSubtitles,
        isTrue,
      );
      expect(VideoSurfaceConfiguration.pictureInPicture.identifier, 'picture-in-picture');
      expect(VideoSurfaceConfiguration.pictureInPicture.supportsSubtitles, isFalse);
      expect(VideoSurfaceConfiguration.stickyHeader.identifier, 'sticky-header');
      expect(VideoSurfaceConfiguration.stickyHeader.supportsSubtitles, isFalse);
    });

    test('VideoAvailabilityState enforces non-empty VideoDisabled reasons', () {
      expect(const VideoEnabled().isVideoDisabled, isFalse);
      expect(
        VideoDisabled(const <VideoDisablingReason>{
          VideoDisablingReason.driverDistractionMode,
        }).isVideoDisabled,
        isTrue,
      );
      expect(
        () => VideoDisabled(const <VideoDisablingReason>{}),
        throwsArgumentError,
      );
    });
  });
}
