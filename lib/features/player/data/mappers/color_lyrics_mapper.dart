import 'dart:ui';

import 'package:musify_mu/core/protocol/generated/spotify/lyrics/color_lyrics.pb.dart'
    as pb;
import 'package:musify_mu/features/player/domain/models/lyrics/lyrics.dart';

/// Translates raw `color-lyrics/v2` protobuf DTOs into validated, immutable
/// [TrackLyrics] domain entities at the data ingestion boundary.
///
/// Enforces fail-fast schema validation so malformed wire payloads throw
/// [FormatException] immediately rather than propagating corrupted values.
abstract final class ColorLyricsMapper {
  static const int _syncTypeUnsynced = 0;
  static const int _syncTypeLineSynced = 1;
  static const int _syncTypeSyllableSynced = 2;

  static const int _capStatusNone = 0;
  static const int _capStatusUncapped = 1;
  static const int _capStatusCapped = 3;

  /// Parses [dto] into a validated [TrackLyrics] domain entity, or returns `null`
  /// when the payload legitimately contains no lyrics body (e.g. empty or
  /// instrumental track wrapper).
  static TrackLyrics? fromProto(pb.ColorLyricsResponse dto) {
    if (!dto.hasLyrics() || dto.lyrics.lines.isEmpty) {
      return null;
    }

    final lyricsDto = dto.lyrics;
    final capStatus = _parseCapStatus(lyricsDto.capStatus);
    final rawLines = lyricsDto.lines;
    final rawAlternatives = lyricsDto.alternatives;

    final metadataColorScheme = dto.hasColors()
        ? _parseColorScheme(dto.colors)
        : null;

    final providerInfo =
        lyricsDto.provider.isEmpty &&
            lyricsDto.providerLyricsId.isEmpty &&
            lyricsDto.providerDisplayName.isEmpty
        ? null
        : LyricsProviderInfo(
            provider: lyricsDto.provider,
            providerLyricsId: lyricsDto.providerLyricsId,
            displayName: lyricsDto.providerDisplayName,
          );

    switch (lyricsDto.syncType) {
      case _syncTypeUnsynced:
        final unsyncedLines = <UnsyncedLyricLine>[
          for (final line in rawLines) UnsyncedLyricLine(words: line.words),
        ];
        final alternatives = _parseAlternatives(
          rawAlternatives,
          lineOrder: null,
        );
        return UnsyncedLyrics(
          metadata: _buildMetadata(
            lyricsDto: lyricsDto,
            hasVocalRemoval: dto.hasVocalRemoval,
            capStatus: capStatus,
            colorScheme: metadataColorScheme,
            providerInfo: providerInfo,
            alternatives: alternatives,
          ),
          lines: unsyncedLines,
        );

      case _syncTypeLineSynced:
        final indexed = <(int, SyncedLyricLine)>[];
        for (int i = 0; i < rawLines.length; i++) {
          final line = rawLines[i];
          final startMs = line.startTimeMs.toInt();
          if (startMs < 0) {
            throw FormatException(
              'LyricsLine[$i] has negative startTimeMs: $startMs',
            );
          }
          indexed.add((
            i,
            SyncedLyricLine(
              startTime: Duration(milliseconds: startMs),
              words: line.words,
            ),
          ));
        }

        final lineOrder = _canonicalOrderIfNeeded(
          indexed,
          (item) => item.startTime,
        );
        final alternatives = _parseAlternatives(
          rawAlternatives,
          lineOrder: lineOrder,
        );
        return LineSyncedLyrics(
          metadata: _buildMetadata(
            lyricsDto: lyricsDto,
            hasVocalRemoval: dto.hasVocalRemoval,
            capStatus: capStatus,
            colorScheme: metadataColorScheme,
            providerInfo: providerInfo,
            alternatives: alternatives,
          ),
          lines: <SyncedLyricLine>[for (final entry in indexed) entry.$2],
        );

      case _syncTypeSyllableSynced:
        final indexed = <(int, SyllableSyncedLyricLine)>[];
        for (int i = 0; i < rawLines.length; i++) {
          final line = rawLines[i];
          final startMs = line.startTimeMs.toInt();
          if (startMs < 0) {
            throw FormatException(
              'LyricsLine[$i] has negative startTimeMs: $startMs',
            );
          }
          final syllables = <LyricSyllable>[];
          for (int s = 0; s < line.syllables.length; s++) {
            final sylDto = line.syllables[s];
            final sylStartMs = sylDto.startTimeMs.toInt();
            final numChars = sylDto.numChars.toInt();
            if (sylStartMs < 0 || numChars < 0) {
              throw FormatException(
                'Syllable[$i][$s] has negative timing or character count '
                '(startTimeMs=$sylStartMs, numChars=$numChars)',
              );
            }
            syllables.add(
              LyricSyllable(
                startTime: Duration(milliseconds: sylStartMs),
                numChars: numChars,
              ),
            );
          }
          indexed.add((
            i,
            SyllableSyncedLyricLine(
              startTime: Duration(milliseconds: startMs),
              words: line.words,
              syllables: syllables,
            ),
          ));
        }

        final lineOrder = _canonicalOrderIfNeeded(
          indexed,
          (item) => item.startTime,
        );
        final alternatives = _parseAlternatives(
          rawAlternatives,
          lineOrder: lineOrder,
        );
        return SyllableSyncedLyrics(
          metadata: _buildMetadata(
            lyricsDto: lyricsDto,
            hasVocalRemoval: dto.hasVocalRemoval,
            capStatus: capStatus,
            colorScheme: metadataColorScheme,
            providerInfo: providerInfo,
            alternatives: alternatives,
          ),
          lines: <SyllableSyncedLyricLine>[
            for (final entry in indexed) entry.$2,
          ],
        );

      default:
        throw FormatException(
          'Unsupported lyrics sync_type: ${lyricsDto.syncType}',
        );
    }
  }

  /// Decodes a Spotify signed-32-bit ARGB color integer into [Color].
  ///
  /// Spotify sends `-14796444` (32-bit signed `0xFF1E3264`) or unsigned RGB ints.
  static Color parseProtoColor(
    int rawValue, {
    Color defaultColor = const Color(0xFF242424),
  }) {
    if (rawValue == 0) {
      return defaultColor;
    }
    final masked = rawValue & 0xFFFFFFFF;
    if ((masked & 0xFF000000) == 0) {
      return Color(0xFF000000 | masked);
    }
    return Color(masked);
  }

  static LyricsColorScheme _parseColorScheme(pb.ColorData colors) {
    return LyricsColorScheme(
      background: parseProtoColor(
        colors.background,
        defaultColor: const Color(0xFF242424),
      ),
      text: parseProtoColor(
        colors.text,
        defaultColor: const Color(0xFFFFFFFF),
      ),
      highlightText: parseProtoColor(
        colors.highlightText,
        defaultColor: const Color(0xFFFFFFFF),
      ),
    );
  }

  static LyricsCapStatus _parseCapStatus(int rawCapStatus) {
    return switch (rawCapStatus) {
      _capStatusNone => LyricsCapStatus.none,
      _capStatusUncapped => LyricsCapStatus.uncapped,
      _capStatusCapped => LyricsCapStatus.capped,
      _ => throw FormatException(
        'Unsupported lyrics cap_status: $rawCapStatus',
      ),
    };
  }

  /// Ensures chronological non-decreasing order for binary search while
  /// returning the index permutation so aligned [Alternative] lines remain in sync.
  static List<int>? _canonicalOrderIfNeeded<T>(
    List<(int, T)> items,
    Duration Function(T item) getStartTime,
  ) {
    bool isSorted = true;
    for (int i = 1; i < items.length; i++) {
      if (getStartTime(items[i].$2) < getStartTime(items[i - 1].$2)) {
        isSorted = false;
        break;
      }
    }
    if (isSorted) {
      return null;
    }
    items.sort((a, b) {
      final timeCmp = getStartTime(a.$2).compareTo(getStartTime(b.$2));
      return timeCmp != 0 ? timeCmp : a.$1.compareTo(b.$1);
    });
    return <int>[for (final entry in items) entry.$1];
  }

  static List<LyricsAlternative> _parseAlternatives(
    List<pb.Alternative> rawAlternatives, {
    required List<int>? lineOrder,
  }) {
    final result = <LyricsAlternative>[];
    for (int i = 0; i < rawAlternatives.length; i++) {
      final alt = rawAlternatives[i];
      if (alt.language.trim().isEmpty) {
        throw FormatException(
          'Lyrics alternative[$i] is missing a valid language code',
        );
      }
      final altLines = lineOrder == null
          ? alt.lines.toList(growable: false)
          : <String>[
              for (final origIdx in lineOrder)
                origIdx < alt.lines.length ? alt.lines[origIdx] : '',
            ];
      result.add(
        LyricsAlternative(
          language: alt.language,
          lines: altLines,
          isRtlLanguage: alt.isRtlLanguage,
        ),
      );
    }
    return result;
  }

  static LyricsMetadata _buildMetadata({
    required pb.LyricsResponse lyricsDto,
    required bool hasVocalRemoval,
    required LyricsCapStatus capStatus,
    required LyricsColorScheme? colorScheme,
    required LyricsProviderInfo? providerInfo,
    required List<LyricsAlternative> alternatives,
  }) {
    final trimmedLang = lyricsDto.language.trim();
    final trimmedSyncUri = lyricsDto.syncLyricsUri.trim();
    return LyricsMetadata(
      language: trimmedLang.isEmpty ? null : trimmedLang,
      isRtlLanguage: lyricsDto.isRtlLanguage,
      provider: providerInfo,
      syncLyricsUri: trimmedSyncUri.isEmpty ? null : trimmedSyncUri,
      capStatus: capStatus,
      hasVocalRemoval: hasVocalRemoval,
      colorScheme: colorScheme,
      alternatives: alternatives,
      translationLanguages: lyricsDto.translationLanguages,
    );
  }
}
