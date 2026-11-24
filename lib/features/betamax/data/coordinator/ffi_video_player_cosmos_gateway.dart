import 'dart:async';
import 'dart:convert';
import 'dart:ffi';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';
import 'package:flutter/foundation.dart'
    show ErrorDescription, FlutterError, FlutterErrorDetails, visibleForTesting;

import '../../../../core/audio/musify_ffi_bindings.dart';
import '../../application/coordinator/video_player_cosmos_gateway.dart';

/// Native status code returned when the gateway handle is null or disposed.
const int _kInvalidHandleStatus = -3;

typedef _SetCommandPortHook = void Function(int dartPort);
typedef _SubscribeHook = int Function();
typedef _PostJsonHook = int Function(String jsonUtf8, int utf8ByteLength);
typedef _UpdateVideoPolicyHook =
    void Function({
      required bool mixedVideoEnabled,
      required bool videoNetworkAvailable,
    });
typedef _UpdateVideoConfigHook =
    void Function({
      required double playbackSpeed,
      String? subtitleLang,
      required bool closedCaptions,
    });

/// Native FFI implementation of [VideoPlayerCosmosGateway] (`sp://videoplayer/v1`).
///
/// Opens a Dart [ReceivePort] registered via `musify_videoplayer_set_command_port`
/// to stream UTF-8 JSON commands from native C++ `CosmosTrackPlayer`, and dispatches
/// state, advance, error, event, policy, and config calls across [MusifyFfiBindings]
/// while deterministically freeing all allocated UTF-8 buffers in `finally` blocks.
final class FfiVideoPlayerCosmosGateway implements VideoPlayerCosmosGateway {
  /// Creates a production gateway backed by [bindings] and a non-null native
  /// `ContextPlayerImpl` [cpiHandle].
  factory FfiVideoPlayerCosmosGateway({
    required MusifyFfiBindings bindings,
    required Pointer<Void> cpiHandle,
    ReceivePort? commandPort,
  }) {
    if (cpiHandle == nullptr) {
      throw ArgumentError.value(
        cpiHandle,
        'cpiHandle',
        'cpiHandle must be a non-null native ContextPlayerImpl pointer',
      );
    }

    return FfiVideoPlayerCosmosGateway._internal(
      commandPort: _resolveCommandPort(commandPort),
      setCommandPort: (int dartPort) {
        bindings.videoplayerSetCommandPort(cpiHandle, dartPort);
      },
      subscribe: () => bindings.videoplayerSubscribe(cpiHandle),
      postState: (String json, int _) => _withNativeUtf8<int>(
        json,
        (Pointer<Utf8> ptr, int byteLen) =>
            bindings.videoplayerPostState(cpiHandle, ptr, byteLen),
      ),
      postAdvance: (String json, int _) => _withNativeUtf8<int>(
        json,
        (Pointer<Utf8> ptr, int byteLen) =>
            bindings.videoplayerPostAdvance(cpiHandle, ptr, byteLen),
      ),
      postError: (String json, int _) => _withNativeUtf8<int>(
        json,
        (Pointer<Utf8> ptr, int byteLen) =>
            bindings.videoplayerPostError(cpiHandle, ptr, byteLen),
      ),
      postEvent: (String json, int _) => _withNativeUtf8<int>(
        json,
        (Pointer<Utf8> ptr, int byteLen) =>
            bindings.videoplayerPostEvent(cpiHandle, ptr, byteLen),
      ),
      updateVideoPolicy: ({
        required bool mixedVideoEnabled,
        required bool videoNetworkAvailable,
      }) {
        bindings.cpiSetVideoPolicy(
          cpiHandle,
          mixedVideoEnabled ? 1 : 0,
          videoNetworkAvailable ? 1 : 0,
        );
      },
      updateVideoConfig: ({
        required double playbackSpeed,
        String? subtitleLang,
        required bool closedCaptions,
      }) {
        final lang = subtitleLang;
        if (lang == null || lang.isEmpty) {
          bindings.cpiSetVideoConfig(
            cpiHandle,
            playbackSpeed,
            nullptr.cast<Utf8>(),
            closedCaptions ? 1 : 0,
          );
          return;
        }
        _withNativeUtf8<void>(
          lang,
          (Pointer<Utf8> ptr, int _) {
            bindings.cpiSetVideoConfig(
              cpiHandle,
              playbackSpeed,
              ptr,
              closedCaptions ? 1 : 0,
            );
          },
        );
      },
    );
  }

  /// Creates an injectable gateway for unit testing without loading `libmusify_audio.so`.
  @visibleForTesting
  factory FfiVideoPlayerCosmosGateway.forTesting({
    ReceivePort? commandPort,
    required void Function(int dartPort) setCommandPort,
    required int Function() subscribe,
    required int Function(String jsonUtf8, int utf8ByteLength) postState,
    required int Function(String jsonUtf8, int utf8ByteLength) postAdvance,
    required int Function(String jsonUtf8, int utf8ByteLength) postError,
    required int Function(String jsonUtf8, int utf8ByteLength) postEvent,
    required void Function({
      required bool mixedVideoEnabled,
      required bool videoNetworkAvailable,
    })
    updateVideoPolicy,
    required void Function({
      required double playbackSpeed,
      String? subtitleLang,
      required bool closedCaptions,
    })
    updateVideoConfig,
  }) {
    return FfiVideoPlayerCosmosGateway._internal(
      commandPort: _resolveCommandPort(commandPort),
      setCommandPort: setCommandPort,
      subscribe: subscribe,
      postState: postState,
      postAdvance: postAdvance,
      postError: postError,
      postEvent: postEvent,
      updateVideoPolicy: updateVideoPolicy,
      updateVideoConfig: updateVideoConfig,
    );
  }

  FfiVideoPlayerCosmosGateway._internal({
    required ReceivePort commandPort,
    required _SetCommandPortHook setCommandPort,
    required _SubscribeHook subscribe,
    required _PostJsonHook postState,
    required _PostJsonHook postAdvance,
    required _PostJsonHook postError,
    required _PostJsonHook postEvent,
    required _UpdateVideoPolicyHook updateVideoPolicy,
    required _UpdateVideoConfigHook updateVideoConfig,
  }) : _commandPort = commandPort,
       _setCommandPort = setCommandPort,
       _subscribe = subscribe,
       _postState = postState,
       _postAdvance = postAdvance,
       _postError = postError,
       _postEvent = postEvent,
       _updateVideoPolicy = updateVideoPolicy,
       _updateVideoConfig = updateVideoConfig {
    _portSubscription = _commandPort.listen(_onPortMessage);
    _setCommandPort(_commandPort.sendPort.nativePort);
  }

  final ReceivePort _commandPort;
  final _SetCommandPortHook _setCommandPort;
  final _SubscribeHook _subscribe;
  final _PostJsonHook _postState;
  final _PostJsonHook _postAdvance;
  final _PostJsonHook _postError;
  final _PostJsonHook _postEvent;
  final _UpdateVideoPolicyHook _updateVideoPolicy;
  final _UpdateVideoConfigHook _updateVideoConfig;

  final StreamController<String> _commandController =
      StreamController<String>.broadcast();
  StreamSubscription<Object?>? _portSubscription;
  bool _isDisposed = false;

  static ReceivePort _resolveCommandPort(ReceivePort? provided) {
    return switch (provided) {
      final port? => port,
      null => ReceivePort('betamax_videoplayer_commands'),
    };
  }

  static T _withNativeUtf8<T>(
    String text,
    T Function(Pointer<Utf8> ptr, int byteLen) action,
  ) {
    final ptr = text.toNativeUtf8();
    try {
      return action(ptr, ptr.length);
    } finally {
      malloc.free(ptr);
    }
  }

  static int _utf8ByteLength(String text) => utf8.encode(text).length;

  /// Exposed for diagnostics/testing: the native Dart port registered with C++.
  @visibleForTesting
  int get nativeCommandPort => _commandPort.sendPort.nativePort;

  /// Whether this gateway has been disposed.
  bool get isDisposed => _isDisposed;

  @override
  Stream<String> get commandJsonStream => _commandController.stream;

  @override
  Future<void> subscribe() async {
    if (_isDisposed) {
      throw StateError('FfiVideoPlayerCosmosGateway has been disposed');
    }
    final status = _subscribe();
    if (status != 0) {
      throw StateError(
        'musify_videoplayer_subscribe failed with native status $status',
      );
    }
  }

  @override
  Future<int> postState(String json) async {
    if (_isDisposed) {
      return _kInvalidHandleStatus;
    }
    return _postState(json, _utf8ByteLength(json));
  }

  @override
  Future<int> postAdvance(String json) async {
    if (_isDisposed) {
      return _kInvalidHandleStatus;
    }
    return _postAdvance(json, _utf8ByteLength(json));
  }

  @override
  Future<int> postError(String json) async {
    if (_isDisposed) {
      return _kInvalidHandleStatus;
    }
    return _postError(json, _utf8ByteLength(json));
  }

  @override
  Future<int> postEvent(String json) async {
    if (_isDisposed) {
      return _kInvalidHandleStatus;
    }
    return _postEvent(json, _utf8ByteLength(json));
  }

  @override
  Future<void> updateVideoPolicy({
    required bool mixedVideoEnabled,
    required bool videoNetworkAvailable,
  }) async {
    if (_isDisposed) {
      return;
    }
    _updateVideoPolicy(
      mixedVideoEnabled: mixedVideoEnabled,
      videoNetworkAvailable: videoNetworkAvailable,
    );
  }

  @override
  Future<void> updateVideoConfig({
    required double playbackSpeed,
    String? subtitleLang,
    required bool closedCaptions,
  }) async {
    if (_isDisposed) {
      return;
    }
    if (playbackSpeed <= 0) {
      throw ArgumentError.value(
        playbackSpeed,
        'playbackSpeed',
        'playbackSpeed must be positive',
      );
    }
    _updateVideoConfig(
      playbackSpeed: playbackSpeed,
      subtitleLang: subtitleLang,
      closedCaptions: closedCaptions,
    );
  }

  @override
  void dispose() {
    if (_isDisposed) {
      return;
    }
    _isDisposed = true;
    _setCommandPort(0);
    final subscription = _portSubscription;
    _portSubscription = null;
    if (subscription != null) {
      unawaited(subscription.cancel());
    }
    _commandPort.close();
    if (!_commandController.isClosed) {
      unawaited(_commandController.close());
    }
  }

  void _onPortMessage(Object? message) {
    if (_isDisposed || _commandController.isClosed) {
      return;
    }
    if (message is String) {
      if (message.isNotEmpty) {
        _commandController.add(message);
      }
      return;
    }
    if (message is Uint8List) {
      if (message.isNotEmpty) {
        try {
          _commandController.add(utf8.decode(message));
        } on FormatException catch (error, stackTrace) {
          FlutterError.reportError(
            FlutterErrorDetails(
              exception: error,
              stack: stackTrace,
              library: 'betamax',
              context: ErrorDescription(
                'decoding UTF-8 command bytes from musify_videoplayer_set_command_port',
              ),
            ),
          );
        }
      }
      return;
    }
    FlutterError.reportError(
      FlutterErrorDetails(
        exception: FormatException(
          'Unexpected message type on betamax command port: ${message.runtimeType}',
        ),
        library: 'betamax',
        context: ErrorDescription(
          'receiving sp://videoplayer/v1/commands native payload',
        ),
      ),
    );
  }
}
