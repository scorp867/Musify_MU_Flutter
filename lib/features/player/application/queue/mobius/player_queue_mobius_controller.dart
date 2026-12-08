// ============================================================================
// 1:1 Replica of Spotify Mobius Player & Queue Controller (`p199p/mgx0.java`)
// Sources:
// - Decompiled Java:
//   - `p199p/mgx0.java`, `p199p/lgx0.java` (Mobius controller wiring)
//   - `p199p/rvy.java` (`ContextPlayerStateClient.getStateStream`)
//   - `p199p/pvy.java` (`ContextPlayerQueueClient.queueStream`)
//   - `p199p/o2l1.java:1205-1336` (`EsContextPlayerState -> PlayerState`)
// - Native binary (`liborbit-jni-spotify.so` arm64):
//   - `ConnectPlayer::playerState` @ `0xda97a0..0xda97b4`
// ============================================================================

import 'dart:async';
import 'dart:developer' as dev;

import 'package:flutter/foundation.dart';
import 'package:flutter_bloc/flutter_bloc.dart' show StateStreamableSource;

import '../../../data/esperanto/context_player_control_client.dart';
import '../../../data/esperanto/context_player_options_client.dart';
import '../../../data/esperanto/context_player_play_client.dart';
import '../../../data/esperanto/context_player_queue_client.dart';
import '../../../data/esperanto/context_player_state_client.dart';
import '../../../domain/commands/options/command_options.dart';
import '../../../domain/commands/options/play_operation.dart';
import '../../../domain/commands/options/play_options.dart';
import '../../../domain/commands/options/play_trigger.dart';
import '../../../domain/commands/options/prepare_play_options.dart';
import '../../../domain/commands/play_command.dart';
import '../../../domain/models/context.dart';
import '../../../domain/models/play_origin.dart';
import '../../../domain/models/player_error.dart';
import '../../../domain/models/player_queue.dart';
import '../../../domain/models/player_response.dart';
import '../../../domain/policies/spotify_track_eligibility_policy.dart';
import 'mobius_loop.dart';
import 'queue_effect.dart';
import 'queue_effect_handler.dart';
import 'queue_event.dart';
import 'queue_mobius_update.dart';
import 'queue_model.dart';

export 'mobius_loop.dart';
export 'mobius_types.dart';
export 'queue_effect.dart';
export 'queue_effect_handler.dart';
export 'queue_event.dart';
export 'queue_mobius_update.dart';
export 'queue_model.dart';
export 'queue_mutation_projector.dart';

/// Mutable holder for dynamic queue resolution without using banned late fields.
final class _DynamicQueueRef {
  PlayerQueue Function()? _getter;

  void bind(PlayerQueue Function() getter) {
    _getter = getter;
  }

  PlayerQueue resolve() {
    return switch (_getter) {
      final g? => g(),
      null => PlayerQueue.empty,
    };
  }
}

/// Mutable holder for dynamic model resolution without using banned late fields.
final class _DynamicModelRef {
  QueueModel Function()? _getter;

  void bind(QueueModel Function() getter) {
    _getter = getter;
  }

  QueueModel resolve() {
    return switch (_getter) {
      final g? => g(),
      null => const QueueModel(),
    };
  }
}

/// 1:1 Application state controller for Player and Queue matching Spotify's
/// pure Mobius Loop architecture (`p199p/mgx0.java`, `p199p/lgx0.java`).
///
/// Drives unidirectional data flow:
/// EventSources -> Update (`jcv0.java`) -> (`QueueModel`, `QueueEffect`) -> EffectHandler (`tbx0/sfo0/wos0`) -> Engine
class PlayerQueueMobiusController extends ChangeNotifier
    implements ValueListenable<QueueModel>, StateStreamableSource<QueueModel> {
  final ContextPlayerQueueClient? _queueClient;
  final ContextPlayerControlClient? _controlClient;
  final ContextPlayerOptionsClient? _optionsClient;
  final ContextPlayerStateClient? _stateClient;
  final ContextPlayerPlayClient? _playClient;

  final QueueMobiusEffectHandler _effectHandler;
  final MobiusLoop<QueueModel, QueueEvent, QueueEffect> _loop;
  final StreamController<PlayerError> _playerErrorsController =
      StreamController<PlayerError>.broadcast();
  final List<StreamSubscription> _subscriptions = [];
  PlayerQueue? _deferredEngineQueue;
  bool _isClosed = false;

  PlayerQueueMobiusController._({
    required ContextPlayerQueueClient? queueClient,
    required ContextPlayerControlClient? controlClient,
    required ContextPlayerOptionsClient? optionsClient,
    required ContextPlayerStateClient? stateClient,
    required ContextPlayerPlayClient? playClient,
    required QueueMobiusEffectHandler effectHandler,
    required MobiusLoop<QueueModel, QueueEvent, QueueEffect> loop,
  })  : _queueClient = queueClient,
        _controlClient = controlClient,
        _optionsClient = optionsClient,
        _stateClient = stateClient,
        _playClient = playClient,
        _effectHandler = effectHandler,
        _loop = loop;

  factory PlayerQueueMobiusController({
    ContextPlayerQueueClient? queueClient,
    ContextPlayerControlClient? controlClient,
    ContextPlayerOptionsClient? optionsClient,
    ContextPlayerStateClient? stateClient,
    ContextPlayerPlayClient? playClient,
    QueueModel initialModel = const QueueModel(isLoading: true),
  }) {
    final queueRef = _DynamicQueueRef();
    final modelRef = _DynamicModelRef();

    final handler = QueueMobiusEffectHandler(
      queueClient: queueClient,
      controlClient: controlClient,
      optionsClient: optionsClient,
      getCurrentQueue: queueRef.resolve,
      getCurrentModel: modelRef.resolve,
    );

    final loop = MobiusLoop<QueueModel, QueueEvent, QueueEffect>(
      update: queueMobiusUpdate,
      effectHandler: handler,
      initialModel: initialModel,
    );

    queueRef.bind(() => loop.currentModel.playerQueue);
    modelRef.bind(() => loop.currentModel);
    if (initialModel.playerQueue != PlayerQueue.empty) {
      handler.notifyEngineQueueCommitted(initialModel.playerQueue);
    }

    final controller = PlayerQueueMobiusController._(
      queueClient: queueClient,
      controlClient: controlClient,
      optionsClient: optionsClient,
      stateClient: stateClient,
      playClient: playClient,
      effectHandler: handler,
      loop: loop,
    );

    controller._init();
    return controller;
  }

  void _init() {
    _effectHandler.onMutationsIdle = () {
      if (_isClosed) {
        _deferredEngineQueue = null;
        return;
      }
      if (_deferredEngineQueue case final latestQueue?) {
        _deferredEngineQueue = null;
        dispatch(QueueUpdatedEvent(latestQueue));
      }
    };

    _subscriptions.add(
      _loop.models.listen((newModel) {
        notifyListeners();
      }),
    );

    final queueClient = _queueClient;
    if (queueClient != null) {
      _subscriptions.add(
        queueClient.queueStream.listen(
          (queue) {
            if (_effectHandler.hasPendingMutations) {
              _effectHandler.notifyEngineQueueCommitted(queue);
              _deferredEngineQueue = queue;
              return;
            }
            _deferredEngineQueue = null;
            dispatch(QueueUpdatedEvent(queue));
          },
          onError: (Object err, StackTrace stackTrace) {
            dev.log(
              'PlayerQueueMobiusController: queueStream error: $err',
              name: 'PlayerQueueMobiusController',
              error: err,
              stackTrace: stackTrace,
            );
            dispatch(QueueErrorEvent(err.toString()));
          },
        ),
      );
    }

    final stateClient = _stateClient;
    if (stateClient != null) {
      _subscriptions.add(
        stateClient.getStateStream().listen(
          (playerState) => dispatch(PlayerStateChangedEvent(playerState)),
          onError: (Object err, StackTrace stackTrace) {
            dev.log(
              'PlayerQueueMobiusController: stateStream error: $err',
              name: 'PlayerQueueMobiusController',
              error: err,
              stackTrace: stackTrace,
            );
            dispatch(QueueErrorEvent(err.toString()));
          },
        ),
      );
      _subscriptions.add(
        stateClient.getErrorStream().listen(
          (playerError) {
            if (!_playerErrorsController.isClosed) {
              _playerErrorsController.add(playerError);
            }
            final message = playerError.reasons.isNotEmpty
                ? '${playerError.error.name}: ${playerError.reasons}'
                : playerError.error.name;
            dispatch(QueueErrorEvent(message));
          },
          onError: (Object err, StackTrace stackTrace) {
            dev.log(
              'PlayerQueueMobiusController: errorStream error: $err',
              name: 'PlayerQueueMobiusController',
              error: err,
              stackTrace: stackTrace,
            );
            dispatch(QueueErrorEvent(err.toString()));
          },
        ),
      );
    }
  }

  ContextPlayerQueueClient? get queueClient => _queueClient;
  ContextPlayerControlClient? get controlClient => _controlClient;
  ContextPlayerOptionsClient? get optionsClient => _optionsClient;
  ContextPlayerStateClient? get stateClient => _stateClient;
  ContextPlayerPlayClient? get playClient => _playClient;
  QueueMobiusEffectHandler get effectHandler => _effectHandler;

  QueueModel get model => _loop.currentModel;

  @override
  QueueModel get state => model;

  @override
  QueueModel get value => model;

  @override
  Stream<QueueModel> get stream => _loop.models;

  /// Broadcast stream of domain [PlayerError]s emitted by native playback.
  Stream<PlayerError> get playerErrors => _playerErrorsController.stream;

  void dispatch(QueueEvent event) {
    if (!_isClosed) {
      if (event is QueueUpdatedEvent) {
        _effectHandler.notifyEngineQueueCommitted(event.queue);
      } else if (event is ResetQueueEvent) {
        _deferredEngineQueue = null;
        _effectHandler.notifyQueueReset();
      }
      _loop.dispatchEvent(event);
    }
  }

  void add(QueueEvent event) => dispatch(event);

  Future<void> playContext(
    Context context, {
    PreparePlayOptions? options,
    PlayOrigin? playOrigin,
    CommandOptions? commandOptions,
  }) async {
    final pc = _playClient;
    if (pc == null) return;
    final origin = switch (playOrigin) {
      final po? => po,
      null => const PlayOrigin(),
    };
    final builder = PlayCommand.builder(context, origin).playOptions(
      const PlayOptions(
        operation: PlayOperation.replace,
        trigger: PlayTrigger.immediately,
      ),
    );
    if (options case final opt?) {
      builder.options(opt);
    }
    final isVault = SpotifyTrackEligibilityPolicy.isVaultContextModel(
      context,
      playOrigin: origin,
    );
    if (isVault) {
      final localOnlyOptions = switch (commandOptions) {
        final existing? => existing.toBuilder().onlyForLocalDevice(true).build(),
        null => CommandOptions.builder().onlyForLocalDevice(true).build(),
      };
      builder.commandOptions(localOnlyOptions);
    } else if (commandOptions case final existing?) {
      builder.commandOptions(existing);
    }
    final command = builder.build();
    try {
      final response = await pc.play(command);
      switch (response) {
        case PlayerResponseSuccess():
          break;
        case PlayerResponseFailure(:final reasons):
          dev.log(
            '[PLAYBACK][CONNECT] playContext failed for ${context.uri}: $reasons',
            name: 'PlayerQueueMobiusController',
          );
          dispatch(
            QueueErrorEvent(
              reasons.isNotEmpty
                  ? reasons
                  : 'Playback failed for ${context.uri}',
            ),
          );
      }
    } catch (err, stackTrace) {
      dev.log(
        '[PLAYBACK][CONNECT] playContext threw for ${context.uri}: $err',
        name: 'PlayerQueueMobiusController',
        error: err,
        stackTrace: stackTrace,
      );
      dispatch(QueueErrorEvent(err.toString()));
      rethrow;
    }
  }

  @override
  bool get isClosed => _isClosed;

  @override
  Future<void> close() async {
    if (_isClosed) return;
    _isClosed = true;
    for (final sub in _subscriptions) {
      await sub.cancel();
    }
    _subscriptions.clear();
    await _playerErrorsController.close();
    _loop.dispose();
  }

  @override
  void dispose() {
    close();
    super.dispose();
  }
}
