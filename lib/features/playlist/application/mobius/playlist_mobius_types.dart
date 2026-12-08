library;

import 'package:flutter/foundation.dart';
import 'package:musify_mu/core/offline/domain/entities/offline_states.dart';
import 'package:musify_mu/features/player/application/queue/mobius/mobius_types.dart';
import 'package:musify_mu/features/player/domain/commands/options/logging_params.dart';
import '../../domain/models/playlist_entity.dart';
import '../../domain/models/playlist_item.dart';
import '../../domain/models/playlist_screen_state.dart';
import '../../domain/models/sort_order.dart';
import '../../presentation/extensions/track_item_metadata_presentation.dart';

/// Sealed hierarchy of all user intents, system notifications, and player sync events.
@immutable
sealed class PlaylistEvent {
  const PlaylistEvent();
}

final class PlaylistLoadedEvent extends PlaylistEvent {
  final PlaylistEntity playlist;
  const PlaylistLoadedEvent(this.playlist);
}

final class PlaylistErrorEvent extends PlaylistEvent {
  final String message;
  const PlaylistErrorEvent(this.message);
}

final class PlaylistRetryTappedEvent extends PlaylistEvent {
  const PlaylistRetryTappedEvent();
}

final class PlaylistPlayTappedEvent extends PlaylistEvent {
  final String? trackUri;
  final LoggingParams? loggingParams;
  const PlaylistPlayTappedEvent({this.trackUri, this.loggingParams});
}

final class PlaylistShuffleTappedEvent extends PlaylistEvent {
  const PlaylistShuffleTappedEvent();
}

final class PlaylistFollowTappedEvent extends PlaylistEvent {
  const PlaylistFollowTappedEvent();
}

final class PlaylistDownloadTappedEvent extends PlaylistEvent {
  const PlaylistDownloadTappedEvent();
}

final class PlaylistSortChangedEvent extends PlaylistEvent {
  final ProvidedSortOrder sortOrder;
  const PlaylistSortChangedEvent(this.sortOrder);
}

final class PlaylistSearchChangedEvent extends PlaylistEvent {
  final String query;
  const PlaylistSearchChangedEvent(this.query);
}

final class PlaylistHeaderOffsetChangedEvent extends PlaylistEvent {
  final double alpha;
  const PlaylistHeaderOffsetChangedEvent(this.alpha);
}

final class PlaylistTrackPlaybackStateChangedEvent extends PlaylistEvent {
  final String? activeTrackUri;
  final bool isPlaying;
  final bool isShuffleEnabled;

  const PlaylistTrackPlaybackStateChangedEvent({
    this.activeTrackUri,
    this.isPlaying = false,
    this.isShuffleEnabled = false,
  });
}

final class PlaylistAddTracksEvent extends PlaylistEvent {
  final List<String> trackUris;
  const PlaylistAddTracksEvent(this.trackUris);
}

final class PlaylistRemoveTrackEvent extends PlaylistEvent {
  final String trackUri;
  const PlaylistRemoveTrackEvent(this.trackUri);
}

final class PlaylistSwipeToQueueEvent extends PlaylistEvent {
  final PlaylistItem item;
  final LoggingParams? loggingParams;
  const PlaylistSwipeToQueueEvent(this.item, {this.loggingParams});
}

/// Sealed hierarchy of all side effects triggered by Mobius state transitions.
@immutable
sealed class PlaylistEffect {
  const PlaylistEffect();
}

final class SubscribePlaylistEffect extends PlaylistEffect {
  final String playlistUri;
  final ProvidedSortOrder sortOrder;
  const SubscribePlaylistEffect(this.playlistUri, this.sortOrder);
}

final class PlayContextEffect extends PlaylistEffect {
  final String playlistUri;
  final String? trackUri;
  final bool shuffle;
  final LoggingParams? loggingParams;
  const PlayContextEffect(
    this.playlistUri, {
    this.trackUri,
    this.shuffle = false,
    this.loggingParams,
  });
}

final class PausePlaybackEffect extends PlaylistEffect {
  const PausePlaybackEffect();
}

final class ToggleShuffleEffect extends PlaylistEffect {
  final bool enable;
  const ToggleShuffleEffect(this.enable);
}

final class ToggleFollowEffect extends PlaylistEffect {
  final String playlistUri;
  final bool follow;
  const ToggleFollowEffect(this.playlistUri, this.follow);
}

final class ToggleDownloadEffect extends PlaylistEffect {
  final String playlistUri;
  final bool download;
  final List<String> trackUris;
  const ToggleDownloadEffect(
    this.playlistUri,
    this.download, {
    this.trackUris = const <String>[],
  });
}

final class ModifyTracksEffect extends PlaylistEffect {
  final String playlistUri;
  final List<String> addUris;
  final List<String> removeUris;
  const ModifyTracksEffect(
    this.playlistUri, {
    this.addUris = const [],
    this.removeUris = const [],
  });
}

final class AddToQueueEffect extends PlaylistEffect {
  final PlaylistItem item;
  final LoggingParams? loggingParams;
  const AddToQueueEffect(this.item, {this.loggingParams});
}

/// Pure state transition function: `(Model, Event) -> Next<Model, Effect>`.
Next<PlaylistScreenState, PlaylistEffect> playlistMobiusUpdate(
  PlaylistScreenState state,
  PlaylistEvent event,
) {
  switch (event) {
    case PlaylistLoadedEvent(:final playlist):
      final currentQuery = state is PlaylistLoadedState ? state.searchQuery : '';
      final items = _filterItems(playlist.items, currentQuery);
      final currentSort = state is PlaylistLoadedState ? state.sortOrder : playlist.sortOrder;
      final currentAlpha = state is PlaylistLoadedState ? state.headerAlpha : 0.0;
      final activeTrack = switch (state) {
        PlaylistLoadedState(:final activeTrackUri) => activeTrackUri,
        PlaylistLoadingState(:final activeTrackUri) => activeTrackUri,
        _ => null,
      };
      final isPlaying = switch (state) {
        PlaylistLoadedState(:final isPlaying) => isPlaying,
        PlaylistLoadingState(:final isPlaying) => isPlaying,
        _ => false,
      };
      final isShuffle = switch (state) {
        PlaylistLoadedState(:final isShuffleEnabled) => isShuffleEnabled,
        PlaylistLoadingState(:final isShuffleEnabled) => isShuffleEnabled,
        _ => false,
      };

      return Next.next(
        PlaylistLoadedState(
          playlist: playlist,
          displayItems: items,
          sortOrder: currentSort,
          searchQuery: currentQuery,
          headerAlpha: currentAlpha,
          activeTrackUri: activeTrack,
          isPlaying: isPlaying,
          isShuffleEnabled: isShuffle,
        ),
      );

    case PlaylistErrorEvent(:final message):
      final uri = switch (state) {
        PlaylistLoadingState(:final playlistUri) => playlistUri,
        PlaylistLoadedState(:final playlist) => playlist.uri,
        PlaylistErrorState(:final playlistUri) => playlistUri,
      };
      return Next.next(PlaylistErrorState(playlistUri: uri, message: message));

    case PlaylistRetryTappedEvent():
      final uri = switch (state) {
        PlaylistLoadingState(:final playlistUri) => playlistUri,
        PlaylistLoadedState(:final playlist) => playlist.uri,
        PlaylistErrorState(:final playlistUri) => playlistUri,
      };
      return Next.next(
        PlaylistLoadingState(playlistUri: uri),
        {SubscribePlaylistEffect(uri, ProvidedSortOrder.custom)},
      );

    case PlaylistPlayTappedEvent(:final trackUri, :final loggingParams):
      if (state is PlaylistLoadedState) {
        if (trackUri == null && state.isPlaying) {
          return Next.next(
            state.copyWith(isPlaying: false),
            {const PausePlaybackEffect()},
          );
        }
        final targetTrack = switch (trackUri) {
          final uri? => uri,
          null => switch (state.activeTrackUri) {
              final active? => active,
              null => state.displayItems.isNotEmpty ? state.displayItems.first.uri : null,
            },
        };
        return Next.next(
          state.copyWith(
            activeTrackUri: targetTrack,
            isPlaying: true,
          ),
          {
            PlayContextEffect(
              state.playlist.uri,
              trackUri: trackUri,
              shuffle: state.isShuffleEnabled,
              loggingParams: loggingParams,
            ),
          },
        );
      }
      return Next.noChange();

    case PlaylistShuffleTappedEvent():
      if (state is PlaylistLoadedState) {
        final nextShuffle = !state.isShuffleEnabled;
        return Next.next(
          state.copyWith(isShuffleEnabled: nextShuffle),
          {ToggleShuffleEffect(nextShuffle)},
        );
      }
      return Next.noChange();

    case PlaylistFollowTappedEvent():
      if (state is PlaylistLoadedState) {
        final nextFollow = !state.playlist.isFollowed;
        final updatedMeta = state.playlist.metadata.copyWith(isFollowed: nextFollow);
        final updatedPlaylist = state.playlist.copyWith(metadata: updatedMeta);
        return Next.next(
          state.copyWith(playlist: updatedPlaylist),
          {ToggleFollowEffect(state.playlist.uri, nextFollow)},
        );
      }
      return Next.noChange();

    case PlaylistDownloadTappedEvent():
      if (state is PlaylistLoadedState) {
        final ctxState = state.playlist.offlineContextState;
        final isCurrentlyActive = state.playlist.isDownloaded ||
            ctxState is OfflineContextRequested ||
            ctxState is OfflineContextWaiting ||
            ctxState is OfflineContextDownloading ||
            ctxState is OfflineContextDownloaded;
        final nextDownload = !isCurrentlyActive;
        return Next.dispatch({
          ToggleDownloadEffect(
            state.playlist.uri,
            nextDownload,
            trackUris: state.playlist.items
                .map((item) => item.uri)
                .toList(growable: false),
          ),
        });
      }
      return Next.noChange();

    case PlaylistSortChangedEvent(:final sortOrder):
      if (state is PlaylistLoadedState) {
        return Next.next(
          state.copyWith(sortOrder: sortOrder),
          {SubscribePlaylistEffect(state.playlist.uri, sortOrder)},
        );
      }
      return Next.noChange();

    case PlaylistSearchChangedEvent(:final query):
      if (state is PlaylistLoadedState) {
        final filtered = _filterItems(state.playlist.items, query);
        return Next.next(
          state.copyWith(searchQuery: query, displayItems: filtered),
        );
      }
      return Next.noChange();

    case PlaylistHeaderOffsetChangedEvent(:final alpha):
      if (state is PlaylistLoadedState) {
        return Next.next(state.copyWith(headerAlpha: alpha));
      }
      return Next.noChange();

    case PlaylistTrackPlaybackStateChangedEvent(
        :final activeTrackUri,
        :final isPlaying,
        :final isShuffleEnabled,
      ):
      if (state is PlaylistLoadedState) {
        return Next.next(
          state.copyWith(
            activeTrackUri: activeTrackUri,
            isPlaying: isPlaying,
            isShuffleEnabled: isShuffleEnabled,
          ),
        );
      } else if (state is PlaylistLoadingState) {
        return Next.next(
          state.copyWith(
            activeTrackUri: activeTrackUri,
            isPlaying: isPlaying,
            isShuffleEnabled: isShuffleEnabled,
          ),
        );
      }
      return Next.noChange();

    case PlaylistAddTracksEvent(:final trackUris):
      if (state is PlaylistLoadedState) {
        return Next.dispatch({
          ModifyTracksEffect(state.playlist.uri, addUris: trackUris),
        });
      }
      return Next.noChange();

    case PlaylistRemoveTrackEvent(:final trackUri):
      if (state is PlaylistLoadedState) {
        return Next.dispatch({
          ModifyTracksEffect(state.playlist.uri, removeUris: [trackUri]),
        });
      }
      return Next.noChange();

    case PlaylistSwipeToQueueEvent(:final item, :final loggingParams):
      return Next.dispatch({
        AddToQueueEffect(item, loggingParams: loggingParams),
      });
  }
}

List<PlaylistItem> _filterItems(List<PlaylistItem> items, String query) {
  if (query.isEmpty) return items;
  final lower = query.toLowerCase();
  return items.where((item) {
    return item.title.toLowerCase().contains(lower) ||
        item.subtitle.toLowerCase().contains(lower) ||
        item.albumName.toLowerCase().contains(lower);
  }).toList();
}
