// 1:1 SharedPreferences-backed persistence store replacing Spotify's
// DataStore `"video-first-state.pb"` (`p199p/wog1.java`, `VideoFirstProto$State`).

import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../domain/models/video_first_user_state.dart';

/// Callback notified when persisted Video-First JSON is structurally corrupt.
typedef VideoFirstStateCorruptionHandler =
    void Function(Object error, StackTrace stackTrace);

/// Repository persisting [VideoFirstUserState].
abstract interface class VideoFirstStateRepository {
  /// Default SharedPreferences storage key (parallels `"video-first-state.pb"`).
  static const String storageKey = 'musicvideos_video_first_user_state';

  /// Current synchronous [VideoFirstUserState].
  VideoFirstUserState get currentState;

  /// Reactive listenable emitting state updates.
  ValueListenable<VideoFirstUserState> get stateListenable;

  /// Broadcast stream emitting state updates.
  Stream<VideoFirstUserState> get stateStream;

  /// Updates and persists the user's [VideoFirstBehaviour].
  Future<void> setBehaviour(VideoFirstBehaviour behaviour);

  /// Updates and persists video-first preference for a specific [contextUri].
  Future<void> setListVideoFirstEnabled(String contextUri, bool enabled);

  /// Updates and persists whether the user currently prefers video mode.
  Future<void> setPreferVideoMode(bool preferVideo);

  /// Records that the user tapped "Switch to video" (`jq7.java:49-53`).
  Future<void> recordSwitchToVideoTap();

  /// Increments the animated switch intro impression count (`C1684ch.java:418-424`).
  Future<void> recordSwitchIntroShown();

  /// Clears persisted user state back to [VideoFirstUserState.initial].
  Future<void> clear();

  /// Disposes stream and notifier resources owned by this repository.
  void dispose();
}

/// [SharedPreferences]-backed implementation of [VideoFirstStateRepository].
class SharedPrefsVideoFirstStateRepository
    implements VideoFirstStateRepository {
  SharedPrefsVideoFirstStateRepository(
    SharedPreferences preferences, {
    String storageKey = VideoFirstStateRepository.storageKey,
    VideoFirstStateCorruptionHandler? onCorruption,
  }) : _preferences = preferences,
       _storageKey = storageKey,
       _stateNotifier = ValueNotifier<VideoFirstUserState>(
         _loadInitialState(
           preferences,
           storageKey: storageKey,
           onCorruption: onCorruption,
         ),
       ),
       _stateStreamController =
           StreamController<VideoFirstUserState>.broadcast();

  final SharedPreferences _preferences;
  final String _storageKey;
  final ValueNotifier<VideoFirstUserState> _stateNotifier;
  final StreamController<VideoFirstUserState> _stateStreamController;
  bool _isDisposed = false;

  static VideoFirstUserState _loadInitialState(
    SharedPreferences preferences, {
    required String storageKey,
    VideoFirstStateCorruptionHandler? onCorruption,
  }) {
    final raw = preferences.getString(storageKey);
    if (raw == null || raw.isEmpty) {
      return VideoFirstUserState.initial;
    }
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! Map<Object?, Object?>) {
        throw const FormatException(
          'Persisted VideoFirstUserState root is not a JSON object',
        );
      }
      final typedMap = <String, Object?>{};
      for (final entry in decoded.entries) {
        final key = entry.key;
        if (key is! String) {
          throw const FormatException(
            'Non-string key in persisted VideoFirstUserState JSON',
          );
        }
        typedMap[key] = entry.value;
      }
      return VideoFirstUserState.fromJson(typedMap);
    } on Object catch (error, stackTrace) {
      if (onCorruption case final handler?) {
        handler(error, stackTrace);
      } else {
        FlutterError.reportError(
          FlutterErrorDetails(
            exception: error,
            stack: stackTrace,
            library: 'musicvideos',
            context: ErrorDescription(
              'while decoding persisted VideoFirstUserState "$storageKey"',
            ),
          ),
        );
      }
      return VideoFirstUserState.initial;
    }
  }

  @override
  VideoFirstUserState get currentState => _stateNotifier.value;

  @override
  ValueListenable<VideoFirstUserState> get stateListenable => _stateNotifier;

  @override
  Stream<VideoFirstUserState> get stateStream => _stateStreamController.stream;

  @override
  Future<void> setBehaviour(VideoFirstBehaviour behaviour) {
    return _persistAndEmit(
      _stateNotifier.value.copyWith(behaviour: behaviour),
    );
  }

  @override
  Future<void> setListVideoFirstEnabled(String contextUri, bool enabled) {
    if (contextUri.trim().isEmpty) {
      throw ArgumentError.value(
        contextUri,
        'contextUri',
        'Context URI must not be empty',
      );
    }
    final nextMap = Map<String, bool>.from(
      _stateNotifier.value.listVideoFirstEnabled,
    )..[contextUri] = enabled;
    return _persistAndEmit(
      _stateNotifier.value.copyWith(listVideoFirstEnabled: nextMap),
    );
  }

  @override
  Future<void> setPreferVideoMode(bool preferVideo) {
    return _persistAndEmit(
      _stateNotifier.value.copyWith(preferVideoMode: preferVideo),
    );
  }

  @override
  Future<void> recordSwitchToVideoTap() {
    return _persistAndEmit(
      _stateNotifier.value.copyWith(hasTappedSwitchToVideo: true),
    );
  }

  @override
  Future<void> recordSwitchIntroShown() {
    final currentCount = _stateNotifier.value.switchButtonIntroShownCount;
    return _persistAndEmit(
      _stateNotifier.value.copyWith(
        switchButtonIntroShownCount: currentCount + 1,
      ),
    );
  }

  @override
  Future<void> clear() async {
    _ensureActive();
    await _preferences.remove(_storageKey);
    if (_isDisposed) {
      return;
    }
    _emit(VideoFirstUserState.initial);
  }

  @override
  void dispose() {
    if (_isDisposed) {
      return;
    }
    _isDisposed = true;
    _stateNotifier.dispose();
    unawaited(_stateStreamController.close());
  }

  Future<void> _persistAndEmit(VideoFirstUserState next) async {
    _ensureActive();
    final encoded = jsonEncode(next.toJson());
    final saved = await _preferences.setString(_storageKey, encoded);
    if (!saved) {
      throw StateError('Failed to persist VideoFirstUserState "$_storageKey"');
    }
    if (_isDisposed) {
      return;
    }
    _emit(next);
  }

  void _emit(VideoFirstUserState next) {
    if (_stateNotifier.value == next) {
      return;
    }
    _stateNotifier.value = next;
    if (!_stateStreamController.isClosed) {
      _stateStreamController.add(next);
    }
  }

  void _ensureActive() {
    if (_isDisposed) {
      throw StateError('SharedPrefsVideoFirstStateRepository is disposed');
    }
  }
}
