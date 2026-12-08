import 'dart:ffi';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';

import '../../features/player/data/esperanto/proto/es_context_page.pb.dart'
    as es_page;
import '../../features/player/data/esperanto/proto/es_context_track.pb.dart'
    as es_track;
import '../../features/player/data/esperanto/proto/es_queue.pb.dart'
    as es_queue;
import '../../features/player/domain/models/context_track.dart';
import 'musify_ffi_bindings.dart';

/// Mirrors C++ EngineState enum values exactly.
enum NativeEngineState {
  uninitialized(0),
  idle(1),
  loading(2),
  prebuffering(3),
  playing(4),
  paused(5),
  stopped(6),
  faulted(7);

  const NativeEngineState(this.value);
  final int value;

  static NativeEngineState fromInt(int v) {
    for (final s in values) {
      if (s.value == v) return s;
    }
    return uninitialized;
  }
}

/// Mirrors C++ EngineStatus enum values exactly.
enum NativeEngineStatus {
  ok(0),
  errorInvalidState(-1),
  errorCodec(-2),
  errorStream(-3),
  errorIO(-4),
  errorInvalidArg(-5),
  errorAuth(-6),
  errorTimeout(-7),
  errorOffline(-8);

  const NativeEngineStatus(this.value);
  final int value;

  static NativeEngineStatus fromInt(int v) {
    for (final s in values) {
      if (s.value == v) return s;
    }
    return errorInvalidState;
  }
}

/// Dart wrapper around the native C++ AudioEngine, with NativeFinalizer to
/// prevent resource leaks on isolate teardown.
///
/// Consumed exclusively by NativeEsperantoTransport to bind the native
/// C++ `RoutingTrackPlayer` -> `CoreAudioTrackPlayer` -> `AudioEngine` stack.
class MusifyNativeAudioEngine implements Finalizable {
  factory MusifyNativeAudioEngine() {
    final handle = _ffi.create();
    if (handle == nullptr) {
      throw StateError('musify_engine_create returned null');
    }
    final engine = MusifyNativeAudioEngine._(handle);
    _destructor.attach(engine, handle.cast(), detach: engine);
    return engine;
  }

  MusifyNativeAudioEngine._(this._handle);

  static final MusifyFfiBindings _ffi = MusifyFfiBindings.instance;

  static final NativeFinalizer _destructor = NativeFinalizer(
    _ffi.lib
        .lookup<NativeFunction<Void Function(Pointer<Void>)>>(
            'musify_engine_destroy')
        .cast(),
  );

  final Pointer<Void> _handle;
  bool _disposed = false;

  /// Exposes the native engine pointer for C++ ContextPlayerImpl binding.
  Pointer<Void> get handle {
    _ensureAlive();
    return _handle;
  }

  // -----------------------------------------------------------------------
  // Control
  // -----------------------------------------------------------------------

  NativeEngineStatus loadLocal(String filePath) {
    _ensureAlive();
    final pathPtr = filePath.toNativeUtf8();
    try {
      final code = _ffi.loadLocal(_handle, pathPtr.cast());
      return NativeEngineStatus.fromInt(code);
    } finally {
      calloc.free(pathPtr);
    }
  }

  NativeEngineStatus play() {
    _ensureAlive();
    return NativeEngineStatus.fromInt(_ffi.play(_handle));
  }

  NativeEngineStatus pause() {
    _ensureAlive();
    return NativeEngineStatus.fromInt(_ffi.pause(_handle));
  }

  NativeEngineStatus seekMs(int positionMs) {
    _ensureAlive();
    return NativeEngineStatus.fromInt(_ffi.seekMs(_handle, positionMs));
  }

  NativeEngineStatus setPlaybackSpeed(double speed) {
    _ensureAlive();
    return NativeEngineStatus.fromInt(_ffi.setPlaybackSpeed(_handle, speed));
  }

  double get playbackSpeed {
    _ensureAlive();
    return _ffi.getPlaybackSpeed(_handle);
  }

  void setCrossfadeDurationMs(int durationMs) {
    _ensureAlive();
    _ffi.setCrossfadeDurationMs(_handle, durationMs);
  }

  int get crossfadeDurationMs {
    _ensureAlive();
    return _ffi.getCrossfadeDurationMs(_handle);
  }

  void setDuckGain(double gain) {
    _ensureAlive();
    _ffi.setDuckGain(_handle, gain.clamp(0.0, 1.0).toDouble());
  }

  void notifyBecomingNoisy() {
    _ensureAlive();
    _ffi.notifyBecomingNoisy(_handle);
  }

  // -----------------------------------------------------------------------
  // Telemetry
  // -----------------------------------------------------------------------

  int get positionMs {
    _ensureAlive();
    return _ffi.getPositionMs(_handle);
  }

  int get durationMs {
    _ensureAlive();
    return _ffi.getDurationMs(_handle);
  }

  NativeEngineState get state {
    _ensureAlive();
    return NativeEngineState.fromInt(_ffi.getState(_handle));
  }

  int get underrunCount {
    _ensureAlive();
    return _ffi.getUnderrunCount(_handle);
  }

  // -----------------------------------------------------------------------
  // Lifecycle
  // -----------------------------------------------------------------------

  void dispose() {
    if (_disposed) return;
    _disposed = true;
    _destructor.detach(this);
    _ffi.destroy(_handle);
  }

  void _ensureAlive() {
    if (_disposed) {
      throw StateError('MusifyNativeAudioEngine already disposed');
    }
  }
}

/// Native C++ ContextProcessor wrapper (1:1 with lo.so ContextProcessor & ContextView).
class NativeContextProcessor implements Finalizable {
  factory NativeContextProcessor() {
    final ffi = MusifyFfiBindings.instance;
    final handle = ffi.cpCreate();
    if (handle == nullptr) {
      throw StateError('musify_context_processor_create returned null');
    }
    final processor = NativeContextProcessor._(ffi, handle);
    _destructor.attach(processor, handle.cast(), detach: processor);
    return processor;
  }

  NativeContextProcessor._(this._ffi, this._handle);

  static final NativeFinalizer _destructor = NativeFinalizer(
    MusifyFfiBindings.instance.lib
        .lookup<NativeFunction<Void Function(Pointer<Void>)>>(
            'musify_context_processor_destroy')
        .cast(),
  );

  final MusifyFfiBindings _ffi;
  final Pointer<Void> _handle;
  bool _disposed = false;

  void dispose() {
    if (_disposed) return;
    _disposed = true;
    _destructor.detach(this);
    _ffi.cpDestroy(_handle);
  }

  void _ensureAlive() {
    if (_disposed) {
      throw StateError('NativeContextProcessor already disposed');
    }
  }

  bool isDelimiter(String uri) {
    final uriPtr = uri.toNativeUtf8();
    try {
      return _ffi.cpIsDelimiter(uriPtr);
    } finally {
      calloc.free(uriPtr);
    }
  }

  void setContextProto({
    required String contextUri,
    required Uint8List pageProtoBytes,
    int initialIndex = 0,
  }) {
    _ensureAlive();
    final cUriPtr = contextUri.toNativeUtf8();
    final bytesPtr = calloc<Uint8>(pageProtoBytes.length);
    bytesPtr.asTypedList(pageProtoBytes.length).setAll(0, pageProtoBytes);

    try {
      _ffi.cpSetContextProto(
        _handle,
        cUriPtr,
        bytesPtr,
        pageProtoBytes.length,
        initialIndex,
      );
    } finally {
      calloc.free(cUriPtr);
      calloc.free(bytesPtr);
    }
  }

  void setContext({
    required String contextUri,
    required String pageUrl,
    required List<ContextTrack> tracks,
    required String nextPageUrl,
    int initialIndex = 0,
  }) {
    final page = es_page.ContextPage(
      pageUrl: pageUrl,
      nextPageUrl: nextPageUrl,
      tracks: tracks.map(
        (t) => es_track.ContextTrack(
          uri: t.uri,
          uid: t.uid,
          metadata: t.metadata.entries,
        ),
      ),
    );
    setContextProto(
      contextUri: contextUri,
      pageProtoBytes: page.writeToBuffer(),
      initialIndex: initialIndex,
    );
  }

  void parseLoadedContextPageProto({
    required int iteration,
    required Uint8List pageProtoBytes,
  }) {
    _ensureAlive();
    final bytesPtr = calloc<Uint8>(pageProtoBytes.length);
    bytesPtr.asTypedList(pageProtoBytes.length).setAll(0, pageProtoBytes);

    try {
      _ffi.cpParseLoadedPageProto(
        _handle,
        iteration,
        bytesPtr,
        pageProtoBytes.length,
      );
    } finally {
      calloc.free(bytesPtr);
    }
  }

  void parseLoadedContextPage({
    required int iteration,
    required String pageUrl,
    required List<ContextTrack> tracks,
    required String nextPageUrl,
  }) {
    final page = es_page.ContextPage(
      pageUrl: pageUrl,
      nextPageUrl: nextPageUrl,
      tracks: tracks.map(
        (t) => es_track.ContextTrack(
          uri: t.uri,
          uid: t.uid,
          metadata: t.metadata.entries,
        ),
      ),
    );
    parseLoadedContextPageProto(
      iteration: iteration,
      pageProtoBytes: page.writeToBuffer(),
    );
  }

  Uint8List? getQueueProto({int maxNextCount = 50}) {
    _ensureAlive();
    final outLenPtr = calloc<Int32>();
    try {
      final bytesPtr = _ffi.cpGetQueueProto(_handle, maxNextCount, outLenPtr);
      final len = outLenPtr.value;
      if (bytesPtr == nullptr || len <= 0) return null;
      try {
        final list = Uint8List(len);
        list.setAll(0, bytesPtr.asTypedList(len));
        return list;
      } finally {
        _ffi.freeBytes(bytesPtr);
      }
    } finally {
      calloc.free(outLenPtr);
    }
  }

  es_queue.Queue? getQueue({int maxNextCount = 50}) {
    final bytes = getQueueProto(maxNextCount: maxNextCount);
    if (bytes == null || bytes.isEmpty) return null;
    return es_queue.Queue.fromBuffer(bytes);
  }

  bool skipNext() {
    _ensureAlive();
    return _ffi.cpSkipNext(_handle);
  }

  bool skipPrev() {
    _ensureAlive();
    return _ffi.cpSkipPrev(_handle);
  }

  bool skipToIndex(int index) {
    _ensureAlive();
    return _ffi.cpSkipToIndex(_handle, index);
  }

  bool skipToUri(String uri) {
    _ensureAlive();
    final uriPtr = uri.toNativeUtf8();
    try {
      return _ffi.cpSkipToUri(_handle, uriPtr);
    } finally {
      calloc.free(uriPtr);
    }
  }

  bool skipToUid(String uid) {
    _ensureAlive();
    final uidPtr = uid.toNativeUtf8();
    try {
      return _ffi.cpSkipToUid(_handle, uidPtr);
    } finally {
      calloc.free(uidPtr);
    }
  }

  void setShuffling(bool shuffle) {
    _ensureAlive();
    _ffi.cpSetShuffling(_handle, shuffle);
  }

  bool get isShuffling {
    _ensureAlive();
    return _ffi.cpIsShuffling(_handle);
  }

  bool get needsNextPage {
    _ensureAlive();
    return _ffi.cpNeedsNextPage(_handle);
  }

  String get nextPageUrl {
    _ensureAlive();
    final urlPtr = _ffi.cpGetNextPageUrl(_handle);
    if (urlPtr == nullptr) return '';
    try {
      return urlPtr.toDartString();
    } finally {
      _ffi.freeString(urlPtr);
    }
  }

  int get currentIteration {
    _ensureAlive();
    return _ffi.cpGetCurrentIteration(_handle);
  }

  int get currentIndex {
    _ensureAlive();
    return _ffi.cpGetCurrentIndex(_handle);
  }
}
