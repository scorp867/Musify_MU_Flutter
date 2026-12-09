// ============================================================================
// 1:1 Replica of Spotify Now Playing Screen (`com.spotify.nowplaying`)
// Sources:
// - Decompiled Java:
//   - `p199p/nhr.java:501-507,513-567` (`connect_entry_point_stub`, `accessory_row`)
//   - `p199p/ac0.java:51-53` (`device_picker_button` -> `devicepicker view`)
//   - `p199p/es81.java:1678-1682` (`spotify:connect-device-picker`, `spotify:internal:gaia-picker`)
//   - `p199p/rrs0.java:28-31` -> `p199p/jhe0.java:63-79` -> `p199p/srs0.java:13-16`
//     -> `p199p/e9o0.java:133-145` -> `p199p/p1r0.java:209` (100ms live position ticker
//     computed from `PlayerState.position(System.currentTimeMillis())`)
//   - `com/spotify/player/model/PlayerState.java:140-145` (`position(long)`)
// - Native binary (`liborbit-jni-spotify.so` arm64):
//   - `ConnectPlayer::playerState` @ `0xda97a0..0xda97b4` (serves clock-adjusted
//     Dealer `timestamp`, `position_as_of_timestamp`, `playback_speed`, `duration`
//     once per state transition without periodic native ticks)
// ============================================================================

import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart' hide RepeatMode;
import 'package:flutter/scheduler.dart';
import 'package:flutter/services.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:musify_mu/core/color/eased_gradient.dart';
import 'package:musify_mu/core/kodiak/dataloader/data_pool.dart';
import 'package:musify_mu/features/player/domain/models/lyrics/lyrics.dart';
import 'package:musify_mu/core/ubi/data/lifecycle/page_instance_id_holder.dart';
import 'package:musify_mu/core/ubi/domain/logging/ubi_logger.dart';
import 'package:musify_mu/core/ubi/domain/models/page_instance_id.dart';
import 'package:musify_mu/features/betamax/betamax.dart';
import 'package:musify_mu/features/canvas/canvas.dart';
import 'package:musify_mu/features/connect/application/mobius/connect_mobius_controller.dart';
import 'package:musify_mu/features/connect/domain/services/connect_output_status_policy.dart';
import 'package:musify_mu/features/home_feed/domain/models/traits/track_v4/track_v4.dart';
import 'package:musify_mu/features/musicvideos/musicvideos.dart';
import 'package:musify_mu/features/player/data/queue/context_track_extensions.dart';
import 'package:musify_mu/features/player/domain/policies/spotify_track_eligibility_policy.dart';
import 'package:musify_mu/features/player/domain/repositories/lyrics_repository.dart';
import 'package:musify_mu/features/player/domain/repositories/scrollsita_repository.dart';

import '../../application/queue/player_queue_bloc.dart';
import '../../application/scroll/now_playing_scroll_bloc.dart';
import '../../data/logging/player_logging_params_factory.dart';
import '../../domain/commands/options/logging_params.dart';
import '../../domain/models/context_track.dart';
import '../../domain/models/now_playing_view_model.dart';
import '../../domain/models/scroll_card_descriptor.dart';
import '../scroll/scroll_card_registry.dart';
import '../widgets/peek_scroll_view.dart';
import '../widgets/player_artwork.dart';
import '../widgets/player_controls.dart';
import '../widgets/player_header.dart';
import '../widgets/player_metadata.dart';
import '../widgets/player_sections.dart';
import '../widgets/player_sheets.dart';
import '../widgets/player_theme.dart';
import '../widgets/pull_to_dismiss_scaffold.dart';
import '../widgets/queue_controls_layout.dart';
import 'fullscreen_lyrics_screen.dart';
import 'queue_sheet_screen.dart';

/// Full-screen edge-to-edge Now Playing screen replicating Spotify NowPlaying
/// 1:1 with pure Mobius loop state controller and reactive cards pipeline.
///
/// Citations:
/// - Decompiled Java: `p199p/nhr.java` (lines 501-507: `connect_entry_point_stub`; lines 513-567: `accessory_row`)
/// - Decompiled Java: `p199p/ac0.java` (lines 51-53: `device_picker_button` -> `devicepicker view`)
/// - Decompiled Java: `p199p/es81.java` (lines 1678-1682: `spotify:connect-device-picker`, `spotify:internal:gaia-picker`)
class PlayerScreen extends StatefulWidget {
  final String title;
  final String artist;
  final String album;
  final Duration duration;
  final String? imageUrl;
  final PlayerQueueMobiusController? queueBloc;
  final ContextTrack? currentTrack;
  final ConnectMobiusController? connectController;
  final NowPlayingScrollController? scrollController;
  final ScrollSitaRepository? scrollSitaRepository;
  final LyricsRepository? lyricsRepository;
  final DataPool? dataPool;
  final ConnectOutputStatusPolicy? outputStatusPolicy;
  final UbiLogger? ubiLogger;
  final PlayerLoggingParamsFactory? loggingParamsFactory;
  final PageInstanceIdHolder? pageInstanceIdHolder;
  final ContextPlayerVideoCoordinator? videoCoordinator;
  final VideoSurfaceManager? videoSurfaceManager;
  final VideoDisablingController? videoDisablingController;
  final BetamaxOrientationBridge? orientationBridge;
  final CanvasPlaybackController? canvasPlaybackController;
  final VideoSwitchController? videoSwitchController;
  final int Function() nowEpochMsProvider;

  static int defaultNowEpochMs() => DateTime.now().millisecondsSinceEpoch;

  const PlayerScreen({
    super.key,
    this.title = '',
    this.artist = '',
    this.album = '',
    this.duration = Duration.zero,
    this.imageUrl,
    this.queueBloc,
    this.currentTrack,
    this.connectController,
    this.scrollController,
    this.scrollSitaRepository,
    this.lyricsRepository,
    this.dataPool,
    this.outputStatusPolicy,
    this.ubiLogger,
    this.loggingParamsFactory,
    this.pageInstanceIdHolder,
    this.videoCoordinator,
    this.videoSurfaceManager,
    this.videoDisablingController,
    this.orientationBridge,
    this.canvasPlaybackController,
    this.videoSwitchController,
    this.nowEpochMsProvider = defaultNowEpochMs,
  });

  static bool _isOpen = false;

  /// Launches the Now Playing view as a full-screen edge-to-edge window with
  /// native Spotify transition curves and single-top route guarding.
  static Future<void> show(
    BuildContext context, {
    String title = '',
    String artist = '',
    String album = '',
    Duration duration = Duration.zero,
    String? imageUrl,
    PlayerQueueMobiusController? queueBloc,
    ContextTrack? currentTrack,
    ConnectMobiusController? connectController,
    NowPlayingScrollController? scrollController,
    ScrollSitaRepository? scrollSitaRepository,
    LyricsRepository? lyricsRepository,
    DataPool? dataPool,
    ConnectOutputStatusPolicy? outputStatusPolicy,
    UbiLogger? ubiLogger,
    PlayerLoggingParamsFactory? loggingParamsFactory,
    PageInstanceIdHolder? pageInstanceIdHolder,
    ContextPlayerVideoCoordinator? videoCoordinator,
    VideoSurfaceManager? videoSurfaceManager,
    VideoDisablingController? videoDisablingController,
    BetamaxOrientationBridge? orientationBridge,
    CanvasPlaybackController? canvasPlaybackController,
    VideoSwitchController? videoSwitchController,
  }) async {
    if (_isOpen) return;
    _isOpen = true;

    final effectiveBloc = switch (queueBloc) {
      final b? => b,
      null => context.read<PlayerQueueBloc?>(),
    };
    final effectiveConnectController = switch (connectController) {
      final c? => c,
      null => context.read<ConnectMobiusController?>(),
    };
    final effectiveScrollController = switch (scrollController) {
      final s? => s,
      null => context.read<NowPlayingScrollController?>(),
    };
    final effectiveScrollSitaRepository = switch (scrollSitaRepository) {
      final r? => r,
      null => context.read<ScrollSitaRepository?>(),
    };
    final effectiveLyricsRepository = switch (lyricsRepository) {
      final r? => r,
      null => context.read<LyricsRepository?>(),
    };
    final effectiveDataPool = switch (dataPool) {
      final d? => d,
      null => context.read<DataPool?>(),
    };
    final effectivePolicy = switch (outputStatusPolicy) {
      final p? => p,
      null => context.read<ConnectOutputStatusPolicy?>(),
    };
    final effectiveUbiLogger = switch (ubiLogger) {
      final l? => l,
      null => context.read<UbiLogger?>(),
    };
    final effectiveLoggingFactory = switch (loggingParamsFactory) {
      final f? => f,
      null => context.read<PlayerLoggingParamsFactory?>(),
    };
    final effectivePageHolder = switch (pageInstanceIdHolder) {
      final h? => h,
      null => context.read<PageInstanceIdHolder?>(),
    };
    final effectiveVideoCoordinator = switch (videoCoordinator) {
      final v? => v,
      null => context.read<ContextPlayerVideoCoordinator?>(),
    };
    final effectiveVideoSurfaceManager = switch (videoSurfaceManager) {
      final m? => m,
      null => context.read<VideoSurfaceManager?>(),
    };
    final effectiveVideoDisablingController =
        switch (videoDisablingController) {
      final d? => d,
      null => context.read<VideoDisablingController?>(),
    };
    final effectiveOrientationBridge = switch (orientationBridge) {
      final o? => o,
      null => context.read<BetamaxOrientationBridge?>(),
    };
    final effectiveCanvasController = switch (canvasPlaybackController) {
      final c? => c,
      null => context.read<CanvasPlaybackController?>(),
    };
    final effectiveVideoSwitchController = switch (videoSwitchController) {
      final s? => s,
      null => context.read<VideoSwitchController?>(),
    };

    try {
      await Navigator.of(context, rootNavigator: true).push(
        PageRouteBuilder<void>(
          opaque: false,
          barrierDismissible: false,
          barrierColor: Colors.black.withValues(alpha: 0.70),
          transitionDuration: const Duration(milliseconds: 320),
          reverseTransitionDuration: const Duration(milliseconds: 280),
          pageBuilder: (context, animation, secondaryAnimation) {
            return PlayerScreen(
              title: title,
              artist: artist,
              album: album,
              duration: duration,
              imageUrl: imageUrl,
              queueBloc: effectiveBloc,
              currentTrack: currentTrack,
              connectController: effectiveConnectController,
              scrollController: effectiveScrollController,
              scrollSitaRepository: effectiveScrollSitaRepository,
              lyricsRepository: effectiveLyricsRepository,
              dataPool: effectiveDataPool,
              outputStatusPolicy: effectivePolicy,
              ubiLogger: effectiveUbiLogger,
              loggingParamsFactory: effectiveLoggingFactory,
              pageInstanceIdHolder: effectivePageHolder,
              videoCoordinator: effectiveVideoCoordinator,
              videoSurfaceManager: effectiveVideoSurfaceManager,
              videoDisablingController: effectiveVideoDisablingController,
              orientationBridge: effectiveOrientationBridge,
              canvasPlaybackController: effectiveCanvasController,
              videoSwitchController: effectiveVideoSwitchController,
            );
          },
          transitionsBuilder: (context, animation, secondaryAnimation, child) {
            const curve = Cubic(0.3, 0.0, 0.0, 1.0);
            final slideAnimation = Tween<Offset>(
              begin: const Offset(0.0, 1.0),
              end: Offset.zero,
            ).animate(
              CurvedAnimation(
                parent: animation,
                curve: curve,
                reverseCurve: curve,
              ),
            );
            return SlideTransition(
              position: slideAnimation,
              child: child,
            );
          },
        ),
      );
    } finally {
      _isOpen = false;
    }
  }

  @override
  State<PlayerScreen> createState() => _PlayerScreenState();
}

class _PlayerScreenState extends State<PlayerScreen>
    with SingleTickerProviderStateMixin {
  final GlobalKey<PeekScrollViewState> _peekScrollKey =
      GlobalKey<PeekScrollViewState>();

  final ValueNotifier<Duration?> _dragNotifier = ValueNotifier<Duration?>(null);
  final ValueNotifier<Duration> _positionNotifier =
      ValueNotifier<Duration>(Duration.zero);
  Duration? _pendingSeekTarget;
  String? _pendingSeekTrackUri;
  int? _pendingSeekRequestedEpochMs;
  int? _pendingSeekBaselineTimestamp;
  int? _pendingSeekBaselinePositionAsOfTimestamp;
  String? _pendingSeekBaselineErrorMessage;
  Timer? _pendingSeekExpiryTimer;
  final ValueNotifier<bool> _showStickyVideoHeaderNotifier =
      ValueNotifier<bool>(false);
  Ticker? _positionTicker;
  Duration? _lastTick;

  PlayerQueueMobiusController? _boundQueueBloc;
  NowPlayingScrollController? _scrollBloc;
  NowPlayingScrollController? _ownedScrollBloc;
  CanvasPlaybackController? _boundCanvasController;
  String? _lastCanvasTrackSignature;
  ScrollCardRegistry _cardRegistry = ScrollCardRegistry();
  DataPool? _dataPool;
  String _currentTrackId = '';
  String _currentArtistUri = '';
  ValueNotifier<FullscreenLyricsViewData>? _fullscreenLyricsNotifier;

  static const double _stickyVideoHeaderScrollThreshold = 200.0;

  NowPlayingTransportPhase _transportPhase = NowPlayingTransportPhase.paused;
  bool _isFavorite = false;
  QueueShuffleMode _shuffleMode = QueueShuffleMode.none;
  QueueRepeatMode _repeatMode = QueueRepeatMode.none;

  PageInstanceId _pageInstanceId = PageInstanceIdHolder.generateNew();

  PageInstanceId get pageInstanceId => _pageInstanceId;

  static const Color _topGradientColor = Color(0xFF1E3264);

  static final Decoration _tier1Decoration = BoxDecoration(
    gradient: EasedGradient.build(
      topColor: _topGradientColor,
      bottomColor: const Color(0xFF121212),
    ),
  );

  PlayerQueueMobiusController? _resolveQueueBloc() {
    if (widget.queueBloc case final explicit?) {
      return explicit;
    }
    return context.read<PlayerQueueBloc?>();
  }

  ConnectMobiusController? _resolveConnectController() {
    if (widget.connectController case final explicit?) {
      return explicit;
    }
    return context.read<ConnectMobiusController?>();
  }

  ConnectOutputStatusPolicy _resolveOutputStatusPolicy() {
    if (widget.outputStatusPolicy case final explicit?) {
      return explicit;
    }
    if (context.read<ConnectOutputStatusPolicy?>() case final provided?) {
      return provided;
    }
    return ConnectOutputStatusPolicy.instance;
  }

  UbiLogger? _resolveUbiLogger() {
    if (widget.ubiLogger case final explicit?) {
      return explicit;
    }
    return context.read<UbiLogger?>();
  }

  PlayerLoggingParamsFactory? _resolveLoggingParamsFactory() {
    if (widget.loggingParamsFactory case final explicit?) {
      return explicit;
    }
    return context.read<PlayerLoggingParamsFactory?>();
  }

  PageInstanceIdHolder? _resolvePageInstanceIdHolder() {
    if (widget.pageInstanceIdHolder case final explicit?) {
      return explicit;
    }
    return context.read<PageInstanceIdHolder?>();
  }

  DataPool? _resolveDataPool() {
    if (widget.dataPool case final explicit?) {
      return explicit;
    }
    return context.read<DataPool?>();
  }

  ScrollSitaRepository? _resolveScrollSitaRepository() {
    if (widget.scrollSitaRepository case final explicit?) {
      return explicit;
    }
    return context.read<ScrollSitaRepository?>();
  }

  LyricsRepository? _resolveLyricsRepository() {
    if (widget.lyricsRepository case final explicit?) {
      return explicit;
    }
    return context.read<LyricsRepository?>();
  }

  ContextPlayerVideoCoordinator? _resolveVideoCoordinator() {
    if (widget.videoCoordinator case final explicit?) {
      return explicit;
    }
    return context.read<ContextPlayerVideoCoordinator?>();
  }

  VideoSurfaceManager? _resolveVideoSurfaceManager() {
    if (widget.videoSurfaceManager case final explicit?) {
      return explicit;
    }
    return context.read<VideoSurfaceManager?>();
  }

  VideoDisablingController? _resolveVideoDisablingController() {
    if (widget.videoDisablingController case final explicit?) {
      return explicit;
    }
    return context.read<VideoDisablingController?>();
  }

  BetamaxOrientationBridge? _resolveOrientationBridge() {
    if (widget.orientationBridge case final explicit?) {
      return explicit;
    }
    return context.read<BetamaxOrientationBridge?>();
  }

  CanvasPlaybackController? _resolveCanvasPlaybackController() {
    if (widget.canvasPlaybackController case final explicit?) {
      return explicit;
    }
    return context.read<CanvasPlaybackController?>();
  }

  VideoSwitchController? _resolveVideoSwitchController() {
    if (widget.videoSwitchController case final explicit?) {
      return explicit;
    }
    return context.read<VideoSwitchController?>();
  }

  ContextTrack? _resolveActiveTrack(PlayerQueueState? queueState) {
    if (queueState?.nowPlaying case final track?) {
      return track;
    }
    if (queueState?.currentTrack case final track?) {
      return track;
    }
    return widget.currentTrack;
  }

  void _syncCanvasForViewModel(
    NowPlayingViewModel vm,
    ContextTrack? activeTrack,
  ) {
    final canvasCtrl = _resolveCanvasPlaybackController();
    if (!identical(_boundCanvasController, canvasCtrl)) {
      if (_lastCanvasTrackSignature != null) {
        if (_boundCanvasController case final previous?) {
          unawaited(previous.stop());
        }
      }
      _boundCanvasController = canvasCtrl;
      _lastCanvasTrackSignature = null;
    }
    if (canvasCtrl == null) {
      return;
    }

    final CanvasMetadata? eligibleCanvas = switch (vm.canvasMetadata) {
      final meta?
          when !vm.isVaultMasked && !vm.isVideoFirstMode && meta.isVideo =>
        meta,
      _ => null,
    };

    if (eligibleCanvas == null || activeTrack == null) {
      if (_lastCanvasTrackSignature != null) {
        _lastCanvasTrackSignature = null;
        unawaited(canvasCtrl.updateTrack(null));
      }
      return;
    }

    final signature =
        '${activeTrack.uri}|${eligibleCanvas.id}|${eligibleCanvas.url}';
    if (_lastCanvasTrackSignature != signature) {
      _lastCanvasTrackSignature = signature;
      unawaited(canvasCtrl.updateTrack(activeTrack));
    }
  }

  NowPlayingScrollController _resolveOrAllocateScrollController() {
    if (widget.scrollController case final explicit?) {
      return explicit;
    }
    if (context.read<NowPlayingScrollController?>() case final provided?) {
      return provided;
    }
    if (_ownedScrollBloc case final existingOwned?) {
      return existingOwned;
    }
    final created = NowPlayingScrollController(
      scrollSitaRepository: _resolveScrollSitaRepository(),
      lyricsRepository: _resolveLyricsRepository(),
    );
    _ownedScrollBloc = created;
    return created;
  }

  NowPlayingScrollController get _requireScrollBloc {
    if (_scrollBloc case final active?) {
      return active;
    }
    throw StateError('PlayerScreen NowPlayingScrollController is not bound');
  }

  LoggingParams? _logPlayerInteraction(
    String elementPath, [
    String actionName = 'hit',
  ]) {
    if (_resolveUbiLogger() case final ubiLogger?) {
      final result = ubiLogger.logInteraction(
        UbiInteractionElement(
          elementPath: elementPath,
          actionName: actionName,
        ),
      );
      if (_resolveLoggingParamsFactory() case final factory?) {
        return factory.createFromInteractionResult(result);
      }
    }
    return null;
  }

  Duration _sampleQueuePosition(PlayerQueueState? queueState) {
    if (queueState case final state?) {
      return Duration(milliseconds: state.positionAt(widget.nowEpochMsProvider()));
    }
    return Duration.zero;
  }

  NowPlayingViewModel _computeViewModel(PlayerQueueState? queueState) {
    final vm = NowPlayingViewModel.fromPlayerQueueState(
      queueState,
      fallbackTrack: widget.currentTrack,
      fallbackTitle: widget.title,
      fallbackArtist: widget.artist,
      fallbackAlbum: widget.album,
      fallbackDuration: widget.duration,
      fallbackImageUrl: widget.imageUrl,
    );
    if (queueState != null) {
      return vm.copyWith(position: _sampleQueuePosition(queueState));
    }
    return vm;
  }

  /// Resolves the canonical Spotify artist URI for an eligible Spotify song,
  /// checking track metadata first and falling back to cached [TrackV4] in
  /// [_dataPool]. Always returns `''` for local and Private Vault tracks.
  String _resolveEffectiveArtistUri(NowPlayingViewModel vm) {
    if (!vm.isSpotifySong) {
      return '';
    }
    if (vm.artistUri.isNotEmpty) {
      return vm.artistUri;
    }
    final pool = _dataPool;
    if (pool == null || vm.trackId.isEmpty) {
      return '';
    }
    final canonicalTrackUri = 'spotify:track:${vm.trackId}';
    final trackV4 = pool.getTrait<TrackV4>(canonicalTrackUri);
    if (trackV4 != null && trackV4.artists.isNotEmpty) {
      if (SpotifyTrackEligibilityPolicy.resolveCanonicalSpotifyArtistUri(
            trackV4.artists.first.uri,
          )
          case final resolved?) {
        return resolved;
      }
    }
    return '';
  }

  void _dispatchScrollIntentForViewModel(
    NowPlayingViewModel vm, {
    required NowPlayingScrollController scrollCtrl,
    bool forceRetry = false,
  }) {
    if (!vm.isSpotifySong || vm.trackId.isEmpty) {
      _currentTrackId = '';
      _currentArtistUri = '';
      scrollCtrl.add(const ClearNowPlayingScroll());
      return;
    }

    final resolvedArtistUri = _resolveEffectiveArtistUri(vm);
    final trackChanged = vm.trackId != _currentTrackId;
    final artistEnriched =
        resolvedArtistUri.isNotEmpty && resolvedArtistUri != _currentArtistUri;

    if (trackChanged || artistEnriched || forceRetry) {
      _currentTrackId = vm.trackId;
      _currentArtistUri = resolvedArtistUri;
      scrollCtrl.add(
        FetchNowPlayingScroll(_currentTrackId, _currentArtistUri),
      );
    }
  }

  @override
  void initState() {
    super.initState();
    _pageInstanceId = PageInstanceIdHolder.generateNew();
    if (_resolvePageInstanceIdHolder() case final holder?) {
      holder.update(_pageInstanceId);
    }

    if (_resolveUbiLogger() case final ubiLogger?) {
      ubiLogger.logImpression(
        const UbiImpressionElement(
          elementPath: 'now_playing_screen',
        ),
      );
    }

    final effectiveQueueBloc = _resolveQueueBloc();
    _boundQueueBloc = effectiveQueueBloc;

    final initialVm = _computeViewModel(effectiveQueueBloc?.state);
    _positionNotifier.value = initialVm.position;
    _transportPhase = initialVm.transportPhase;

    _dataPool = _resolveDataPool();
    _cardRegistry = ScrollCardRegistry(dataPool: _dataPool);

    final scrollCtrl = _resolveOrAllocateScrollController();
    _scrollBloc = scrollCtrl;
    scrollCtrl.addListener(_onScrollStateChanged);

    _syncCardRegistry();

    // 1:1 with Spotify `p199p/rrs0.java` -> `p199p/jhe0.java:63-79` ->
    // `p199p/srs0.java:13-16` -> `p199p/p1r0.java:209` (100ms live position ticker).
    // Sampling immediately on first tick (`prevTick == null`) and guarding
    // `elapsed < prevTick` ensures restarting the ticker after pause/buffering
    // never stalls waiting for `elapsed` to pass a stale `_lastTick`.
    final ticker = createTicker((elapsed) {
      final prevTick = _lastTick;
      if (prevTick == null ||
          elapsed < prevTick ||
          elapsed - prevTick >= const Duration(milliseconds: 100)) {
        _lastTick = elapsed;
        if (_dragNotifier.value == null && mounted) {
          if (_boundQueueBloc case final activeBloc?) {
            final nextPos = _resolveAuthoritativePosition(activeBloc.state);
            if (_positionNotifier.value != nextPos) {
              _positionNotifier.value = nextPos;
            }
          }
        }
      }
    });
    _positionTicker = ticker;
    _syncTickerForTransportPhase(_transportPhase);

    _dispatchScrollIntentForViewModel(
      initialVm,
      scrollCtrl: scrollCtrl,
      forceRetry: initialVm.isSpotifySong && initialVm.trackId.isNotEmpty,
    );

    _syncCanvasForViewModel(
      initialVm,
      _resolveActiveTrack(effectiveQueueBloc?.state),
    );

    effectiveQueueBloc?.addListener(_onQueueStateChanged);
  }

  @override
  void didUpdateWidget(covariant PlayerScreen oldWidget) {
    super.didUpdateWidget(oldWidget);
    final nextQueueBloc = _resolveQueueBloc();
    if (!identical(_boundQueueBloc, nextQueueBloc)) {
      _boundQueueBloc?.removeListener(_onQueueStateChanged);
      _boundQueueBloc = nextQueueBloc;
      nextQueueBloc?.addListener(_onQueueStateChanged);
      final reboundVm = _computeViewModel(nextQueueBloc?.state);
      _transportPhase = reboundVm.transportPhase;
      if (_dragNotifier.value == null) {
        _positionNotifier.value = _resolveAuthoritativePosition(
          nextQueueBloc?.state,
        );
      }
      _syncTickerForTransportPhase(reboundVm.transportPhase);
    }

    final nextDataPool = _resolveDataPool();
    if (!identical(_dataPool, nextDataPool)) {
      _dataPool = nextDataPool;
      _cardRegistry = ScrollCardRegistry(dataPool: _dataPool);
    }

    final repositoriesChangedForOwned =
        widget.scrollController == null &&
        (widget.scrollSitaRepository != oldWidget.scrollSitaRepository ||
            widget.lyricsRepository != oldWidget.lyricsRepository);

    if (widget.scrollController != oldWidget.scrollController ||
        repositoriesChangedForOwned) {
      _scrollBloc?.removeListener(_onScrollStateChanged);
      if (widget.scrollController != null || repositoriesChangedForOwned) {
        if (_ownedScrollBloc case final owned?) {
          unawaited(owned.close());
          _ownedScrollBloc = null;
        }
      }
      final nextScroll = _resolveOrAllocateScrollController();
      _scrollBloc = nextScroll;
      nextScroll.addListener(_onScrollStateChanged);
      final vm = _computeViewModel(_boundQueueBloc?.state);
      _dispatchScrollIntentForViewModel(
        vm,
        scrollCtrl: nextScroll,
        forceRetry: vm.isSpotifySong && vm.trackId.isNotEmpty,
      );
    } else if (widget.currentTrack != oldWidget.currentTrack) {
      final vm = _computeViewModel(_boundQueueBloc?.state);
      _dispatchScrollIntentForViewModel(vm, scrollCtrl: _requireScrollBloc);
    }

    final latestVm = _computeViewModel(_boundQueueBloc?.state);
    _syncCanvasForViewModel(
      latestVm,
      _resolveActiveTrack(_boundQueueBloc?.state),
    );
    if (!latestVm.isVideoFirstMode && _showStickyVideoHeaderNotifier.value) {
      _showStickyVideoHeaderNotifier.value = false;
    }

    _syncCardRegistry();
    _syncFullscreenLyricsNotifier();
  }

  @override
  void dispose() {
    if (_lastCanvasTrackSignature != null) {
      _lastCanvasTrackSignature = null;
      if (_boundCanvasController case final canvasCtrl?) {
        unawaited(canvasCtrl.stop());
      }
    }
    _boundCanvasController = null;
    _boundQueueBloc?.removeListener(_onQueueStateChanged);
    _boundQueueBloc = null;
    _scrollBloc?.removeListener(_onScrollStateChanged);
    _scrollBloc = null;
    if (_ownedScrollBloc case final owned?) {
      _ownedScrollBloc = null;
      unawaited(owned.close());
    }
    _pendingSeekExpiryTimer?.cancel();
    _pendingSeekExpiryTimer = null;
    _fullscreenLyricsNotifier = null;
    _positionTicker?.dispose();
    _positionTicker = null;
    _showStickyVideoHeaderNotifier.dispose();
    _positionNotifier.dispose();
    _dragNotifier.dispose();
    super.dispose();
  }

  TrackLyrics? _currentLyrics() {
    final scrollState = _scrollBloc?.state;
    if (scrollState is NowPlayingScrollLoaded) {
      return scrollState.lyrics;
    }
    return null;
  }

  FullscreenLyricsViewData _buildFullscreenLyricsData() {
    final queueState = _boundQueueBloc?.state;
    final vm = _computeViewModel(queueState);
    final lyrics = vm.isSpotifySong ? _currentLyrics() : null;
    final trackUri = vm.isSpotifySong
        ? (vm.trackUri.isNotEmpty
              ? vm.trackUri
              : (_currentTrackId.isNotEmpty
                    ? 'spotify:track:$_currentTrackId'
                    : ''))
        : '';
    return FullscreenLyricsViewData(
      trackUri: trackUri,
      title: vm.title,
      artist: vm.artist,
      imageUrl: vm.imageUrl,
      duration: vm.duration,
      transportPhase: _boundQueueBloc != null
          ? vm.transportPhase
          : _transportPhase,
      canSkipNext: vm.canSkipNext,
      canSkipPrevious: vm.canSkipPrev,
      lyrics: lyrics,
    );
  }

  void _syncFullscreenLyricsNotifier() {
    if (_fullscreenLyricsNotifier case final notifier?) {
      final next = _buildFullscreenLyricsData();
      if (notifier.value != next) {
        notifier.value = next;
      }
    }
  }

  void _syncCardRegistry() {
    final vm = _computeViewModel(_boundQueueBloc?.state);
    final lyrics = vm.isSpotifySong ? _currentLyrics() : null;

    _cardRegistry.registerDefaultCards(
      defaultArtistName: vm.artist,
      lyrics: lyrics,
      positionListenable: _positionNotifier,
      enableSpotifyDataPool: vm.isSpotifySong,
      onTapLyrics: _onExpandLyrics,
      onShowAllCredits: _onShowAllCreditsFromCard,
      onShowAllEvents: _noopCallback,
    );
  }

  static void _noopCallback() {}

  void _onShowAllCreditsFromCard() {
    if (!mounted) {
      return;
    }
    final vm = _computeViewModel(_boundQueueBloc?.state);
    _showCreditsDetailSheet(
      context,
      title: vm.title,
      artist: vm.artist,
      album: vm.album,
      duration: vm.duration,
    );
  }

  void _onScrollStateChanged() {
    _syncCardRegistry();
    _syncFullscreenLyricsNotifier();
  }

  void _onQueueStateChanged() {
    if (_boundQueueBloc case final bloc?) {
      final vm = _computeViewModel(bloc.state);
      final previousPhase = _transportPhase;
      if (vm.transportPhase != _transportPhase) {
        setState(() {
          _transportPhase = vm.transportPhase;
        });
      }
      _syncTickerForTransportPhase(vm.transportPhase);
      if (_dragNotifier.value == null) {
        _positionNotifier.value = _resolveAuthoritativePosition(bloc.state);
      }
      if (_scrollBloc case final scrollCtrl?) {
        final bufferingJustFinished =
            previousPhase ==
                NowPlayingTransportPhase.bufferingUnplayedSegment &&
            vm.transportPhase == NowPlayingTransportPhase.playing &&
            scrollCtrl.state is! NowPlayingScrollLoaded;
        _dispatchScrollIntentForViewModel(
          vm,
          scrollCtrl: scrollCtrl,
          forceRetry: bufferingJustFinished,
        );
      }
      _syncCanvasForViewModel(vm, _resolveActiveTrack(bloc.state));
      if (!vm.isVideoFirstMode && _showStickyVideoHeaderNotifier.value) {
        _showStickyVideoHeaderNotifier.value = false;
      }
      _syncCardRegistry();
      _syncFullscreenLyricsNotifier();
    }
  }

  void _syncTickerForTransportPhase(NowPlayingTransportPhase phase) {
    final ticker = _positionTicker;
    if (ticker == null) {
      return;
    }
    switch (phase) {
      case NowPlayingTransportPhase.playing:
        if (!ticker.isActive) {
          _lastTick = null;
          ticker.start();
        }
      case NowPlayingTransportPhase.paused:
      case NowPlayingTransportPhase.bufferingUnplayedSegment:
        if (ticker.isActive) {
          ticker.stop();
        }
        _lastTick = null;
    }
  }

  @override
  Widget build(BuildContext context) {
    final bloc = _boundQueueBloc;
    if (bloc != null) {
      return ValueListenableBuilder<PlayerQueueState>(
        valueListenable: bloc,
        builder: (context, queueState, _) {
          return _buildContent(context, queueState: queueState);
        },
      );
    }
    return _buildContent(context);
  }

  Widget _buildContent(BuildContext context, {PlayerQueueState? queueState}) {
    final vm = _computeViewModel(queueState);
    final activeTrack = switch (queueState?.currentTrack) {
      final track? => track,
      null => widget.currentTrack,
    };
    final track = activeTrack;
    final displayTitle = vm.title;
    final displayArtist = vm.artist;
    final displayAlbum = vm.album;
    final displayDuration = vm.duration;
    final displayImageUrl = vm.imageUrl;

    final isPlaying = vm.isPlaying;
    final transportPhase = vm.transportPhase;
    final shuffleMode = vm.shuffleMode;
    final repeatMode = vm.repeatMode;

    final effectiveConnectController = _resolveConnectController();
    final policy = _resolveOutputStatusPolicy();

    return ValueListenableBuilder<NowPlayingScrollState>(
      valueListenable: _requireScrollBloc,
      builder: (context, scrollState, _) {
        final isSpotifySong = vm.isSpotifySong;
        final activeTrackUri = isSpotifySong
            ? (vm.trackUri.isNotEmpty
                  ? vm.trackUri
                  : (_currentTrackId.isNotEmpty
                        ? 'spotify:track:$_currentTrackId'
                        : ''))
            : '';
        final activeArtistUri = _resolveEffectiveArtistUri(vm);

        TrackLyrics? trackLyrics;
        List<ScrollCardDescriptor> cards = const [];

        if (isSpotifySong) {
          if (scrollState is NowPlayingScrollLoaded) {
            cards = scrollState.cards
                .map((desc) {
                  if (desc is CreatorBioCardDescriptor &&
                      desc.creatorUri.isEmpty &&
                      activeArtistUri.isNotEmpty) {
                    return CreatorBioCardDescriptor(
                      creatorUri: activeArtistUri,
                      title: desc.title,
                    );
                  }
                  return desc;
                })
                .toList(growable: false);
            trackLyrics = scrollState.lyrics;
          } else if (scrollState is NowPlayingScrollFailure) {
            cards = scrollState.fallbackCards;
          }
        }

        if (cards.isEmpty) {
          cards = <ScrollCardDescriptor>[
            LyricsCardDescriptor(entityUri: activeTrackUri),
            CreatorBioCardDescriptor(
              creatorUri: activeArtistUri,
              title: 'About the artist',
            ),
            CreditsCardDescriptor(
              entityUri: activeTrackUri,
              contributorUris: const [],
            ),
          ];
        }

        final visibleCards = cards
            .where((d) => d is! MerchCardDescriptor)
            .toList(growable: false);
        final effectiveCards = visibleCards.isNotEmpty ? visibleCards : cards;

        final ScrollCardDescriptor peekingDesc;
        final List<ScrollCardDescriptor> expandedDescs;

        final hasValidLyrics =
            isSpotifySong &&
            trackLyrics != null &&
            trackLyrics.lines.isNotEmpty;

        final lyricsDesc =
            effectiveCards.whereType<LyricsCardDescriptor>().firstOrNull;
        final creatorBioDesc =
            effectiveCards.whereType<CreatorBioCardDescriptor>().firstOrNull;

        if (hasValidLyrics && lyricsDesc != null) {
          peekingDesc = lyricsDesc;
          expandedDescs = effectiveCards
              .where((d) => !identical(d, lyricsDesc))
              .toList(growable: false);
        } else if (creatorBioDesc != null) {
          peekingDesc = creatorBioDesc;
          expandedDescs = effectiveCards
              .where((d) => !identical(d, creatorBioDesc))
              .toList(growable: false);
        } else {
          peekingDesc = effectiveCards.first;
          expandedDescs = effectiveCards.skip(1).toList(growable: false);
        }

        final resolvedPeeking = _cardRegistry.buildCard(context, peekingDesc);
        final peekingWidget = switch (resolvedPeeking) {
          final w? => w,
          null => PlayerAboutArtistSection(
              key: const ValueKey('bio_default'),
              artistName: displayArtist,
              dataPool: isSpotifySong ? _dataPool : null,
              artistUri: activeArtistUri,
            ),
        };

        final expandedWidgets = expandedDescs
            .map((d) => _cardRegistry.buildCard(context, d))
            .whereType<Widget>()
            .toList(growable: false);

        final artworkKeyString = switch (track?.uid) {
          final uid? when uid.isNotEmpty => uid,
          _ => switch (track?.uri) {
              final uri? when uri.isNotEmpty => uri,
              _ => switch (displayImageUrl) {
                  final url? => url,
                  null => 'default',
                },
            },
        };

        final videoCoordinator = _resolveVideoCoordinator();
        final surfaceManager = _resolveVideoSurfaceManager();
        final disablingController = _resolveVideoDisablingController();
        final orientationBridge = _resolveOrientationBridge();
        final canvasController = _resolveCanvasPlaybackController();
        final switchController = _resolveVideoSwitchController();

        Widget buildScaffoldForVideoAndConnect({
          required BetamaxPlayer? activePlayer,
          required ConnectState? connectState,
        }) {
          final isConnectDisabled =
              SpotifyTrackEligibilityPolicy.isVaultConnectDisabled(
                playerState: queueState?.playerState,
                currentTrack: track,
              );
          final isRemoteOutputActive = !isConnectDisabled &&
              connectState != null &&
              policy.isRemoteOutputActive(connectState);
          final isVaultMasked = vm.isVaultMasked;
          final isVideoFirstActive = vm.isVideoFirstMode &&
              !isRemoteOutputActive &&
              !isVaultMasked &&
              activePlayer != null &&
              surfaceManager != null;

          return AnnotatedRegion<SystemUiOverlayStyle>(
            value: const SystemUiOverlayStyle(
              statusBarColor: Colors.transparent,
              statusBarIconBrightness: Brightness.light,
              statusBarBrightness: Brightness.dark,
              systemNavigationBarColor: Colors.transparent,
              systemNavigationBarDividerColor: Colors.transparent,
              systemNavigationBarIconBrightness: Brightness.light,
            ),
            child: PullToDismissScaffold(
              barrierBaseAlpha: 0.70,
              builder: (context, dismissController) {
                final topInset = MediaQuery.paddingOf(context).top;
                return NotificationListener<ScrollNotification>(
                  onNotification: _handlePeekScrollNotification,
                  child: Stack(
                    children: [
                      PeekScrollView(
                        key: _peekScrollKey,
                        dismissController: dismissController,
                        peekHeight: 64.0,
                        tier1Decoration: _tier1Decoration,
                        header: PlayerHeader(
                          onClose: dismissController.dismiss,
                          onMore: () => _showMoreOptions(
                            context,
                            title: displayTitle,
                            artist: displayArtist,
                            album: displayAlbum,
                            duration: displayDuration,
                            activeTrack: track,
                            isPlayingVal: isPlaying,
                            shuffleVal: shuffleMode,
                            repeatVal: repeatMode,
                          ),
                          contextTitle: 'PLAYING FROM ALBUM',
                          contextSubtitle: displayAlbum,
                        ),
                        mainContent: Column(
                          children: [
                            const Spacer(flex: 1),
                            Flexible(
                              flex: 16,
                              child: AnimatedSwitcher(
                                key: const ValueKey<String>(
                                  'now_playing_mode_router',
                                ),
                                duration: const Duration(milliseconds: 200),
                                child: isVideoFirstActive
                                    ? _buildVideoFirstHero(
                                        context,
                                        vm: vm,
                                        activeTrack: track,
                                        queueState: queueState,
                                        activePlayer: activePlayer,
                                        surfaceManager: surfaceManager,
                                        disablingController:
                                            disablingController,
                                        videoCoordinator: videoCoordinator,
                                        orientationBridge: orientationBridge,
                                        switchController: switchController,
                                        displayImageUrl: displayImageUrl,
                                        isVaultMasked: isVaultMasked,
                                      )
                                    : _buildStandardAudioCanvasHero(
                                        context,
                                        vm: vm,
                                        queueState: queueState,
                                        artworkKeyString: artworkKeyString,
                                        displayImageUrl: displayImageUrl,
                                        isVaultMasked: isVaultMasked,
                                        canvasController: canvasController,
                                        switchController: switchController,
                                      ),
                              ),
                            ),
                            const Spacer(flex: 1),
                            RepaintBoundary(
                              child: PlayerMetadata(
                                title: displayTitle,
                                artist: displayArtist,
                                isFavorite: _isFavorite,
                                onFavoriteChanged: _toggleFavorite,
                              ),
                            ),
                            const SizedBox(height: 10),
                            RepaintBoundary(
                              child: _buildSeekBarSlot(
                                displayDuration: displayDuration,
                                transportPhase: transportPhase,
                                activeVideoPlayer:
                                    isVideoFirstActive ? activePlayer : null,
                              ),
                            ),
                            const SizedBox(height: 8),
                            RepaintBoundary(
                              child: PlayerPlaybackControls(
                                transportPhase: transportPhase,
                                canSkipNext: vm.canSkipNext,
                                canSkipPrevious: vm.canSkipPrev,
                                shuffleMode: shuffleMode,
                                repeatMode: repeatMode,
                                onPlayPause: _handlePlayPause,
                                onShuffle: _handleShuffle,
                                onRepeat: _handleRepeat,
                                onNext: _handleNext,
                                onPrevious: _handlePrevious,
                              ),
                            ),
                            const SizedBox(height: 6),
                            PlayerUtilityRow(
                              connectController: effectiveConnectController,
                              outputStatusPolicy: policy,
                              isConnectDisabled: isConnectDisabled,
                              onQueue: () => _showQueue(
                                context,
                                activeTrack: track,
                                isPlayingVal: isPlaying,
                                shuffleVal: shuffleMode,
                                repeatVal: repeatMode,
                              ),
                            ),
                            const SizedBox(height: 8),
                          ],
                        ),
                        peekingCard: peekingWidget,
                        expandedCards: expandedWidgets,
                      ),
                      if (isVideoFirstActive)
                        Positioned(
                          top: topInset,
                          left: 0.0,
                          right: 0.0,
                          child: ValueListenableBuilder<bool>(
                            valueListenable: _showStickyVideoHeaderNotifier,
                            builder: (context, showSticky, _) {
                              if (!showSticky) {
                                return const SizedBox.shrink();
                              }
                              return MinimizedVideoStickyHeader(
                                player: activePlayer,
                                surfaceManager: surfaceManager,
                                title: displayTitle,
                                subtitle: displayArtist,
                                isPlaying: isPlaying,
                                isVaultMasked: isVaultMasked,
                                placeholder: PlayerArtworkImage(
                                  imageUrl: displayImageUrl,
                                ),
                                onPlayPause: _handlePlayPause,
                                onTap: () =>
                                    _peekScrollKey.currentState?.scrollToTop(),
                              );
                            },
                          ),
                        ),
                    ],
                  ),
                );
              },
            ),
          );
        }

        Widget buildWithConnect(BetamaxPlayer? activePlayer) {
          if (effectiveConnectController case final connectCtrl?) {
            return ValueListenableBuilder<ConnectState>(
              valueListenable: connectCtrl,
              builder: (context, connectState, _) {
                return buildScaffoldForVideoAndConnect(
                  activePlayer: activePlayer,
                  connectState: connectState,
                );
              },
            );
          }
          return buildScaffoldForVideoAndConnect(
            activePlayer: activePlayer,
            connectState: null,
          );
        }

        if (videoCoordinator case final coordinator?) {
          return ValueListenableBuilder<BetamaxPlayer?>(
            valueListenable: coordinator.activePlayerListenable,
            builder: (context, activePlayer, _) {
              return buildWithConnect(activePlayer);
            },
          );
        }
        return buildWithConnect(null);
      },
    );
  }

  bool _handlePeekScrollNotification(ScrollNotification notification) {
    if (notification.depth != 0 || notification.metrics.axis != Axis.vertical) {
      return false;
    }
    final shouldShow =
        notification.metrics.pixels >= _stickyVideoHeaderScrollThreshold;
    if (_showStickyVideoHeaderNotifier.value != shouldShow) {
      _showStickyVideoHeaderNotifier.value = shouldShow;
    }
    return false;
  }

  Widget _buildSeekBarSlot({
    required Duration displayDuration,
    required NowPlayingTransportPhase transportPhase,
    required BetamaxPlayer? activeVideoPlayer,
  }) {
    Widget buildSeekBar(SeekFrameResolver? resolver) {
      return ValueListenableBuilder<Duration?>(
        valueListenable: _dragNotifier,
        builder: (context, dragPos, _) {
          return ValueListenableBuilder<Duration>(
            valueListenable: _positionNotifier,
            builder: (context, pos, _) {
              final currentPos = switch (dragPos) {
                final d? => d,
                null => pos,
              };
              return PlayerSeekBar(
                duration: displayDuration,
                position: currentPos,
                dragPosition: dragPos,
                transportPhase: transportPhase,
                seekFrameResolver: resolver,
                onDragPositionChanged: (newDragPos) {
                  _dragNotifier.value = newDragPos;
                  if (newDragPos != null) {
                    _positionNotifier.value = newDragPos;
                  }
                },
                onSeek: _handleSeek,
              );
            },
          );
        },
      );
    }

    if (activeVideoPlayer case final player?) {
      return ValueListenableBuilder<SeekFrameResolver?>(
        valueListenable: player.seekFrameResolverListenable,
        builder: (context, resolver, _) => buildSeekBar(resolver),
      );
    }
    return buildSeekBar(null);
  }

  Widget _buildStandardAudioCanvasHero(
    BuildContext context, {
    required NowPlayingViewModel vm,
    required PlayerQueueState? queueState,
    required String artworkKeyString,
    required String? displayImageUrl,
    required bool isVaultMasked,
    required CanvasPlaybackController? canvasController,
    required VideoSwitchController? switchController,
  }) {
    final Widget artwork = PlayerAlbumArtwork(
      key: ValueKey('artwork_$artworkKeyString'),
      imageUrl: displayImageUrl,
    );

    final bool hasEligibleVideoCanvas = switch (vm.canvasMetadata) {
      final meta? when !isVaultMasked && meta.isVideo => true,
      _ => false,
    };

    final Widget visualSurface =
        (hasEligibleVideoCanvas && canvasController != null)
            ? ClipRRect(
                borderRadius: BorderRadius.circular(8.0),
                child: CanvasVideoBackground(
                  key: const ValueKey<String>('now_playing_canvas_background'),
                  controller: canvasController,
                  coverArt: artwork,
                  isVaultMasked: isVaultMasked,
                ),
              )
            : artwork;

    final bool showSwitchToVideo = switch (vm.videoSwitchAvailability) {
      CanSwitchToVideo() => true,
      VideoSwitchRestricted(:final targetDirection, :final shouldHideButton) =>
        targetDirection == VideoSwitchDirection.toVideo && !shouldHideButton,
      CanSwitchToAudio() || VideoSwitchUnavailable() => false,
    };

    return RepaintBoundary(
      key: const ValueKey<String>('now_playing_mode_audio_canvas'),
      child: ConstrainedBox(
        constraints: const BoxConstraints(
          maxWidth: 380,
          maxHeight: 380,
        ),
        child: showSwitchToVideo
            ? Stack(
                alignment: Alignment.center,
                children: [
                  visualSurface,
                  Positioned(
                    bottom: 12.0,
                    child: _buildVideoAudioSwitchPill(
                      availability: vm.videoSwitchAvailability,
                      switchController: switchController,
                      contextUri: queueState?.playerState?.contextUri,
                    ),
                  ),
                ],
              )
            : visualSurface,
      ),
    );
  }

  Widget _buildVideoFirstHero(
    BuildContext context, {
    required NowPlayingViewModel vm,
    required ContextTrack? activeTrack,
    required PlayerQueueState? queueState,
    required BetamaxPlayer activePlayer,
    required VideoSurfaceManager surfaceManager,
    required VideoDisablingController? disablingController,
    required ContextPlayerVideoCoordinator? videoCoordinator,
    required BetamaxOrientationBridge? orientationBridge,
    required VideoSwitchController? switchController,
    required String? displayImageUrl,
    required bool isVaultMasked,
  }) {
    final bool isPodcast = activeTrack?.isEpisodeOrPodcast == true;
    final String? contextUri = queueState?.playerState?.contextUri;
    final bool showSwitchToAudioPill = switch (vm.videoSwitchAvailability) {
      CanSwitchToAudio() => true,
      VideoSwitchRestricted(:final targetDirection, :final shouldHideButton) =>
        targetDirection == VideoSwitchDirection.toAudio && !shouldHideButton,
      CanSwitchToVideo() || VideoSwitchUnavailable() => false,
    };

    final VoidCallback? onSwitchToAudio = switch (vm.videoSwitchAvailability) {
      CanSwitchToAudio() when switchController != null => () {
          unawaited(switchController.switchToAudio(contextUri: contextUri));
        },
      _ => null,
    };

    return RepaintBoundary(
      key: const ValueKey<String>('now_playing_mode_video_first'),
      child: Column(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          Flexible(
            child: ClipRRect(
              borderRadius: BorderRadius.circular(8.0),
              child: ValueListenableBuilder<Duration?>(
                valueListenable: _dragNotifier,
                builder: (context, dragPos, _) {
                  return ValueListenableBuilder<Subtitle?>(
                    valueListenable: activePlayer.selectedSubtitleListenable,
                    builder: (context, activeSub, _) {
                      return VideoFirstNowPlayingView(
                        player: activePlayer,
                        surfaceManager: surfaceManager,
                        isPlaying: vm.isPlaying,
                        isScrubbing: dragPos != null,
                        isVaultMasked: isVaultMasked,
                        hasActiveSubtitle: activeSub != null,
                        useSkip15SecondsControls: isPodcast,
                        placeholder: PlayerArtworkImage(
                          imageUrl: displayImageUrl,
                        ),
                        onPlayPause: _handlePlayPause,
                        onSecondaryLeftPressed: isPodcast
                            ? () => _handleSeekRelativeSeconds(-15, vm.duration)
                            : _handlePrevious,
                        onSecondaryRightPressed: isPodcast
                            ? () => _handleSeekRelativeSeconds(15, vm.duration)
                            : _handleNext,
                        onSeekBySeconds: (delta) =>
                            _handleSeekRelativeSeconds(delta, vm.duration),
                        onCaptionsPressed: () => _openSubtitleSelectorSheet(
                          context,
                          player: activePlayer,
                          videoCoordinator: videoCoordinator,
                        ),
                        onSettingsPressed: () => _openVideoSettingsSheet(
                          context,
                          player: activePlayer,
                          videoCoordinator: videoCoordinator,
                          disablingController: disablingController,
                        ),
                        onCollapseVideoPressed: onSwitchToAudio,
                        onFullscreenPressed: () => _openFullscreenVideo(
                          context,
                          activePlayer: activePlayer,
                          surfaceManager: surfaceManager,
                          orientationBridge: orientationBridge,
                          videoCoordinator: videoCoordinator,
                          disablingController: disablingController,
                          switchController: switchController,
                          displayImageUrl: displayImageUrl,
                          isVaultMasked: isVaultMasked,
                        ),
                      );
                    },
                  );
                },
              ),
            ),
          ),
          if (showSwitchToAudioPill) ...[
            const SizedBox(height: 10.0),
            _buildVideoAudioSwitchPill(
              availability: vm.videoSwitchAvailability,
              switchController: switchController,
              contextUri: contextUri,
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildVideoAudioSwitchPill({
    required VideoSwitchAvailability availability,
    required VideoSwitchController? switchController,
    required String? contextUri,
  }) {
    final VoidCallback? onSwitchToVideo = switchController == null
        ? null
        : () => unawaited(
              switchController.switchToVideo(contextUri: contextUri),
            );
    final VoidCallback? onSwitchToAudio = switchController == null
        ? null
        : () => unawaited(
              switchController.switchToAudio(contextUri: contextUri),
            );

    if (switchController == null) {
      return VideoAudioSwitchButton(
        availability: availability,
        onSwitchToVideo: onSwitchToVideo,
        onSwitchToAudio: onSwitchToAudio,
      );
    }

    return ValueListenableBuilder<VideoSwitchPhase>(
      valueListenable: switchController.phaseListenable,
      builder: (context, phase, _) {
        return VideoAudioSwitchButton(
          availability: availability,
          isSwitching: phase is VideoSwitchInFlight,
          onSwitchToVideo: onSwitchToVideo,
          onSwitchToAudio: onSwitchToAudio,
        );
      },
    );
  }

  void _handleSeekRelativeSeconds(int deltaSeconds, Duration duration) {
    final currentMs = _positionNotifier.value.inMilliseconds;
    final rawTargetMs = math.max(0, currentMs + (deltaSeconds * 1000));
    final durationMs = duration.inMilliseconds;
    final targetMs = durationMs > 0 && rawTargetMs > durationMs
        ? durationMs
        : rawTargetMs;
    _handleSeek(Duration(milliseconds: targetMs));
  }

  void _openSubtitleSelectorSheet(
    BuildContext context, {
    required BetamaxPlayer player,
    required ContextPlayerVideoCoordinator? videoCoordinator,
  }) {
    unawaited(
      SubtitleSelectorSheet.show(
        context,
        availableSubtitles: player.availableSubtitles,
        selectedSubtitle: player.selectedSubtitle,
        onSubtitleSelected: (Subtitle? subtitle) {
          unawaited(player.selectSubtitle(subtitle));
          if (videoCoordinator case final coordinator?) {
            unawaited(
              coordinator.updateVideoConfig(
                playbackSpeed: player.playbackSpeed,
                subtitle: subtitle,
              ),
            );
          }
        },
      ),
    );
  }

  void _openVideoSettingsSheet(
    BuildContext context, {
    required BetamaxPlayer player,
    required ContextPlayerVideoCoordinator? videoCoordinator,
    required VideoDisablingController? disablingController,
  }) {
    unawaited(
      showModalBottomSheet<void>(
        context: context,
        backgroundColor: BetamaxVideoTokens.backgroundBase,
        isScrollControlled: true,
        shape: const RoundedRectangleBorder(
          borderRadius: BorderRadius.vertical(top: Radius.circular(16.0)),
        ),
        builder: (BuildContext sheetContext) {
          return ValueListenableBuilder<double>(
            valueListenable: player.playbackSpeedListenable,
            builder: (context, speed, _) {
              return ValueListenableBuilder<Subtitle?>(
                valueListenable: player.selectedSubtitleListenable,
                builder: (context, selectedSubtitle, _) {
                  Widget buildSheet(bool audioOnlyForPodcasts) {
                    return VideoSettingsSheet(
                      currentPlaybackSpeed: speed,
                      selectedSubtitle: selectedSubtitle,
                      streamAudioOnlyForPodcasts: audioOnlyForPodcasts,
                      onPlaybackSpeedSelected: (double nextSpeed) {
                        unawaited(player.setPlaybackSpeed(nextSpeed));
                        if (videoCoordinator case final coordinator?) {
                          unawaited(
                            coordinator.updateVideoConfig(
                              playbackSpeed: nextSpeed,
                              subtitle: player.selectedSubtitle,
                            ),
                          );
                        }
                      },
                      onSubtitlesPressed: () {
                        Navigator.of(sheetContext).maybePop();
                        _openSubtitleSelectorSheet(
                          context,
                          player: player,
                          videoCoordinator: videoCoordinator,
                        );
                      },
                      onStreamAudioOnlyChanged: (bool audioOnly) {
                        disablingController?.setVideoPodcastLocalSwitch(
                          audioOnly,
                        );
                        if (videoCoordinator case final coordinator?) {
                          unawaited(
                            coordinator.updateVideoPolicy(
                              mixedVideoEnabled: !audioOnly,
                              videoNetworkAvailable: true,
                            ),
                          );
                        }
                      },
                    );
                  }

                  if (disablingController case final ctrl?) {
                    return ValueListenableBuilder<VideoAvailabilityState>(
                      valueListenable: ctrl.availabilityListenable,
                      builder: (context, _, _) {
                        return buildSheet(ctrl.isVideoPodcastLocalSwitchEnabled);
                      },
                    );
                  }
                  return buildSheet(false);
                },
              );
            },
          );
        },
      ),
    );
  }

  void _openFullscreenVideo(
    BuildContext context, {
    required BetamaxPlayer activePlayer,
    required VideoSurfaceManager surfaceManager,
    required BetamaxOrientationBridge? orientationBridge,
    required ContextPlayerVideoCoordinator? videoCoordinator,
    required VideoDisablingController? disablingController,
    required VideoSwitchController? switchController,
    required String? displayImageUrl,
    required bool isVaultMasked,
  }) {
    final effectiveOrientationBridge = switch (orientationBridge) {
      final bridge? => bridge,
      null => MethodChannelBetamaxOrientationBridge(),
    };

    FullscreenVideoPlaybackState buildFullscreenState() {
      final vm = _computeViewModel(_boundQueueBloc?.state);
      return FullscreenVideoPlaybackState(
        trackTitle: vm.title,
        contextTitle: vm.album,
        isPlaying: vm.isPlaying,
        positionMs: _positionNotifier.value.inMilliseconds,
        durationMs: vm.duration.inMilliseconds,
        playbackSpeed: activePlayer.playbackSpeed,
        hasActiveSubtitle: activePlayer.selectedSubtitle != null,
        canSwitchToAudio: vm.videoSwitchAvailability is CanSwitchToAudio,
      );
    }

    final stateNotifier = ValueNotifier<FullscreenVideoPlaybackState>(
      buildFullscreenState(),
    );

    void syncFullscreenState() {
      if (!mounted) {
        return;
      }
      final next = buildFullscreenState();
      if (stateNotifier.value != next) {
        stateNotifier.value = next;
      }
    }

    final boundQueueBloc = _boundQueueBloc;
    boundQueueBloc?.addListener(syncFullscreenState);
    _positionNotifier.addListener(syncFullscreenState);
    activePlayer.selectedSubtitleListenable.addListener(syncFullscreenState);
    activePlayer.playbackSpeedListenable.addListener(syncFullscreenState);

    unawaited(
      Navigator.of(context)
          .push<void>(
            MaterialPageRoute<void>(
              builder: (BuildContext routeContext) {
                return FullscreenVideoScreen(
                  player: activePlayer,
                  surfaceManager: surfaceManager,
                  orientationBridge: effectiveOrientationBridge,
                  playbackStateListenable: stateNotifier,
                  isVaultMasked: isVaultMasked,
                  placeholder: PlayerArtworkImage(imageUrl: displayImageUrl),
                  onPlayPause: _handlePlayPause,
                  onPreviousTrack: _handlePrevious,
                  onNextTrack: _handleNext,
                  onSeekTo: (int posMs) =>
                      _handleSeek(Duration(milliseconds: posMs)),
                  onSeekBySeconds: (int delta) {
                    final currentDuration = _computeViewModel(
                      _boundQueueBloc?.state,
                    ).duration;
                    _handleSeekRelativeSeconds(delta, currentDuration);
                  },
                  onSpeedPressed: () => _openVideoSettingsSheet(
                    routeContext,
                    player: activePlayer,
                    videoCoordinator: videoCoordinator,
                    disablingController: disablingController,
                  ),
                  onCaptionsPressed: () => _openSubtitleSelectorSheet(
                    routeContext,
                    player: activePlayer,
                    videoCoordinator: videoCoordinator,
                  ),
                  onSettingsPressed: () => _openVideoSettingsSheet(
                    routeContext,
                    player: activePlayer,
                    videoCoordinator: videoCoordinator,
                    disablingController: disablingController,
                  ),
                  onSwitchToAudio: switchController == null
                      ? null
                      : () {
                          unawaited(
                            switchController.switchToAudio(
                              contextUri: _boundQueueBloc
                                  ?.state.playerState?.contextUri,
                            ),
                          );
                          Navigator.of(routeContext).maybePop();
                        },
                  onExitFullscreen: () {
                    if (routeContext.mounted) {
                      Navigator.of(routeContext).pop();
                    }
                  },
                );
              },
            ),
          )
          .whenComplete(() {
            boundQueueBloc?.removeListener(syncFullscreenState);
            _positionNotifier.removeListener(syncFullscreenState);
            activePlayer.selectedSubtitleListenable.removeListener(
              syncFullscreenState,
            );
            activePlayer.playbackSpeedListenable.removeListener(
              syncFullscreenState,
            );
            stateNotifier.dispose();
          }),
    );
  }

  void _clearPendingSeek() {
    _pendingSeekTarget = null;
    _pendingSeekTrackUri = null;
    _pendingSeekRequestedEpochMs = null;
    _pendingSeekBaselineTimestamp = null;
    _pendingSeekBaselinePositionAsOfTimestamp = null;
    _pendingSeekBaselineErrorMessage = null;
    _pendingSeekExpiryTimer?.cancel();
    _pendingSeekExpiryTimer = null;
  }

  Duration _resolveAuthoritativePosition(PlayerQueueState? queueState) {
    final sampled = _sampleQueuePosition(queueState);
    final pendingTarget = _pendingSeekTarget;
    if (pendingTarget == null) {
      return sampled;
    }

    final ps = queueState?.playerState;
    final currentTrackUri = ps?.track?.uri;
    final requestedAtMs = _pendingSeekRequestedEpochMs;
    final elapsedMs = requestedAtMs != null
        ? (widget.nowEpochMsProvider() - requestedAtMs)
        : 0;
    final trackChanged = currentTrackUri != _pendingSeekTrackUri;
    final errMsg = queueState?.errorMessage;
    final errorArrived = errMsg != null &&
        errMsg.isNotEmpty &&
        errMsg != _pendingSeekBaselineErrorMessage;
    final statePositionMoved = ps != null &&
        ps.positionAsOfTimestamp != _pendingSeekBaselinePositionAsOfTimestamp;
    final stateTimestampMoved =
        ps != null && ps.timestamp != _pendingSeekBaselineTimestamp;
    final delta = (sampled - pendingTarget).abs();
    final nearTarget =
        (statePositionMoved && delta <= const Duration(milliseconds: 400)) ||
            (stateTimestampMoved && delta <= const Duration(milliseconds: 250));
    final timedOut = elapsedMs >= 2500;

    if (trackChanged || errorArrived || nearTarget || timedOut) {
      _clearPendingSeek();
      return sampled;
    }
    return pendingTarget;
  }

  void _handleSeek(Duration pos) {
    final lp = _logPlayerInteraction('seek_bar', 'drag');
    if (_boundQueueBloc case final bloc?) {
      final ps = bloc.state.playerState;
      _pendingSeekExpiryTimer?.cancel();
      _pendingSeekTarget = pos;
      _pendingSeekTrackUri = ps?.track?.uri;
      _pendingSeekRequestedEpochMs = widget.nowEpochMsProvider();
      _pendingSeekBaselineTimestamp = ps?.timestamp;
      _pendingSeekBaselinePositionAsOfTimestamp = ps?.positionAsOfTimestamp;
      _pendingSeekBaselineErrorMessage = bloc.state.errorMessage;
      _pendingSeekExpiryTimer = Timer(const Duration(milliseconds: 2500), () {
        if (!mounted || _pendingSeekTarget == null) return;
        _clearPendingSeek();
        if (_dragNotifier.value == null) {
          if (_boundQueueBloc case final activeBloc?) {
            _positionNotifier.value = _sampleQueuePosition(activeBloc.state);
          }
        }
      });
      _positionNotifier.value = pos;
      _dragNotifier.value = null;
      bloc.dispatch(SeekToPositionEvent(pos, loggingParams: lp));
    } else {
      _positionNotifier.value = pos;
      _dragNotifier.value = null;
    }
  }

  void _handlePlayPause() {
    final lp = _logPlayerInteraction('play_pause_button');
    if (_boundQueueBloc case final bloc?) {
      bloc.dispatch(TogglePlayPauseEvent(loggingParams: lp));
    } else {
      setState(() {
        _transportPhase = switch (_transportPhase) {
          NowPlayingTransportPhase.playing ||
          NowPlayingTransportPhase.bufferingUnplayedSegment =>
            NowPlayingTransportPhase.paused,
          NowPlayingTransportPhase.paused => NowPlayingTransportPhase.playing,
        };
        _syncTickerForTransportPhase(_transportPhase);
      });
      _syncFullscreenLyricsNotifier();
    }
  }

  void _handleShuffle() {
    final lp = _logPlayerInteraction('shuffle_button');
    if (_boundQueueBloc case final bloc?) {
      bloc.dispatch(ToggleShuffleEvent(loggingParams: lp));
    } else {
      setState(() {
        _shuffleMode = _shuffleMode == QueueShuffleMode.all
            ? QueueShuffleMode.none
            : QueueShuffleMode.all;
      });
    }
  }

  void _handleRepeat() {
    final lp = _logPlayerInteraction('repeat_button');
    if (_boundQueueBloc case final bloc?) {
      bloc.dispatch(ToggleRepeatEvent(loggingParams: lp));
    } else {
      setState(() {
        if (_repeatMode == QueueRepeatMode.none) {
          _repeatMode = QueueRepeatMode.all;
        } else if (_repeatMode == QueueRepeatMode.all) {
          _repeatMode = QueueRepeatMode.one;
        } else {
          _repeatMode = QueueRepeatMode.none;
        }
      });
    }
  }

  void _handleNext() {
    if (_boundQueueBloc?.state case final qState? when !qState.canSkipNext) {
      return;
    }
    final lp = _logPlayerInteraction('skip_next_button');
    _boundQueueBloc?.dispatch(SkipToNextTrackEvent(loggingParams: lp));
  }

  void _handlePrevious() {
    if (_boundQueueBloc?.state case final qState?
        when !qState.canSkipPrevious) {
      return;
    }
    final lp = _logPlayerInteraction('skip_previous_button');
    _boundQueueBloc?.dispatch(SkipToPrevTrackEvent(loggingParams: lp));
  }

  void _onExpandLyrics() {
    final vm = _computeViewModel(_boundQueueBloc?.state);
    final lyrics = vm.isSpotifySong ? _currentLyrics() : null;
    if (lyrics == null) {
      _peekScrollKey.currentState?.scrollToExpanded();
      return;
    }
    if (_fullscreenLyricsNotifier != null) {
      return;
    }

    final notifier = ValueNotifier<FullscreenLyricsViewData>(
      _buildFullscreenLyricsData(),
    );
    _fullscreenLyricsNotifier = notifier;

    unawaited(
      FullscreenLyricsScreen.show(
        context,
        viewDataListenable: notifier,
        positionListenable: _positionNotifier,
        dragPositionListenable: _dragNotifier,
        onDragPositionChanged: (newDragPos) {
          _dragNotifier.value = newDragPos;
          if (newDragPos != null) {
            _positionNotifier.value = newDragPos;
          }
        },
        onSeek: _handleSeek,
        onPlayPause: _handlePlayPause,
        onNext: _handleNext,
        onPrevious: _handlePrevious,
        dataPool: _dataPool,
      ).whenComplete(() {
        if (identical(_fullscreenLyricsNotifier, notifier)) {
          _fullscreenLyricsNotifier = null;
        }
        notifier.dispose();
      }),
    );
  }

  void _toggleFavorite() {
    setState(() {
      _isFavorite = !_isFavorite;
    });
  }

  void _showQueue(
    BuildContext context, {
    ContextTrack? activeTrack,
    bool? isPlayingVal,
    QueueShuffleMode? shuffleVal,
    QueueRepeatMode? repeatVal,
  }) {
    _logPlayerInteraction('queue_button', 'hit');
    final resolvedTrack = switch (activeTrack) {
      final t? => t,
      null => widget.currentTrack,
    };
    final resolvedIsPlaying = switch (isPlayingVal) {
      final p? => p,
      null => _transportPhase != NowPlayingTransportPhase.paused,
    };
    final resolvedShuffle = switch (shuffleVal) {
      final s? => s,
      null => _shuffleMode,
    };
    final resolvedRepeat = switch (repeatVal) {
      final r? => r,
      null => _repeatMode,
    };
    QueueSheetScreen.show(
      context,
      bloc: _boundQueueBloc,
      nowPlayingContextTrack: resolvedTrack,
      isPlaying: resolvedIsPlaying,
      shuffleMode: resolvedShuffle,
      repeatMode: resolvedRepeat,
      onPlayPause: _handlePlayPause,
      onShuffleTapped: _handleShuffle,
      onRepeatTapped: _handleRepeat,
    );
  }

  void _showCreditsDetailSheet(
    BuildContext context, {
    required String title,
    required String artist,
    required String album,
    required Duration duration,
  }) {
    showModalBottomSheet<void>(
      context: context,
      backgroundColor: PlayerColors.surface,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(16)),
      ),
      builder: (detailsContext) {
        return PlayerTrackDetailsSheet(
          title: title,
          artist: artist,
          album: album,
          duration: duration,
        );
      },
    );
  }

  void _showMoreOptions(
    BuildContext context, {
    required String title,
    required String artist,
    required String album,
    required Duration duration,
    ContextTrack? activeTrack,
    bool isPlayingVal = false,
    QueueShuffleMode shuffleVal = QueueShuffleMode.none,
    QueueRepeatMode repeatVal = QueueRepeatMode.none,
  }) {
    showModalBottomSheet<void>(
      context: context,
      backgroundColor: PlayerColors.surface,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(16)),
      ),
      builder: (bottomSheetContext) {
        return PlayerOptionsSheet(
          onShowDetails: () => _showCreditsDetailSheet(
            context,
            title: title,
            artist: artist,
            album: album,
            duration: duration,
          ),
          onShowQueue: () {
            _showQueue(
              context,
              activeTrack: activeTrack,
              isPlayingVal: isPlayingVal,
              shuffleVal: shuffleVal,
              repeatVal: repeatVal,
            );
          },
        );
      },
    );
  }
}
