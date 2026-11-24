import 'package:equatable/equatable.dart';
import 'package:meta/meta.dart';

/// Subtitle track descriptor mirroring `p199p.y7a1`.
///
/// Handles Spotify's `"-x-cc"` closed-caption language tag suffix convention.
@immutable
final class Subtitle extends Equatable {
  static const String closedCaptionSuffix = '-x-cc';

  const Subtitle({
    required this.languageCode,
    required this.isClosedCaption,
    this.mimeType,
    this.url,
  });

  /// Parses a Spotify language tag such as `"en"` or `"en-x-cc"`.
  factory Subtitle.fromLanguageTag(
    String rawTag, {
    String? mimeType,
    String? url,
  }) {
    final trimmed = rawTag.trim();
    if (trimmed.isEmpty) {
      throw FormatException('Subtitle language tag must not be empty');
    }
    if (trimmed.endsWith(closedCaptionSuffix)) {
      final baseCode = trimmed.substring(
        0,
        trimmed.length - closedCaptionSuffix.length,
      );
      if (baseCode.isEmpty) {
        throw FormatException(
          'Subtitle language tag "$rawTag" is missing a language code before "$closedCaptionSuffix"',
        );
      }
      return Subtitle(
        languageCode: baseCode,
        isClosedCaption: true,
        mimeType: mimeType,
        url: url,
      );
    }
    return Subtitle(
      languageCode: trimmed,
      isClosedCaption: false,
      mimeType: mimeType,
      url: url,
    );
  }

  /// Base ISO language code without `"-x-cc"` suffix.
  final String languageCode;

  /// Whether this track is a closed-caption track.
  final bool isClosedCaption;

  /// Resolved subtitle MIME type (e.g., `text/vtt`, `application/ttml+xml`).
  final String? mimeType;

  /// Resolved subtitle URL when sourced from a manifest.
  final String? url;

  /// Telemetry & wire tag string (`y7a1.f283224h`), appending `"-x-cc"` when [isClosedCaption].
  String get telemetryTag =>
      isClosedCaption ? '$languageCode$closedCaptionSuffix' : languageCode;

  @override
  List<Object?> get props => <Object?>[
    languageCode,
    isClosedCaption,
    mimeType,
    url,
  ];
}
