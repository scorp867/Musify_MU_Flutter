import 'dart:async';
import 'dart:developer' as dev;

import 'package:musify_mu/core/offline/domain/services/offline_download_manager.dart';
import 'package:musify_mu/features/player/application/queue/mobius/mobius_types.dart';
import 'package:musify_mu/features/player/data/esperanto/context_player_control_client.dart';
import 'package:musify_mu/features/player/data/esperanto/context_player_options_client.dart';
import 'package:musify_mu/features/player/domain/commands/pause_command.dart';
import 'package:musify_mu/features/player/domain/commands/play_as_next_in_queue_command.dart';
import 'package:musify_mu/features/player/domain/commands/set_shuffling_context_command.dart';
import 'package:musify_mu/features/player/domain/models/context_track.dart';
import 'package:musify_mu/features/playlist/data/repositories/playlist_repository_impl.dart';
import 'package:musify_mu/features/playlist/domain/repositories/playlist_repository.dart';
import 'package:musify_mu/features/playlist/presentation/extensions/track_item_metadata_presentation.dart';
import 'playlist_mobius_types.dart';

/// Mobius effect handler coordinating side-effects for the Playlist state loop.
class PlaylistMobiusEffectHandler
    implements MobiusEffectHandler<PlaylistEffect, PlaylistEvent> {
  final PlaylistRepository _repository;
  final ContextPlayerOptionsClient _optionsClient;
  final ContextPlayerControlClient _controlClient;
  final OfflineDownloadManager? _downloadManager;
  Future<void> _downloadTail = Future<void>.value();

  PlaylistMobiusEffectHandler({
    required PlaylistRepository repository,
    required ContextPlayerOptionsClient optionsClient,
    required ContextPlayerControlClient controlClient,
    OfflineDownloadManager? downloadManager,
  })  : _repository = repository,
        _optionsClient = optionsClient,
        _controlClient = controlClient,
        _downloadManager = downloadManager;

  @override
  Future<PlaylistEvent?> handleEffect(PlaylistEffect effect) async {
    try {
      switch (effect) {
        case SubscribePlaylistEffect(:final playlistUri, :final sortOrder):
          final playlist = await _repository.getPlaylist(
            playlistUri,
            sortOrder: sortOrder,
          );
          return PlaylistLoadedEvent(playlist);

        case PlayContextEffect(
            :final playlistUri,
            :final trackUri,
            :final shuffle,
            :final loggingParams,
          ):
          await _repository.playPlaylist(
            playlistUri: playlistUri,
            skipToUri: trackUri,
            shuffle: shuffle,
            loggingParams: loggingParams,
          );
          return null;

        case PausePlaybackEffect():
          await _controlClient.pause(PauseCommand.create());
          return null;

        case ToggleShuffleEffect(:final enable):
          await _optionsClient.setShufflingContext(
            SetShufflingContextCommand(value: enable),
          );
          return null;

        case ToggleFollowEffect(:final playlistUri, :final follow):
          await _repository.setFollowed(
            playlistUri: playlistUri,
            follow: follow,
          );
          return null;

        case ToggleDownloadEffect():
          return await _enqueueToggleDownload(effect);

        case ModifyTracksEffect(
            :final playlistUri,
            :final addUris,
            :final removeUris,
          ):
          await _repository.modifyPlaylist(
            playlistUri: playlistUri,
            addUris: addUris,
            removeUris: removeUris,
          );
          final updated = await _repository.getPlaylist(playlistUri);
          return PlaylistLoadedEvent(updated);

        case AddToQueueEffect(:final item, :final loggingParams):
          final track = ContextTrack.builder(item.uri)
              .uid(item.uid.isNotEmpty ? item.uid : item.uri)
              .metadata({
                ContextTrackMetadata.keyTitle: item.title,
                ContextTrackMetadata.keyArtistName: item.subtitle,
                ContextTrackMetadata.keyAlbumTitle: item.albumName,
                if (item.imageXlargeUrl.isNotEmpty)
                  ContextTrackMetadata.keyImageXlargeUrl: item.imageXlargeUrl,
                if (item.imageLargeUrl.isNotEmpty)
                  ContextTrackMetadata.keyImageLargeUrl: item.imageLargeUrl,
                if (item.imageUrl.isNotEmpty)
                  ContextTrackMetadata.keyImageUrl: item.imageUrl,
                if (item.imageSmallUrl.isNotEmpty)
                  ContextTrackMetadata.keyImageSmallUrl: item.imageSmallUrl,
                if (item.durationMs > 0)
                  ContextTrackMetadata.keyDuration: item.durationMs.toString(),
                ContextTrackMetadata.keyIsExplicit:
                    item.isExplicit ? 'true' : 'false',
                ContextTrackMetadata.keyEntityUri: item.uri,
                ContextTrackMetadata.keyIsQueued: 'true',
              })
              .build();
          final builder = PlayAsNextInQueueCommand.builder([track]);
          if (loggingParams case final validLog?) {
            builder.loggingParams(validLog);
          }
          await _controlClient.playAsNextInQueue(builder.build());
          return null;
      }
    } catch (e) {
      return PlaylistErrorEvent(e.toString());
    }
  }

  Future<PlaylistEvent?> _enqueueToggleDownload(ToggleDownloadEffect effect) {
    final previous = _downloadTail;
    final tailCompleter = Completer<void>();
    final resultCompleter = Completer<PlaylistEvent?>();
    _downloadTail = tailCompleter.future;

    () async {
      await previous;
      try {
        await _executeToggleDownload(effect);
        if (!resultCompleter.isCompleted) {
          resultCompleter.complete(null);
        }
      } catch (error, stackTrace) {
        dev.log(
          'PlaylistMobiusEffectHandler: ToggleDownloadEffect failed for ${effect.playlistUri}: $error',
          name: 'PlaylistMobiusEffectHandler',
          error: error,
          stackTrace: stackTrace,
        );
        if (!resultCompleter.isCompleted) {
          resultCompleter.complete(null);
        }
      }
    }()
        .whenComplete(() {
      if (!tailCompleter.isCompleted) {
        tailCompleter.complete();
      }
    });

    return resultCompleter.future;
  }

  Future<void> _executeToggleDownload(ToggleDownloadEffect effect) async {
    final repo = _repository;
    final manager = _downloadManager;

    if (!effect.download) {
      if (manager != null) {
        await manager.removeContextDownload(effect.playlistUri);
      } else if (repo is PlaylistRepositoryImpl) {
        await repo.setDownloaded(
          playlistUri: effect.playlistUri,
          download: false,
        );
      }
      return;
    }

    if (repo is PlaylistRepositoryImpl) {
      if (manager != null) {
        final persistedUris = await repo.ensurePlaylistCachedForOffline(
          effect.playlistUri,
        );
        final effectiveUris =
            effect.trackUris.isNotEmpty ? effect.trackUris : persistedUris;
        final result = await manager.downloadContext(
          effect.playlistUri,
          trackUris: effectiveUris,
        );
        if (result is ResultFailure<void, OfflineErrorCode>) {
          dev.log(
            'PlaylistMobiusEffectHandler: downloadContext(${effect.playlistUri}) failed: ${result.error.name}',
            name: 'PlaylistMobiusEffectHandler',
          );
        }
      } else {
        await repo.setDownloaded(
          playlistUri: effect.playlistUri,
          download: true,
          trackUris: effect.trackUris,
        );
      }
      return;
    }

    if (manager != null) {
      final List<String> effectiveUris;
      if (effect.trackUris.isNotEmpty) {
        effectiveUris = effect.trackUris;
      } else {
        final playlist = await repo.getPlaylist(effect.playlistUri);
        effectiveUris =
            playlist.items.map((i) => i.uri).toList(growable: false);
      }
      final result = await manager.downloadContext(
        effect.playlistUri,
        trackUris: effectiveUris,
      );
      if (result is ResultFailure<void, OfflineErrorCode>) {
        dev.log(
          'PlaylistMobiusEffectHandler: downloadContext(${effect.playlistUri}) failed: ${result.error.name}',
          name: 'PlaylistMobiusEffectHandler',
        );
      }
    }
  }
}
