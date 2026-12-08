import 'package:flutter/material.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:musify_mu/core/offline/application/offline_availability_cubit.dart';
import 'package:musify_mu/core/offline/domain/entities/offline_states.dart';
import 'package:musify_mu/core/ui/icons/spotify_encore_icons.dart';

/// Reads an optional ancestor provider/bloc safely so isolated widget tests
/// without root offline/network providers continue rendering cleanly.
T? readOptionalOfflineProvider<T>(BuildContext context) {
  try {
    return context.read<T>();
  } catch (_) {
    return null;
  }
}

/// Resolves [OfflineContextState] for [contextUri], handling canonical Liked
/// Songs URI aliases (`spotify:collection:tracks` vs canonical playlist ID).
OfflineContextState resolveOfflineContextState(
  OfflineAvailabilityState state,
  String contextUri,
) {
  final direct = state.contextStateFor(contextUri);
  if (direct is! OfflineContextNotDownloaded) {
    return direct;
  }
  if (contextUri == 'spotify:collection:tracks' ||
      contextUri == 'spotify:internal:collection:tracks') {
    final canonical = state.contextStateFor(
      'spotify:playlist:37i9dQZF1F5p3rmiWPIYgZ',
    );
    if (canonical is! OfflineContextNotDownloaded) {
      return canonical;
    }
  } else if (contextUri == 'spotify:playlist:37i9dQZF1F5p3rmiWPIYgZ') {
    final collection = state.contextStateFor('spotify:collection:tracks');
    if (collection is! OfflineContextNotDownloaded) {
      return collection;
    }
  }
  return direct;
}

/// Resolves the effective [OfflineItemState] combining live cubit updates with
/// model-level fallbacks when the cubit has not yet emitted an entry for the URI.
OfflineItemState resolveEffectiveOfflineItemState({
  required OfflineItemState cubitState,
  required bool sawCubitState,
  required OfflineItemState fallbackItemState,
  required bool legacyIsDownloaded,
}) {
  if (cubitState is! OfflineItemNotDownloaded) {
    return cubitState;
  }
  if (sawCubitState) {
    return const OfflineItemNotDownloaded();
  }
  if (fallbackItemState is! OfflineItemNotDownloaded) {
    return fallbackItemState;
  }
  if (legacyIsDownloaded) {
    return const OfflineItemDownloaded(0, StreamQualityTier.normal);
  }
  return const OfflineItemNotDownloaded();
}

/// Resolves the effective [OfflineContextState] combining live cubit updates
/// with model-level fallbacks.
OfflineContextState resolveEffectiveOfflineContextState({
  required OfflineContextState cubitState,
  required bool sawCubitState,
  required OfflineContextState fallbackContextState,
  required bool legacyIsDownloaded,
}) {
  if (cubitState is! OfflineContextNotDownloaded) {
    return cubitState;
  }
  if (sawCubitState) {
    return const OfflineContextNotDownloaded();
  }
  if (fallbackContextState is! OfflineContextNotDownloaded) {
    return fallbackContextState;
  }
  if (legacyIsDownloaded) {
    return const OfflineContextDownloaded(0, 0);
  }
  return const OfflineContextNotDownloaded();
}

/// Compact Spotify-parity offline sync badge (`DownloadBadgeView` / `p3u`).
///
/// Shown ONLY for explicit offline sync states (`Downloaded`, `Downloading`,
/// `Waiting`, `WaitingForRedownload`, `Error`). Passively cached, head-only,
/// uncached, expired, and limit-exceeded tracks render `SizedBox.shrink()`.
class OfflineDownloadBadge extends StatefulWidget {
  final String uri;
  final bool isContext;
  final OfflineItemState fallbackItemState;
  final OfflineContextState fallbackContextState;
  final bool legacyIsDownloaded;
  final double size;
  final EdgeInsetsGeometry padding;

  const OfflineDownloadBadge.track({
    super.key,
    required String trackUri,
    this.fallbackItemState = const OfflineItemNotDownloaded(),
    this.legacyIsDownloaded = false,
    this.size = 13.0,
    this.padding = EdgeInsets.zero,
  })  : uri = trackUri,
        isContext = false,
        fallbackContextState = const OfflineContextNotDownloaded();

  const OfflineDownloadBadge.context({
    super.key,
    required String contextUri,
    this.fallbackContextState = const OfflineContextNotDownloaded(),
    this.legacyIsDownloaded = false,
    this.size = 13.0,
    this.padding = EdgeInsets.zero,
  })  : uri = contextUri,
        isContext = true,
        fallbackItemState = const OfflineItemNotDownloaded();

  @override
  State<OfflineDownloadBadge> createState() => _OfflineDownloadBadgeState();
}

class _OfflineDownloadBadgeState extends State<OfflineDownloadBadge> {
  static const Color _downloadedGreen = Color(0xFF1ED760);
  static const Color _waitingSubdued = Color(0xFFB3B3B3);
  static const Color _progressTrack = Color(0x40FFFFFF);

  bool _sawCubitItemState = false;
  bool _sawCubitContextState = false;
  String? _scheduledObservationKey;

  @override
  void didUpdateWidget(covariant OfflineDownloadBadge oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.uri != widget.uri || oldWidget.isContext != widget.isContext) {
      _sawCubitItemState = false;
      _sawCubitContextState = false;
      _scheduledObservationKey = null;
    }
  }

  void _recordCubitObservation({
    required bool isContext,
    required bool hasNonIdleState,
  }) {
    if (!hasNonIdleState) return;
    final key = '${widget.uri}|$isContext';
    if (_scheduledObservationKey == key) return;
    _scheduledObservationKey = key;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      if (isContext) {
        _sawCubitContextState = true;
      } else {
        _sawCubitItemState = true;
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    final normalizedUri = widget.uri.trim();
    final cubit = normalizedUri.isNotEmpty
        ? readOptionalOfflineProvider<OfflineAvailabilityCubit>(context)
        : null;

    if (widget.isContext) {
      if (cubit == null) {
        final effective = resolveEffectiveOfflineContextState(
          cubitState: const OfflineContextNotDownloaded(),
          sawCubitState: false,
          fallbackContextState: widget.fallbackContextState,
          legacyIsDownloaded: widget.legacyIsDownloaded,
        );
        return _wrapPadding(_buildContextBadge(effective));
      }

      return BlocSelector<OfflineAvailabilityCubit, OfflineAvailabilityState,
          OfflineContextState>(
        bloc: cubit,
        selector: (state) => resolveOfflineContextState(state, normalizedUri),
        builder: (context, cubitState) {
          final hasCubitState = cubitState is! OfflineContextNotDownloaded;
          _recordCubitObservation(
            isContext: true,
            hasNonIdleState: hasCubitState,
          );
          final effective = resolveEffectiveOfflineContextState(
            cubitState: cubitState,
            sawCubitState: _sawCubitContextState,
            fallbackContextState: widget.fallbackContextState,
            legacyIsDownloaded: widget.legacyIsDownloaded,
          );
          return _wrapPadding(_buildContextBadge(effective));
        },
      );
    }

    if (cubit == null) {
      final effective = resolveEffectiveOfflineItemState(
        cubitState: const OfflineItemNotDownloaded(),
        sawCubitState: false,
        fallbackItemState: widget.fallbackItemState,
        legacyIsDownloaded: widget.legacyIsDownloaded,
      );
      return _wrapPadding(_buildItemBadge(effective));
    }

    return BlocSelector<OfflineAvailabilityCubit, OfflineAvailabilityState,
        OfflineItemState>(
      bloc: cubit,
      selector: (state) => state.itemStateFor(normalizedUri),
      builder: (context, cubitState) {
        final hasCubitState = cubitState is! OfflineItemNotDownloaded;
        _recordCubitObservation(
          isContext: false,
          hasNonIdleState: hasCubitState,
        );
        final effective = resolveEffectiveOfflineItemState(
          cubitState: cubitState,
          sawCubitState: _sawCubitItemState,
          fallbackItemState: widget.fallbackItemState,
          legacyIsDownloaded: widget.legacyIsDownloaded,
        );
        return _wrapPadding(_buildItemBadge(effective));
      },
    );
  }

  Widget _wrapPadding(Widget? icon) {
    if (icon == null) {
      return const SizedBox.shrink();
    }
    if (widget.padding == EdgeInsets.zero) {
      return icon;
    }
    return Padding(padding: widget.padding, child: icon);
  }

  Widget? _buildItemBadge(OfflineItemState state) {
    return switch (state) {
      OfflineItemDownloaded() => SpotifyIcon.downloaded(
          key: const ValueKey<String>('offline_badge_downloaded'),
          color: _downloadedGreen,
          size: widget.size,
        ),
      OfflineItemDownloading(:final progressPercent) =>
        _buildProgressIndicator(progressPercent.toDouble()),
      OfflineItemWaiting() || OfflineItemWaitingForRedownload() =>
        SpotifyIcon.download(
          key: const ValueKey<String>('offline_badge_waiting'),
          color: _waitingSubdued,
          size: widget.size,
        ),
      OfflineItemError() => SpotifyIcon.error(
          key: const ValueKey<String>('offline_badge_error'),
          color: Colors.white,
          size: widget.size,
        ),
      OfflineItemNotDownloaded() ||
      OfflineItemExpired() ||
      OfflineItemLimitExceeded() =>
        null,
    };
  }

  Widget? _buildContextBadge(OfflineContextState state) {
    return switch (state) {
      OfflineContextDownloaded() => SpotifyIcon.downloaded(
          key: const ValueKey<String>('offline_badge_downloaded'),
          color: _downloadedGreen,
          size: widget.size,
        ),
      OfflineContextDownloading(:final progress) =>
        _buildProgressIndicator(progress.percentComplete),
      OfflineContextRequested() || OfflineContextWaiting() =>
        SpotifyIcon.download(
          key: const ValueKey<String>('offline_badge_waiting'),
          color: _waitingSubdued,
          size: widget.size,
        ),
      OfflineContextError() => SpotifyIcon.error(
          key: const ValueKey<String>('offline_badge_error'),
          color: Colors.white,
          size: widget.size,
        ),
      OfflineContextNotDownloaded() => null,
    };
  }

  Widget _buildProgressIndicator(double percentComplete) {
    final normalizedValue = percentComplete > 0.0
        ? (percentComplete / 100.0).clamp(0.0, 1.0)
        : null;
    return SizedBox(
      key: const ValueKey<String>('offline_badge_downloading'),
      width: widget.size,
      height: widget.size,
      child: CircularProgressIndicator(
        strokeWidth: 1.8,
        value: normalizedValue,
        valueColor: const AlwaysStoppedAnimation<Color>(_downloadedGreen),
        backgroundColor: _progressTrack,
      ),
    );
  }
}
