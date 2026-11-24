// Clean playback engine abstraction decoupling `lib/features/canvas/` from
// Betamax concrete player implementations (`p199p/syc.java` -> `u5a` / `w5a`).

import 'package:flutter/foundation.dart';

/// Abstract engine adapter that drives muted, looping Canvas video playback
/// into a Flutter texture surface.
///
/// Implementations (e.g. a Betamax adapter wired in Wave 2) MUST configure:
/// - `muted = true` (isolated from the main audio playback pipeline),
/// - `repeatMode = 2` looping semantics when `loop == true`, and
/// - `ASPECT_FILL` surface presentation (`syc.java:153,399,420`).
abstract interface class CanvasPlaybackEngineAdapter {
  /// Loads and begins muted Canvas playback at [startPositionMs].
  Future<void> loadAndPlayCanvas({
    required String url,
    required int startPositionMs,
    required bool loop,
  });

  /// Pauses active Canvas video decoding without destroying the loaded item.
  Future<void> pause();

  /// Resumes a previously paused Canvas video item.
  Future<void> resume();

  /// Stops active Canvas playback and releases the current item/surface binding.
  Future<void> stop();

  /// Reactive Flutter texture ID backing the active Canvas video surface,
  /// or `null` when no texture is allocated/attached.
  ValueListenable<int?> get textureIdListenable;

  /// Reactive flag flipped to `true` once the first decoded video frame has
  /// rendered (`ucl1.java:43-51` triggers the 400ms alpha fade-in).
  ValueListenable<bool> get hasFirstFrameListenable;

  /// Disposes underlying player/texture resources owned by the adapter.
  void dispose();
}
