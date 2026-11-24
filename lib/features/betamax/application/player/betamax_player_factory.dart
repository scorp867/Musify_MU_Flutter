import 'package:uuid/uuid.dart';

import '../../data/manifest/spotify_manifest_client.dart';
import '../../data/manifest/spotify_manifest_parser.dart';
import '../../data/platform/betamax_platform_bridge.dart';
import '../../domain/models/betamax_config.dart';
import '../surface/video_surface_manager.dart';
import 'betamax_player.dart';
import 'playback_listener.dart';

/// Factory constructing configured [BetamaxPlayer] instances mirroring `p199p.s5a`.
final class BetamaxPlayerFactory {
  BetamaxPlayerFactory({
    required BetamaxPlatformBridge bridge,
    required VideoSurfaceManager surfaceManager,
    BetamaxConfig config = const BetamaxConfig(),
    SpotifyManifestClient? manifestClient,
    SpotifyManifestParser? manifestParser,
    int Function()? clockMs,
    String Function(String featureName)? slotIdGenerator,
  }) : _bridge = bridge,
       _surfaceManager = surfaceManager,
       _config = config,
       _manifestClient = manifestClient,
       _manifestParser = manifestParser ?? SpotifyManifestParser(config: config),
       _clockMs = clockMs,
       _slotIdGenerator = slotIdGenerator ?? _defaultSlotIdGenerator;

  final BetamaxPlatformBridge _bridge;
  final VideoSurfaceManager _surfaceManager;
  final BetamaxConfig _config;
  final SpotifyManifestClient? _manifestClient;
  final SpotifyManifestParser _manifestParser;
  final int Function()? _clockMs;
  final String Function(String featureName) _slotIdGenerator;

  static String _defaultSlotIdGenerator(String featureName) =>
      '$featureName-${const Uuid().v4()}';

  BetamaxPlayer createPlayer({
    required String featureName,
    String? slotId,
    bool useSimpleCache = true,
    bool isAudioOnlyBufferProfile = false,
    List<PlaybackListener> listeners = const <PlaybackListener>[],
  }) {
    final resolvedSlotId = slotId ?? _slotIdGenerator(featureName);
    return BetamaxPlayer(
      slotId: resolvedSlotId,
      bridge: _bridge,
      surfaceManager: _surfaceManager,
      config: _config,
      manifestClient: _manifestClient,
      manifestParser: _manifestParser,
      useSimpleCache: useSimpleCache,
      isAudioOnlyBufferProfile: isAudioOnlyBufferProfile,
      clockMs: _clockMs,
      initialListeners: listeners,
    );
  }
}
