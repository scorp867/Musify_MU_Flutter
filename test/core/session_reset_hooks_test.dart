import 'dart:async';
import 'dart:io' as io;

import 'package:dio/dio.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:musify_mu/core/cache/app_cache_manager.dart';
import 'package:musify_mu/core/config/runtime_context.dart';
import 'package:musify_mu/core/kodiak/dataloader/data_pool_impl.dart';
import 'package:musify_mu/core/kodiak/dataloader/kodiak_disk_cache.dart';
import 'package:musify_mu/core/kodiak/extendedmetadataimpl/extended_metadata_data_source.dart';
import 'package:musify_mu/core/kodiak/extendedmetadataimpl/extended_metadata_plugin_registry.dart';
import 'package:musify_mu/core/kodiak/table/cell_key.dart';
import 'package:musify_mu/core/kodiak/table/table_key.dart';
import 'package:musify_mu/core/network/client/network_client.dart';
import 'package:musify_mu/core/network/client/queued_network_client.dart';
import 'package:musify_mu/core/network/priority/network_priority.dart';
import 'package:musify_mu/core/network/result/network_result.dart';
import 'package:musify_mu/core/network/spotify/auth/platform_cookie_service.dart';
import 'package:musify_mu/core/network/status/network_monitor_service.dart';
import 'package:musify_mu/core/network/status/network_status.dart';
import 'package:musify_mu/core/protocol/generated/spotify/lyrics/color_lyrics.pb.dart';
import 'package:musify_mu/features/home_feed/domain/models/traits.dart';
import 'package:musify_mu/features/player/data/datasources/color_lyrics_client.dart';
import 'package:musify_mu/features/player/data/repositories/color_lyrics_repository.dart';

final class _FakeNetworkMonitor implements NetworkMonitorService {
  final StreamController<NetworkStatus> _controller =
      StreamController<NetworkStatus>.broadcast();
  NetworkStatus _status;

  _FakeNetworkMonitor({NetworkStatus initialStatus = NetworkStatus.online})
      : _status = initialStatus;

  @override
  NetworkStatus get currentStatus => _status;

  @override
  Stream<NetworkStatus> get statusStream => _controller.stream;

  void emit(NetworkStatus status) {
    _status = status;
    _controller.add(status);
  }

  @override
  void recordLatency(Duration latency) {}

  @override
  void recordSuccess() {}

  @override
  void recordTimeout() {}

  @override
  void recordConnectionError() {}

  @override
  void dispose() {
    _controller.close();
  }
}

final class _HangingNetworkClient implements NetworkClient {
  final List<CancelToken?> receivedTokens = <CancelToken?>[];
  final List<Completer<NetworkResult<Uint8List>>> pendingCompleters =
      <Completer<NetworkResult<Uint8List>>>[];

  @override
  Future<NetworkResult<Uint8List>> get(
    Uri uri, {
    Map<String, String>? headers,
    CancelToken? cancelToken,
    NetworkPriority priority = NetworkPriority.interactive,
    Duration? timeout,
    String? tag,
    Duration? ttl,
    bool bufferIfOffline = false,
  }) {
    receivedTokens.add(cancelToken);
    final completer = Completer<NetworkResult<Uint8List>>();
    pendingCompleters.add(completer);
    if (cancelToken != null) {
      cancelToken.whenCancel.then((_) {
        if (!completer.isCompleted) {
          completer.complete(
            const NetworkResult.failure(
              NetworkException(
                message: 'Cancelled via token',
                reason: NetworkFailureReason.cancelled,
              ),
            ),
          );
        }
      });
    }
    return completer.future;
  }

  @override
  Future<NetworkResult<Uint8List>> post(
    Uri uri,
    Uint8List body, {
    Map<String, String>? headers,
    CancelToken? cancelToken,
    NetworkPriority priority = NetworkPriority.interactive,
    String contentType = 'application/x-protobuf',
    Duration? timeout,
    String? tag,
    Duration? ttl,
    bool bufferIfOffline = false,
  }) =>
      get(
        uri,
        headers: headers,
        cancelToken: cancelToken,
        priority: priority,
        timeout: timeout,
        tag: tag,
        ttl: ttl,
        bufferIfOffline: bufferIfOffline,
      );

  @override
  Future<NetworkResult<Map<String, List<String>>>> head(
    Uri uri, {
    Map<String, String>? headers,
    Duration? timeout,
    bool bufferIfOffline = false,
  }) async =>
      const NetworkResult.success(<String, List<String>>{});

  @override
  void close({bool force = false}) {}
}

final class _RecordingKodiakDiskCache extends KodiakDiskCache {
  int loadCalls = 0;
  int disposeCalls = 0;

  _RecordingKodiakDiskCache({required super.cacheManager});

  @override
  Future<KodiakDiskCacheData?> load(
    ExtendedMetadataPluginRegistry registry,
  ) async {
    loadCalls += 1;
    return null;
  }

  @override
  void dispose() {
    disposeCalls += 1;
    super.dispose();
  }
}

final class _FakeColorLyricsClient extends Fake implements ColorLyricsClient {
  Completer<ColorLyricsResponse?>? nextCompleter;
  int fetchCalls = 0;

  @override
  Future<ColorLyricsResponse?> getColorLyrics({
    required String trackId,
    String? clientLanguage,
    bool vocalRemoval = false,
    bool preview = false,
    String? host,
  }) {
    fetchCalls += 1;
    if (nextCompleter case final completer?) {
      return completer.future;
    }
    return Future<ColorLyricsResponse?>.value(ColorLyricsResponse());
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('PlatformCookieService', () {
    const channel = MethodChannel(PlatformCookieService.channelName);

    tearDown(() {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, null);
    });

    test('invokes getCookies, clearWebSession, and configureLoginWebView on Android and propagates PlatformException', () async {
      final calls = <MethodCall>[];
      var failClear = false;
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async {
        calls.add(call);
        if (call.method == 'getCookies') {
          return 'sp_dc=cookie_abc';
        }
        if (call.method == 'clearWebSession') {
          if (failClear) {
            throw PlatformException(
              code: 'CLEAR_WEB_SESSION_ERROR',
              message: 'native clear failed',
            );
          }
          return true;
        }
        if (call.method == 'configureLoginWebView') {
          return true;
        }
        return null;
      });

      final service = PlatformCookieService(isAndroidProvider: () => true);

      final cookies = await service.getCookies('https://open.spotify.com');
      expect(cookies, equals('sp_dc=cookie_abc'));
      await service.clearWebSession();
      final configured = await service.configureLoginWebView(7);
      expect(configured, isTrue);
      expect(
        calls.map((c) => c.method).toList(),
        equals(['getCookies', 'clearWebSession', 'configureLoginWebView']),
      );
      expect(
        calls.last.arguments,
        equals(<String, Object>{'webViewId': 7}),
      );

      failClear = true;
      await expectLater(
        service.clearWebSession(),
        throwsA(isA<PlatformException>()),
      );
      await expectLater(
        service.getCookies('   '),
        throwsA(isA<ArgumentError>()),
      );
      await expectLater(
        service.configureLoginWebView(-1),
        throwsA(isA<ArgumentError>()),
      );
    });

    test('degrades cleanly on non-Android platforms without invoking channel', () async {
      var invoked = false;
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async {
        invoked = true;
        return null;
      });

      final service = PlatformCookieService(isAndroidProvider: () => false);
      expect(await service.getCookies('https://open.spotify.com'), isNull);
      await service.clearWebSession();
      expect(await service.configureLoginWebView(0), isFalse);
      expect(invoked, isFalse);
    });
  });

  group('RuntimeContext.resetProfile', () {
    test('resets country and catalogue to defaults while preserving timezone and locale', () {
      final ctx = RuntimeContext(
        country: 'GB',
        catalogue: 'premium',
        timezone: 'Europe/London',
        acceptLanguage: 'en-GB',
      );
      var notifications = 0;
      ctx.addChangeListener(() => notifications += 1);

      ctx.resetProfile();
      expect(ctx.country, equals(RuntimeContext.defaultCountry));
      expect(ctx.catalogue, equals(RuntimeContext.defaultCatalogue));
      expect(ctx.timezone, equals('Europe/London'));
      expect(ctx.acceptLanguage, equals('en-GB'));
      expect(notifications, equals(1));

      // Calling resetProfile again when already neutral is a no-op
      ctx.resetProfile();
      expect(notifications, equals(1));
    });
  });

  group('AppCacheManager.clearUser & purgeUser', () {
    late io.Directory tempRoot;
    const pathChannel = MethodChannel('plugins.flutter.io/path_provider');

    setUp(() {
      tempRoot = io.Directory.systemTemp.createTempSync('app_cache_reset_test_');
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(pathChannel, (call) async {
        if (call.method == 'getApplicationSupportDirectory') {
          return tempRoot.path;
        }
        return null;
      });
    });

    tearDown(() {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(pathChannel, null);
      if (tempRoot.existsSync()) {
        tempRoot.deleteSync(recursive: true);
      }
    });

    test('clearUser resets active user & bumps generation; purgeUser removes only target user directory', () async {
      final manager = AppCacheManager();
      await manager.setUser('user_a');
      final dirA = await manager.featureDir('kodiak');
      final fileA = io.File('${dirA.path}${io.Platform.pathSeparator}a.bin')
        ..writeAsBytesSync(<int>[1, 2, 3]);

      await manager.setUser('user_b');
      final dirB = await manager.featureDir('kodiak');
      final fileB = io.File('${dirB.path}${io.Platform.pathSeparator}b.bin')
        ..writeAsBytesSync(<int>[4, 5, 6]);

      final genBeforeClear = manager.generation;
      manager.clearUser();
      expect(manager.hasUser, isFalse);
      expect(manager.currentUserId, isNull);
      expect(manager.generation, equals(genBeforeClear + 1));

      // Purge only user_a; user_b must remain untouched
      await manager.purgeUser('user_a');
      expect(fileA.existsSync(), isFalse);
      expect(fileB.existsSync(), isTrue);

      // Purging nonexistent user is safe
      await manager.purgeUser('user_nonexistent');
      expect(fileB.existsSync(), isTrue);

      // Reject path traversal
      await expectLater(
        manager.purgeUser('../user_b'),
        throwsA(isA<ArgumentError>()),
      );
      expect(fileB.existsSync(), isTrue);
    });
  });

  group('DataPoolImpl & ExtendedMetadataDataSourceImpl resetForUserChange', () {
    test('flushes store, rawPayloads, resolvedKinds, cellStore, unavailableCells and resets diskLoadFuture', () async {
      final cacheManager = AppCacheManager();
      final diskCache = _RecordingKodiakDiskCache(cacheManager: cacheManager);
      final dataSource = ExtendedMetadataDataSourceImpl();
      final pool = DataPoolImpl(
        dataSource: dataSource,
        diskCache: diskCache,
      );
      addTearDown(() {
        pool.dispose();
        dataSource.dispose();
      });

      const uri = 'spotify:track:1111111111111111111111';
      final cellKey = CellKey(const TableKey<SimpleCardTrait>(), uri);
      final unavailableKey = CellKey(const TableKey<IdentityTrait>(), uri);

      await pool.ensureDiskLoaded();
      expect(diskCache.loadCalls, equals(1));

      pool.ingestCells(<CellKey, Trait>{
        cellKey: const SimpleCardTrait(title: 'Song A', subtitle: 'Artist A'),
      });
      pool.ingestRawPayloads(<(int, String), Uint8List>{
        (10, uri): Uint8List.fromList(<int>[1, 2, 3]),
      });
      dataSource.markUnavailable(unavailableKey);

      expect(pool.getTrait<SimpleCardTrait>(uri)?.title, equals('Song A'));
      expect(pool.isKindResolved(uri, 10), isTrue);
      expect(dataSource.rawPayloads, isNotEmpty);
      expect(dataSource.unavailableCells, contains(unavailableKey));

      pool.resetForUserChange();

      expect(pool.getTrait<SimpleCardTrait>(uri), isNull);
      expect(pool.getTraits(uri), isNull);
      expect(pool.isKindResolved(uri, 10), isFalse);
      expect(dataSource.getTrait<SimpleCardTrait>(cellKey), isNull);
      expect(dataSource.rawPayloads, isEmpty);
      expect(dataSource.unavailableCells, isEmpty);
      expect(diskCache.disposeCalls, equals(1));

      // Disk load future was reset so next user reloads from disk
      await pool.ensureDiskLoaded();
      expect(diskCache.loadCalls, equals(2));
    });
  });

  group('QueuedNetworkClient.clearPending', () {
    test('cancels both offline-queued and online in-flight requests cleanly while staying usable', () async {
      final monitor = _FakeNetworkMonitor(initialStatus: NetworkStatus.online);
      final delegate = _HangingNetworkClient();
      final client = QueuedNetworkClient(
        delegate: delegate,
        monitorService: monitor,
      );
      addTearDown(() {
        client.close();
        monitor.dispose();
      });

      // Start an in-flight request while online
      final inFlightFuture = client.get(
        Uri.parse('https://api.spotify.com/v1/me'),
      );
      expect(delegate.receivedTokens, hasLength(1));

      // Switch offline and queue a buffered POST mutation
      monitor.emit(NetworkStatus.offline);
      final queuedFuture = client.post(
        Uri.parse('https://api.spotify.com/v1/me/tracks'),
        Uint8List(0),
        bufferIfOffline: true,
      );
      expect(client.controller.queueLength, equals(1));

      client.clearPending();

      final results = await Future.wait([inFlightFuture, queuedFuture]);
      expect(results[0].isFailure, isTrue);
      expect(results[0].errorOrNull?.reason, equals(NetworkFailureReason.cancelled));
      expect(results[1].isFailure, isTrue);
      expect(results[1].errorOrNull?.reason, equals(NetworkFailureReason.cancelled));
      expect(delegate.receivedTokens.single?.isCancelled, isTrue);
      expect(client.controller.queueLength, equals(0));

      // Subsequent request for new user still works cleanly
      monitor.emit(NetworkStatus.online);
      final nextFuture = client.get(Uri.parse('https://api.spotify.com/v1/next'));
      delegate.pendingCompleters.last.complete(
        NetworkResult.success(Uint8List.fromList(<int>[42])),
      );
      final nextRes = await nextFuture;
      expect(nextRes.isSuccess, isTrue);
    });
  });

  group('ColorLyricsRepositoryImpl.clearCache', () {
    test('clears cached lyrics and prevents stale in-flight write from repopulating after clearCache', () async {
      final client = _FakeColorLyricsClient();
      final repo = ColorLyricsRepositoryImpl(client: client);
      const trackId = '4cOdK2wGLETKBW3PvgPWqT';

      final inFlight = Completer<ColorLyricsResponse?>();
      client.nextCompleter = inFlight;

      final firstCall = repo.getLyrics(trackId);
      repo.clearCache();
      inFlight.complete(ColorLyricsResponse());
      await firstCall;

      // Cache must remain empty so a subsequent fetch hits the network again
      client.nextCompleter = null;
      await repo.getLyrics(trackId);
      expect(client.fetchCalls, equals(2));

      // Second fetch populated cache -> third call hits memory cache
      await repo.getLyrics(trackId);
      expect(client.fetchCalls, equals(2));

      // clearCache evicts cached response
      repo.clearCache();
      await repo.getLyrics(trackId);
      expect(client.fetchCalls, equals(3));
    });
  });
}
