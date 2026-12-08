// ============================================================================
// 1:1 Replica of Spotify Mobius Queue Effect Handler
// Sources:
// - Decompiled Java:
//   - `p199p/tbx0.java`, `p199p/lgx0.java` (Mobius queue effect dispatcher)
//   - `p199p/sfo0.java:118-128`, `p199p/xos0.java:46-48` (SetQueue mutations)
//   - `p199p/wos0.java:40-87` (maps visible reorder index via `erl.m42237b` back
//     to raw `playerQueue.nextTracks()` index without disturbing delimiters)
//   - `p199p/erl.java:40-69` (`m42237b` delimiter & hidden/banned track filtering)
// ============================================================================

import 'dart:async';

import '../../../data/esperanto/context_player_control_client.dart';
import '../../../data/esperanto/context_player_options_client.dart';
import '../../../data/esperanto/context_player_queue_client.dart';
import '../../../data/queue/queue_key_resolver.dart';
import '../../../domain/commands/add_to_queue_command.dart';
import '../../../domain/commands/options/command_options.dart';
import '../../../domain/commands/pause_command.dart';
import '../../../domain/commands/play_as_next_in_queue_command.dart';
import '../../../domain/commands/resume_command.dart';
import '../../../domain/commands/seek_to_command.dart';
import '../../../domain/commands/set_options_command.dart';
import '../../../domain/commands/set_queue_command.dart';
import '../../../domain/commands/set_shuffling_context_command.dart';
import '../../../domain/commands/skip_to_next_track_command.dart';
import '../../../domain/commands/skip_to_prev_track_command.dart';
import '../../../domain/models/context_track.dart';
import '../../../domain/models/player_queue.dart';
import '../../../domain/models/player_response.dart';
import 'mobius_types.dart';
import 'queue_effect.dart';
import 'queue_event.dart';
import 'queue_model.dart';
import 'queue_mutation_projector.dart';

/// 1:1 replica of Spotify Mobius Queue Effect Handler (`tbx0.java`, `sfo0.java`, `wos0.java`, `lgx0.java`).
///
/// Executes asynchronous side effects against Esperanto ContextPlayer clients,
/// serializing all queue-mutating operations in a strict FIFO chain against the
/// latest committed/staged queue snapshot and propagating explicit rollback
/// events when a mutation fails.
class QueueMobiusEffectHandler implements MobiusEffectHandler<QueueEffect, QueueEvent> {
  final ContextPlayerQueueClient? queueClient;
  final ContextPlayerControlClient? controlClient;
  final ContextPlayerOptionsClient? optionsClient;
  final PlayerQueue Function() getCurrentQueue;
  final QueueModel Function() getCurrentModel;
  void Function()? onMutationsIdle;

  Future<void> _mutationChain = Future<void>.value();
  int _pendingMutationCount = 0;
  PlayerQueue? _latestCommittedEngineQueue;
  PlayerQueue? _stagedWorkingQueue;
  PlayerQueue? _lastStandaloneSourceQueue;
  int _engineCommitSeq = 0;

  QueueMobiusEffectHandler({
    this.queueClient,
    this.controlClient,
    this.optionsClient,
    required this.getCurrentQueue,
    required this.getCurrentModel,
    this.onMutationsIdle,
  });

  /// True while one or more queue mutations are executing or queued in FIFO order.
  bool get hasPendingMutations => _pendingMutationCount > 0;

  /// Records an authoritative queue emission from the native C++ engine.
  void notifyEngineQueueCommitted(PlayerQueue engineQueue) {
    _engineCommitSeq++;
    _latestCommittedEngineQueue = engineQueue;
    if (_pendingMutationCount == 0) {
      _stagedWorkingQueue = engineQueue;
    } else if (_stagedWorkingQueue case final staged?
        when engineQueue.revision.isNotEmpty &&
            staged.revision != engineQueue.revision) {
      _stagedWorkingQueue = staged.toBuilder().revision(engineQueue.revision).build();
    }
  }

  /// Resets staged queue state when the queue is explicitly reset.
  void notifyQueueReset() {
    _engineCommitSeq++;
    _latestCommittedEngineQueue = PlayerQueue.empty;
    if (_pendingMutationCount == 0) {
      _stagedWorkingQueue = PlayerQueue.empty;
    }
  }

  static int _countQueuedWithUri(PlayerQueue? queue, String uri) {
    if (queue == null) return 0;
    int count = 0;
    for (final t in queue.nextTracks) {
      if (t.uri == uri && QueueKeyResolver.isQueued(t)) {
        count++;
      }
    }
    return count;
  }

  static PlayerQueue _projectAddToQueue(
    PlayerQueue baseQueue,
    ContextTrack track, {
    required bool playNext,
  }) {
    final updatedMeta = Map<String, String>.from(track.metadata)
      ..[ContextTrackMetadata.keyIsQueued] = 'true'
      ..['provider'] = 'queue';
    final queuedTrack = track
        .toBuilder()
        .provider('queue')
        .metadata(updatedMeta)
        .build();

    final nextTracks = List<ContextTrack>.from(baseQueue.nextTracks);
    if (playNext) {
      nextTracks.insert(0, queuedTrack);
    } else {
      int insertIdx = 0;
      while (insertIdx < nextTracks.length &&
          !nextTracks[insertIdx].isDelimiter() &&
          QueueKeyResolver.isQueued(nextTracks[insertIdx])) {
        insertIdx++;
      }
      nextTracks.insert(insertIdx, queuedTrack);
    }
    return baseQueue.toBuilder().nextTracks(nextTracks).build();
  }

  PlayerQueue _resolveWorkingBaseQueue() {
    if (_latestCommittedEngineQueue == null) {
      final externalQueue = getCurrentQueue();
      if (_stagedWorkingQueue case final staged?
          when identical(externalQueue, _lastStandaloneSourceQueue)) {
        return staged;
      }
      _lastStandaloneSourceQueue = externalQueue;
      return externalQueue;
    }
    if (_stagedWorkingQueue case final staged?) {
      return staged;
    }
    if (_latestCommittedEngineQueue case final committed?) {
      return committed;
    }
    return getCurrentQueue();
  }

  Future<QueueEvent?> _enqueueSerialMutation(
    Future<QueueEvent?> Function() action,
  ) {
    _pendingMutationCount++;
    final completer = Completer<QueueEvent?>();
    _mutationChain = _mutationChain.then((_) async {
      try {
        final event = await action();
        completer.complete(event);
      } catch (err) {
        completer.complete(QueueErrorEvent(err.toString()));
      } finally {
        _pendingMutationCount--;
        if (_pendingMutationCount == 0) {
          if (onMutationsIdle case final idleCallback?) {
            idleCallback();
          }
        }
      }
    });
    return completer.future;
  }

  Future<QueueEvent?> _commitSetQueueMutation({
    required ContextPlayerQueueClient qc,
    required PlayerQueue baseQueue,
    required PlayerQueue updatedQueue,
    Set<String> removedKeys = const {},
  }) async {
    try {
      final preCommitSeq = _engineCommitSeq;
      final command = SetQueueCommand.builder(playerQueue: updatedQueue)
          .options(CommandOptions.builder().overrideRestrictions(true).build())
          .build();
      final response = await qc.setQueue(command);
      return switch (response) {
        PlayerResponseSuccess() => () {
            final latest = _latestCommittedEngineQueue;
            _stagedWorkingQueue =
                (_engineCommitSeq != preCommitSeq &&
                        latest != null &&
                        latest.revision.isNotEmpty)
                    ? updatedQueue.toBuilder().revision(latest.revision).build()
                    : updatedQueue;
            return null;
          }(),
        PlayerResponseFailure(:final reasons) => () {
            _stagedWorkingQueue = baseQueue;
            return QueueMutationFailedEvent(
              rollbackQueue: baseQueue,
              failedRemovalKeys: removedKeys,
              errorMessage: reasons.isEmpty ? 'Queue update failed' : reasons,
            );
          }(),
      };
    } catch (err) {
      _stagedWorkingQueue = baseQueue;
      return QueueMutationFailedEvent(
        rollbackQueue: baseQueue,
        failedRemovalKeys: removedKeys,
        errorMessage: err.toString(),
      );
    }
  }

  static QueueEvent? _mapCommandResponse(
    PlayerResponse response,
    String defaultError,
  ) {
    return switch (response) {
      PlayerResponseSuccess() => null,
      PlayerResponseFailure(:final reasons) =>
        QueueErrorEvent(reasons.isEmpty ? defaultError : reasons),
    };
  }

  @override
  Future<QueueEvent?> handleEffect(QueueEffect effect) async {
    try {
      switch (effect) {
        // 1:1 with Spotify sfo0.java case 27 & xos0.java m92227d
        case RemoveTracksEffect(:final tracks):
          return await _enqueueSerialMutation(() async {
            final qc = queueClient;
            if (qc == null) return null;

            final baseQueue = _resolveWorkingBaseQueue();
            final removedKeys = Set<String>.unmodifiable(
              tracks.map(QueueKeyResolver.resolveKey).toSet(),
            );
            final updatedQueue = QueueMutationProjector.removeTracks(
              baseQueue,
              tracks,
            );
            return _commitSetQueueMutation(
              qc: qc,
              baseQueue: baseQueue,
              updatedQueue: updatedQueue,
              removedKeys: removedKeys,
            );
          });

        // 1:1 with Spotify wos0.java lines 40-87 & lr5.java lines 580-596:
        // Resolve the visible `destinationIndex` against the delimiter-filtered
        // visible list and map it back to raw `nextTracks` so delimiters and
        // post-delimiter tracks are never crossed or lost.
        case ReorderTrackEffect(
            :final track,
            :final destinationIndex,
            :final sourceVisibleIndex,
          ):
          return await _enqueueSerialMutation(() async {
            final qc = queueClient;
            if (qc == null) return null;

            final baseQueue = _resolveWorkingBaseQueue();
            if (baseQueue.nextTracks.isEmpty) return null;

            final updatedQueue = QueueMutationProjector.reorderTrack(
              baseQueue,
              track: track,
              destinationVisibleIndex: destinationIndex,
              sourceVisibleIndex: sourceVisibleIndex,
            );
            return _commitSetQueueMutation(
              qc: qc,
              baseQueue: baseQueue,
              updatedQueue: updatedQueue,
            );
          });

        // 1:1 with Spotify p2k1 line 207 / dwp0 lines 28-33 / pvy.java line 36
        // Appends to user queue without mutating or removing context tracks
        case AddToQueueEffect(:final track, :final playNext, :final loggingParams):
          return await _enqueueSerialMutation(() async {
            final ctrl = controlClient;
            final qc = queueClient;
            final baseBefore = _resolveWorkingBaseQueue();
            final preCommitSeq = _engineCommitSeq;
            final preCommitted = _latestCommittedEngineQueue;
            final preQueuedCount = _countQueuedWithUri(preCommitted, track.uri);

            if (playNext && ctrl != null) {
              final builder = PlayAsNextInQueueCommand.builder([track]);
              if (loggingParams case final lp?) {
                builder.loggingParams(lp);
              }
              final response = await ctrl.playAsNextInQueue(builder.build());
              final failure = _mapCommandResponse(
                response,
                'Play as next in queue failed',
              );
              if (failure == null) {
                final latest = _latestCommittedEngineQueue;
                if (_engineCommitSeq != preCommitSeq &&
                    latest != null &&
                    _countQueuedWithUri(latest, track.uri) > preQueuedCount) {
                  _stagedWorkingQueue = latest;
                } else {
                  _stagedWorkingQueue = _projectAddToQueue(
                    _stagedWorkingQueue ?? baseBefore,
                    track,
                    playNext: true,
                  );
                }
                _lastStandaloneSourceQueue = null;
              }
              return failure;
            }
            if (qc != null) {
              final builder = AddToQueueCommand.builder(track);
              if (loggingParams case final lp?) {
                builder.loggingParams(lp);
              }
              final response = await qc.addToQueue(builder.build());
              final failure = _mapCommandResponse(
                response,
                'Add to queue failed',
              );
              if (failure == null) {
                final latest = _latestCommittedEngineQueue;
                if (_engineCommitSeq != preCommitSeq &&
                    latest != null &&
                    _countQueuedWithUri(latest, track.uri) > preQueuedCount) {
                  _stagedWorkingQueue = latest;
                } else {
                  _stagedWorkingQueue = _projectAddToQueue(
                    _stagedWorkingQueue ?? baseBefore,
                    track,
                    playNext: false,
                  );
                }
                _lastStandaloneSourceQueue = null;
              }
              return failure;
            }
            return null;
          });

        // 1:1 with Spotify w9x0.java / fcx0
        case ClearQueueEffect():
          return await _enqueueSerialMutation(() async {
            final qc = queueClient;
            if (qc == null) return null;

            final baseQueue = _resolveWorkingBaseQueue();
            final updatedQueue = QueueMutationProjector.clearUserQueue(baseQueue);
            return _commitSetQueueMutation(
              qc: qc,
              baseQueue: baseQueue,
              updatedQueue: updatedQueue,
            );
          });

        case ResetQueueEffect():
          return await _enqueueSerialMutation(() async {
            final qc = queueClient;
            if (qc == null) return null;

            final baseQueue = _resolveWorkingBaseQueue();
            final emptyWithRevision = PlayerQueue(revision: baseQueue.revision);
            return _commitSetQueueMutation(
              qc: qc,
              baseQueue: baseQueue,
              updatedQueue: emptyWithRevision,
            );
          });

        // 1:1 with Spotify bpp.java line 767 / uyb0.java line 140
        case SkipToTrackEffect(:final track):
          final ctrl = controlClient;
          if (ctrl != null) {
            final command = SkipToNextTrackCommand.builder().track(track).build();
            final response = await ctrl.skipToNext(command);
            return _mapCommandResponse(response, 'Skip to track failed');
          }
          return null;

        case SetQueueEffect(:final queue):
          return await _enqueueSerialMutation(() async {
            final qc = queueClient;
            if (qc == null) return null;

            final baseQueue = _resolveWorkingBaseQueue();
            final targetQueue = queue.revision.isEmpty && baseQueue.revision.isNotEmpty
                ? queue.toBuilder().revision(baseQueue.revision).build()
                : queue;
            return _commitSetQueueMutation(
              qc: qc,
              baseQueue: baseQueue,
              updatedQueue: targetQueue,
            );
          });

        case ToggleShuffleEffect(:final enableShuffle, :final loggingParams):
          final opt = optionsClient;
          if (opt != null) {
            final builder = SetShufflingContextCommand.builder(enableShuffle);
            if (loggingParams case final lp?) {
              builder.loggingParams(lp);
            }
            final response = await opt.setShufflingContext(builder.build());
            return _mapCommandResponse(response, 'Toggle shuffle failed');
          }
          return null;

        case ToggleRepeatEffect(
            :final repeatingContext,
            :final repeatingTrack,
            :final loggingParams,
          ):
          final opt = optionsClient;
          if (opt != null) {
            final builder = SetOptionsCommand.builder()
                .repeatingContext(repeatingContext)
                .repeatingTrack(repeatingTrack);
            if (loggingParams case final lp?) {
              builder.loggingParams(lp);
            }
            final response = await opt.setOptions(builder.build());
            return _mapCommandResponse(response, 'Toggle repeat failed');
          }
          return null;

        // Determines play/pause from the authoritative QueueModel.isPlaying
        // derived from PlayerState (isPlaying && !isPaused), NOT from whether
        // a track object is present in the queue.
        case TogglePlayPauseEffect():
          final ctrl = controlClient;
          if (ctrl != null) {
            final model = getCurrentModel();
            final response = model.isPlaying
                ? await ctrl.pause(PauseCommand.create())
                : await ctrl.resume(ResumeCommand.create());
            return _mapCommandResponse(response, 'Toggle play/pause failed');
          }
          return null;

        case SkipToNextTrackEffect(:final loggingParams):
          final ctrl = controlClient;
          if (ctrl != null) {
            final builder = SkipToNextTrackCommand.builder();
            if (loggingParams case final lp?) {
              builder.loggingParams(lp);
            }
            final response = await ctrl.skipToNext(builder.build());
            return _mapCommandResponse(response, 'Skip next failed');
          }
          return null;

        case SkipToPrevTrackEffect(:final loggingParams):
          final ctrl = controlClient;
          if (ctrl != null) {
            final builder = SkipToPrevTrackCommand.builder();
            if (loggingParams case final lp?) {
              builder.loggingParams(lp);
            }
            final response = await ctrl.skipToPrev(builder.build());
            return _mapCommandResponse(response, 'Skip previous failed');
          }
          return null;

        case SeekToPositionEffect(:final position, :final loggingParams):
          final ctrl = controlClient;
          if (ctrl != null) {
            final builder = SeekToCommand.builder(position.inMilliseconds);
            if (loggingParams case final lp?) {
              builder.loggingParams(lp);
            }
            final response = await ctrl.seekTo(builder.build());
            return _mapCommandResponse(response, 'Seek failed');
          }
          return null;
      }
    } catch (e) {
      return QueueErrorEvent(e.toString());
    }
  }

  List<ContextTrack> currentQueueTracks() => _resolveWorkingBaseQueue().nextTracks;
}
