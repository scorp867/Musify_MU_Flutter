import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:musify_mu/core/offline/domain/services/offline_download_manager.dart';
import 'package:musify_mu/features/player/data/esperanto/context_player_control_client.dart';
import 'package:musify_mu/features/player/data/esperanto/context_player_options_client.dart';
import 'package:musify_mu/features/playlist/application/mobius/playlist_effect_handler.dart';
import 'package:musify_mu/features/playlist/application/mobius/playlist_mobius_types.dart';
import 'package:musify_mu/features/playlist/domain/models/playlist_entity.dart';
import 'package:musify_mu/features/playlist/domain/models/playlist_item.dart';
import 'package:musify_mu/features/playlist/domain/models/playlist_metadata.dart';
import 'package:musify_mu/features/playlist/domain/models/playlist_screen_state.dart';
import 'package:musify_mu/features/playlist/domain/models/sort_order.dart';
import 'package:musify_mu/features/playlist/domain/models/track_item_metadata.dart';
import 'package:musify_mu/features/playlist/domain/repositories/playlist_repository.dart';

final class _FakePlaylistRepo extends Fake implements PlaylistRepository {
  late PlaylistEntity nextPlaylist;

  @override
  Future<PlaylistEntity> getPlaylist(
    String playlistUri, {
    ProvidedSortOrder sortOrder = ProvidedSortOrder.custom,
  }) async =>
      nextPlaylist;
}

final class _FakeOptionsClient extends Fake
    implements ContextPlayerOptionsClient {}

final class _FakeControlClient extends Fake
    implements ContextPlayerControlClient {}

final class _FakeDownloadManager extends Fake implements OfflineDownloadManager {
  final List<(String contextUri, List<String> trackUris)> downloads =
      <(String, List<String>)>[];
  final List<String> removals = <String>[];
  Completer<void>? pendingDownload;

  @override
  Future<Result<void, OfflineErrorCode>> downloadContext(
    String contextUri, {
    required List<String> trackUris,
  }) async {
    downloads.add((contextUri, List<String>.unmodifiable(trackUris)));
    if (pendingDownload case final completer?) {
      await completer.future;
    }
    return const Result<void, OfflineErrorCode>.success(null);
  }

  @override
  Future<Result<void, OfflineErrorCode>> removeContextDownload(
    String contextUri,
  ) async {
    removals.add(contextUri);
    return const Result<void, OfflineErrorCode>.success(null);
  }
}

void main() {
  group('Playlist Offline Download Mobius Wiring', () {
    const playlistUri = 'spotify:playlist:offline_mix';
    final playlist = PlaylistEntity(
      metadata: const PlaylistMetadata(uri: playlistUri, name: 'Offline Mix'),
      items: const <PlaylistItem>[
        PlaylistItem(
          uri: 'spotify:track:t1',
          uid: 'u1',
          rowPosition: 0,
          trackMetadata: TrackItemMetadata(
            title: 'Alpha',
            uri: 'spotify:track:t1',
          ),
        ),
        PlaylistItem(
          uri: 'spotify:track:t2',
          uid: 'u2',
          rowPosition: 1,
          trackMetadata: TrackItemMetadata(
            title: 'Beta',
            uri: 'spotify:track:t2',
          ),
        ),
      ],
      isLoaded: true,
    );

    test('PlaylistDownloadTappedEvent never fakes optimistic isDownloaded and dispatches ToggleDownloadEffect with trackUris', () {
      final loaded = PlaylistLoadedState(
        playlist: playlist,
        displayItems: playlist.items,
        sortOrder: ProvidedSortOrder.custom,
      );

      final next = playlistMobiusUpdate(
        loaded,
        const PlaylistDownloadTappedEvent(),
      );

      expect(next.hasModel, isFalse);
      expect(next.effects, hasLength(1));
      final effect = next.effects.single as ToggleDownloadEffect;
      expect(effect.playlistUri, equals(playlistUri));
      expect(effect.download, isTrue);
      expect(
        effect.trackUris,
        equals(<String>['spotify:track:t1', 'spotify:track:t2']),
      );

      // When actively downloading or downloaded, tapping download requests removal.
      final downloadingLoaded = loaded.copyWith(
        playlist: playlist.copyWith(
          offlineContextState: const OfflineContextDownloading(
            OfflineProgress(
              percentComplete: 50.0,
              downloadedTracks: 1,
              totalTracks: 2,
              downloadedBytes: 100,
              totalBytes: 200,
            ),
          ),
        ),
      );
      final removeNext = playlistMobiusUpdate(
        downloadingLoaded,
        const PlaylistDownloadTappedEvent(),
      );
      final removeEffect = removeNext.effects.single as ToggleDownloadEffect;
      expect(removeEffect.download, isFalse);
    });

    test('PlaylistLoadedEvent preserves active searchQuery during live offline updates', () {
      final loaded = PlaylistLoadedState(
        playlist: playlist,
        displayItems: <PlaylistItem>[playlist.items.first],
        searchQuery: 'alpha',
        sortOrder: ProvidedSortOrder.custom,
      );

      final next = playlistMobiusUpdate(
        loaded,
        PlaylistLoadedEvent(playlist.copyWith(isDownloaded: true)),
      );
      final model = next.model as PlaylistLoadedState;
      expect(model.searchQuery, equals('alpha'));
      expect(model.displayItems, hasLength(1));
      expect(model.displayItems.single.uri, equals('spotify:track:t1'));
    });

    test('PlaylistMobiusEffectHandler serializes ToggleDownloadEffect to OfflineDownloadManager', () async {
      final repo = _FakePlaylistRepo()..nextPlaylist = playlist;
      final downloadManager = _FakeDownloadManager();
      final blocker = Completer<void>();
      downloadManager.pendingDownload = blocker;

      final handler = PlaylistMobiusEffectHandler(
        repository: repo,
        optionsClient: _FakeOptionsClient(),
        controlClient: _FakeControlClient(),
        downloadManager: downloadManager,
      );

      final firstFuture = handler.handleEffect(
        const ToggleDownloadEffect(
          playlistUri,
          true,
          trackUris: <String>['spotify:track:t1', 'spotify:track:t2'],
        ),
      );
      final secondFuture = handler.handleEffect(
        const ToggleDownloadEffect(playlistUri, false),
      );

      await pumpEventQueue();
      expect(downloadManager.downloads, hasLength(1));
      // Serialized: removal waits until downloadContext completes.
      expect(downloadManager.removals, isEmpty);

      blocker.complete();
      await Future.wait(<Future<PlaylistEvent?>>[firstFuture, secondFuture]);
      expect(downloadManager.removals, equals(<String>[playlistUri]));
    });
  });
}
