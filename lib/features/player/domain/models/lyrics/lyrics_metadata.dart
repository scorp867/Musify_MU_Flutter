import 'dart:collection';
import 'dart:ui';

import 'package:equatable/equatable.dart';
import 'package:meta/meta.dart';

/// Availability cap status reported by Spotify's color-lyrics service (`ace0`).
enum LyricsCapStatus {
  /// No explicit cap status reported (`0`).
  none,

  /// Full lyrics available (`1`).
  uncapped,

  /// Preview / capped lyrics (`3`), rendered with a "Lyrics preview" header.
  capped;

  /// Whether this track only provides a capped preview payload.
  bool get isPreview => this == capped;
}

/// Attribution metadata for the lyrics supplier.
@immutable
final class LyricsProviderInfo extends Equatable {
  final String provider;
  final String providerLyricsId;
  final String displayName;

  const LyricsProviderInfo({
    required this.provider,
    required this.providerLyricsId,
    required this.displayName,
  });

  /// Standard Spotify attribution footer text when a display name is present.
  String? get attributionLabel {
    final trimmed = displayName.trim();
    if (trimmed.isEmpty) {
      return null;
    }
    return 'Lyrics provided by $trimmed';
  }

  @override
  List<Object?> get props => <Object?>[
    provider,
    providerLyricsId,
    displayName,
  ];
}

/// Optional color tokens supplied by the lyrics endpoint (`ColorData`).
@immutable
final class LyricsColorScheme extends Equatable {
  final Color background;
  final Color text;
  final Color highlightText;

  const LyricsColorScheme({
    required this.background,
    required this.text,
    required this.highlightText,
  });

  @override
  List<Object?> get props => <Object?>[background, text, highlightText];
}

/// Alternate script / romanized representation aligned by line index (`Alternative`).
@immutable
final class LyricsAlternative extends Equatable {
  final String language;
  final UnmodifiableListView<String> lines;
  final bool isRtlLanguage;

  LyricsAlternative({
    required this.language,
    required List<String> lines,
    required this.isRtlLanguage,
  }) : lines = UnmodifiableListView<String>(List<String>.of(lines)) {
    if (language.trim().isEmpty) {
      throw ArgumentError.value(
        language,
        'language',
        'Alternative language must not be empty',
      );
    }
  }

  /// Returns the aligned alternative line for [index], or null if this
  /// alternative has fewer entries than the primary track lines.
  String? lineAt(int index) {
    if (index < 0 || index >= lines.length) {
      return null;
    }
    return lines[index];
  }

  @override
  List<Object?> get props => <Object?>[language, lines, isRtlLanguage];
}

/// Rich track-level metadata extracted from `color-lyrics/v2`.
@immutable
final class LyricsMetadata extends Equatable {
  final String? language;
  final bool isRtlLanguage;
  final LyricsProviderInfo? provider;
  final String? syncLyricsUri;
  final LyricsCapStatus capStatus;
  final bool hasVocalRemoval;
  final LyricsColorScheme? colorScheme;
  final UnmodifiableListView<LyricsAlternative> alternatives;
  final UnmodifiableListView<String> translationLanguages;

  LyricsMetadata({
    required this.language,
    required this.isRtlLanguage,
    required this.provider,
    required this.syncLyricsUri,
    required this.capStatus,
    required this.hasVocalRemoval,
    required this.colorScheme,
    required List<LyricsAlternative> alternatives,
    required List<String> translationLanguages,
  }) : alternatives = UnmodifiableListView<LyricsAlternative>(
         List<LyricsAlternative>.of(alternatives),
       ),
       translationLanguages = UnmodifiableListView<String>(
         List<String>.of(translationLanguages),
       );

  @override
  List<Object?> get props => <Object?>[
    language,
    isRtlLanguage,
    provider,
    syncLyricsUri,
    capStatus,
    hasVocalRemoval,
    colorScheme,
    alternatives,
    translationLanguages,
  ];
}
