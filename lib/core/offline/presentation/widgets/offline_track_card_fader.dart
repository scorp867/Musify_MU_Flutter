import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:musify_mu/core/network/status/bloc/network_status_bloc.dart';
import 'package:musify_mu/core/network/status/network_status.dart';
import 'package:musify_mu/core/offline/application/offline_availability_cubit.dart';
import 'package:musify_mu/core/offline/domain/entities/offline_states.dart';
import 'package:musify_mu/core/offline/presentation/widgets/offline_download_badge.dart';

/// Wraps a track or episode row/card to fade out to [offlineDimOpacity]
/// (`0.35`) strictly when literal device connectivity ([NetworkStatusBloc]) is
/// [NetworkStatus.offline] and the item is NOT offline-available.
///
/// Offline-available items (`OfflinePlayability.downloaded`,
/// `OfflinePlayability.cachedComplete`, `OfflineItemDownloaded`,
/// or [isAlwaysOfflineAvailable] local/vault files) render at full `1.0`
/// opacity and remain interactive. Unavailable faded items absorb pointer input
/// and are excluded from semantics while faded. Collections (playlists, albums,
/// shows, carousels, library entries) are intentionally not wrapped here so
/// users can still browse them offline to reach cached tracks inside.
class OfflineTrackCardFader extends StatefulWidget {
  static const double defaultOfflineDimOpacity = 0.35;

  final String uri;
  final OfflinePlayability fallbackPlayability;
  final OfflineItemState fallbackItemState;
  final bool legacyIsDownloaded;
  final bool isPlayable;
  final bool isAlwaysOfflineAvailable;
  final double offlineDimOpacity;
  final Widget child;

  const OfflineTrackCardFader({
    super.key,
    required String trackUri,
    this.fallbackPlayability = OfflinePlayability.unavailable,
    this.fallbackItemState = const OfflineItemNotDownloaded(),
    this.legacyIsDownloaded = false,
    this.isPlayable = true,
    this.isAlwaysOfflineAvailable = false,
    this.offlineDimOpacity = defaultOfflineDimOpacity,
    required this.child,
  }) : uri = trackUri;

  const OfflineTrackCardFader.track({
    super.key,
    required String trackUri,
    this.fallbackPlayability = OfflinePlayability.unavailable,
    this.fallbackItemState = const OfflineItemNotDownloaded(),
    this.legacyIsDownloaded = false,
    this.isPlayable = true,
    this.isAlwaysOfflineAvailable = false,
    this.offlineDimOpacity = defaultOfflineDimOpacity,
    required this.child,
  }) : uri = trackUri;

  @override
  State<OfflineTrackCardFader> createState() => _OfflineTrackCardFaderState();
}

class _OfflineTrackCardFaderState extends State<OfflineTrackCardFader> {
  OfflinePlayability _resolvedPlayability = OfflinePlayability.unavailable;
  bool _sawCubitItemState = false;
  String? _lastResolvedKey;
  String? _scheduledResolveKey;
  String? _scheduledObservationKey;

  @override
  void didUpdateWidget(covariant OfflineTrackCardFader oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.uri != widget.uri ||
        oldWidget.isAlwaysOfflineAvailable != widget.isAlwaysOfflineAvailable) {
      _resolvedPlayability = OfflinePlayability.unavailable;
      _sawCubitItemState = false;
      _lastResolvedKey = null;
      _scheduledResolveKey = null;
      _scheduledObservationKey = null;
    }
  }

  void _recordCubitObservation({required bool hasNonIdleState}) {
    if (!hasNonIdleState) return;
    final key = widget.uri;
    if (_scheduledObservationKey == key) return;
    _scheduledObservationKey = key;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      _sawCubitItemState = true;
    });
  }

  void _scheduleResolvePlayabilityIfNeeded({
    required OfflineAvailabilityCubit cubit,
    required OfflinePlayability snapshotPlayability,
    required bool isDeviceOffline,
    required int volatileBytes,
  }) {
    final normalizedUri = widget.uri.trim();
    if (normalizedUri.isEmpty || widget.isAlwaysOfflineAvailable) {
      return;
    }
    if (snapshotPlayability != OfflinePlayability.unavailable ||
        widget.fallbackPlayability != OfflinePlayability.unavailable) {
      return;
    }

    final resolveKey = '$normalizedUri|$isDeviceOffline|$volatileBytes';
    if (_lastResolvedKey == resolveKey || _scheduledResolveKey == resolveKey) {
      return;
    }
    _scheduledResolveKey = resolveKey;

    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || cubit.isClosed) return;
      _lastResolvedKey = resolveKey;
      unawaited(
        _resolvePlayability(cubit, normalizedUri),
      );
    });
  }

  Future<void> _resolvePlayability(
    OfflineAvailabilityCubit cubit,
    String normalizedUri,
  ) async {
    try {
      final resolved = await cubit.resolveTrackPlayability(normalizedUri);
      if (!mounted || widget.uri.trim() != normalizedUri) return;
      if (_resolvedPlayability != resolved) {
        setState(() {
          _resolvedPlayability = resolved;
        });
      }
    } catch (_) {
      // Defensive guard for isolated test fakes that omit resolveTrackPlayability.
    }
  }

  @override
  Widget build(BuildContext context) {
    if (widget.isAlwaysOfflineAvailable) {
      return _wrapOpacity(shouldFade: !widget.isPlayable);
    }

    final networkBloc = readOptionalOfflineProvider<NetworkStatusBloc>(context);
    final offlineCubit =
        readOptionalOfflineProvider<OfflineAvailabilityCubit>(context);

    if (networkBloc == null) {
      return _buildWithConnectivity(
        context,
        isDeviceOffline: false,
        offlineCubit: offlineCubit,
      );
    }

    return BlocSelector<NetworkStatusBloc, NetworkStatusState, bool>(
      bloc: networkBloc,
      selector: (state) => state.status == NetworkStatus.offline,
      builder: (context, isDeviceOffline) {
        return _buildWithConnectivity(
          context,
          isDeviceOffline: isDeviceOffline,
          offlineCubit: offlineCubit,
        );
      },
    );
  }

  Widget _buildWithConnectivity(
    BuildContext context, {
    required bool isDeviceOffline,
    required OfflineAvailabilityCubit? offlineCubit,
  }) {
    final normalizedUri = widget.uri.trim();

    if (offlineCubit == null || normalizedUri.isEmpty) {
      final isOfflineAvailable = widget.fallbackPlayability.isPlayableOffline ||
          widget.fallbackItemState is OfflineItemDownloaded ||
          widget.legacyIsDownloaded;
      return _wrapOpacity(
        shouldFade:
            !widget.isPlayable || (isDeviceOffline && !isOfflineAvailable),
      );
    }

    return BlocSelector<
        OfflineAvailabilityCubit,
        OfflineAvailabilityState,
        ({
          OfflinePlayability playability,
          OfflineItemState itemState,
          int volatileBytes,
        })>(
      bloc: offlineCubit,
      selector: (state) => (
        playability: state.playabilityFor(normalizedUri),
        itemState: state.itemStateFor(normalizedUri),
        volatileBytes: state.storageStats.volatileBytes,
      ),
      builder: (context, selected) {
        final hasCubitItem = selected.itemState is! OfflineItemNotDownloaded;
        _recordCubitObservation(hasNonIdleState: hasCubitItem);
        _scheduleResolvePlayabilityIfNeeded(
          cubit: offlineCubit,
          snapshotPlayability: selected.playability,
          isDeviceOffline: isDeviceOffline,
          volatileBytes: selected.volatileBytes,
        );

        final effectivePlayability =
            selected.playability != OfflinePlayability.unavailable
                ? selected.playability
                : (_resolvedPlayability != OfflinePlayability.unavailable
                    ? _resolvedPlayability
                    : widget.fallbackPlayability);

        final effectiveItemState = resolveEffectiveOfflineItemState(
          cubitState: selected.itemState,
          sawCubitState: _sawCubitItemState,
          fallbackItemState: widget.fallbackItemState,
          legacyIsDownloaded: widget.legacyIsDownloaded,
        );

        final isOfflineAvailable = effectivePlayability.isPlayableOffline ||
            effectiveItemState is OfflineItemDownloaded;
        return _wrapOpacity(
          shouldFade:
              !widget.isPlayable || (isDeviceOffline && !isOfflineAvailable),
        );
      },
    );
  }

  Widget _wrapOpacity({required bool shouldFade}) {
    return ExcludeSemantics(
      excluding: shouldFade,
      child: AbsorbPointer(
        absorbing: shouldFade,
        child: Opacity(
          opacity: shouldFade ? widget.offlineDimOpacity : 1.0,
          child: widget.child,
        ),
      ),
    );
  }
}
