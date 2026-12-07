import '../../../data/queue/context_track_extensions.dart';
import '../../../data/queue/queue_key_resolver.dart';
import '../../../data/queue/queue_track_filter.dart';
import '../../../domain/models/context_track.dart';
import '../../../domain/models/player_queue.dart';
import '../../../domain/policies/spotify_track_eligibility_policy.dart';
import 'queue_model.dart';

final class _IndexedQueueEntry {
  final int rawIndex;
  final ContextTrack track;

  const _IndexedQueueEntry({
    required this.rawIndex,
    required this.track,
  });
}

/// Pure deterministic queue mutation and model projection helper shared across
/// `queueMobiusUpdate` and `QueueMobiusEffectHandler`.
abstract final class QueueMutationProjector {
  /// Projects an authoritative or optimistic [PlayerQueue] onto [baseModel].
  static QueueModel projectQueueToModel(
    QueueModel baseModel,
    PlayerQueue queue, {
    Set<String>? pendingRemovalKeysOverride,
    bool updateCurrentTrackFromQueue = false,
    String? errorMessage,
    bool clearErrorMessage = false,
  }) {
    final filtered = QueueTrackFilter.partitionAndFilter(queue.nextTracks);
    final userQueue = filtered.userQueue;
    final contextTracks = filtered.contextTracks;

    final activeKeys = <String>{};
    for (final t in userQueue) {
      activeKeys.add(QueueKeyResolver.resolveKey(t));
    }
    for (final t in contextTracks) {
      activeKeys.add(QueueKeyResolver.resolveKey(t));
    }

    final candidatePending = switch (pendingRemovalKeysOverride) {
      final overrideKeys? => overrideKeys,
      null => baseModel.pendingRemovalKeys,
    };
    final updatedPending = <String>{};
    for (final k in candidatePending) {
      if (activeKeys.contains(k)) {
        updatedPending.add(k);
      }
    }

    final ContextTrack? nextTrack;
    if (userQueue.isNotEmpty) {
      nextTrack = userQueue.first;
    } else if (contextTracks.isNotEmpty) {
      nextTrack = contextTracks.first;
    } else {
      nextTrack = null;
    }

    return baseModel.copyWith(
      currentTrack: updateCurrentTrackFromQueue ? queue.track : null,
      clearCurrentTrack: updateCurrentTrackFromQueue && queue.track == null,
      nextTrack: nextTrack,
      clearNextTrack: nextTrack == null,
      userQueue: List<ContextTrack>.unmodifiable(userQueue),
      contextTracks: List<ContextTrack>.unmodifiable(contextTracks),
      pendingRemovalKeys: Set<String>.unmodifiable(updatedPending),
      totalQueuedCount: userQueue.length,
      playerQueue: queue,
      isLoading: false,
      errorMessage: errorMessage,
      clearErrorMessage: clearErrorMessage,
    );
  }

  /// Removes one matching occurrence per entry in [tracksToRemove] (plus any
  /// tracks matching [additionalKeysToRemove]) from [current.nextTracks] while
  /// preserving delimiters and post-delimiter entries.
  static PlayerQueue removeTracks(
    PlayerQueue current,
    List<ContextTrack> tracksToRemove, {
    Set<String> additionalKeysToRemove = const {},
  }) {
    if (current.nextTracks.isEmpty) {
      return current;
    }
    final remainingSingleOccurrenceKeys =
        tracksToRemove.map(QueueKeyResolver.resolveKey).toList();
    final remaining = <ContextTrack>[];

    for (final t in current.nextTracks) {
      if (t.isDelimiter()) {
        remaining.add(t);
        continue;
      }
      final key = QueueKeyResolver.resolveKey(t);
      final idx = remainingSingleOccurrenceKeys.indexOf(key);
      if (idx != -1) {
        remainingSingleOccurrenceKeys.removeAt(idx);
        continue;
      }
      if (additionalKeysToRemove.contains(key)) {
        continue;
      }
      remaining.add(t);
    }

    return current.toBuilder().nextTracks(remaining).build();
  }

  /// Clears all user-queued entries from [current.nextTracks] while preserving
  /// context tracks, delimiters, and post-delimiter entries.
  static PlayerQueue clearUserQueue(PlayerQueue current) {
    if (current.nextTracks.isEmpty) {
      return current;
    }
    final contextOnly = <ContextTrack>[];
    for (final t in current.nextTracks) {
      if (!QueueKeyResolver.isQueued(t)) {
        contextOnly.add(t);
      }
    }
    return current.toBuilder().nextTracks(contextOnly).build();
  }

  /// Reorders [track] to [destinationVisibleIndex] within the visible queue
  /// while preserving section-boundary semantics and delimiter boundaries.
  static PlayerQueue reorderTrack(
    PlayerQueue current, {
    required ContextTrack track,
    required int destinationVisibleIndex,
    int? sourceVisibleIndex,
    Set<String> excludedKeys = const {},
  }) {
    if (current.nextTracks.isEmpty) {
      return current;
    }

    final nextTracks = List<ContextTrack>.from(current.nextTracks);
    final visibleEntries = _buildVisibleIndexedEntries(
      nextTracks,
      excludedKeys: excludedKeys,
    );
    if (visibleEntries.isEmpty) {
      return current;
    }

    final visibleSourceIdx = _resolveVisibleSourceIndex(
      visibleEntries,
      track: track,
      sourceVisibleIndex: sourceVisibleIndex,
    );
    if (visibleSourceIdx == -1) {
      return current;
    }

    final maxVisibleIdx = visibleEntries.length - 1;
    final boundVisibleDest = destinationVisibleIndex < 0
        ? 0
        : (destinationVisibleIndex > maxVisibleIdx
            ? maxVisibleIdx
            : destinationVisibleIndex);

    final sourceEntry = visibleEntries[visibleSourceIdx];
    final wasQueued = QueueKeyResolver.isQueued(sourceEntry.track);

    int otherQueuedCount = 0;
    for (int i = 0; i < visibleEntries.length; i++) {
      if (i != visibleSourceIdx &&
          QueueKeyResolver.isQueued(visibleEntries[i].track)) {
        otherQueuedCount++;
      }
    }

    // Exact section boundary invariant:
    // - Moving an already-queued track keeps it queued when dropped anywhere
    //   up to the boundary slot `otherQueuedCount` (bottom of userQueue).
    // - Moving a context track promotes it into userQueue ONLY when dropped
    //   strictly inside userQueue (`boundVisibleDest < otherQueuedCount`),
    //   never when reordered to the top slot of contextTracks (`== otherQueuedCount`).
    final targetIsQueued = wasQueued
        ? (boundVisibleDest <= otherQueuedCount)
        : (boundVisibleDest < otherQueuedCount);

    if (visibleSourceIdx == boundVisibleDest && wasQueued == targetIsQueued) {
      return current;
    }

    final anchorRawIndex = visibleEntries[boundVisibleDest].rawIndex;
    final movedItem = nextTracks.removeAt(sourceEntry.rawIndex);

    final isVault = SpotifyTrackEligibilityPolicy.isVaultTrack(movedItem);
    final nextProvider = targetIsQueued
        ? 'queue'
        : (isVault
            ? SpotifyTrackEligibilityPolicy.vaultProvider
            : 'context');
    final updatedMetadata = Map<String, String>.from(movedItem.metadata);
    updatedMetadata[ContextTrackMetadata.keyIsQueued] =
        targetIsQueued ? 'true' : 'false';
    updatedMetadata['provider'] = nextProvider;

    final mutatedTrack = movedItem
        .toBuilder()
        .provider(nextProvider)
        .metadata(updatedMetadata)
        .build();

    final insertIdx =
        anchorRawIndex <= nextTracks.length ? anchorRawIndex : nextTracks.length;
    nextTracks.insert(insertIdx, mutatedTrack);

    return current.toBuilder().nextTracks(nextTracks).build();
  }

  static List<_IndexedQueueEntry> _buildVisibleIndexedEntries(
    List<ContextTrack> nextTracks, {
    required Set<String> excludedKeys,
  }) {
    final rawUser = <_IndexedQueueEntry>[];
    final rawContext = <_IndexedQueueEntry>[];

    for (int i = 0; i < nextTracks.length; i++) {
      final track = nextTracks[i];
      final entry = _IndexedQueueEntry(rawIndex: i, track: track);
      if (QueueKeyResolver.isQueued(track)) {
        rawUser.add(entry);
      } else {
        rawContext.add(entry);
      }
    }

    return <_IndexedQueueEntry>[
      ..._filterIndexedEntries(rawUser, excludedKeys: excludedKeys),
      ..._filterIndexedEntries(rawContext, excludedKeys: excludedKeys),
    ];
  }

  static List<_IndexedQueueEntry> _filterIndexedEntries(
    List<_IndexedQueueEntry> entries, {
    required Set<String> excludedKeys,
  }) {
    final result = <_IndexedQueueEntry>[];
    for (final entry in entries) {
      final track = entry.track;
      if (track.isDelimiter()) {
        break;
      }
      bool isBlacklisted = false;
      for (final prefix in QueueTrackFilter.blacklistedPrefixes) {
        if (track.uri.startsWith(prefix)) {
          isBlacklisted = true;
          break;
        }
      }
      if (isBlacklisted || track.isCollectionBanned || track.isHidden) {
        continue;
      }
      final key = QueueKeyResolver.resolveKey(track);
      if (excludedKeys.contains(key)) {
        continue;
      }
      result.add(entry);
    }
    return result;
  }

  static int _resolveVisibleSourceIndex(
    List<_IndexedQueueEntry> visibleEntries, {
    required ContextTrack track,
    required int? sourceVisibleIndex,
  }) {
    final needleKey = QueueKeyResolver.resolveKey(track);
    if (sourceVisibleIndex case final srcIdx?
        when srcIdx >= 0 && srcIdx < visibleEntries.length) {
      final candidate = visibleEntries[srcIdx].track;
      if (QueueKeyResolver.resolveKey(candidate) == needleKey ||
          (track.uid.isNotEmpty && candidate.uid == track.uid)) {
        return srcIdx;
      }
    }
    for (int i = 0; i < visibleEntries.length; i++) {
      if (QueueKeyResolver.resolveKey(visibleEntries[i].track) == needleKey) {
        return i;
      }
    }
    if (track.uid.isNotEmpty) {
      for (int i = 0; i < visibleEntries.length; i++) {
        if (visibleEntries[i].track.uid == track.uid) {
          return i;
        }
      }
    }
    return -1;
  }
}
