import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:fixnum/fixnum.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:musify_mu/core/cache/app_cache_manager.dart';
import 'package:musify_mu/core/config/runtime_context.dart';
import 'package:musify_mu/core/network/priority/network_priority.dart';
import 'package:musify_mu/core/network/result/network_result.dart';
import 'package:musify_mu/core/network/spotify/transport/spotify_transport.dart';
import 'package:musify_mu/core/profile/data/active_user_profile_holder.dart';
import 'package:musify_mu/core/profile/data/cache/user_profile_cache.dart';
import 'package:musify_mu/core/profile/data/parsers/spotify_user_profile_wire_parser.dart';
import 'package:musify_mu/core/profile/data/repositories/user_profile_resolver_impl.dart';
import 'package:musify_mu/core/profile/data/sources/spotify_user_profile_remote_source.dart';
import 'package:musify_mu/core/protocol/generated/spotify/entity_extension_data.pb.dart';
import 'package:musify_mu/core/protocol/generated/spotify/extended_metadata.pb.dart';
import 'package:musify_mu/core/protocol/generated/spotify/extension_kind.pbenum.dart';
import 'package:musify_mu/features/auth/domain/entities/spotify_user.dart';
import 'package:protobuf/protobuf.dart';
import 'package:protobuf/well_known_types/google/protobuf/any.pb.dart' as any_pb;

Uint8List _encodeStringValue(String value) {
  final writer = CodedBufferWriter();
  writer.writeField(1, PbFieldType.OS, value);
  return writer.toBuffer();
}

Uint8List _encodeInt32Value(int value) {
  final writer = CodedBufferWriter();
  writer.writeField(1, PbFieldType.O3, value);
  return writer.toBuffer();
}

Uint8List _encodeImage({
  required int maxWidth,
  required int maxHeight,
  required String url,
}) {
  final writer = CodedBufferWriter();
  if (maxWidth > 0) {
    writer.writeField(1, PbFieldType.O3, maxWidth);
  }
  if (maxHeight > 0) {
    writer.writeField(2, PbFieldType.O3, maxHeight);
  }
  if (url.isNotEmpty) {
    writer.writeField(3, PbFieldType.OS, url);
  }
  return writer.toBuffer();
}

Uint8List _encodeUserProfileProto({
  String? username,
  String? displayName,
  List<({int width, int height, String url})> images = const [],
  int? colorRgb,
  String? socialHandle,
  String? accountId,
}) {
  final writer = CodedBufferWriter();
  if (username != null) {
    writer.writeField(1, PbFieldType.OY, _encodeStringValue(username));
  }
  if (displayName != null) {
    writer.writeField(2, PbFieldType.OY, _encodeStringValue(displayName));
  }
  for (final img in images) {
    writer.writeField(
      3,
      PbFieldType.OY,
      _encodeImage(maxWidth: img.width, maxHeight: img.height, url: img.url),
    );
  }
  if (colorRgb != null) {
    writer.writeField(11, PbFieldType.OY, _encodeInt32Value(colorRgb));
  }
  if (socialHandle != null) {
    writer.writeField(22, PbFieldType.OY, _encodeStringValue(socialHandle));
  }
  if (accountId != null) {
    writer.writeField(24, PbFieldType.OY, _encodeStringValue(accountId));
  }
  return writer.toBuffer();
}

Uint8List _buildBatchedResponse({
  required ExtensionKind kind,
  required List<({String uri, int statusCode, int ttlSeconds, Uint8List payload})>
      items,
}) {
  final array = EntityExtensionDataArray()..extensionKind = kind;
  for (final item in items) {
    array.extensionData.add(
      EntityExtensionData()
        ..entityUri = item.uri
        ..header = (EntityExtensionDataHeader()
          ..statusCode = item.statusCode
          ..cacheTtlInSeconds = Int64(item.ttlSeconds))
        ..extensionData = (any_pb.Any()..value = item.payload),
    );
  }
  final response = BatchedExtensionResponse()..extendedMetadata.add(array);
  return Uint8List.fromList(response.writeToBuffer());
}

final class _RecordedRequest {
  final String method;
  final String path;
  final Uint8List? body;
  final Map<String, String>? extraHeaders;

  const _RecordedRequest({
    required this.method,
    required this.path,
    this.body,
    this.extraHeaders,
  });
}

final class _FakeTransport implements SpotifyTransport {
  final List<_RecordedRequest> calls = <_RecordedRequest>[];
  Future<NetworkResult<Uint8List>> Function(_RecordedRequest req)? onPost;
  Future<NetworkResult<Uint8List>> Function(_RecordedRequest req)? onGet;

  @override
  Future<Uint8List?> get(
    String path, {
    Map<String, String>? extraHeaders,
    CancelToken? cancelToken,
    NetworkPriority priority = NetworkPriority.interactive,
    String? baseHost,
    String? tag,
    Duration? ttl,
  }) async {
    final res = await getResult(
      path,
      extraHeaders: extraHeaders,
      cancelToken: cancelToken,
      priority: priority,
      baseHost: baseHost,
      tag: tag,
      ttl: ttl,
    );
    return res.dataOrNull;
  }

  @override
  Future<Uint8List?> post(
    String path,
    Uint8List body, {
    Map<String, String>? extraHeaders,
    String contentType = 'application/x-protobuf',
    CancelToken? cancelToken,
    NetworkPriority priority = NetworkPriority.interactive,
    String? baseHost,
    String? tag,
    Duration? ttl,
    bool bufferIfOffline = false,
  }) async {
    final res = await postResult(
      path,
      body,
      extraHeaders: extraHeaders,
      contentType: contentType,
      cancelToken: cancelToken,
      priority: priority,
      baseHost: baseHost,
      tag: tag,
      ttl: ttl,
      bufferIfOffline: bufferIfOffline,
    );
    return res.dataOrNull;
  }

  @override
  Future<NetworkResult<Uint8List>> getResult(
    String path, {
    Map<String, String>? extraHeaders,
    CancelToken? cancelToken,
    NetworkPriority priority = NetworkPriority.interactive,
    String? baseHost,
    String? tag,
    Duration? ttl,
  }) async {
    final req = _RecordedRequest(
      method: 'GET',
      path: path,
      extraHeaders: extraHeaders,
    );
    calls.add(req);
    if (onGet case final handler?) {
      return handler(req);
    }
    return const NetworkFailure<Uint8List>(
      NetworkException(
        message: 'Not found',
        reason: NetworkFailureReason.notFound,
      ),
      statusCode: 404,
    );
  }

  @override
  Future<NetworkResult<Uint8List>> postResult(
    String path,
    Uint8List body, {
    Map<String, String>? extraHeaders,
    String contentType = 'application/x-protobuf',
    CancelToken? cancelToken,
    NetworkPriority priority = NetworkPriority.interactive,
    String? baseHost,
    String? tag,
    Duration? ttl,
    bool bufferIfOffline = false,
  }) async {
    final req = _RecordedRequest(
      method: 'POST',
      path: path,
      body: body,
      extraHeaders: extraHeaders,
    );
    calls.add(req);
    if (onPost case final handler?) {
      return handler(req);
    }
    return const NetworkFailure<Uint8List>(
      NetworkException(
        message: 'Offline',
        reason: NetworkFailureReason.offline,
      ),
    );
  }
}

final class _TempAppCacheManager extends AppCacheManager {
  final Directory rootDir;

  _TempAppCacheManager(this.rootDir);

  @override
  Future<Directory> featureDir(String namespace) async {
    final userFolder = switch (currentUserId) {
      final String id when id.isNotEmpty => id,
      _ => '_guest',
    };
    final dir = Directory(
      '${rootDir.path}${Platform.pathSeparator}$userFolder${Platform.pathSeparator}$namespace',
    );
    if (!await dir.exists()) {
      await dir.create(recursive: true);
    }
    return dir;
  }
}

void main() {
  group('SpotifyUserProfileWireParser', () {
    test('parses USER_PROFILE_V2 / Identity proto, selects largest-area avatar, and forces opaque color alpha', () {
      final bytes = _encodeUserProfileProto(
        username: '31xyzcanonical999',
        displayName: 'Syed Umair',
        images: const [
          (width: 64, height: 64, url: 'https://i.scdn.co/small.jpg'),
          (width: 640, height: 640, url: 'https://i.scdn.co/large.jpg'),
          (width: 300, height: 300, url: 'https://i.scdn.co/medium.jpg'),
        ],
        colorRgb: 0x1DB954,
        socialHandle: '@syed',
        accountId: 'acc_42',
      );

      final profile = SpotifyUserProfileWireParser.parseUserProfile(bytes);
      expect(profile.username, equals('31xyzcanonical999'));
      expect(profile.displayName, equals('Syed Umair'));
      expect(profile.hasDisplayName, isTrue);
      expect(profile.effectiveDisplayName, equals('Syed Umair'));
      expect(profile.avatarUrl, equals('https://i.scdn.co/large.jpg'));
      expect(profile.color, equals(0xFF1DB954));
      expect(profile.socialHandle, equals('@syed'));
      expect(profile.accountId, equals('acc_42'));
    });

    test('falls back to canonical username when display name is empty or absent (tm20.java:1206)', () {
      final bytes = _encodeUserProfileProto(
        username: '31nonameuser',
        displayName: '',
      );

      final profile = SpotifyUserProfileWireParser.parseUserProfile(bytes);
      expect(profile.hasDisplayName, isFalse);
      expect(profile.displayName, isNull);
      expect(profile.effectiveDisplayName, equals('31nonameuser'));
      expect(profile.avatarUrl, isNull);
    });

    test('fails fast with FormatException on empty, malformed, or missing-username protobuf bytes', () {
      expect(
        () => SpotifyUserProfileWireParser.parseUserProfile(Uint8List(0)),
        throwsA(isA<FormatException>()),
      );

      // Invalid wire type for field 1 (varint instead of length-delimited)
      final wrongWire = Uint8List.fromList(<int>[0x08, 0x01]);
      expect(
        () => SpotifyUserProfileWireParser.parseUserProfile(wrongWire),
        throwsA(isA<FormatException>()),
      );

      // Missing canonical username with no fallback
      final missingUsername = _encodeUserProfileProto(displayName: 'Ghost');
      expect(
        () => SpotifyUserProfileWireParser.parseUserProfile(missingUsername),
        throwsA(isA<FormatException>()),
      );
    });

    test('parseBatchedExtensionResponse extracts server cacheTtlInSeconds and skips non-200 entities', () {
      final batchedBytes = _buildBatchedResponse(
        kind: ExtensionKind.USER_PROFILE_V2,
        items: [
          (
            uri: 'spotify:user:alice%2001',
            statusCode: 200,
            ttlSeconds: 7200,
            payload: _encodeUserProfileProto(
              username: 'alice 01',
              displayName: 'Alice Wonderland',
              images: const [
                (width: 300, height: 300, url: 'https://i.scdn.co/alice.jpg'),
              ],
            ),
          ),
          (
            uri: 'spotify:user:missing_user',
            statusCode: 404,
            ttlSeconds: 300,
            payload: _encodeUserProfileProto(
              username: 'missing_user',
              displayName: 'Should Skip',
            ),
          ),
        ],
      );

      final parsed =
          SpotifyUserProfileWireParser.parseBatchedExtensionResponse(
        batchedBytes,
      );
      expect(parsed.containsKey('alice 01'), isTrue);
      expect(parsed.containsKey('missing_user'), isFalse);
      expect(parsed['alice 01']?.profile.displayName, equals('Alice Wonderland'));
      expect(parsed['alice 01']?.cacheTtlSeconds, equals(7200));
    });
  });

  group('SpotifyUserProfileRemoteSource', () {
    test('uses USER_PROFILE_V2 (215) first, falls back to USER_PROFILE (15) then identity/v3 ONLY for unresolved users', () async {
      final transport = _FakeTransport();
      final source = SpotifyUserProfileRemoteSource(
        transport: transport,
        ctx: RuntimeContext(),
      );

      transport.onPost = (req) async {
        expect(req.path, equals('/extended-metadata/v0/extended-metadata'));
        expect(req.extraHeaders?['Accept'], equals('application/x-protobuf'));
        final body = req.body;
        expect(body, isNotNull);
        final decoded = BatchedEntityRequest.fromBuffer(body ?? Uint8List(0));
        final queriedKind = decoded.entityRequest.first.query.first.extensionKind;

        if (queriedKind == ExtensionKind.USER_PROFILE_V2) {
          // Resolve ONLY u_v2 in primary batch
          return NetworkSuccess<Uint8List>(
            _buildBatchedResponse(
              kind: ExtensionKind.USER_PROFILE_V2,
              items: [
                (
                  uri: 'spotify:user:u_v2',
                  statusCode: 200,
                  ttlSeconds: 3600,
                  payload: _encodeUserProfileProto(
                    username: 'u_v2',
                    displayName: 'From V2',
                  ),
                ),
              ],
            ),
          );
        }

        // Secondary batch (USER_PROFILE = 15) must only query unresolved u_v1 & u_id3
        expect(queriedKind, equals(ExtensionKind.USER_PROFILE));
        expect(
          decoded.entityRequest.map((e) => e.entityUri).toSet(),
          equals(<String>{'spotify:user:u_v1', 'spotify:user:u_id3'}),
        );
        return NetworkSuccess<Uint8List>(
          _buildBatchedResponse(
            kind: ExtensionKind.USER_PROFILE,
            items: [
              (
                uri: 'spotify:user:u_v1',
                statusCode: 200,
                ttlSeconds: 1800,
                payload: _encodeUserProfileProto(
                  username: 'u_v1',
                  displayName: 'From V1',
                ),
              ),
            ],
          ),
        );
      };

      transport.onGet = (req) async {
        expect(req.path, equals('/identity/v3/user/username/u_id3'));
        expect(req.extraHeaders?['Accept'], equals('application/x-protobuf'));
        expect(
          req.extraHeaders?['Content-Type'],
          equals('application/x-protobuf'),
        );
        return NetworkSuccess<Uint8List>(
          _encodeUserProfileProto(
            username: 'u_id3',
            displayName: 'From IdentityV3',
            images: const [
              (width: 200, height: 200, url: 'https://i.scdn.co/id3.jpg'),
            ],
          ),
        );
      };

      final result = await source.fetchBatch(<String>['u_v2', 'u_v1', 'u_id3']);
      expect(result, isA<UserProfileBatchFetchSuccess>());
      if (result case final UserProfileBatchFetchSuccess success) {
        expect(success.entries['u_v2']?.profile.displayName, equals('From V2'));
        expect(success.entries['u_v1']?.profile.displayName, equals('From V1'));
        expect(
          success.entries['u_id3']?.profile.displayName,
          equals('From IdentityV3'),
        );
        expect(
          success.entries['u_id3']?.profile.avatarUrl,
          equals('https://i.scdn.co/id3.jpg'),
        );
      }
      expect(transport.calls, hasLength(3));
    });
  });

  group('UserProfileCache & UserProfileResolverImpl', () {
    late Directory tempDir;

    setUp(() async {
      tempDir = await Directory.systemTemp.createTemp('musify_profile_test_');
    });

    tearDown(() async {
      if (await tempDir.exists()) {
        await tempDir.delete(recursive: true);
      }
    });

    test('active-user fast path returns displayName & avatarUrl with ZERO network calls', () async {
      final cacheManager = _TempAppCacheManager(tempDir);
      await cacheManager.setUser('31activeid');
      final transport = _FakeTransport();
      final activeHolder = ActiveUserProfileHolder(
        initialUser: const SpotifyUser(
          id: '31activeid',
          displayName: 'Syed Umair',
          avatarUrl: 'https://i.scdn.co/active.jpg',
        ),
      );
      final resolver = UserProfileResolverImpl(
        remoteSource: SpotifyUserProfileRemoteSource(
          transport: transport,
          ctx: RuntimeContext(),
        ),
        cache: UserProfileCache(cacheManager: cacheManager),
        activeUserProvider: () => activeHolder.current,
      );

      final syncHit = resolver.getCachedSync('31activeid');
      expect(syncHit?.displayName, equals('Syed Umair'));
      expect(syncHit?.avatarUrl, equals('https://i.scdn.co/active.jpg'));

      final asyncHit = await resolver.resolve('spotify:user:31activeid');
      expect(asyncHit?.effectiveDisplayName, equals('Syed Umair'));
      expect(transport.calls, isEmpty);
    });

    test('coalesces concurrent in-flight requests, caches to disk honoring TTL, and clears memory cache on teardown', () async {
      var nowMs = 1700000000000;
      final cacheManager = _TempAppCacheManager(tempDir);
      await cacheManager.setUser('active_user');
      final transport = _FakeTransport();
      final gate = Completer<void>();

      transport.onPost = (req) async {
        await gate.future;
        return NetworkSuccess<Uint8List>(
          _buildBatchedResponse(
            kind: ExtensionKind.USER_PROFILE_V2,
            items: [
              (
                uri: 'spotify:user:31friend_a',
                statusCode: 200,
                ttlSeconds: 300,
                payload: _encodeUserProfileProto(
                  username: '31friend_a',
                  displayName: 'Friend Alice',
                  images: const [
                    (width: 256, height: 256, url: 'https://i.scdn.co/a.jpg'),
                  ],
                ),
              ),
              (
                uri: 'spotify:user:spotify',
                statusCode: 200,
                ttlSeconds: 300,
                payload: _encodeUserProfileProto(
                  username: 'spotify',
                  displayName: 'Spotify',
                ),
              ),
            ],
          ),
        );
      };

      final cache = UserProfileCache(
        cacheManager: cacheManager,
        nowMsProvider: () => nowMs,
      );
      final resolver = UserProfileResolverImpl(
        remoteSource: SpotifyUserProfileRemoteSource(
          transport: transport,
          ctx: RuntimeContext(),
        ),
        cache: cache,
        activeUserProvider: () => null,
      );

      // Fire two concurrent overlapping batch calls -> must coalesce into ONE HTTP POST!
      final f1 = resolver.resolveBatch(<String>['31friend_a', 'spotify']);
      final f2 = resolver.resolveBatch(<String>['31friend_a']);
      await pumpEventQueue();
      expect(transport.calls, hasLength(1));

      gate.complete();
      final results = await Future.wait([f1, f2]);
      expect(results[0]['31friend_a']?.displayName, equals('Friend Alice'));
      expect(results[0]['spotify']?.displayName, equals('Spotify'));
      expect(results[1]['31friend_a']?.displayName, equals('Friend Alice'));

      // Subsequent lookup hits in-memory cache (still 1 HTTP call total)
      final cachedAgain = await resolver.resolve('31friend_a');
      expect(cachedAgain?.displayName, equals('Friend Alice'));
      expect(transport.calls, hasLength(1));

      // Clear memory cache (simulating app restart / teardown), verify disk reload works before TTL
      resolver.clearMemoryCache();
      expect(resolver.getCachedSync('31friend_a'), isNull);

      final fromDisk = await resolver.resolve('31friend_a', allowNetwork: false);
      expect(fromDisk?.displayName, equals('Friend Alice'));
      expect(fromDisk?.avatarUrl, equals('https://i.scdn.co/a.jpg'));
      expect(transport.calls, hasLength(1));

      // Advance clock past 300s server TTL -> fresh sync miss triggers network refresh
      nowMs += 301 * 1000;
      expect(resolver.getCachedSync('31friend_a'), isNull);

      await resolver.resolve('31friend_a');
      expect(transport.calls, hasLength(2));
    });

    test('UserProfileCache prunes corrupt JSON disk entries without losing valid cached profiles', () async {
      const nowMs = 1700000000000;
      final cacheManager = _TempAppCacheManager(tempDir);
      await cacheManager.setUser('alice');

      final dir = await cacheManager.featureDir(UserProfileCache.cacheNamespace);
      final file = File(
        '${dir.path}${Platform.pathSeparator}${UserProfileCache.cacheFileName}',
      );
      await file.writeAsString(
        jsonEncode(<String, Object?>{
          'version': 1,
          'profiles': <String, Object?>{
            'good_user': <String, Object?>{
              'u': 'good_user',
              'n': 'Good User',
              'c': nowMs,
              'e': nowMs + 600000,
            },
            'corrupt_user': <String, Object?>{
              'u': '',
              'c': -1,
              'e': 0,
            },
          },
        }),
      );

      final cache = UserProfileCache(
        cacheManager: cacheManager,
        nowMsProvider: () => nowMs,
      );
      await cache.ensureLoaded();

      expect(cache.getFreshSync('good_user')?.displayName, equals('Good User'));
      expect(cache.getFreshSync('corrupt_user'), isNull);
    });
  });
}
