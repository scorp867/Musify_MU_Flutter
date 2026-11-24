// 1:1 replica of Spotify Canvas playback lifecycle controller
// (`p199p/syc.java` + `p199p/ucl1.java`).

import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';

import '../../player/domain/models/context_track.dart';
import '../domain/models/canvas_metadata.dart';
import '../domain/repositories/canvas_preference_repository.dart';
import 'canvas_playback_engine_adapter.dart';
import 'canvas_playback_state.dart';

/// Deterministic random millisecond offset provider (`[0, maxExclusive)`).
typedef CanvasRandomMsGenerator = int Function(int maxExclusive);

int _defaultRandomMsGenerator(int maxExclusive) {
  if (maxExclusive <= 0) {
    return 0;
  }
  return math.Random().nextInt(maxExclusive);
}

/// Coordinates muted, looping Canvas video playback across:
/// - active [ContextTrack] metadata (`CanvasMetadata`),
/// - user [CanvasPreferenceRepository] toggle,
/// - view visibility / scroll obscuration (`setVisible`),
/// - application foreground / background lifecycle (`setAppForeground`), and
/// - Vault privacy masking (`musify_vault_masked` / `setVaultMasked`).
class CanvasPlaybackController {
  CanvasPlaybackController({
    required CanvasPlaybackEngineAdapter engineAdapter,
    required CanvasPreferenceRepository preferenceRepository,
    CanvasRandomMsGenerator? randomMsGenerator,
    bool initiallyVisible = true,
    bool initiallyForeground = true,
    bool initiallyVaultMasked = false,
  }) : _engineAdapter = engineAdapter,
       _preferenceRepository = preferenceRepository,
       _randomMsGenerator = switch (randomMsGenerator) {
         final generator? => generator,
         null => _defaultRandomMsGenerator,
       },
       _isVisible = initiallyVisible,
       _isAppForeground = initiallyForeground,
       _isVaultMasked = initiallyVaultMasked,
       _stateNotifier = ValueNotifier<CanvasPlaybackState>(const CanvasIdle()),
       _stateStreamController =
           StreamController<CanvasPlaybackState>.broadcast() {
    _preferenceRepository.isCanvasEnabledListenable.addListener(
      _onPreferenceChanged,
    );
    _engineAdapter.textureIdListenable.addListener(_onAdapterSignalChanged);
    _engineAdapter.hasFirstFrameListenable.addListener(_onAdapterSignalChanged);
  }

  /// Spotify's exact first-frame reveal fade duration (`ucl1.java:49`).
  static const Duration firstFrameFadeDuration =
      CanvasMetadata.firstFrameFadeInDuration;

  final CanvasPlaybackEngineAdapter _engineAdapter;
  final CanvasPreferenceRepository _preferenceRepository;
  final CanvasRandomMsGenerator _randomMsGenerator;
  final ValueNotifier<CanvasPlaybackState> _stateNotifier;
  final StreamController<CanvasPlaybackState> _stateStreamController;

  ContextTrack? _currentTrack;
  CanvasMetadata? _activeMetadata;
  CanvasMetadata? _loadedMetadata;
  bool _isVisible;
  bool _isAppForeground;
  bool _isVaultMasked;
  bool _isAdapterPaused = false;
  bool _isDisposed = false;
  int _operationGeneration = 0;

  /// Serializes asynchronous engine commands in FIFO order without boolean locks.
  Future<void> _serialQueue = Future<void>.value();

  /// Current immutable [CanvasPlaybackState].
  CanvasPlaybackState get state => _stateNotifier.value;

  /// Reactive listenable for UI bindings (`ValueListenableBuilder`).
  ValueListenable<CanvasPlaybackState> get stateListenable => _stateNotifier;

  /// Broadcast stream of state transitions.
  Stream<CanvasPlaybackState> get stateStream => _stateStreamController.stream;

  /// Current active video [CanvasMetadata], or `null` when ineligible.
  CanvasMetadata? get activeMetadata => _activeMetadata;

  /// Whether the Canvas surface is currently reported as visible.
  bool get isVisible => _isVisible;

  /// Whether the application is currently reported in the foreground.
  bool get isAppForeground => _isAppForeground;

  /// Whether external Vault masking is currently active.
  bool get isVaultMasked => _isVaultMasked;

  /// Updates the active [ContextTrack] and reconciles Canvas playback.
  Future<void> updateTrack(ContextTrack? track) {
    return _enqueue(() async {
      _currentTrack = track;
      await _reconcileLocked();
    });
  }

  /// Updates visibility / scroll obscuration (`syc.java:211-244,446-481`).
  Future<void> setVisible(bool visible) {
    return _enqueue(() async {
      if (_isVisible == visible) {
        return;
      }
      _isVisible = visible;
      await _reconcileLocked();
    });
  }

  /// Updates app foreground/background lifecycle state (`syc.java:146,359`).
  Future<void> setAppForeground(bool foreground) {
    return _enqueue(() async {
      if (_isAppForeground == foreground) {
        return;
      }
      _isAppForeground = foreground;
      await _reconcileLocked();
    });
  }

  /// Updates Vault privacy mask override; engaging mask stops & resets immediately.
  Future<void> setVaultMasked(bool masked) {
    return _enqueue(() async {
      if (_isVaultMasked == masked) {
        return;
      }
      _isVaultMasked = masked;
      await _reconcileLocked();
    });
  }

  /// Explicitly stops Canvas playback and returns to [CanvasIdle].
  Future<void> stop() {
    return _enqueue(() async {
      _currentTrack = null;
      await _stopAndResetLocked();
    });
  }

  /// Detaches listeners and closes state streams.
  void dispose() {
    if (_isDisposed) {
      return;
    }
    _isDisposed = true;
    _operationGeneration += 1;
    _preferenceRepository.isCanvasEnabledListenable.removeListener(
      _onPreferenceChanged,
    );
    _engineAdapter.textureIdListenable.removeListener(_onAdapterSignalChanged);
    _engineAdapter.hasFirstFrameListenable.removeListener(
      _onAdapterSignalChanged,
    );
    _stateNotifier.dispose();
    unawaited(_stateStreamController.close());
  }

  void _onPreferenceChanged() {
    if (_isDisposed) {
      return;
    }
    unawaited(_enqueue(_reconcileLocked));
  }

  void _onAdapterSignalChanged() {
    if (_isDisposed) {
      return;
    }
    final loaded = _loadedMetadata;
    if (loaded == null) {
      return;
    }

    final textureId = _engineAdapter.textureIdListenable.value;
    final hasFirstFrame = _engineAdapter.hasFirstFrameListenable.value;

    switch (_stateNotifier.value) {
      case CanvasLoading(:final metadata) when metadata == loaded:
        if (textureId != null && !_isAdapterPaused && _canPlayNow) {
          _emitState(
            CanvasReady(
              metadata,
              textureId: textureId,
              isPaused: false,
              hasFirstFrame: hasFirstFrame,
            ),
          );
        }
      case CanvasReady(:final metadata, :final isPaused)
          when metadata == loaded:
        if (textureId != null) {
          _emitState(
            CanvasReady(
              metadata,
              textureId: textureId,
              isPaused: isPaused,
              hasFirstFrame: hasFirstFrame,
            ),
          );
        } else {
          _emitState(CanvasLoading(metadata));
        }
      case CanvasPaused(:final metadata) when metadata == loaded:
        _emitState(CanvasPaused(metadata, textureId: textureId));
      case CanvasIdle() || CanvasLoading() || CanvasReady() || CanvasPaused() || CanvasError():
        break;
    }
  }

  bool get _canPlayNow => _isVisible && _isAppForeground;

  Future<void> _enqueue(Future<void> Function() task) {
    if (_isDisposed) {
      return Future<void>.value();
    }
    final next = _serialQueue.then((_) async {
      if (_isDisposed) {
        return;
      }
      await task();
    });
    _serialQueue = next.then(
      (_) {},
      onError: (Object _, StackTrace _) {
        // Errors are captured inside individual tasks and converted into
        // `CanvasError` state; keep the serial queue alive for future commands.
      },
    );
    return next;
  }

  CanvasMetadata? _resolveEligibleVideoMetadata() {
    if (_isVaultMasked) {
      return null;
    }
    if (!_preferenceRepository.isCanvasEnabled) {
      return null;
    }
    final track = _currentTrack;
    if (track == null) {
      return null;
    }
    final parsed = CanvasMetadata.fromContextTrack(track);
    if (parsed == null || !parsed.isVideo) {
      return null;
    }
    return parsed;
  }

  Future<void> _reconcileLocked() async {
    final eligible = _resolveEligibleVideoMetadata();
    if (eligible == null) {
      await _stopAndResetLocked();
      return;
    }

    final previousLoaded = _loadedMetadata;
    final bool isTrackChanged =
        previousLoaded != null && !_isSameCanvasMedia(previousLoaded, eligible);
    if (isTrackChanged) {
      await _stopAndResetLocked();
    }

    _activeMetadata = eligible;

    if (!_canPlayNow) {
      await _suspendLocked(eligible);
      return;
    }

    if (_loadedMetadata != null &&
        _isSameCanvasMedia(_loadedMetadata, eligible)) {
      if (_isAdapterPaused) {
        await _resumeLocked(eligible);
      }
      return;
    }

    await _loadAndPlayLocked(eligible);
  }

  Future<void> _stopAndResetLocked() async {
    _operationGeneration += 1;
    final hadLoaded = _loadedMetadata != null;
    final hadErrorOrActive =
        _activeMetadata != null || _stateNotifier.value is! CanvasIdle;
    _activeMetadata = null;
    _loadedMetadata = null;
    _isAdapterPaused = false;

    if (hadLoaded) {
      try {
        await _engineAdapter.stop();
      } on Object catch (error) {
        // Stopping a torn-down adapter must still reset controller to idle,
        // while reporting the failure cleanly via FlutterError in debug/test.
        FlutterError.reportError(
          FlutterErrorDetails(
            exception: error,
            library: 'canvas',
            context: ErrorDescription(
              'while stopping CanvasPlaybackEngineAdapter',
            ),
          ),
        );
      }
    }

    if (hadLoaded || hadErrorOrActive) {
      _emitState(const CanvasIdle());
    }
  }

  Future<void> _suspendLocked(CanvasMetadata metadata) async {
    if (_loadedMetadata != null &&
        _isSameCanvasMedia(_loadedMetadata, metadata)) {
      if (!_isAdapterPaused) {
        final generation = ++_operationGeneration;
        try {
          await _engineAdapter.pause();
          if (_isDisposed || generation != _operationGeneration) {
            return;
          }
          _isAdapterPaused = true;
          _emitState(
            CanvasPaused(
              metadata,
              textureId: _engineAdapter.textureIdListenable.value,
            ),
          );
        } on Object catch (error) {
          if (_isDisposed || generation != _operationGeneration) {
            return;
          }
          _emitState(CanvasError(metadata, error.toString()));
        }
      } else {
        _emitState(
          CanvasPaused(
            metadata,
            textureId: _engineAdapter.textureIdListenable.value,
          ),
        );
      }
      return;
    }

    // Track became active while obscured/backgrounded: defer decoder load
    // until visible & foreground so off-screen tracks consume zero codec slots.
    _emitState(CanvasPaused(metadata, textureId: null));
  }

  Future<void> _resumeLocked(CanvasMetadata metadata) async {
    final generation = ++_operationGeneration;
    try {
      await _engineAdapter.resume();
      if (_isDisposed || generation != _operationGeneration) {
        return;
      }
      _isAdapterPaused = false;
      final textureId = _engineAdapter.textureIdListenable.value;
      if (textureId != null) {
        _emitState(
          CanvasReady(
            metadata,
            textureId: textureId,
            isPaused: false,
            hasFirstFrame: _engineAdapter.hasFirstFrameListenable.value,
          ),
        );
      } else {
        _emitState(CanvasLoading(metadata));
      }
    } on Object catch (error) {
      if (_isDisposed || generation != _operationGeneration) {
        return;
      }
      _emitState(CanvasError(metadata, error.toString()));
    }
  }

  Future<void> _loadAndPlayLocked(CanvasMetadata metadata) async {
    final generation = ++_operationGeneration;
    _emitState(CanvasLoading(metadata));

    final int startPositionMs = metadata.usesRandomStartOffset
        ? _computeRandomOffsetMs()
        : 0;

    try {
      await _engineAdapter.loadAndPlayCanvas(
        url: metadata.url,
        startPositionMs: startPositionMs,
        loop: true,
      );
      if (_isDisposed || generation != _operationGeneration) {
        return;
      }

      _loadedMetadata = metadata;
      _isAdapterPaused = false;

      if (!_canPlayNow) {
        await _suspendLocked(metadata);
        return;
      }

      final textureId = _engineAdapter.textureIdListenable.value;
      if (textureId != null) {
        _emitState(
          CanvasReady(
            metadata,
            textureId: textureId,
            isPaused: false,
            hasFirstFrame: _engineAdapter.hasFirstFrameListenable.value,
          ),
        );
      }
    } on Object catch (error) {
      if (_isDisposed || generation != _operationGeneration) {
        return;
      }
      _loadedMetadata = null;
      _isAdapterPaused = false;
      _emitState(CanvasError(metadata, error.toString()));
    }
  }

  int _computeRandomOffsetMs() {
    final generated = _randomMsGenerator(CanvasMetadata.randomStartMaxOffsetMs);
    if (generated < 0 || generated >= CanvasMetadata.randomStartMaxOffsetMs) {
      throw RangeError.range(
        generated,
        0,
        CanvasMetadata.randomStartMaxOffsetMs - 1,
        'startPositionMs',
        'Canvas random start offset must be in [0, ${CanvasMetadata.randomStartMaxOffsetMs})',
      );
    }
    return generated;
  }

  bool _isSameCanvasMedia(CanvasMetadata? a, CanvasMetadata b) {
    if (a == null) {
      return false;
    }
    return a.trackUri == b.trackUri &&
        a.url == b.url &&
        a.id == b.id &&
        a.type == b.type;
  }

  void _emitState(CanvasPlaybackState next) {
    if (_isDisposed) {
      return;
    }
    if (_stateNotifier.value == next) {
      return;
    }
    _stateNotifier.value = next;
    if (!_stateStreamController.isClosed) {
      _stateStreamController.add(next);
    }
  }
}
