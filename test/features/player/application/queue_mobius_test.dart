import 'dart:async';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:musify_mu/features/player/application/queue/mobius/player_queue_mobius_controller.dart';
import 'package:musify_mu/features/player/data/esperanto/context_player_play_client.dart';
import 'package:musify_mu/features/player/data/esperanto/context_player_queue_client.dart';
import 'package:musify_mu/features/player/data/esperanto/esperanto_transport.dart';
import 'package:musify_mu/features/player/data/queue/queue_key_resolver.dart';
import 'package:musify_mu/features/player/domain/commands/play_command.dart';
import 'package:musify_mu/features/player/domain/commands/set_queue_command.dart';
import 'package:musify_mu/features/player/domain/models/context.dart';
import 'package:musify_mu/features/player/domain/models/context_track.dart';
import 'package:musify_mu/features/player/domain/models/play_origin.dart';
import 'package:musify_mu/features/player/domain/models/player_options.dart';
import 'package:musify_mu/features/player/domain/models/player_queue.dart';
import 'package:musify_mu/features/player/domain/models/player_response.dart';
import 'package:musify_mu/features/player/domain/models/player_state.dart';

void main() {
  group('Spotify Mobius Queue Pure Reducer (queueMobiusUpdate) Tests', () {
    late ContextTrack track1;
    late ContextTrack track2;
    late ContextTrack userTrack;

    setUp(() {
      track1 = ContextTrack.builder('spotify:track:1')
          .uid('uid1')
          .metadata({ContextTrackMetadata.keyTitle: 'Track 1'})
          .build();
      track2 = ContextTrack.builder('spotify:track:2')
          .uid('uid2')
          .metadata({ContextTrackMetadata.keyTitle: 'Track 2'})
          .build();
      userTrack = ContextTrack.builder('spotify:track:u')
          .uid('uid_u')
          .provider('queue')
          .metadata({
            ContextTrackMetadata.keyTitle: 'User Track',
            ContextTrackMetadata.keyIsQueued: 'true',
          })
          .build();
    });

    test('AddToQueueEvent emits AddToQueueEffect', () {
      final initial = QueueModel(
        playerQueue: PlayerQueue(nextTracks: [track1]),
        contextTracks: [track1],
      );
      final next = queueMobiusUpdate(initial, AddToQueueEvent(track: track2));

      expect(next.hasEffects, isTrue);
      expect(next.effects.first, isA<AddToQueueEffect>());
    });

    test('RemoveTrackEvent marks pending removal and emits RemoveTracksEffect', () {
      final initial = QueueModel(
        playerQueue: PlayerQueue(nextTracks: [userTrack, track1]),
        userQueue: [userTrack],
        contextTracks: [track1],
      );
      final next = queueMobiusUpdate(initial, RemoveTrackEvent(userTrack));

      expect(next.hasModel, isTrue);
      final model = next.model;
      expect(model, isNotNull);
      if (model != null) {
        final key = QueueKeyResolver.resolveKey(userTrack);
        expect(model.pendingRemovalKeys.contains(key), isTrue);
        expect(model.visibleTracks.contains(userTrack), isFalse);
      }
      expect(next.hasEffects, isTrue);
      expect(next.effects.first, isA<RemoveTracksEffect>());
    });

    test('ReorderTrackEvent optimistically projects reordered queue and dispatches ReorderTrackEffect', () {
      final initial = QueueModel(
        playerQueue: PlayerQueue(nextTracks: [track1, track2]),
        contextTracks: [track1, track2],
      );
      final next = queueMobiusUpdate(
        initial,
        ReorderTrackEvent(track: track2, destinationVisibleIndex: 0),
      );

      expect(next.hasModel, isTrue);
      final model = next.model;
      expect(model, isNotNull);
      if (model != null) {
        expect(model.contextTracks.map((t) => t.uid), equals(['uid2', 'uid1']));
        expect(model.userQueue, isEmpty);
      }
      expect(next.hasEffects, isTrue);
      expect(next.effects.first, isA<ReorderTrackEffect>());
    });

    test('ReorderTrackEvent moving context track to top of context section does not hijack into userQueue', () {
      final initial = QueueModel(
        playerQueue: PlayerQueue(nextTracks: [userTrack, track1, track2]),
        userQueue: [userTrack],
        contextTracks: [track1, track2],
        totalQueuedCount: 1,
      );
      final next = queueMobiusUpdate(
        initial,
        ReorderTrackEvent(
          track: track2,
          destinationVisibleIndex: 1,
          sourceVisibleIndex: 2,
        ),
      );

      expect(next.hasModel, isTrue);
      final model = next.model;
      expect(model, isNotNull);
      if (model != null) {
        expect(model.userQueue.map((t) => t.uid), equals(['uid_u']));
        expect(model.contextTracks.map((t) => t.uid), equals(['uid2', 'uid1']));
        expect(model.totalQueuedCount, equals(1));
      }
    });

    test('ClearQueueEvent optimistically clears userQueue while preserving contextTracks and dispatches ClearQueueEffect', () {
      final initial = QueueModel(
        playerQueue: PlayerQueue(nextTracks: [userTrack, track1]),
        userQueue: [userTrack],
        contextTracks: [track1],
        totalQueuedCount: 1,
      );
      final next = queueMobiusUpdate(initial, const ClearQueueEvent());

      expect(next.hasModel, isTrue);
      final model = next.model;
      expect(model, isNotNull);
      if (model != null) {
        expect(model.userQueue, isEmpty);
        expect(model.totalQueuedCount, equals(0));
        expect(model.contextTracks.map((t) => t.uid), equals(['uid1']));
      }
      expect(next.hasEffects, isTrue);
      expect(next.effects.first, isA<ClearQueueEffect>());
    });

    test('ToggleShuffleEvent computes next shuffle mode and dispatches ToggleShuffleEffect', () {
      final initial = QueueModel(
        playerState: PlayerState(
          options: const PlayerOptions(shufflingContext: false),
        ),
      );
      final next = queueMobiusUpdate(initial, const ToggleShuffleEvent());

      expect(next.hasEffects, isTrue);
      final effect = next.effects.first as ToggleShuffleEffect;
      expect(effect.enableShuffle, isTrue);
    });

    test('ToggleRepeatEvent cycles None -> Context -> Track -> None', () {
      // 1. None -> Context
      final state0 = QueueModel(
        playerState: PlayerState(
          options: const PlayerOptions(
            repeatingContext: false,
            repeatingTrack: false,
          ),
        ),
      );
      final next1 = queueMobiusUpdate(state0, const ToggleRepeatEvent());
      final effect1 = next1.effects.first as ToggleRepeatEffect;
      expect(effect1.repeatingContext, isTrue);
      expect(effect1.repeatingTrack, isFalse);

      // 2. Context -> Track
      final state1 = QueueModel(
        playerState: PlayerState(
          options: const PlayerOptions(
            repeatingContext: true,
            repeatingTrack: false,
          ),
        ),
      );
      final next2 = queueMobiusUpdate(state1, const ToggleRepeatEvent());
      final effect2 = next2.effects.first as ToggleRepeatEffect;
      expect(effect2.repeatingContext, isFalse);
      expect(effect2.repeatingTrack, isTrue);

      // 3. Track -> None
      final state2 = QueueModel(
        playerState: PlayerState(
          options: const PlayerOptions(
            repeatingContext: false,
            repeatingTrack: true,
          ),
        ),
      );
      final next3 = queueMobiusUpdate(state2, const ToggleRepeatEvent());
      final effect3 = next3.effects.first as ToggleRepeatEffect;
      expect(effect3.repeatingContext, isFalse);
      expect(effect3.repeatingTrack, isFalse);
    });

    test('TogglePlayPauseEvent dispatches TogglePlayPauseEffect without premature state mutation', () {
      final initial = QueueModel(
        playerState: const PlayerState(isPlaying: false),
      );
      final next = queueMobiusUpdate(initial, const TogglePlayPauseEvent());

      expect(next.hasModel, isFalse);
      expect(next.hasEffects, isTrue);
      expect(next.effects.first, isA<TogglePlayPauseEffect>());
    });

    test('SkipToNextTrackEvent and SkipToPrevTrackEvent dispatch effects without model change', () {
      final initial = QueueModel.empty();

      final nextSkip = queueMobiusUpdate(initial, const SkipToNextTrackEvent());
      expect(nextSkip.hasModel, isFalse);
      expect(nextSkip.hasEffects, isTrue);
      expect(nextSkip.effects.first, isA<SkipToNextTrackEffect>());

      final prevSkip = queueMobiusUpdate(initial, const SkipToPrevTrackEvent());
      expect(prevSkip.hasModel, isFalse);
      expect(prevSkip.hasEffects, isTrue);
      expect(prevSkip.effects.first, isA<SkipToPrevTrackEffect>());
    });
  });

  group('MobiusLoop Execution and Feedback Loop Tests', () {
    test('dispatches events, emits model changes, and executes side effects', () async {
      final sampleTrack = ContextTrack.builder('spotify:track:sample')
          .uid('sample_uid')
          .metadata({ContextTrackMetadata.keyIsQueued: 'true'})
          .build();
      final handledEffects = <QueueEffect>[];

      final effectHandler = _MockEffectHandler((effect) async {
        handledEffects.add(effect);
        if (effect is ClearQueueEffect) {
          return const QueueUpdatedEvent(PlayerQueue.empty);
        }
        return null;
      });

      final loop = MobiusLoop<QueueModel, QueueEvent, QueueEffect>(
        initialModel: QueueModel(
          playerQueue: PlayerQueue(nextTracks: [sampleTrack]),
        ),
        update: queueMobiusUpdate,
        effectHandler: effectHandler,
      );

      final emissions = <QueueModel>[];
      final sub = loop.models.listen(emissions.add);

      loop.dispatchEvent(const ClearQueueEvent());

      await Future.delayed(const Duration(milliseconds: 50));

      expect(handledEffects.length, equals(1));
      expect(handledEffects.first, isA<ClearQueueEffect>());
      expect(emissions.isNotEmpty, isTrue);

      await sub.cancel();
      loop.dispose();
    });

    test('QueueMobiusEffectHandler serializes rapid concurrent removals without resurrecting earlier removed tracks', () async {
      final t1 = ContextTrack.builder('spotify:track:1').uid('u1').build();
      final t2 = ContextTrack.builder('spotify:track:2').uid('u2').build();
      final t3 = ContextTrack.builder('spotify:track:3').uid('u3').build();
      final rawQueue = PlayerQueue(revision: '10', nextTracks: [t1, t2, t3]);

      final fakeQueueClient = _AsyncRecordingQueueClient();
      final handler = QueueMobiusEffectHandler(
        queueClient: fakeQueueClient,
        getCurrentQueue: () => rawQueue,
        getCurrentModel: () => QueueModel(playerQueue: rawQueue),
      );

      // Dispatch two removals back-to-back before the first async SetQueue completes.
      final results = await Future.wait([
        handler.handleEffect(RemoveTracksEffect([t1])),
        handler.handleEffect(RemoveTracksEffect([t2])),
      ]);

      expect(results, equals([null, null]));
      expect(fakeQueueClient.commands.length, equals(2));
      expect(
        fakeQueueClient.commands[0].nextTracks.map((t) => t.uid),
        equals(['u2', 'u3']),
      );
      expect(
        fakeQueueClient.commands[1].nextTracks.map((t) => t.uid),
        equals(['u3']),
      );
    });

    test('PlayerResponseFailure rolls back optimistic state and clears pendingRemovalKeys', () async {
      final t1 = ContextTrack.builder('spotify:track:1').uid('u1').build();
      final t2 = ContextTrack.builder('spotify:track:2').uid('u2').build();
      final initialQueue = PlayerQueue(revision: '5', nextTracks: [t1, t2]);

      final failingClient = _AsyncRecordingQueueClient(
        responseToReturn: const PlayerResponseFailure('set_queue_rejected'),
      );
      final controller = PlayerQueueMobiusController(
        queueClient: failingClient,
        initialModel: const QueueModel(isLoading: false),
      );
      addTearDown(() async {
        await controller.close();
      });

      controller.dispatch(QueueUpdatedEvent(initialQueue));
      expect(controller.state.visibleTracks.map((t) => t.uid), equals(['u1', 'u2']));

      controller.dispatch(RemoveTrackEvent(t1));
      // Optimistically hidden while SetQueue is in flight.
      expect(controller.state.visibleTracks.map((t) => t.uid), equals(['u2']));

      await Future<void>.delayed(const Duration(milliseconds: 30));

      // Rolled back cleanly after backend failure: t1 is visible again!
      expect(controller.state.pendingRemovalKeys, isEmpty);
      expect(controller.state.visibleTracks.map((t) => t.uid), equals(['u1', 'u2']));
      expect(controller.state.errorMessage, equals('set_queue_rejected'));
    });

    test('playContext forces CommandOptions(onlyForLocalDevice: true) for Vault contexts only', () async {
      final fakePlayClient = _RecordingPlayClient();
      final controller = PlayerQueueMobiusController(
        playClient: fakePlayClient,
        initialModel: const QueueModel(isLoading: false),
      );
      addTearDown(() async {
        await controller.close();
      });

      await controller.playContext(
        Context.builder('spotify:internal:vault-playlist:secret_1')
            .metadata(const {'is_vault_context': 'true'})
            .build(),
        playOrigin: const PlayOrigin(featureIdentifier: 'vault_playlist'),
      );
      expect(fakePlayClient.commands.length, equals(1));
      expect(
        fakePlayClient.commands[0].commandOptions?.onlyForLocalDevice,
        isTrue,
      );

      await controller.playContext(
        Context.builder('spotify:playlist:37i9dQZF1DXcBWIGoYBM5M').build(),
        playOrigin: const PlayOrigin(featureIdentifier: 'playlist'),
      );
      expect(fakePlayClient.commands.length, equals(2));
      expect(fakePlayClient.commands[1].commandOptions, isNull);
    });
  });
}

final class _NoopTransport implements EsperantoTransport {
  const _NoopTransport();

  @override
  Future<Uint8List> callSingle(String service, String method, Uint8List payload) async =>
      Uint8List(0);

  @override
  Stream<Uint8List> callStream(String service, String method, Uint8List payload) =>
      const Stream<Uint8List>.empty();

  @override
  Uint8List callSync(String service, String method, Uint8List payload) => Uint8List(0);
}

final class _AsyncRecordingQueueClient extends ContextPlayerQueueClient {
  final List<SetQueueCommand> commands = [];
  final PlayerResponse responseToReturn;

  _AsyncRecordingQueueClient({
    this.responseToReturn = const PlayerResponseSuccess(),
  }) : super(const _NoopTransport());

  @override
  Future<PlayerResponse> setQueue(SetQueueCommand command) async {
    await Future<void>.delayed(const Duration(milliseconds: 5));
    commands.add(command);
    return responseToReturn;
  }
}

final class _RecordingPlayClient extends ContextPlayerPlayClient {
  final List<PlayCommand> commands = [];

  _RecordingPlayClient() : super(const _NoopTransport());

  @override
  Future<PlayerResponse> play(PlayCommand command) async {
    commands.add(command);
    return const PlayerResponseSuccess();
  }
}

class _MockEffectHandler implements MobiusEffectHandler<QueueEffect, QueueEvent> {
  final Future<QueueEvent?> Function(QueueEffect) _handler;
  _MockEffectHandler(this._handler);

  @override
  Future<QueueEvent?> handleEffect(QueueEffect effect) => _handler(effect);
}
