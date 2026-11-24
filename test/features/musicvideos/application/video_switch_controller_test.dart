import 'dart:async';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:musify_mu/features/musicvideos/musicvideos.dart';
import 'package:musify_mu/features/player/data/esperanto/context_player_control_client.dart';
import 'package:musify_mu/features/player/data/esperanto/esperanto_transport.dart';
import 'package:musify_mu/features/player/data/esperanto/proto/es_response_with_reasons.pb.dart'
    as proto_resp;
import 'package:musify_mu/features/player/data/esperanto/proto/es_signal_request.pb.dart'
    as proto_sig;
import 'package:musify_mu/features/player/domain/models/player_response.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _CapturedSignalCall {
  const _CapturedSignalCall({
    required this.service,
    required this.method,
    required this.request,
  });

  final String service;
  final String method;
  final proto_sig.SignalRequest request;
}

class _FakeSignalEsperantoTransport implements EsperantoTransport {
  final List<_CapturedSignalCall> calls = <_CapturedSignalCall>[];
  Future<Uint8List> Function(_CapturedSignalCall call)? onSignal;

  static Uint8List okResponseBytes() {
    final resp = proto_resp.ResponseWithReasons()
      ..error = proto_resp.ResponseWithReasons_Error.OK;
    return Uint8List.fromList(resp.writeToBuffer());
  }

  static Uint8List failureResponseBytes(String reason) {
    final resp = proto_resp.ResponseWithReasons()
      ..error = proto_resp.ResponseWithReasons_Error.RESTRICTED
      ..reasons = reason;
    return Uint8List.fromList(resp.writeToBuffer());
  }

  @override
  Future<Uint8List> callSingle(
    String service,
    String method,
    Uint8List payload,
  ) async {
    final decoded = proto_sig.SignalRequest.fromBuffer(payload);
    final captured = _CapturedSignalCall(
      service: service,
      method: method,
      request: decoded,
    );
    calls.add(captured);
    if (onSignal case final handler?) {
      return handler(captured);
    }
    return okResponseBytes();
  }

  @override
  Stream<Uint8List> callStream(
    String service,
    String method,
    Uint8List payload,
  ) => const Stream<Uint8List>.empty();

  @override
  Uint8List callSync(String service, String method, Uint8List payload) =>
      Uint8List(0);
}

void main() {
  group('VideoSwitchController', () {
    late _FakeSignalEsperantoTransport transport;
    late ContextPlayerControlClient controlClient;
    late SharedPrefsVideoFirstStateRepository stateRepo;
    late VideoSwitchController controller;

    setUp(() async {
      SharedPreferences.setMockInitialValues(<String, Object>{});
      final prefs = await SharedPreferences.getInstance();
      transport = _FakeSignalEsperantoTransport();
      controlClient = ContextPlayerControlClient(transport);
      stateRepo = SharedPrefsVideoFirstStateRepository(prefs);
      controller = VideoSwitchController(
        controlClient: controlClient,
        stateRepository: stateRepo,
      );
    });

    tearDown(() {
      controller.dispose();
      stateRepo.dispose();
    });

    test('dispatches SignalCommand("switch-to-video") and updates user state', () async {
      final outcome = await controller.switchToVideo(
        contextUri: 'spotify:playlist:mv-list',
      );

      expect(
        outcome,
        equals(
          const VideoSwitchDispatched(
            direction: VideoSwitchDirection.toVideo,
            response: PlayerResponseSuccess(),
          ),
        ),
      );
      expect(transport.calls.length, equals(1));
      expect(
        transport.calls.single.service,
        equals(ContextPlayerControlClient.serviceName),
      );
      expect(transport.calls.single.method, equals('Signal'));
      expect(transport.calls.single.request.signalId, equals('switch-to-video'));

      expect(stateRepo.currentState.preferVideoMode, isTrue);
      expect(stateRepo.currentState.hasTappedSwitchToVideo, isTrue);
      expect(
        stateRepo.currentState.isVideoFirstEnabledForList('spotify:playlist:mv-list'),
        isTrue,
      );
      expect(controller.phase, equals(const VideoSwitchIdle()));
    });

    test('dispatches SignalCommand("switch-to-audio") and updates user state', () async {
      await stateRepo.setPreferVideoMode(true);
      final outcome = await controller.switchToAudio(
        contextUri: 'spotify:playlist:mv-list',
      );

      expect(
        outcome,
        equals(
          const VideoSwitchDispatched(
            direction: VideoSwitchDirection.toAudio,
            response: PlayerResponseSuccess(),
          ),
        ),
      );
      expect(transport.calls.single.request.signalId, equals('switch-to-audio'));
      expect(stateRepo.currentState.preferVideoMode, isFalse);
      expect(
        stateRepo.currentState.isVideoFirstEnabledForList('spotify:playlist:mv-list'),
        isFalse,
      );
    });

    test('does not mutate persisted video preference when ContextPlayer rejects signal', () async {
      transport.onSignal = (_) async =>
          _FakeSignalEsperantoTransport.failureResponseBytes('not_supported');

      final outcome = await controller.switchToVideo();
      expect(
        outcome,
        equals(
          const VideoSwitchDispatched(
            direction: VideoSwitchDirection.toVideo,
            response: PlayerResponseFailure('not_supported'),
          ),
        ),
      );
      expect(stateRepo.currentState.preferVideoMode, isFalse);
      expect(stateRepo.currentState.hasTappedSwitchToVideo, isFalse);
    });

    test('single-flight queue ignores overlapping taps until first request finishes', () async {
      final pending = Completer<Uint8List>();
      transport.onSignal = (_) => pending.future;

      final firstFuture = controller.switchToVideo();
      expect(
        controller.phase,
        equals(const VideoSwitchInFlight(VideoSwitchDirection.toVideo)),
      );

      // Rapid overlapping taps are ignored cleanly without extra RPC calls.
      final overlappingVideo = await controller.switchToVideo();
      final overlappingAudio = await controller.switchToAudio();

      expect(
        overlappingVideo,
        equals(const VideoSwitchIgnoredInFlight(VideoSwitchDirection.toVideo)),
      );
      expect(
        overlappingAudio,
        equals(const VideoSwitchIgnoredInFlight(VideoSwitchDirection.toAudio)),
      );
      expect(transport.calls.length, equals(1));

      pending.complete(_FakeSignalEsperantoTransport.okResponseBytes());
      final firstOutcome = await firstFuture;
      expect(firstOutcome, isA<VideoSwitchDispatched>());
      expect(controller.phase, equals(const VideoSwitchIdle()));

      // Subsequent tap after completion succeeds.
      transport.onSignal = null;
      final secondOutcome = await controller.switchToAudio();
      expect(secondOutcome, isA<VideoSwitchDispatched>());
      expect(transport.calls.length, equals(2));
    });

    test('releases single-flight gate cleanly when transport throws', () async {
      transport.onSignal = (_) async => throw StateError('transport closed');

      await expectLater(() => controller.switchToVideo(), throwsStateError);
      expect(controller.phase, equals(const VideoSwitchIdle()));

      transport.onSignal = null;
      final recovered = await controller.switchToAudio();
      expect(recovered, isA<VideoSwitchDispatched>());
    });

    test('switchForAvailability dispatches only for actionable states', () async {
      expect(
        await controller.switchForAvailability(const VideoSwitchUnavailable()),
        isNull,
      );
      expect(
        await controller.switchForAvailability(
          VideoSwitchRestricted(
            targetDirection: VideoSwitchDirection.toVideo,
            reasons: const <String>{
              VideoSwitchRestrictionReasons.disallowedByAccountManager,
            },
          ),
        ),
        isNull,
      );
      expect(transport.calls, isEmpty);

      final toVideoOutcome = await controller.switchForAvailability(
        const CanSwitchToVideo(trackUri: 'spotify:track:1'),
      );
      expect(toVideoOutcome, isA<VideoSwitchDispatched>());
      expect(transport.calls.last.request.signalId, equals('switch-to-video'));

      final toAudioOutcome = await controller.switchForAvailability(
        const CanSwitchToAudio(trackUri: 'spotify:track:1'),
      );
      expect(toAudioOutcome, isA<VideoSwitchDispatched>());
      expect(transport.calls.last.request.signalId, equals('switch-to-audio'));
    });

    test('returns VideoSwitchControllerDisposed after dispose', () async {
      controller.dispose();
      final outcome = await controller.switchToVideo();
      expect(
        outcome,
        equals(
          const VideoSwitchControllerDisposed(VideoSwitchDirection.toVideo),
        ),
      );
      expect(transport.calls, isEmpty);
    });
  });
}
