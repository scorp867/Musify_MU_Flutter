# Synced Lyrics Architecture & OOP Refactor Plan

## Context & Objectives
Upgrade Musify's Spotify Color Lyrics feature (`color-lyrics/v2`) from a static 5-line raw-protobuf preview into a synchronized, frequency-isolated, OOP domain-driven lyrics experience spanning both:
1. Live-synced **compact preview card** (`PlayerLyricsSection`) in `PeekScrollView`.
2. Dedicated **fullscreen synchronized lyrics screen** (`FullscreenLyricsScreen`) with auto-scroll, manual-scroll Sync recovery, tap-to-seek, syllable-level progressive highlight, RTL directionality, `Alternatives` script switching, provider attribution, and mini transport controls.
3. Preserve existing card color resolution (`VisualIdentityTrait` palette hierarchy first, `LyricsColorScheme` fallback second, surface fallback last).

---

## Findings from Spotify Decompiled Reference & Local Codebase Audit
- **Proto Wire Bug**: `protos/spotify/lyrics/color_lyrics.proto` declared `repeated string translation_languages = 18;`, whereas Spotify's `LyricsResponse.java` defines `TRANSLATION_LANGUAGES_FIELD_NUMBER = 19`.
- **Sync Algorithms (`upc0.java`, `s7d0.java`, `y3g.java`, `zru.java`)**:
  - Sync types (`bce0.java`): `0 = UNSYNCED`, `1 = LINE_SYNCED`, `2 = SYLLABLE_SYNCED`.
  - Cap status (`ace0.java`): `0 = NONE`, `1 = UNCAPPED`, `3 = CAPPED` (`"Lyrics preview"` title when capped vs `"Lyrics"`).
  - Active line resolution uses binary search over sorted start timestamps with a `+100ms` lookahead (`position + 100ms`), returning `-1` prior to the first line or when unsynced.
  - Syllable-synced highlighting accumulates `syllable.numChars` where `syllable.startTime <= position` (`zru.java` renders highlighted vs upcoming text spans).
  - Blank lines render `'♪'` (`x1m1.java:1104`).
- **UI Architecture (`pzl1.java`, `t0m1.java`, `tdn.java`, `t1m1.java`, `du80.java`)**:
  - Compact card caps body height cleanly, supports alternative script switching & expansion to fullscreen, shows `"Lyrics provided by ..."` attribution.
  - Fullscreen pauses auto-scroll on manual user scroll and surfaces a `"Sync"` action to snap back to the active line; tapping any synced line seeks playback to `line.startTime`.
- **Musify Leak/Perf Issues Fixed**:
  - Previously, `PlayerLyricsSection`, `LyricsRepository`, `NowPlayingScrollState`, and `PlayerScreen` depended directly on generated protobuf `ColorLyricsResponse`.
  - `PlayerScreen._onPositionChanged()` previously called `_syncCardRegistry()` + `setState(() {})` on the entire screen when the active lyric line changed.

---

## Architecture & Module Breakdown

### 1. Protobuf Wire Schema Fix
- Update `protos/spotify/lyrics/color_lyrics.proto`: change `translation_languages = 18` -> `19`.
- Regenerate `lib/core/protocol/generated/spotify/lyrics/color_lyrics.pb*.dart` via `protoc --dart_out`.

### 2. Clean Domain Entities & Boundary Mapper
- **`lib/features/player/domain/models/lyrics/track_lyrics.dart`** (and cohesive sub-files/exports via `lyrics.dart` barrel):
  - `sealed class TrackLyrics extends Equatable` (`@immutable`):
    - `final class UnsyncedLyrics extends TrackLyrics` (`UnmodifiableListView<UnsyncedLyricLine> lines`)
    - `final class LineSyncedLyrics extends TrackLyrics` (`UnmodifiableListView<SyncedLyricLine> lines`)
    - `final class SyllableSyncedLyrics extends TrackLyrics` (`UnmodifiableListView<SyllableSyncedLyricLine> lines`)
  - `sealed class LyricLine extends Equatable`:
    - `UnsyncedLyricLine`, `SyncedLyricLine`, `SyllableSyncedLyricLine`
  - `final class LyricSyllable extends Equatable` (`Duration startTime`, `int numChars`)
  - `final class LyricsAlternative extends Equatable` (`String language`, `UnmodifiableListView<String> lines`, `bool isRtlLanguage`)
  - `final class LyricsMetadata extends Equatable` (`String? language`, `bool isRtlLanguage`, `LyricsProviderInfo? provider`, `String? syncLyricsUri`, `LyricsCapStatus capStatus`, `bool hasVocalRemoval`, `LyricsColorScheme? colorScheme`, `UnmodifiableListView<LyricsAlternative> alternatives`, `UnmodifiableListView<String> translationLanguages`)
  - `final class LyricsProviderInfo extends Equatable`
  - `final class LyricsColorScheme extends Equatable`
  - `enum LyricsCapStatus { none, uncapped, capped }`
  - `sealed class TrackLyricsStatus extends Equatable`:
    - `TrackLyricsAvailable(TrackLyrics lyrics)`
    - `TrackLyricsUnavailable()`
    - `TrackLyricsFailure(String message)`
- **`lib/features/player/domain/repositories/lyrics_repository.dart`**:
  - Return `Future<TrackLyrics?>` instead of raw protobuf `ColorLyricsResponse?`.
- **`lib/features/player/data/mappers/color_lyrics_mapper.dart`**:
  - Fail-fast boundary mapper validating protobuf wire values (`sync_type`, `cap_status`, non-negative `startTimeMs` and `numChars`, non-empty `Alternative.language`), throwing `FormatException` on malformed schemas.
  - Returns `null` only when `!dto.hasLyrics() || dto.lyrics.lines.isEmpty`.
- **`lib/features/player/data/repositories/color_lyrics_repository.dart`**:
  - Uses `ColorLyricsMapper.fromProto`, preserves epoch-guarded memory cache (caching both available and unavailable outcomes cleanly).
- **`lib/features/player/application/scroll/` (`now_playing_scroll_state.dart`, `now_playing_scroll_bloc.dart`)**:
  - Replace `ColorLyricsResponse?` with `TrackLyricsStatus lyricsStatus` (plus convenience getter `TrackLyrics? get lyrics`).

### 3. Pure O(log N) Sync Engine
- **`lib/features/player/domain/services/lyrics_sync_engine.dart`**:
  - Pure stateless evaluator `LyricsSyncEngine.evaluate(TrackLyrics lyrics, Duration position, {Duration lookahead = const Duration(milliseconds: 100)})` -> `LyricsSyncSnapshot`.
  - Binary search for active line (`-1` when unsynced or before `lines.first.startTime - lookahead`).
  - Syllable char count computation for `SyllableSyncedLyrics`.
  - Clean UTF-16 surrogate-safe character boundary splitting helper.

### 4. Presentation Layer (Frequency-Isolated & Reused Text Widgets)
- **`lib/features/player/presentation/widgets/sections/lyrics_color_parser.dart`** & **`lyrics_card.dart`**:
  - Shared `LyricsPaletteResolver` preserving `VisualIdentityTrait` palette hierarchy -> `LyricsColorScheme` -> surface fallback.
  - Reusable `SyncedLyricLineView` widget (handles `'♪'` instrumental display, syllable partial highlight spans, past/active/future contrast, RTL directionality, optional `Alternative` script display, smooth GPU `AnimatedScale`).
  - Refactored `PlayerLyricsSection`: accepts `TrackLyrics?` + `ValueListenable<Duration>? positionListenable` + `VoidCallback? onTapHeader` + initial `activeLineIndex` fallback when no listenable is passed (e.g. unit tests / debug screen).
  - Compact synced list window auto-scrolls smoothly to keep active line centered, shows `"Lyrics"` vs `"Lyrics preview"`, optional alternative script toggle, expand icon button, `"Show lyrics"` action, and `"Lyrics provided by ..."` attribution.
- **`lib/features/player/presentation/screens/fullscreen_lyrics_screen.dart`**:
  - Live-reactive via `ValueListenable<FullscreenLyricsViewData>` and `ValueListenable<Duration> positionListenable` so track transitions mid-viewing update seamlessly.
  - Header with close button, artwork thumbnail (bounded cache size), title/artist, and `Alternatives` script picker (Original / Alternate / Interlinear Both).
  - Measured-layout scroll offset engine for accurate auto-scroll across multi-line wrapped lyrics + vertical edge-fade `ShaderMask`.
  - Manual scroll detection pausing auto-scroll and revealing crisp `"Sync"` button (rounded rectangle `BorderRadius.circular(10)`, `>= 44dp` height) to re-engage auto-scroll.
  - Tap-to-seek on any synced line + haptic feedback.
  - Bottom safe-area mini transport controls (`PlayerSeekBar` + Previous / Play-Pause / Next).
- **`lib/features/player/presentation/scroll/scroll_card_registry.dart` & `player_screen.dart`**:
  - Pass `ValueListenable<Duration>? positionListenable` and `TrackLyrics? lyrics`.
  - Remove `_onPositionChanged` full-screen `setState` and card registry churn.
  - Update `_onExpandLyrics` to push `FullscreenLyricsScreen` with live notifier updates synced from `_boundQueueBloc`, `_scrollBloc`, and `_dataPool`.
- **`lib/features/player/presentation/screens/debug_now_playing_screen.dart`**:
  - Update cleanly for `TrackLyricsStatus` / `TrackLyrics` domain models.

---

## Verification Plan
1. Update existing tests (`now_playing_cards_pipeline_test.dart`, `session_reset_hooks_test.dart`, `scroll_card_registry_test.dart`) to domain models.
2. Add comprehensive unit & widget tests:
   - Protobuf wire tag 19 roundtrip + `ColorLyricsMapper` validation/fail-fast `FormatException` tests.
   - `LyricsSyncEngine` binary search, `+100ms` lookahead, pre-intro `-1`, syllable accumulation, surrogate safety.
   - `PlayerLyricsSection` live sync updates via `ValueNotifier<Duration>`, RTL, `Alternatives` toggle, attribution, `"Lyrics preview"` title.
   - `FullscreenLyricsScreen` auto-scroll, manual scroll `"Sync"` button flow, tap-to-seek, script switching, live track change updates.
3. Run static analysis (`flutter analyze`), test suite (`flutter test`), project scripts (`lint_runner.py`, `mobile_audit.py`), and `flutter build apk --debug`.
