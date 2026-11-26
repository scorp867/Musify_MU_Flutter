import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:musify_mu/features/betamax/betamax.dart';

import 'betamax_fakes.dart';

Map<String, Object?> _sampleManifestJson({
  bool includeBothCtrAndCbcs = true,
  bool useStructuredSubtitles = true,
  String? keyIdBase64,
}) {
  final effectiveKeyId =
      keyIdBase64 ?? base64Encode(List<int>.generate(16, (i) => i + 1));
  return <String, Object?>{
    'contents': <Object?>[
      <String, Object?>{
        'segment_length': 4,
        'start_time_millis': 0,
        'end_time_millis': 120000,
        'video_profiles': <Object?>[
          <String, Object?>{
            'id': 101,
            'bitrate': 1500000,
            'codec': 'avc1.640028',
            'resolution': 720,
            'width': 1280,
            'height': 720,
            'mime_type': 'video/mp4',
            'key_id': effectiveKeyId,
            'file_type': 'mp4',
            'max_bitrate': 1800000,
            'encryption_indices': includeBothCtrAndCbcs
                ? <int>[0, 1]
                : <int>[0],
          },
        ],
        'audio_profiles': <Object?>[
          <String, Object?>{
            'id': 201,
            'bitrate': 128000,
            'codec': 'mp4a.40.2',
            'mime_type': 'audio/mp4',
            'key_id': effectiveKeyId,
            'file_type': 'm4a',
            'max_bitrate': 160000,
            'encryption_indices': includeBothCtrAndCbcs
                ? <int>[0, 1]
                : <int>[0],
            'language': 'en',
            'original_language': true,
          },
        ],
        'encryption_infos': <Object?>[
          <String, Object?>{
            'key_system': 'widevine',
            'encryption_scheme': 'cenc/ctr',
            'license_server_endpoint': '/widevine-license/v1/video/license',
          },
          if (includeBothCtrAndCbcs)
            <String, Object?>{
              'key_system': 'widevine',
              'encryption_scheme': 'cenc/cbcs',
              'license_server_endpoint': '/widevine-license/v1/video/license',
            },
        ],
        'volume_gain_applied': -2.5,
        'original_loudness': <String, Object?>{
          'loudness': -14.2,
          'true_peak': -1.0,
          'max_momentary_loudness': -9.5,
        },
      },
    ],
    'start_time_millis': 0,
    'end_time_millis': 120000,
    'initialization_template': 'init/{{profile_id}}.{{file_type}}',
    'segment_template': 'seg/{{profile_id}}/{segment}.{{file_type}}',
    'base_urls': <String>['https://cdn.spotify.example/video/'],
    if (useStructuredSubtitles)
      'subtitles': <String, Object?>{
        'base_urls': <String>['https://cdn.spotify.example/subs/'],
        'variants': <Object?>[
          <String, Object?>{
            'path': 'en_cc.vtt',
            'language_code': 'en',
            'closed_caption': true,
            'type': 'webvtt',
          },
          <String, Object?>{
            'path': 'de.ttml',
            'language_code': 'de',
            'closed_caption': false,
            'type': 'ttml',
          },
        ],
      }
    else ...<String, Object?>{
      'subtitle_base_urls': <String>['https://cdn.spotify.example/legacy_subs/'],
      'subtitle_language_codes': <String>['en-x-cc', 'fr'],
      'subtitle_template': 'sub_{{language_code}}.vtt',
    },
    'seekpanels': <String, Object?>{
      'base_urls': <String>['https://cdn.spotify.example/seek/'],
      'templates': <String>['{{variant_id}}/panel_{{panel_id}}.jpg'],
      'variants': <Object?>[
        <String, Object?>{
          'id': 'low',
          'template_index': 0,
          'mime_type': 'image/jpeg',
          'frame_height': 90,
          'frame_width': 160,
          'rows': 2,
          'columns': 2,
          'panel_ids': <String>['p0', 'p1'],
          'frames': <String, Object?>{
            'frame_deltas_in_seconds': <String, Object?>{
              'values': <int>[2000, 2000, 2000, 2000, 2000, 2000],
              'timescale': 1000,
            },
          },
        },
        <String, Object?>{
          'id': 'high',
          'template_index': 0,
          'mime_type': 'image/jpeg',
          'frame_height': 180,
          'frame_width': 320,
          'rows': 2,
          'columns': 3,
          'frames': <int>[2000, 2000, 2000, 2000, 2000, 2000],
        },
      ],
    },
  };
}

void main() {
  group('SpotifyJsonManifest & SpotifyManifestParser', () {
    test('fails fast with FormatException on missing required fields or wrong types', () {
      expect(
        () => SpotifyJsonManifest.fromJson(<String, Object?>{}),
        throwsFormatException,
      );
      final broken = _sampleManifestJson();
      broken['start_time_millis'] = 'not-an-int';
      expect(
        () => SpotifyJsonManifest.fromJson(broken),
        throwsFormatException,
      );
    });

    test('CBCS vs CTR filter drops CTR on API >= 25 when both exist, drops CBCS on API < 25', () {
      final manifest = SpotifyJsonManifest.fromJson(_sampleManifestJson());

      const parserApi34 = SpotifyManifestParser(androidApiLevel: 34);
      final planApi34 = parserApi34.buildAdaptiveMediaPlan(manifest);
      expect(planApi34.videoProfiles.single.encryptionScheme, 'cenc/cbcs');
      expect(planApi34.audioProfiles.single.encryptionScheme, 'cenc/cbcs');

      const parserApi24 = SpotifyManifestParser(androidApiLevel: 24);
      final planApi24 = parserApi24.buildAdaptiveMediaPlan(manifest);
      expect(planApi24.videoProfiles.single.encryptionScheme, 'cenc/ctr');

      final ctrOnlyManifest = SpotifyJsonManifest.fromJson(
        _sampleManifestJson(includeBothCtrAndCbcs: false),
      );
      final planCtrOnly = parserApi34.buildAdaptiveMediaPlan(ctrOnlyManifest);
      expect(planCtrOnly.videoProfiles.single.encryptionScheme, 'cenc/ctr');
    });

    test('synthesizes exact ISO BMFF v1 PSSH atom bytes for common and Widevine UUIDs', () {
      final rawKeyId = Uint8List.fromList(List<int>.generate(16, (i) => i + 1));
      final keyIdB64 = base64Encode(rawKeyId);

      final commonPssh = SpotifyManifestParser.buildCommonPsshFromKeyIdBase64(
        keyIdB64,
      );
      expect(commonPssh.length, 52);
      final view = ByteData.sublistView(commonPssh);
      expect(view.getUint32(0, Endian.big), 52);
      expect(view.getUint32(4, Endian.big), 0x70737368); // 'pssh'
      expect(view.getUint32(8, Endian.big), 0x01000000); // version 1
      expect(
        commonPssh.sublist(12, 28),
        SpotifyManifestParser.parseUuidBytes(
          SpotifyManifestParser.commonPsshUuid,
        ),
      );
      expect(view.getUint32(28, Endian.big), 1); // 1 keyId
      expect(commonPssh.sublist(32, 48), rawKeyId);
      expect(view.getUint32(48, Endian.big), 0); // 0 initData bytes

      final widevinePssh =
          SpotifyManifestParser.buildWidevinePsshFromKeyIdBase64(keyIdB64);
      expect(widevinePssh.length, 70);
      final wvView = ByteData.sublistView(widevinePssh);
      expect(wvView.getUint32(0, Endian.big), 70);
      expect(
        widevinePssh.sublist(12, 28),
        SpotifyManifestParser.parseUuidBytes(
          SpotifyManifestParser.widevineUuid,
        ),
      );
      expect(wvView.getUint32(48, Endian.big), 18); // WidevinePsshData proto length
      expect(widevinePssh[52], 0x12); // field 2 (key_id), length-delimited
      expect(widevinePssh[53], 0x10); // 16 bytes
      expect(widevinePssh.sublist(54, 70), rawKeyId);
    });

    test('substitutes templates and serializes exact MethodChannel mediaPlan contract', () {
      final manifest = SpotifyJsonManifest.fromJson(_sampleManifestJson());
      const parser = SpotifyManifestParser();
      final plan = parser.buildAdaptiveMediaPlan(manifest);

      expect(plan.videoProfiles.single.initUrl, 'init/101.mp4');
      expect(
        plan.videoProfiles.single.segmentTemplateUrl,
        'seg/101/{segment}.mp4',
      );
      expect(plan.audioProfiles.single.initUrl, 'init/201.m4a');
      expect(plan.audioProfiles.single.originalLanguage, isTrue);
      expect(plan.videoProfiles.single.psshBase64, isNotNull);
      final decodedPssh = base64Decode(plan.videoProfiles.single.psshBase64 ?? '');
      expect(
        decodedPssh.sublist(12, 28),
        SpotifyManifestParser.parseUuidBytes(SpotifyManifestParser.widevineUuid),
      );
      expect(plan.subtitles.length, 2);
      expect(plan.subtitles[0].mimeType, 'text/vtt');
      expect(plan.subtitles[0].closedCaption, isTrue);
      expect(plan.subtitles[1].mimeType, 'application/ttml+xml');
      expect(plan.drm?.videoLicenseUrl,
          'https://spclient.wg.spotify.com/widevine-license/v1/video/license');
      expect(plan.drm?.forceL3, isTrue);

      final channelMap = plan.toMethodChannelMap();
      expect(channelMap['sourceType'], 'spotify_adaptive');
      expect(channelMap['durationMs'], 120000);
      expect(channelMap['segmentLengthSec'], 4);
      expect(channelMap['originalLoudness'], -14.2);
      expect(channelMap['volumeGainApplied'], -2.5);
    });

    test('filters out video/mp2t, audio/mp2t, and unsupported encryption_indices (g121/lq81 parity)', () {
      final keyId = base64Encode(List<int>.generate(16, (i) => i + 7));
      final rawManifest = <String, Object?>{
        'contents': <Object?>[
          <String, Object?>{
            'segment_length': 4,
            'start_time_millis': 0,
            'end_time_millis': 60000,
            'video_profiles': <Object?>[
              <String, Object?>{
                'id': 10,
                'bitrate': 1000000,
                'codec': 'avc1.64001f',
                'resolution': 720,
                'width': 1280,
                'height': 720,
                'mime_type': 'video/mp2t',
                'file_type': 'ts',
                'max_bitrate': 1200000,
                'encryption_indices': <int>[0],
              },
              <String, Object?>{
                'id': 11,
                'bitrate': 1500000,
                'codec': 'vp09.00.21.08',
                'resolution': 720,
                'width': 1280,
                'height': 720,
                'mime_type': 'video/mp4',
                'key_id': keyId,
                'file_type': 'mp4',
                'max_bitrate': 1800000,
                'encryption_indices': <int>[2], // FairPlay-only -> must drop!
              },
              <String, Object?>{
                'id': 12,
                'bitrate': 1200000,
                'codec': 'vp09.00.21.08',
                'resolution': 720,
                'width': 1280,
                'height': 720,
                'mime_type': 'video/mp4',
                'key_id': keyId,
                'file_type': 'mp4',
                'max_bitrate': 1400000,
                'encryption_indices': <int>[0], // CTR-only dropped when CBCS exists on API 34!
              },
              <String, Object?>{
                'id': 13,
                'bitrate': 1400000,
                'codec': 'vp09.00.21.08',
                'resolution': 720,
                'width': 1280,
                'height': 720,
                'mime_type': 'video/mp4',
                'key_id': keyId,
                'file_type': 'mp4',
                'max_bitrate': 1600000,
                'encryption_indices': <int>[1], // Widevine CBCS -> kept!
              },
            ],
            'audio_profiles': <Object?>[
              <String, Object?>{
                'id': 20,
                'bitrate': 128000,
                'codec': 'mp4a.40.2',
                'mime_type': 'audio/mp2t',
                'file_type': 'ts',
                'max_bitrate': 160000,
                'encryption_indices': <int>[1],
              },
              <String, Object?>{
                'id': 21,
                'bitrate': 128000,
                'codec': 'mp4a.40.2',
                'mime_type': 'audio/mp4',
                'key_id': keyId,
                'file_type': 'm4a',
                'max_bitrate': 160000,
                'encryption_indices': <int>[2], // FairPlay-only -> must drop!
              },
              <String, Object?>{
                'id': 22,
                'bitrate': 128000,
                'codec': 'mp4a.40.2',
                'mime_type': 'audio/mp4',
                'key_id': keyId,
                'file_type': 'm4a',
                'max_bitrate': 160000,
                'encryption_indices': <int>[1],
                'language': 'en',
                'original_language': true,
              },
              <String, Object?>{
                'id': 23,
                'bitrate': 128000,
                'codec': 'mp4a.40.2',
                'mime_type': 'audio/mp4',
                'file_type': 'm4a',
                'max_bitrate': 160000,
                'language': 'es',
                'original_language': false,
              },
            ],
            'encryption_infos': <Object?>[
              <String, Object?>{
                'key_system': 'widevine',
                'encryption_scheme': 'cenc/ctr',
                'license_server_endpoint': '/widevine-license/v1/video/license',
              },
              <String, Object?>{
                'key_system': 'widevine',
                'encryption_scheme': 'cenc/cbcs',
                'license_server_endpoint': '/widevine-license/v1/video/license',
              },
              <String, Object?>{
                'key_system': 'fairplay',
                'encryption_scheme': 'cenc/cbcs',
                'license_server_endpoint': '/fairplay-license/v1/video/license',
              },
            ],
          },
        ],
        'start_time_millis': 0,
        'end_time_millis': 60000,
        'initialization_template': 'init/{{profile_id}}.{{file_type}}',
        'segment_template': 'seg/{{profile_id}}/{{segment_timestamp}}.{{file_type}}',
        'base_urls': <String>['https://cdn.spotify.example/video/'],
      };

      final manifest = SpotifyJsonManifest.fromJson(rawManifest);
      const parser = SpotifyManifestParser(androidApiLevel: 34);
      final plan = parser.buildAdaptiveMediaPlan(manifest);

      expect(plan.videoProfiles.map((p) => p.id), <int>[13]);
      expect(plan.videoProfiles.single.encryptionScheme, 'cenc/cbcs');
      expect(plan.audioProfiles.map((p) => p.id), <int>[22, 23]);
      expect(plan.audioProfiles[0].originalLanguage, isTrue);
      expect(plan.audioProfiles[0].encryptionScheme, 'cenc/cbcs');
      expect(plan.audioProfiles[1].originalLanguage, isFalse);
      expect(plan.audioProfiles[1].encryptionScheme, isNull);
      expect(plan.audioProfiles[1].psshBase64, isNull);
    });

    test('resolves legacy subtitle_template with {{language_code}} and -x-cc parsing', () {
      final manifest = SpotifyJsonManifest.fromJson(
        _sampleManifestJson(useStructuredSubtitles: false),
      );
      final subs = SpotifyManifestParser.resolveSubtitles(manifest);
      expect(subs.length, 2);
      expect(
        subs[0].url,
        'https://cdn.spotify.example/legacy_subs/sub_en-x-cc.vtt',
      );
      expect(subs[0].languageCode, 'en');
      expect(subs[0].closedCaption, isTrue);
      expect(subs[1].languageCode, 'fr');
      expect(subs[1].closedCaption, isFalse);
    });

    test('resolveMediaSourceUri follows exact lpl.m60954b priority and 640000 target bitrate', () {
      const parser = SpotifyManifestParser();

      // Priority 1: media.manifest_id beats media.manifest & media.external_url
      expect(
        parser.resolveMediaSourceUri(<String, String>{
          'media.manifest_id': 'abc123',
          'media.manifest':
              '[{"url":"https://a.mp4","bitrate":640000,"mimeType":"video/mp4"}]',
          'media.external_url': 'https://external.mp4',
        }),
        'spotify-video://abc123',
      );

      // Priority 2: media.manifest picks closest bitrate to 640000 matching video/webm|video/mp4|video/3gpp
      final inlineJson = jsonEncode(<Object?>[
        <String, Object?>{
          'url': 'https://audio-only.ogg',
          'bitrate': 640000,
          'mimeType': 'audio/ogg',
        },
        <String, Object?>{
          'url': 'https://low.mp4',
          'bitrate': 250000,
          'mimeType': 'video/mp4',
        },
        <String, Object?>{
          'url': 'https://best.webm',
          'bitrate': 600000,
          'mimeType': 'video/webm',
        },
        <String, Object?>{
          'url': 'https://high.mp4',
          'bitrate': 1500000,
          'mimeType': 'video/mp4',
        },
      ]);
      expect(
        parser.resolveMediaSourceUri(<String, String>{
          'media.manifest': inlineJson,
          'media.external_url': 'https://external.mp4',
        }),
        'https://best.webm',
      );

      // Priority 3: media.external_url
      expect(
        parser.resolveMediaSourceUri(<String, String>{
          'media.external_url': 'https://external.mp4',
        }),
        'https://external.mp4',
      );
    });
  });

  group('SpotifyManifestClient', () {
    test('sends exact URL & headers including hyphen-stripped X-rid', () async {
      final httpClient = FakeHttpClient((request) async {
        return http.Response(jsonEncode(_sampleManifestJson()), 200);
      });
      final client = SpotifyManifestClient(
        httpClient: httpClient,
        authHeaderProvider: () async => const BetamaxAuthCredentials(
          accessToken: 'tok-abc',
          clientToken: 'ctok-xyz',
        ),
        requestIdGenerator: () => '12345678-1234-1234-1234-1234567890ab',
      );

      final manifest = await client.fetchManifest('spotify-video://src42');
      expect(manifest.durationMillis, 120000);

      final req = httpClient.recordedRequests.single;
      expect(
        req.url.toString(),
        'https://spclient.wg.spotify.com/manifests/v9/json/sources/src42/options/gzip+no_h264_high+supports_drm',
      );
      expect(req.headers['Authorization'], 'Bearer tok-abc');
      expect(req.headers['client-token'], 'ctok-xyz');
      expect(req.headers['Accept'], 'application/json;charset=UTF-8');
      expect(req.headers['X-rid'], '123456781234123412341234567890ab');
    });

    test('forwards client profile headers, retries once on 401, and supplies live DRM headers', () async {
      var attempt = 0;
      final httpClient = FakeHttpClient((req) async {
        attempt += 1;
        if (attempt == 1) {
          return http.Response('{"error":"expired"}', 401);
        }
        return http.Response(jsonEncode(_sampleManifestJson()), 200);
      });
      var refreshCalls = 0;
      final client = SpotifyManifestClient(
        httpClient: httpClient,
        authHeaderProvider: () async => const BetamaxAuthCredentials(
          accessToken: 'stale-token',
          clientToken: 'ctok-1',
          additionalHeaders: <String, String>{
            'User-Agent': 'Spotify/9.0.0 Android/34',
            'app-platform': 'Android',
            'spotify-app-version': '9.0.0',
          },
        ),
        refreshAuthHeaderProvider: () async {
          refreshCalls += 1;
          return const BetamaxAuthCredentials(
            accessToken: 'fresh-token',
            clientToken: 'ctok-2',
            additionalHeaders: <String, String>{
              'User-Agent': 'Spotify/9.0.0 Android/34',
              'app-platform': 'Android',
              'spotify-app-version': '9.0.0',
            },
          );
        },
        requestIdGenerator: () => 'req-$attempt',
      );

      final manifest = await client.fetchManifest('spotify-video://src401');
      expect(manifest.durationMillis, 120000);
      expect(refreshCalls, 1);
      expect(httpClient.recordedRequests, hasLength(2));
      expect(
        httpClient.recordedRequests[0].headers['Authorization'],
        'Bearer stale-token',
      );
      expect(
        httpClient.recordedRequests[0].headers['User-Agent'],
        'Spotify/9.0.0 Android/34',
      );
      expect(
        httpClient.recordedRequests[0].headers['app-platform'],
        'Android',
      );
      expect(
        httpClient.recordedRequests[1].headers['Authorization'],
        'Bearer fresh-token',
      );
      expect(
        httpClient.recordedRequests[1].headers['client-token'],
        'ctok-2',
      );

      final drmHeaders = await client.resolveAuthHeaders();
      expect(drmHeaders['Authorization'], 'Bearer stale-token');
      expect(drmHeaders['client-token'], 'ctok-1');
      expect(drmHeaders['User-Agent'], 'Spotify/9.0.0 Android/34');
      expect(drmHeaders['app-platform'], 'Android');
      expect(drmHeaders['spotify-app-version'], '9.0.0');
    });

    test('maps t5f0 reason codes, HTTP statuses, timeouts, socket errors, and cancel', () async {
      expect(
        SpotifyManifestClient.mapHttpFailure(
          statusCode: 403,
          responseBody: '{"reason":"GEO_RESTRICTED"}',
        ).errorCode,
        BetamaxErrorCode.errorGeorestricted,
      );
      expect(
        SpotifyManifestClient.mapHttpFailure(
          statusCode: 403,
          responseBody: '{"error":{"reason":"COUNTRY_RESTRICTED"}}',
        ).errorCode,
        BetamaxErrorCode.errorCountryRestricted,
      );
      expect(
        SpotifyManifestClient.mapHttpFailure(
          statusCode: 410,
          responseBody: '',
        ).errorCode,
        BetamaxErrorCode.errorGone,
      );
      expect(
        SpotifyManifestClient.mapHttpFailure(
          statusCode: 403,
          responseBody: '{"reason":"MANIFEST_DELETED"}',
        ).errorCode,
        BetamaxErrorCode.errorManifestDeleted,
      );

      // Socket error
      final socketClient = SpotifyManifestClient(
        httpClient: FakeHttpClient(
          (_) async => throw const SocketException('offline'),
        ),
        authHeaderProvider: () async =>
            const BetamaxAuthCredentials(accessToken: 't'),
      );
      await expectLater(
        socketClient.fetchManifest('src1'),
        throwsA(
          isA<ManifestLoadException>().having(
            (e) => e.errorCode,
            'errorCode',
            BetamaxErrorCode.errorNetworkConnectionFailed,
          ),
        ),
      );

      // Cancellation while in flight
      final completer = Completer<http.Response>();
      final cancelClient = SpotifyManifestClient(
        httpClient: FakeHttpClient((_) => completer.future),
        authHeaderProvider: () async =>
            const BetamaxAuthCredentials(accessToken: 't'),
      );
      final token = ManifestRequestCancelToken();
      final future = cancelClient.fetchManifest('src1', cancelToken: token);
      token.cancel();
      await expectLater(
        future,
        throwsA(
          isA<ManifestLoadException>().having(
            (e) => e.errorCode,
            'errorCode',
            BetamaxErrorCode.errorPlaybackKilled,
          ),
        ),
      );
    });
  });

  group('SeekFrameResolver', () {
    test('resolves sprite coordinates via binary search, tier selection, and panel_ids', () {
      final manifest = SpotifyJsonManifest.fromJson(_sampleManifestJson());
      const parser = SpotifyManifestParser();
      final collection = parser.extractSeekFrameCollection(manifest);
      final resolver = SeekFrameResolver(collection);

      // Small target picks low variant (160x90, 2x2 grid = 4 frames per panel)
      final tile0 = resolver.resolveTile(
        positionMs: 0,
        targetWidth: 120,
        targetHeight: 80,
      );
      expect(tile0, isNotNull);
      expect(tile0?.spriteUrl, 'https://cdn.spotify.example/seek/low/panel_p0.jpg');
      expect(tile0?.col, 0);
      expect(tile0?.row, 0);

      // At 10000ms -> frameIndex 4 (cumulative timestamps: 0->0, 2000->0, 4000->1, 6000->2, 8000->3, 10000->4)
      // panelIndex = 4 ~/ 4 = 1 -> panel_id 'p1', localIdx = 0 -> (col=0, row=0)
      final tilePanel1 = resolver.resolveTile(
        positionMs: 10500,
        targetWidth: 120,
        targetHeight: 80,
      );
      expect(
        tilePanel1?.spriteUrl,
        'https://cdn.spotify.example/seek/low/panel_p1.jpg',
      );
      expect(tilePanel1?.panelIndex, 1);
      expect(tilePanel1?.col, 0);
      expect(tilePanel1?.row, 0);
      expect(tilePanel1?.snappedTimestampMs, 10000);

      // Larger target picks high variant (320x180, 2x3 grid, fallback numeric panel_id '0')
      final tileHigh = resolver.resolveTile(
        positionMs: 8500,
        targetWidth: 300,
        targetHeight: 160,
      );
      expect(
        tileHigh?.spriteUrl,
        'https://cdn.spotify.example/seek/high/panel_0.jpg',
      );
      expect(tileHigh?.frameIndex, 3);
      expect(tileHigh?.col, 0);
      expect(tileHigh?.row, 1);

      resolver.dispose();
    });

    test('coalesces rapid scrub requests with 50ms throttle', () async {
      final manifest = SpotifyJsonManifest.fromJson(_sampleManifestJson());
      const parser = SpotifyManifestParser();
      final resolver = SeekFrameResolver(
        parser.extractSeekFrameCollection(manifest),
        throttleMs: 50,
      );

      final resolved = <SeekFrameTileRequest?>[];
      resolver.requestTileThrottled(
        positionMs: 2000,
        targetWidth: 160,
        targetHeight: 90,
        onResolved: resolved.add,
      );
      resolver.requestTileThrottled(
        positionMs: 6000,
        targetWidth: 160,
        targetHeight: 90,
        onResolved: resolved.add,
      );
      resolver.requestTileThrottled(
        positionMs: 10000,
        targetWidth: 160,
        targetHeight: 90,
        onResolved: resolved.add,
      );

      expect(resolved, isEmpty);
      await Future<void>.delayed(const Duration(milliseconds: 80));
      expect(resolved.length, 1);
      expect(resolved.single?.snappedTimestampMs, 10000);
      resolver.dispose();
    });
  });
}
