import 'dart:collection';

import 'package:flutter_test/flutter_test.dart';
import 'package:musify_mu/core/offline/data/dtos/offline_native_event_dto.dart';
import 'package:musify_mu/core/offline/domain/entities/offline_states.dart';

void main() {
  group('OfflineStates & Enums', () {
    test('OfflinePlayability maps native codes 0, 1, 2 and rejects invalid codes', () {
      expect(
        OfflinePlayability.fromNativeCode(0),
        equals(OfflinePlayability.unavailable),
      );
      expect(
        OfflinePlayability.fromNativeCode(1),
        equals(OfflinePlayability.cachedComplete),
      );
      expect(
        OfflinePlayability.fromNativeCode(2),
        equals(OfflinePlayability.downloaded),
      );
      expect(OfflinePlayability.unavailable.isPlayableOffline, isFalse);
      expect(OfflinePlayability.cachedComplete.isPlayableOffline, isTrue);
      expect(OfflinePlayability.cachedComplete.isDownloaded, isFalse);
      expect(OfflinePlayability.downloaded.isPlayableOffline, isTrue);
      expect(OfflinePlayability.downloaded.isDownloaded, isTrue);
      expect(
        () => OfflinePlayability.fromNativeCode(3),
        throwsA(isA<FormatException>()),
      );
    });

    test('OfflineWaitingReason & OfflineErrorCode map exact ABI codes and fail fast on unknown codes', () {
      expect(
        OfflineWaitingReason.fromNativeCode(0),
        equals(OfflineWaitingReason.none),
      );
      expect(
        OfflineWaitingReason.fromNativeCode(1),
        equals(OfflineWaitingReason.inQueue),
      );
      expect(
        OfflineWaitingReason.fromNativeCode(2),
        equals(OfflineWaitingReason.offlineMode),
      );
      expect(
        OfflineWaitingReason.fromNativeCode(3),
        equals(OfflineWaitingReason.noConnection),
      );
      expect(
        OfflineWaitingReason.fromNativeCode(4),
        equals(OfflineWaitingReason.syncNotAllowed),
      );
      expect(
        () => OfflineWaitingReason.fromNativeCode(9),
        throwsA(isA<FormatException>()),
      );

      expect(
        OfflineErrorCode.fromNativeCode(8),
        equals(OfflineErrorCode.diskFull),
      );
      expect(
        OfflineErrorCode.fromNativeCode(14),
        equals(OfflineErrorCode.expired),
      );
      expect(
        OfflineErrorCode.fromNativeCode(19),
        equals(OfflineErrorCode.tooManyTracks),
      );
      expect(
        OfflineErrorCode.fromNativeCode(23),
        equals(OfflineErrorCode.notAllowed),
      );
      expect(
        OfflineErrorCode.fromNativeCode(36),
        equals(OfflineErrorCode.connectionDisabled),
      );
      expect(
        OfflineErrorCode.fromNativeCode(7028),
        equals(OfflineErrorCode.deviceLimitReached),
      );
      expect(
        OfflineErrorCode.fromNativeCode(-1),
        equals(OfflineErrorCode.generic),
      );
      expect(
        () => OfflineErrorCode.fromNativeCode(42),
        throwsA(isA<FormatException>()),
      );
    });

    test('OfflineItemState and OfflineContextState structural equality and exhaustive switch work', () {
      const states = <OfflineItemState>[
        OfflineItemNotDownloaded(),
        OfflineItemWaiting(OfflineWaitingReason.noConnection, 20),
        OfflineItemDownloading(55),
        OfflineItemDownloaded(4096000, StreamQualityTier.veryHigh),
        OfflineItemWaitingForRedownload(10),
        OfflineItemExpired(),
        OfflineItemLimitExceeded(),
        OfflineItemError(OfflineErrorCode.diskFull),
      ];
      final codes = states.map((s) {
        return switch (s) {
          OfflineItemNotDownloaded() => 0,
          OfflineItemError() => 1,
          OfflineItemExpired() => 2,
          OfflineItemDownloaded() => 3,
          OfflineItemWaitingForRedownload() => 4,
          OfflineItemDownloading() => 5,
          OfflineItemWaiting() => 6,
          OfflineItemLimitExceeded() => 7,
        };
      }).toList();
      expect(codes, equals(<int>[0, 6, 5, 3, 4, 2, 7, 1]));

      const ctxStates = <OfflineContextState>[
        OfflineContextNotDownloaded(),
        OfflineContextError(OfflineErrorCode.connectionDisabled),
        OfflineContextRequested(),
        OfflineContextDownloaded(12, 50000000),
        OfflineContextDownloading(
          OfflineProgress(
            percentComplete: 50.0,
            downloadedTracks: 6,
            totalTracks: 12,
            downloadedBytes: 25000000,
            totalBytes: 50000000,
          ),
        ),
        OfflineContextWaiting(OfflineWaitingReason.syncNotAllowed, 25.0),
      ];
      expect(
        ctxStates.map((c) => c.nativeCode).toList(),
        equals(<int>[0, 1, 2, 3, 4, 5]),
      );

      final snap = OfflineAvailabilitySnapshot(
        activeUserId: 'u1',
        contexts: UnmodifiableMapView<String, OfflineContextState>(const {}),
        items: UnmodifiableMapView<String, OfflineItemState>(const {}),
        playabilities: UnmodifiableMapView<String, OfflinePlayability>(const {}),
        totalProgress: OfflineTotalProgress.idle,
        storageStats: const NativeStorageStats(
          volatileBytes: 100,
          lockedBytes: 200,
          freeBytes: 300,
        ),
      );
      expect(snap.storageStats.totalCacheBytes, equals(300));
      expect(snap.playabilityFor('missing'), equals(OfflinePlayability.unavailable));
      expect(snap.itemStateFor('missing'), equals(const OfflineItemNotDownloaded()));
      expect(
        snap.contextStateFor('missing'),
        equals(const OfflineContextNotDownloaded()),
      );
    });
  });

  group('OfflineNativeEventDto strict parser', () {
    test('parses valid snapshot, item, context, total, storage, and preflight JSON', () {
      const snapshotJson = '''
      {
        "type": "snapshot",
        "userId": "user_alice",
        "contexts": [
          {
            "contextUri": "spotify:playlist:p1",
            "state": 4,
            "percent": 50,
            "downloadedTracks": 1,
            "totalTracks": 2,
            "downloadedBytes": 2048,
            "totalBytes": 4096,
            "waitingReason": 0,
            "errorCode": 0
          },
          {
            "contextUri": "spotify:playlist:p2",
            "state": 5,
            "percent": 25.5,
            "downloadedTracks": 1,
            "totalTracks": 4,
            "downloadedBytes": 1024,
            "totalBytes": 4096,
            "waitingReason": 4,
            "errorCode": 0
          }
        ],
        "items": [
          {
            "trackUri": "spotify:track:t1",
            "state": 3,
            "progress": 100,
            "sizeBytes": 2048,
            "tier": 3,
            "playability": 2,
            "errorCode": 0
          },
          {
            "trackUri": "spotify:track:t2",
            "state": 1,
            "progress": 0,
            "sizeBytes": 0,
            "tier": 0,
            "playability": 0,
            "errorCode": 8
          }
        ],
        "total": {
          "downloading": true,
          "percent": 50.0,
          "downloadedTracks": 1,
          "totalTracks": 2,
          "downloadedBytes": 2048,
          "totalBytes": 4096
        },
        "storage": {
          "volatileBytes": 512,
          "lockedBytes": 2048,
          "freeBytes": 1000000
        }
      }
      ''';

      final parsed = OfflineNativeEventDto.parseEventJson(snapshotJson);
      expect(parsed, isA<OfflineSnapshotEventDto>());
      final snap = (parsed as OfflineSnapshotEventDto).toSnapshot();
      expect(snap.activeUserId, equals('user_alice'));
      expect(
        snap.contextStateFor('spotify:playlist:p1'),
        equals(
          const OfflineContextDownloading(
            OfflineProgress(
              percentComplete: 50.0,
              downloadedTracks: 1,
              totalTracks: 2,
              downloadedBytes: 2048,
              totalBytes: 4096,
            ),
          ),
        ),
      );
      expect(
        snap.contextStateFor('spotify:playlist:p2'),
        equals(
          const OfflineContextWaiting(
            OfflineWaitingReason.syncNotAllowed,
            25.5,
          ),
        ),
      );
      expect(
        snap.itemStateFor('spotify:track:t1'),
        equals(const OfflineItemDownloaded(2048, StreamQualityTier.high)),
      );
      expect(
        snap.playabilityFor('spotify:track:t1'),
        equals(OfflinePlayability.downloaded),
      );
      expect(
        snap.itemStateFor('spotify:track:t2'),
        equals(const OfflineItemError(OfflineErrorCode.diskFull)),
      );
      expect(snap.totalProgress.downloading, isTrue);
      expect(snap.storageStats.lockedBytes, equals(2048));

      final itemDelta = OfflineNativeEventDto.parseEventJson(
        '{"type":"item","trackUri":"spotify:track:t3","state":5,"progress":67,"sizeBytes":100,"tier":4,"playability":0,"errorCode":0}',
      ) as OfflineItemDeltaEventDto;
      expect(itemDelta.state, equals(const OfflineItemDownloading(67)));

      final contextDelta = OfflineNativeEventDto.parseEventJson(
        '{"type":"context","contextUri":"spotify:playlist:p3","state":3,"percent":100,"downloadedTracks":5,"totalTracks":5,"downloadedBytes":5000,"totalBytes":5000,"waitingReason":0,"errorCode":0}',
      ) as OfflineContextDeltaEventDto;
      expect(contextDelta.state, equals(const OfflineContextDownloaded(5, 5000)));

      final totalDelta = OfflineNativeEventDto.parseEventJson(
        '{"type":"total","downloading":false,"percent":100,"downloadedTracks":5,"totalTracks":5,"downloadedBytes":5000,"totalBytes":5000}',
      ) as OfflineTotalDeltaEventDto;
      expect(totalDelta.totalProgress.downloadedTracks, equals(5));

      final storageDelta = OfflineNativeEventDto.parseEventJson(
        '{"type":"storage","volatileBytes":0,"lockedBytes":5000,"freeBytes":90000}',
      ) as OfflineStorageDeltaEventDto;
      expect(storageDelta.storageStats.lockedBytes, equals(5000));

      final preflight = OfflineNativeEventDto.parsePreflightJson(
        '{"hasSufficientStorage":false,"totalDownloadBytes":12000000,"totalTracks":8,"downloadsInProgress":true}',
      );
      expect(preflight.hasSufficientStorage, isFalse);
      expect(preflight.totalDownloadBytes, equals(12000000));
      expect(preflight.totalTracks, equals(8));
      expect(preflight.downloadsInProgress, isTrue);
    });

    test('fails fast with FormatException on missing fields, bad types, negative values, or unknown codes', () {
      const malformedPayloads = <String>[
        '',
        '{not json',
        '[]',
        '{"type":"unknown"}',
        // Missing trackUri
        '{"type":"item","state":3,"progress":100,"sizeBytes":100,"tier":3,"playability":2,"errorCode":0}',
        // Empty trackUri
        '{"type":"item","trackUri":"   ","state":3,"progress":100,"sizeBytes":100,"tier":3,"playability":2,"errorCode":0}',
        // Out of range progress
        '{"type":"item","trackUri":"spotify:track:t1","state":5,"progress":101,"sizeBytes":100,"tier":3,"playability":0,"errorCode":0}',
        // Negative sizeBytes
        '{"type":"item","trackUri":"spotify:track:t1","state":3,"progress":100,"sizeBytes":-1,"tier":3,"playability":2,"errorCode":0}',
        // Unknown state code
        '{"type":"item","trackUri":"spotify:track:t1","state":99,"progress":0,"sizeBytes":0,"tier":0,"playability":0,"errorCode":0}',
        // Unknown playability code
        '{"type":"item","trackUri":"spotify:track:t1","state":0,"progress":0,"sizeBytes":0,"tier":0,"playability":9,"errorCode":0}',
        // Unknown tier code
        '{"type":"item","trackUri":"spotify:track:t1","state":3,"progress":100,"sizeBytes":100,"tier":9,"playability":2,"errorCode":0}',
        // Wrong type for percent
        '{"type":"context","contextUri":"spotify:playlist:p1","state":4,"percent":"50","downloadedTracks":1,"totalTracks":2,"downloadedBytes":1,"totalBytes":2,"waitingReason":0,"errorCode":0}',
        // Missing field in storage
        '{"type":"storage","volatileBytes":10,"lockedBytes":20}',
      ];

      for (final payload in malformedPayloads) {
        expect(
          () => OfflineNativeEventDto.parseEventJson(payload),
          throwsA(isA<FormatException>()),
          reason: 'Expected FormatException for payload: $payload',
        );
      }

      expect(
        () => OfflineNativeEventDto.parsePreflightJson(
          '{"hasSufficientStorage":true,"totalDownloadBytes":-5,"totalTracks":1,"downloadsInProgress":false}',
        ),
        throwsA(isA<FormatException>()),
      );
    });
  });
}
