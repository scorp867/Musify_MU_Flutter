// 1:1 replica of Spotify Music Video <-> Audio SignalCommand dispatcher
// (`p199p/jq7.java:37,62,75`, `p199p/C1807ft.java:1115`).

import 'dart:async';

import 'package:equatable/equatable.dart';
import 'package:flutter/foundation.dart';

import '../../player/data/esperanto/context_player_control_client.dart';
import '../../player/domain/commands/signal_command.dart';
import '../../player/domain/models/player_response.dart';
import '../data/repositories/video_first_state_repository.dart';
import '../domain/models/video_switch_state.dart';

/// Reactive phase of [VideoSwitchController]'s single-flight command queue.
@immutable
sealed class VideoSwitchPhase extends Equatable {
  const VideoSwitchPhase();
}

/// Controller is ready to accept the next switch command.
final class VideoSwitchIdle extends VideoSwitchPhase {
  const VideoSwitchIdle();

  @override
  List<Object?> get props => const <Object?>[];
}

/// A [SignalCommand] switch request is currently in flight.
final class VideoSwitchInFlight extends VideoSwitchPhase {
  const VideoSwitchInFlight(this.direction);

  final VideoSwitchDirection direction;

  @override
  List<Object?> get props => <Object?>[direction];
}

/// Result returned by [VideoSwitchController.switchToVideo] / [switchToAudio].
@immutable
sealed class VideoSwitchOutcome extends Equatable {
  const VideoSwitchOutcome();
}

/// Command was sent to `ContextPlayerControlClient.signal(...)`.
final class VideoSwitchDispatched extends VideoSwitchOutcome {
  const VideoSwitchDispatched({
    required this.direction,
    required this.response,
  });

  final VideoSwitchDirection direction;
  final PlayerResponse response;

  bool get isSuccess => response.isSuccess;

  @override
  List<Object?> get props => <Object?>[direction, response];
}

/// Overlapping tap was ignored because another switch request is in flight.
final class VideoSwitchIgnoredInFlight extends VideoSwitchOutcome {
  const VideoSwitchIgnoredInFlight(this.direction);

  final VideoSwitchDirection direction;

  @override
  List<Object?> get props => <Object?>[direction];
}

/// Request was rejected because the controller has already been disposed.
final class VideoSwitchControllerDisposed extends VideoSwitchOutcome {
  const VideoSwitchControllerDisposed(this.direction);

  final VideoSwitchDirection direction;

  @override
  List<Object?> get props => <Object?>[direction];
}

enum _ControllerLifecycle {
  active,
  disposed,
}

/// Dispatches Spotify `'switch-to-video'` and `'switch-to-audio'` [SignalCommand]s
/// via [ContextPlayerControlClient.signal] while preserving native queue & position.
///
/// Uses a single-flight serialized queue backed by an active [Future] reference
/// (zero raw boolean concurrency locks) so rapid overlapping taps are ignored
/// cleanly while a switch request is in flight.
class VideoSwitchController {
  VideoSwitchController({
    required ContextPlayerControlClient controlClient,
    required VideoFirstStateRepository stateRepository,
  }) : _controlClient = controlClient,
       _stateRepository = stateRepository,
       _phaseNotifier = ValueNotifier<VideoSwitchPhase>(
         const VideoSwitchIdle(),
       );

  final ContextPlayerControlClient _controlClient;
  final VideoFirstStateRepository _stateRepository;
  final ValueNotifier<VideoSwitchPhase> _phaseNotifier;

  _ControllerLifecycle _lifecycle = _ControllerLifecycle.active;

  /// Active single-flight operation handle (`null` when idle).
  Future<VideoSwitchOutcome>? _activeFlight;

  /// Current command execution phase.
  VideoSwitchPhase get phase => _phaseNotifier.value;

  /// Reactive listenable emitting [VideoSwitchIdle] / [VideoSwitchInFlight].
  ValueListenable<VideoSwitchPhase> get phaseListenable => _phaseNotifier;

  /// Dispatches `SignalCommand.create('switch-to-video')` (`jq7.java:62,75`).
  Future<VideoSwitchOutcome> switchToVideo({String? contextUri}) {
    return _dispatchSingleFlight(
      direction: VideoSwitchDirection.toVideo,
      signalId: VideoSwitchSignals.switchToVideo,
      contextUri: contextUri,
    );
  }

  /// Dispatches `SignalCommand.create('switch-to-audio')` (`C1807ft.java:1115`).
  Future<VideoSwitchOutcome> switchToAudio({String? contextUri}) {
    return _dispatchSingleFlight(
      direction: VideoSwitchDirection.toAudio,
      signalId: VideoSwitchSignals.switchToAudio,
      contextUri: contextUri,
    );
  }

  /// Exhaustively dispatches based on [availability].
  ///
  /// Returns `null` when [availability] is unavailable or restricted.
  Future<VideoSwitchOutcome?> switchForAvailability(
    VideoSwitchAvailability availability, {
    String? contextUri,
  }) async {
    return switch (availability) {
      CanSwitchToVideo() => switchToVideo(contextUri: contextUri),
      CanSwitchToAudio() => switchToAudio(contextUri: contextUri),
      VideoSwitchUnavailable() || VideoSwitchRestricted() => null,
    };
  }

  /// Releases owned notifier resources.
  void dispose() {
    if (_lifecycle == _ControllerLifecycle.disposed) {
      return;
    }
    _lifecycle = _ControllerLifecycle.disposed;
    _activeFlight = null;
    _phaseNotifier.dispose();
  }

  Future<VideoSwitchOutcome> _dispatchSingleFlight({
    required VideoSwitchDirection direction,
    required String signalId,
    required String? contextUri,
  }) {
    if (_lifecycle == _ControllerLifecycle.disposed) {
      return Future<VideoSwitchOutcome>.value(
        VideoSwitchControllerDisposed(direction),
      );
    }

    if (_activeFlight != null) {
      return Future<VideoSwitchOutcome>.value(
        VideoSwitchIgnoredInFlight(direction),
      );
    }

    final completer = Completer<VideoSwitchOutcome>();
    final flight = completer.future;
    _activeFlight = flight;
    _phaseNotifier.value = VideoSwitchInFlight(direction);

    unawaited(
      _executeSignal(
        direction: direction,
        signalId: signalId,
        contextUri: contextUri,
        flight: flight,
        completer: completer,
      ),
    );

    return flight;
  }

  Future<void> _executeSignal({
    required VideoSwitchDirection direction,
    required String signalId,
    required String? contextUri,
    required Future<VideoSwitchOutcome> flight,
    required Completer<VideoSwitchOutcome> completer,
  }) async {
    try {
      final response = await _controlClient.signal(
        SignalCommand.create(signalId),
      );

      if (_lifecycle == _ControllerLifecycle.active && response.isSuccess) {
        await _persistPostSwitchState(
          direction: direction,
          contextUri: contextUri,
        );
      }

      if (!completer.isCompleted) {
        completer.complete(
          VideoSwitchDispatched(direction: direction, response: response),
        );
      }
    } on Object catch (error, stackTrace) {
      if (!completer.isCompleted) {
        completer.completeError(error, stackTrace);
      }
    } finally {
      if (identical(_activeFlight, flight)) {
        _activeFlight = null;
      }
      if (_lifecycle == _ControllerLifecycle.active) {
        _phaseNotifier.value = const VideoSwitchIdle();
      }
    }
  }

  Future<void> _persistPostSwitchState({
    required VideoSwitchDirection direction,
    required String? contextUri,
  }) async {
    switch (direction) {
      case VideoSwitchDirection.toVideo:
        await _stateRepository.setPreferVideoMode(true);
        await _stateRepository.recordSwitchToVideoTap();
        if (contextUri case final uri? when uri.trim().isNotEmpty) {
          await _stateRepository.setListVideoFirstEnabled(uri.trim(), true);
        }
      case VideoSwitchDirection.toAudio:
        await _stateRepository.setPreferVideoMode(false);
        if (contextUri case final uri? when uri.trim().isNotEmpty) {
          await _stateRepository.setListVideoFirstEnabled(uri.trim(), false);
        }
    }
  }
}
