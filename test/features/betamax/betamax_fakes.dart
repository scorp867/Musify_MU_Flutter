import 'dart:async';
import 'dart:convert';

import 'package:http/http.dart' as http;
import 'package:musify_mu/features/betamax/betamax.dart';

final class RecordedPlatformCall {
  const RecordedPlatformCall(this.method, this.args);

  final String method;
  final Map<String, Object?> args;

  @override
  String toString() => 'RecordedPlatformCall($method, $args)';
}

final class FakeBetamaxPlatformBridge implements BetamaxPlatformBridge {
  final StreamController<BetamaxPlatformEvent> _eventsController =
      StreamController<BetamaxPlatformEvent>.broadcast();

  final List<RecordedPlatformCall> calls = <RecordedPlatformCall>[];
  int _nextTextureId = 100;
  BetamaxPositionSnapshot nextPositionSnapshot = const BetamaxPositionSnapshot(
    positionMs: 0,
    bufferedPositionMs: 0,
    durationMs: 60000,
  );

  @override
  Stream<BetamaxPlatformEvent> get events => _eventsController.stream;

  void emitEvent(BetamaxPlatformEvent event) {
    _eventsController.add(event);
  }

  List<RecordedPlatformCall> callsFor(String method, {String? slotId}) {
    return calls.where((call) {
      if (call.method != method) {
        return false;
      }
      if (slotId != null && call.args['slotId'] != slotId) {
        return false;
      }
      return true;
    }).toList(growable: false);
  }

  @override
  Future<int> createSlot({
    required String slotId,
    bool useSimpleCache = true,
    bool isAudioOnlyBufferProfile = false,
  }) async {
    final textureId = _nextTextureId++;
    calls.add(
      RecordedPlatformCall('createSlot', <String, Object?>{
        'slotId': slotId,
        'useSimpleCache': useSimpleCache,
        'isAudioOnlyBufferProfile': isAudioOnlyBufferProfile,
        'textureId': textureId,
      }),
    );
    return textureId;
  }

  @override
  Future<void> disposeSlot({required String slotId}) async {
    calls.add(
      RecordedPlatformCall('disposeSlot', <String, Object?>{'slotId': slotId}),
    );
  }

  @override
  Future<void> loadMedia({
    required String slotId,
    required ResolvedMediaPlan mediaPlan,
    required int startPositionMs,
    int? endPositionMs,
    required bool autoPlay,
    required BetamaxRepeatMode repeatMode,
    required bool muted,
    int audioFadeDurationMs = 0,
  }) async {
    calls.add(
      RecordedPlatformCall('loadMedia', <String, Object?>{
        'slotId': slotId,
        'mediaPlan': mediaPlan,
        'startPositionMs': startPositionMs,
        'endPositionMs': endPositionMs,
        'autoPlay': autoPlay,
        'repeatMode': repeatMode,
        'muted': muted,
        'audioFadeDurationMs': audioFadeDurationMs,
      }),
    );
  }

  @override
  Future<void> play({required String slotId}) async {
    calls.add(RecordedPlatformCall('play', <String, Object?>{'slotId': slotId}));
  }

  @override
  Future<void> pause({required String slotId}) async {
    calls.add(
      RecordedPlatformCall('pause', <String, Object?>{'slotId': slotId}),
    );
  }

  @override
  Future<void> stop({required String slotId}) async {
    calls.add(RecordedPlatformCall('stop', <String, Object?>{'slotId': slotId}));
  }

  @override
  Future<void> retry({required String slotId}) async {
    calls.add(
      RecordedPlatformCall('retry', <String, Object?>{'slotId': slotId}),
    );
  }

  @override
  Future<void> seekTo({required String slotId, required int positionMs}) async {
    calls.add(
      RecordedPlatformCall('seekTo', <String, Object?>{
        'slotId': slotId,
        'positionMs': positionMs,
      }),
    );
  }

  @override
  Future<void> setPlaybackSpeed({
    required String slotId,
    required double speed,
  }) async {
    calls.add(
      RecordedPlatformCall('setPlaybackSpeed', <String, Object?>{
        'slotId': slotId,
        'speed': speed,
      }),
    );
  }

  @override
  Future<void> setVolume({
    required String slotId,
    required double volume,
  }) async {
    calls.add(
      RecordedPlatformCall('setVolume', <String, Object?>{
        'slotId': slotId,
        'volume': volume,
      }),
    );
  }

  @override
  Future<void> setRepeatMode({
    required String slotId,
    required BetamaxRepeatMode repeatMode,
  }) async {
    calls.add(
      RecordedPlatformCall('setRepeatMode', <String, Object?>{
        'slotId': slotId,
        'repeatMode': repeatMode,
      }),
    );
  }

  @override
  Future<void> setVideoDisabled({
    required String slotId,
    required bool disabled,
  }) async {
    calls.add(
      RecordedPlatformCall('setVideoDisabled', <String, Object?>{
        'slotId': slotId,
        'disabled': disabled,
      }),
    );
  }

  @override
  Future<void> setTextDisabled({
    required String slotId,
    required bool disabled,
  }) async {
    calls.add(
      RecordedPlatformCall('setTextDisabled', <String, Object?>{
        'slotId': slotId,
        'disabled': disabled,
      }),
    );
  }

  @override
  Future<void> selectSubtitle({
    required String slotId,
    String? languageCode,
    required bool closedCaption,
  }) async {
    calls.add(
      RecordedPlatformCall('selectSubtitle', <String, Object?>{
        'slotId': slotId,
        'languageCode': languageCode,
        'closedCaption': closedCaption,
      }),
    );
  }

  @override
  Future<void> setMaxVideoBitrate({
    required String slotId,
    int? maxBitrateBps,
    int? maxWidth,
    int? maxHeight,
  }) async {
    calls.add(
      RecordedPlatformCall('setMaxVideoBitrate', <String, Object?>{
        'slotId': slotId,
        'maxBitrateBps': maxBitrateBps,
        'maxWidth': maxWidth,
        'maxHeight': maxHeight,
      }),
    );
  }

  @override
  Future<void> setSurfaceAttached({
    required String slotId,
    required bool attached,
  }) async {
    calls.add(
      RecordedPlatformCall('setSurfaceAttached', <String, Object?>{
        'slotId': slotId,
        'attached': attached,
      }),
    );
  }

  @override
  Future<BetamaxPositionSnapshot> getPosition({required String slotId}) async {
    calls.add(
      RecordedPlatformCall('getPosition', <String, Object?>{'slotId': slotId}),
    );
    return nextPositionSnapshot;
  }

  @override
  Future<void> setKeepScreenOn({required bool enabled}) async {
    calls.add(
      RecordedPlatformCall('setKeepScreenOn', <String, Object?>{
        'enabled': enabled,
      }),
    );
  }

  Future<void> close() => _eventsController.close();
}

final class FakeVideoPlayerCosmosGateway implements VideoPlayerCosmosGateway {
  final StreamController<String> _commandsController =
      StreamController<String>.broadcast(sync: true);

  final List<String> postedStates = <String>[];
  final List<String> postedAdvances = <String>[];
  final List<String> postedErrors = <String>[];
  final List<String> postedEvents = <String>[];
  final List<String> postOrder = <String>[];

  int subscribeCount = 0;
  bool disposed = false;

  Future<int> Function(String json)? onPostState;
  Future<int> Function(String json)? onPostAdvance;
  Future<int> Function(String json)? onPostError;

  @override
  Stream<String> get commandJsonStream => _commandsController.stream;

  void emitCommandJson(String json) {
    _commandsController.add(json);
  }

  void emitCommandMap(Map<String, Object?> map) {
    _commandsController.add(jsonEncode(map));
  }

  @override
  Future<void> subscribe() async {
    subscribeCount += 1;
  }

  @override
  Future<int> postState(String json) async {
    final handler = onPostState;
    if (handler != null) {
      final result = await handler(json);
      postedStates.add(json);
      postOrder.add('state');
      return result;
    }
    postedStates.add(json);
    postOrder.add('state');
    return 0;
  }

  @override
  Future<int> postAdvance(String json) async {
    final handler = onPostAdvance;
    if (handler != null) {
      final result = await handler(json);
      postedAdvances.add(json);
      postOrder.add('advance');
      return result;
    }
    postedAdvances.add(json);
    postOrder.add('advance');
    return 0;
  }

  @override
  Future<int> postError(String json) async {
    final handler = onPostError;
    if (handler != null) {
      final result = await handler(json);
      postedErrors.add(json);
      postOrder.add('error');
      return result;
    }
    postedErrors.add(json);
    postOrder.add('error');
    return 0;
  }

  @override
  Future<int> postEvent(String json) async {
    postedEvents.add(json);
    postOrder.add('event');
    return 0;
  }

  @override
  Future<void> updateVideoPolicy({
    required bool mixedVideoEnabled,
    required bool videoNetworkAvailable,
  }) async {}

  @override
  Future<void> updateVideoConfig({
    required double playbackSpeed,
    String? subtitleLang,
    required bool closedCaptions,
  }) async {}

  @override
  void dispose() {
    disposed = true;
    unawaited(_commandsController.close());
  }
}

final class FakeHttpClient extends http.BaseClient {
  FakeHttpClient(this._handler);

  final Future<http.Response> Function(http.BaseRequest request) _handler;
  final List<http.BaseRequest> recordedRequests = <http.BaseRequest>[];

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    recordedRequests.add(request);
    final response = await _handler(request);
    return http.StreamedResponse(
      Stream<List<int>>.value(response.bodyBytes),
      response.statusCode,
      headers: response.headers,
      reasonPhrase: response.reasonPhrase,
    );
  }
}
