// 1:1 replica of Spotify Canvas metadata ingestion (`p199p/tfi1.java`,
// `p199p/fyc.java`, `p199p/wwc.java`).

import 'package:equatable/equatable.dart';
import 'package:meta/meta.dart';

import '../../../player/domain/models/context_track.dart';

/// Exact Spotify `ContextTrack.metadata` keys for Canvas (`p199p/tfi1.java:169-195`).
abstract final class CanvasMetadataKeys {
  static const String type = 'canvas.type';
  static const String url = 'canvas.url';
  static const String fileId = 'canvas.fileId';
  static const String id = 'canvas.id';
  static const String artistName = 'canvas.artist.name';
  static const String artistUri = 'canvas.artist.uri';
  static const String artistAvatar = 'canvas.artist.avatar';
  static const String explicit = 'canvas.explicit';

  /// Musify Vault privacy masking key. When `'true'`, Canvas MUST be suppressed.
  static const String vaultMasked = 'musify_vault_masked';
}

/// 1:1 replica of Spotify `canvas.type` enum (`p199p/wwc.java`).
enum CanvasType {
  /// Static image Canvas (`IMAGE`).
  image('IMAGE'),

  /// Non-looping video Canvas (`VIDEO`).
  video('VIDEO'),

  /// Seamlessly looping video Canvas (`VIDEO_LOOPING`, `wwc.f267565c`).
  videoLooping('VIDEO_LOOPING'),

  /// Looping video Canvas started at a random `[0, 8000)` ms offset
  /// (`VIDEO_LOOPING_RANDOM`, `wwc.f267566d`).
  videoLoopingRandom('VIDEO_LOOPING_RANDOM'),

  /// Animated GIF Canvas (`GIF`).
  gif('GIF'),

  /// Unrecognized Canvas type token.
  unknown('UNKNOWN');

  const CanvasType(this.wireValue);

  /// Exact wire token emitted in `ContextTrack.metadata['canvas.type']`.
  final String wireValue;

  /// Whether this Canvas type is rendered through the video playback adapter.
  bool get isVideo => switch (this) {
    CanvasType.video ||
    CanvasType.videoLooping ||
    CanvasType.videoLoopingRandom => true,
    CanvasType.image || CanvasType.gif || CanvasType.unknown => false,
  };

  /// Whether this Canvas type explicitly specifies looping playback.
  bool get isLoopingVideo => switch (this) {
    CanvasType.videoLooping || CanvasType.videoLoopingRandom => true,
    CanvasType.image ||
    CanvasType.video ||
    CanvasType.gif ||
    CanvasType.unknown => false,
  };

  /// Whether playback starts at a randomized `[0, 8000)` ms offset (`syc.java:411-419`).
  bool get usesRandomStartOffset => this == CanvasType.videoLoopingRandom;

  /// Parses raw `canvas.type` wire token into a [CanvasType].
  static CanvasType parse(String raw) {
    final normalized = raw.trim().toUpperCase();
    return switch (normalized) {
      'IMAGE' => CanvasType.image,
      'VIDEO' => CanvasType.video,
      'VIDEO_LOOPING' => CanvasType.videoLooping,
      'VIDEO_LOOPING_RANDOM' => CanvasType.videoLoopingRandom,
      'GIF' => CanvasType.gif,
      _ => CanvasType.unknown,
    };
  }
}

/// Immutable Canvas artist attribution (`canvas.artist.*` in `tfi1.java:181-188`).
@immutable
class CanvasArtist extends Equatable {
  const CanvasArtist({
    this.name,
    this.uri,
    this.avatarUrl,
  });

  final String? name;
  final String? uri;
  final String? avatarUrl;

  bool get isEmpty => name == null && uri == null && avatarUrl == null;

  @override
  List<Object?> get props => <Object?>[name, uri, avatarUrl];
}

/// Immutable parsed Canvas track metadata (`p199p/fyc.java`, `p199p/tfi1.java`).
@immutable
class CanvasMetadata extends Equatable {
  const CanvasMetadata({
    required this.trackUri,
    required this.id,
    required this.url,
    required this.type,
    this.fileId,
    this.artist,
    this.isExplicit = false,
  });

  /// Spotify Betamax feature identifier for Canvas playback (`syc.java:398`).
  static const String featureIdentifier = 'canvas-video';

  /// Upper bound (exclusive) in ms for `VIDEO_LOOPING_RANDOM` start offset (`syc.java:415`).
  static const int randomStartMaxOffsetMs = 8000;

  /// Betamax repeat mode semantics for Canvas (`u5a.m83248p(2)` in `syc.java:399`).
  static const int canvasRepeatMode = 2;

  /// First-frame alpha fade-in duration (`ucl1.java:49`).
  static const Duration firstFrameFadeInDuration = Duration(milliseconds: 400);

  final String trackUri;
  final String id;
  final String url;
  final String? fileId;
  final CanvasType type;
  final CanvasArtist? artist;
  final bool isExplicit;

  bool get isVideo => type.isVideo;
  bool get isImage => type == CanvasType.image;
  bool get isGif => type == CanvasType.gif;
  bool get usesRandomStartOffset => type.usesRandomStartOffset;

  /// Resolves the Spotify Betamax URI matching `syc.java:379-394`:
  /// uses `'spotify-video://$fileId'` when [fileId] is present, else [url].
  String get betamaxUri {
    if (fileId case final validFileId? when validFileId.isNotEmpty) {
      return 'spotify-video://$validFileId';
    }
    return url;
  }

  /// Parses [CanvasMetadata] from [track.metadata].
  ///
  /// Returns `null` when:
  /// - the track is vault-masked (`musify_vault_masked == 'true'`),
  /// - `canvas.type` is absent, blank, or unrecognized (`CanvasType.unknown`), or
  /// - `canvas.url` is absent or blank.
  static CanvasMetadata? fromContextTrack(ContextTrack track) {
    return fromMetadata(
      trackUri: track.uri,
      metadata: track.metadata,
    );
  }

  /// Parses [CanvasMetadata] directly from a raw metadata map.
  static CanvasMetadata? fromMetadata({
    required String trackUri,
    required Map<String, String> metadata,
  }) {
    if (metadata[CanvasMetadataKeys.vaultMasked] == 'true') {
      return null;
    }

    final rawType = _nonBlankOrNull(metadata[CanvasMetadataKeys.type]);
    if (rawType == null) {
      return null;
    }

    final parsedType = CanvasType.parse(rawType);
    if (parsedType == CanvasType.unknown) {
      return null;
    }

    final validUrl = _nonBlankOrNull(metadata[CanvasMetadataKeys.url]);
    if (validUrl == null) {
      return null;
    }

    final validFileId = _nonBlankOrNull(metadata[CanvasMetadataKeys.fileId]);
    final idValue = switch (metadata[CanvasMetadataKeys.id]) {
      final rawId? => rawId.trim(),
      null => '',
    };

    final artistName = _nonBlankOrNull(metadata[CanvasMetadataKeys.artistName]);
    final artistUri = _nonBlankOrNull(metadata[CanvasMetadataKeys.artistUri]);
    final artistAvatar = _nonBlankOrNull(
      metadata[CanvasMetadataKeys.artistAvatar],
    );

    final CanvasArtist? artist =
        (artistName != null || artistUri != null || artistAvatar != null)
            ? CanvasArtist(
                name: artistName,
                uri: artistUri,
                avatarUrl: artistAvatar,
              )
            : null;

    final rawExplicit = metadata[CanvasMetadataKeys.explicit];
    final isExplicit = switch (rawExplicit) {
      final value? => value.trim().toLowerCase() == 'true',
      null => false,
    };

    return CanvasMetadata(
      trackUri: trackUri,
      id: idValue,
      url: validUrl,
      fileId: validFileId,
      type: parsedType,
      artist: artist,
      isExplicit: isExplicit,
    );
  }

  static String? _nonBlankOrNull(String? raw) {
    if (raw case final value?) {
      final trimmed = value.trim();
      if (trimmed.isNotEmpty) {
        return trimmed;
      }
    }
    return null;
  }

  @override
  List<Object?> get props => <Object?>[
    trackUri,
    id,
    url,
    fileId,
    type,
    artist,
    isExplicit,
  ];
}
