import 'dart:async';
import 'dart:isolate';

import 'package:flutter_test/flutter_test.dart';
import 'package:musify_mu/core/audio/native_playback_session_bridge.dart';
import 'package:musify_mu/core/offline/data/repositories/native_offline_availability_repository.dart';
import 'package:musify_mu/core/offline/domain/entities/offline_states.dart';

final class _MockBridge extends Fake implements NativePlaybackSessionBridge {
  final StreamController<String> _eventsController =
      StreamController<String>.broadcast();
  final StreamController<String> _userController =
      StreamController<String>.broadcast();
  final ReceivePort _receivePort = ReceivePort();
  StreamSubscription<Object?>? _portSub;

  bool bridgeActive = true;
  String? snapshotJson;
  ({int volatileBytes, int lockedBytes, int freeBytes}) storageStats = (
    volatileBytes: 4096,
    lockedBytes: 8192,
    freeBytes: 1000000,
  );
  final Map<String, int> playabilityOverrides = <String, int>{};
  final List<(String contextUri, List<String> trackUris)> addContextCalls =
      <(String, List<String>)>[];
  final List<String> removeContextCalls = <String>[];
  int removeAllCalls = 0;
  int clearUnlockedCalls = 0;
  String preflightJson =
      '{"hasSufficientStorage":true,"totalDownloadBytes":300000,"totalTracks":2,"downloadsInProgress":false}';
  final List<StreamQualityTier> bulkStartCalls = <StreamQualityTier>[];
  int bulkCancelCalls = 0;
  int addContextReturnCode = 0;
  int removeContextReturnCode = 0;
  int bulkStartReturnCode = 0;

  @override
  bool get isBridgeActive => bridgeActive;

  @override
  Stream<String> get offlineEventStrings => _eventsController.stream;

  @override
  Stream<String> get activeOfflineUserChanges => _userController.stream;

  @override
  bool startOfflineEventPort() {
    if (!bridgeActive) return false;
    _portSub ??= _receivePort.listen((msg) {
      if (msg is String) {
        _eventsController.add(msg);
      }
    });
    return true;
  }

  SendPort get sendPort => _receivePort.sendPort;

  @override
  String? getOfflineSnapshotJson() => snapshotJson;

  @override
  ({int volatileBytes, int lockedBytes, int freeBytes})
      getOfflineStorageStats() => storageStats;

  @override
  int offlineGetTrackPlayability(String trackUri) =>
      playabilityOverrides[trackUri] ?? 0;

  @override
  int offlineAddContext(String contextUri, List<String> trackUris) {
    addContextCalls.add((contextUri, List<String>.unmodifiable(trackUris)));
    return addContextReturnCode;
  }

  @override
  int offlineRemoveContext(String contextUri) {
    removeContextCalls.add(contextUri);
    return removeContextReturnCode;
  }

  @override
  void offlineRemoveAll() {
    removeAllCalls += 1;
    storageStats = (
      volatileBytes: storageStats.volatileBytes,
      lockedBytes: 0,
      freeBytes: storageStats.freeBytes,
    );
    snapshotJson = '''
    {
      "type":"snapshot",
      "userId":"alice",
      "contexts":[],
      "items":[],
      "total":{"downloading":false,"percent":0,"downloadedTracks":0,"totalTracks":0,"downloadedBytes":0,"totalBytes":0},
      "storage":{"volatileBytes":${storageStats.volatileBytes},"lockedBytes":0,"freeBytes":${storageStats.freeBytes}}
    }
    ''';
  }

  @override
  void clearUnlockedAudioCache() {
    clearUnlockedCalls += 1;
    storageStats = (
      volatileBytes: 0,
      lockedBytes: storageStats.lockedBytes,
      freeBytes: storageStats.freeBytes,
    );
    snapshotJson = null;
  }

  @override
  String? offlineBulkRedownloadPreflight(StreamQualityTier targetTier) =>
      preflightJson;

  @override
  int offlineBulkRedownloadStart(StreamQualityTier targetTier) {
    bulkStartCalls.add(targetTier);
    return bulkStartReturnCode;
  }

  @override
  void offlineBulkRedownloadCancel() {
    bulkCancelCalls += 1;
  }

  Future<void> disposeFake() async {
    await _portSub?.cancel();
    _receivePort.close();
    await _eventsController.close();
    await _userController.close();
  }
}

void main() {
  group('NativeOfflineAvailabilityRepository', () {
    test('hydrates initial snapshot, streams live ReceivePort deltas, and queries fallback playability', () async {
      final bridge = _MockBridge()
        ..snapshotJson = '''
        {
          "type": "snapshot",
          "userId": "alice",
          "contexts": [
            {
              "contextUri": "spotify:playlist:p1",
              "state": 4,
              "percent": 50.0,
              "downloadedTracks": 1,
              "totalTracks": 2,
              "downloadedBytes": 1000,
              "totalBytes": 2000,
              "waitingReason": 0,
              "errorCode": 0
            }
          ],
          "items": [
            {
              "trackUri": "spotify:track:t1",
              "state": 3,
              "progress": 100,
              "sizeBytes": 1000,
              "tier": 3,
              "playability": 2,
              "errorCode": 0
            }
          ],
          "total": {
            "downloading": true,
            "percent": 50.0,
            "downloadedTracks": 1,
            "totalTracks": 2,
            "downloadedBytes": 1000,
            "totalBytes": 2000
          },
          "storage": {
            "volatileBytes": 4096,
            "lockedBytes": 8192,
            "freeBytes": 1000000
          }
        }
        ''';
      final repo = NativeOfflineAvailabilityRepository(sessionBridge: bridge);
      addTearDown(() async {
        await repo.dispose();
        await bridge.disposeFake();
      });

      await repo.init();

      final contextStates = <OfflineContextState>[];
      final sub = repo
          .watchContextState('spotify:playlist:p1')
          .listen(contextStates.add);
      addTearDown(sub.cancel);

      final itemsStates = <Map<String, OfflineItemState>>[];
      final itemsSub = repo
          .watchItemsState(<String>['spotify:track:t1', 'spotify:track:t2'])
          .listen((m) => itemsStates.add(Map<String, OfflineItemState>.of(m)));
      addTearDown(itemsSub.cancel);

      await pumpEventQueue();
      expect(contextStates.single, isA<OfflineContextDownloading>());
      expect(
        itemsStates.single['spotify:track:t1'],
        equals(const OfflineItemDownloaded(1000, StreamQualityTier.high)),
      );
      expect(itemsStates.single.containsKey('spotify:track:t2'), isFalse);

      // Push delta events through ReceivePort
      bridge.sendPort.send(
        '{"type":"item","trackUri":"spotify:track:t2","state":3,"progress":100,"sizeBytes":1000,"tier":3,"playability":2,"errorCode":0}',
      );
      bridge.sendPort.send(
        '{"type":"context","contextUri":"spotify:playlist:p1","state":3,"percent":100,"downloadedTracks":2,"totalTracks":2,"downloadedBytes":2000,"totalBytes":2000,"waitingReason":0,"errorCode":0}',
      );
      await pumpEventQueue();

      expect(
        contextStates.last,
        equals(const OfflineContextDownloaded(2, 2000)),
      );
      expect(
        itemsStates.last['spotify:track:t2'],
        equals(const OfflineItemDownloaded(1000, StreamQualityTier.high)),
      );

      // Passive volatile cache fallback query for track not in pinned snapshot
      bridge.playabilityOverrides['spotify:track:volatile_only'] = 1;
      expect(
        await repo.getTrackPlayability('spotify:track:volatile_only'),
        equals(OfflinePlayability.cachedComplete),
      );
      expect(
        await repo.getTrackPlayability('spotify:track:t1'),
        equals(OfflinePlayability.downloaded),
      );
    });

    test('forwards download, remove, preflight, bulk redownload, and clearVolatileAudioCache preserving downloads', () async {
      final bridge = _MockBridge();
      final repo = NativeOfflineAvailabilityRepository(sessionBridge: bridge);
      addTearDown(() async {
        await repo.dispose();
        await bridge.disposeFake();
      });

      await repo.init();

      final ok = await repo.downloadContext(
        'spotify:playlist:p1',
        trackUris: <String>['spotify:track:t1', 'spotify:track:t2'],
      );
      expect(ok.isSuccess, isTrue);
      expect(bridge.addContextCalls, hasLength(1));

      bridge.addContextReturnCode = 8; // DiskFull
      final diskFull = await repo.downloadTrack('spotify:track:t3');
      expect(diskFull.isFailure, isTrue);
      expect(diskFull.errorOrNull, equals(OfflineErrorCode.diskFull));

      final statsAfterVolatileClear = await repo.clearVolatileAudioCache();
      expect(bridge.clearUnlockedCalls, equals(1));
      expect(statsAfterVolatileClear.volatileBytes, equals(0));
      expect(statsAfterVolatileClear.lockedBytes, equals(8192));

      final preflight = await repo.preflightBulkRedownload(
        StreamQualityTier.veryHigh,
      );
      expect(preflight.totalTracks, equals(2));
      expect(preflight.totalDownloadBytes, equals(300000));

      final startRes = await repo.startBulkRedownload(
        StreamQualityTier.veryHigh,
      );
      expect(startRes.isSuccess, isTrue);
      expect(bridge.bulkStartCalls, equals(<StreamQualityTier>[StreamQualityTier.veryHigh]));

      await repo.cancelBulkRedownload();
      expect(bridge.bulkCancelCalls, equals(1));

      final removeRes = await repo.removeTrackDownload('spotify:track:t3');
      expect(removeRes.isSuccess, isTrue);
      expect(bridge.removeContextCalls, equals(<String>['spotify:track:t3']));

      final removeAllRes = await repo.removeAllDownloads();
      expect(removeAllRes.isSuccess, isTrue);
      expect(bridge.removeAllCalls, equals(1));
    });
  });
}
