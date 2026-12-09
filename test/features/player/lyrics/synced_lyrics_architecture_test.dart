import 'package:fixnum/fixnum.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:musify_mu/core/kodiak/dataloader/data_pool.dart';
import 'package:musify_mu/core/kodiak/dataloader/data_pool_impl.dart';
import 'package:musify_mu/core/kodiak/extendedmetadataimpl/extended_metadata_data_source.dart';
import 'package:musify_mu/core/protocol/generated/spotify/lyrics/color_lyrics.pb.dart'
    as pb;
import 'package:musify_mu/features/home_feed/domain/models/traits.dart';
import 'package:musify_mu/features/player/application/queue/mobius/player_queue_mobius_controller.dart';
import 'package:musify_mu/features/player/data/mappers/color_lyrics_mapper.dart';
import 'package:musify_mu/features/player/domain/models/context_track.dart';
import 'package:musify_mu/features/player/domain/models/lyrics/lyrics.dart';
import 'package:musify_mu/features/player/domain/models/now_playing_view_model.dart';
import 'package:musify_mu/features/player/domain/models/play_origin.dart';
import 'package:musify_mu/features/player/domain/models/player_state.dart';
import 'package:musify_mu/features/player/domain/models/scroll_card_descriptor.dart';
import 'package:musify_mu/features/player/domain/repositories/lyrics_repository.dart';
import 'package:musify_mu/features/player/domain/repositories/scrollsita_repository.dart';
import 'package:musify_mu/features/player/domain/services/lyrics_sync_engine.dart';
import 'package:musify_mu/features/player/presentation/screens/fullscreen_lyrics_screen.dart';
import 'package:musify_mu/features/player/presentation/screens/player_screen.dart';
import 'package:musify_mu/features/player/presentation/widgets/sections/lyrics_card.dart';
import 'package:musify_mu/features/player/presentation/widgets/sections/lyrics_color_parser.dart';

LyricsMetadata _buildMetadata({
  String? language = 'en',
  bool isRtlLanguage = false,
  LyricsProviderInfo? provider,
  LyricsCapStatus capStatus = LyricsCapStatus.uncapped,
  bool hasVocalRemoval = false,
  LyricsColorScheme? colorScheme,
  List<LyricsAlternative> alternatives = const <LyricsAlternative>[],
  List<String> translationLanguages = const <String>[],
}) {
  return LyricsMetadata(
    language: language,
    isRtlLanguage: isRtlLanguage,
    provider: provider,
    syncLyricsUri: null,
    capStatus: capStatus,
    hasVocalRemoval: hasVocalRemoval,
    colorScheme: colorScheme,
    alternatives: alternatives,
    translationLanguages: translationLanguages,
  );
}

void main() {
  group('Protobuf schema & ColorLyricsMapper boundary validation', () {
    test(
      'roundtrips translation_languages on wire field 19 cleanly',
      () {
        final dto = pb.ColorLyricsResponse(
          hasVocalRemoval: true,
          colors: pb.ColorData(
            background: 0xFF1E3264.toSigned(32),
            text: 0xFFCCCCCC.toSigned(32),
            highlightText: -1,
          ),
          lyrics: pb.LyricsResponse(
            syncType: 1,
            language: 'ja',
            isRtlLanguage: false,
            provider: 'musixmatch',
            providerLyricsId: 'mx-42',
            providerDisplayName: 'Musixmatch',
            capStatus: 1,
            translationLanguages: const <String>['en', 'es'],
            lines: <pb.LyricsLine>[
              pb.LyricsLine(startTimeMs: Int64(1200), words: 'Hello world'),
            ],
          ),
        );

        final decodedDto = pb.ColorLyricsResponse.fromBuffer(dto.writeToBuffer());
        expect(decodedDto.lyrics.translationLanguages, equals(const ['en', 'es']));

        final domain = ColorLyricsMapper.fromProto(decodedDto);
        expect(domain, isA<LineSyncedLyrics>());
        final synced = domain! as LineSyncedLyrics;
        expect(synced.metadata.translationLanguages, equals(const ['en', 'es']));
        expect(synced.metadata.hasVocalRemoval, isTrue);
        expect(synced.metadata.provider?.attributionLabel, 'Lyrics provided by Musixmatch');
        expect(synced.metadata.colorScheme?.background, const Color(0xFF1E3264));
      },
    );

    test('returns null when lyrics message is absent or empty', () {
      expect(ColorLyricsMapper.fromProto(pb.ColorLyricsResponse()), isNull);
      expect(
        ColorLyricsMapper.fromProto(
          pb.ColorLyricsResponse(lyrics: pb.LyricsResponse(lines: const [])),
        ),
        isNull,
      );
    });

    test('canonicalizes unsorted timed lines while keeping aligned alternatives', () {
      final dto = pb.ColorLyricsResponse(
        lyrics: pb.LyricsResponse(
          syncType: 1,
          alternatives: <pb.Alternative>[
            pb.Alternative(
              language: 'en-Latn',
              isRtlLanguage: false,
              lines: const <String>['Second alt', 'First alt'],
            ),
          ],
          lines: <pb.LyricsLine>[
            pb.LyricsLine(startTimeMs: Int64(4000), words: 'Second line'),
            pb.LyricsLine(startTimeMs: Int64(1500), words: 'First line'),
          ],
        ),
      );

      final parsed = ColorLyricsMapper.fromProto(dto)! as LineSyncedLyrics;
      expect(parsed.lines.map((l) => l.words).toList(), equals(['First line', 'Second line']));
      expect(parsed.metadata.alternatives.single.lines, equals(['First alt', 'Second alt']));
    });

    test('throws FormatException on invalid syncType, capStatus, negative timings, or empty alternative language', () {
      expect(
        () => ColorLyricsMapper.fromProto(
          pb.ColorLyricsResponse(
            lyrics: pb.LyricsResponse(
              syncType: 99,
              lines: <pb.LyricsLine>[pb.LyricsLine(words: 'line')],
            ),
          ),
        ),
        throwsFormatException,
      );

      expect(
        () => ColorLyricsMapper.fromProto(
          pb.ColorLyricsResponse(
            lyrics: pb.LyricsResponse(
              syncType: 1,
              capStatus: 2,
              lines: <pb.LyricsLine>[pb.LyricsLine(startTimeMs: Int64(100), words: 'line')],
            ),
          ),
        ),
        throwsFormatException,
      );

      expect(
        () => ColorLyricsMapper.fromProto(
          pb.ColorLyricsResponse(
            lyrics: pb.LyricsResponse(
              syncType: 1,
              lines: <pb.LyricsLine>[pb.LyricsLine(startTimeMs: Int64(-50), words: 'bad')],
            ),
          ),
        ),
        throwsFormatException,
      );

      expect(
        () => ColorLyricsMapper.fromProto(
          pb.ColorLyricsResponse(
            lyrics: pb.LyricsResponse(
              syncType: 2,
              lines: <pb.LyricsLine>[
                pb.LyricsLine(
                  startTimeMs: Int64(100),
                  words: 'word',
                  syllables: <pb.Syllable>[
                    pb.Syllable(
                      startTimeMs: Int64(100),
                      numChars: Int64(-1),
                    ),
                  ],
                ),
              ],
            ),
          ),
        ),
        throwsFormatException,
      );

      expect(
        () => ColorLyricsMapper.fromProto(
          pb.ColorLyricsResponse(
            lyrics: pb.LyricsResponse(
              syncType: 0,
              lines: <pb.LyricsLine>[pb.LyricsLine(words: 'line')],
              alternatives: <pb.Alternative>[
                pb.Alternative(language: '   ', lines: const <String>['alt']),
              ],
            ),
          ),
        ),
        throwsFormatException,
      );
    });
  });

  group('LyricsSyncEngine', () {
    test('returns unsynced snapshot for UnsyncedLyrics', () {
      final lyrics = UnsyncedLyrics(
        metadata: _buildMetadata(),
        lines: const <UnsyncedLyricLine>[
          UnsyncedLyricLine(words: 'Static line 1'),
          UnsyncedLyricLine(words: ''),
        ],
      );

      final snapshot = LyricsSyncEngine.evaluate(lyrics, const Duration(seconds: 12));
      expect(snapshot.isSynced, isFalse);
      expect(snapshot.activeLineIndex, equals(-1));
      expect(snapshot.phaseForLine(0), equals(LyricsLinePhase.unsynced));
      expect(lyrics.lines[1].displayWords, equals(LyricLine.instrumentalGlyph));
    });

    test('binary search applies +100ms lookahead and returns -1 before line 0', () {
      final lyrics = LineSyncedLyrics(
        metadata: _buildMetadata(),
        lines: <SyncedLyricLine>[
          SyncedLyricLine(startTime: const Duration(milliseconds: 5000), words: 'Line 0'),
          SyncedLyricLine(startTime: const Duration(milliseconds: 10000), words: 'Line 1'),
          SyncedLyricLine(startTime: const Duration(milliseconds: 15000), words: 'Line 2'),
        ],
      );

      final beforeThreshold = LyricsSyncEngine.evaluate(
        lyrics,
        const Duration(milliseconds: 4899),
      );
      expect(beforeThreshold.activeLineIndex, equals(-1));
      expect(beforeThreshold.phaseForLine(0), equals(LyricsLinePhase.future));

      final atLookahead = LyricsSyncEngine.evaluate(
        lyrics,
        const Duration(milliseconds: 4900),
      );
      expect(atLookahead.activeLineIndex, equals(0));
      expect(atLookahead.phaseForLine(0), equals(LyricsLinePhase.active));
      expect(atLookahead.phaseForLine(1), equals(LyricsLinePhase.future));

      final middle = LyricsSyncEngine.evaluate(
        lyrics,
        const Duration(milliseconds: 12000),
      );
      expect(middle.activeLineIndex, equals(1));
      expect(middle.phaseForLine(0), equals(LyricsLinePhase.past));
      expect(middle.phaseForLine(1), equals(LyricsLinePhase.active));
      expect(middle.phaseForLine(2), equals(LyricsLinePhase.future));
    });

    test('computes progressive syllable highlights and guards UTF-16 surrogate boundaries', () {
      final lyrics = SyllableSyncedLyrics(
        metadata: _buildMetadata(),
        lines: <SyllableSyncedLyricLine>[
          SyllableSyncedLyricLine(
            startTime: const Duration(milliseconds: 1000),
            words: 'Hi 🎵 you',
            syllables: <LyricSyllable>[
              LyricSyllable(startTime: const Duration(milliseconds: 1000), numChars: 3),
              // '🎵' occupies 2 UTF-16 code units; numChars == 1 points mid-surrogate
              LyricSyllable(startTime: const Duration(milliseconds: 1500), numChars: 1),
              LyricSyllable(startTime: const Duration(milliseconds: 2000), numChars: 5),
            ],
          ),
        ],
      );

      final step1 = LyricsSyncEngine.evaluate(
        lyrics,
        const Duration(milliseconds: 1200),
      );
      expect(step1.activeLineIndex, equals(0));
      expect(step1.highlightedCharCount, equals(3));

      final step2 = LyricsSyncEngine.evaluate(
        lyrics,
        const Duration(milliseconds: 1600),
      );
      // Aligned past the low surrogate so '🎵' stays intact (3 + 2 = 5 code units).
      expect(step2.highlightedCharCount, equals(5));
      final split = LyricsSyncEngine.splitHighlightedText(
        'Hi 🎵 you',
        step2.highlightedCharCount,
      );
      expect(split.$1, equals('Hi 🎵'));
      expect(split.$2, equals(' you'));
    });
  });

  group('PlayerLyricsSection & LyricsPaletteResolver', () {
    test('preserves VisualIdentityTrait palette priority over ColorLyrics ColorData', () {
      const trait = VisualIdentityTrait(
        higherContrast: VisualColorSet(
          backgroundBase: 0xFF102030,
          backgroundTintedBase: 0xFF203040,
          textBase: 0xFFFAFAFA,
          textSubdued: 0xFFB0BEC5,
          textBrightAccent: 0xFF1ED760,
        ),
      );
      final lyrics = UnsyncedLyrics(
        metadata: _buildMetadata(
          colorScheme: const LyricsColorScheme(
            background: Color(0xFF991122),
            text: Color(0xFFCCCCCC),
            highlightText: Color(0xFFEEEEEE),
          ),
        ),
        lines: const <UnsyncedLyricLine>[UnsyncedLyricLine(words: 'Line')],
      );

      final withTrait = LyricsPaletteResolver.resolve(
        visualIdentity: trait,
        lyrics: lyrics,
      );
      expect(withTrait.startBackground, equals(const Color(0xFF102030)));

      final withoutTrait = LyricsPaletteResolver.resolve(
        visualIdentity: null,
        lyrics: lyrics,
      );
      expect(withoutTrait.startBackground, equals(const Color(0xFF991122)));
    });

    testWidgets(
      'compact card keeps minimal header layout and updates synced highlight via positionListenable',
      (tester) async {
        final pool = DataPoolImpl(dataSource: ExtendedMetadataDataSourceImpl());
        addTearDown(pool.dispose);
        const trackUri = 'spotify:track:compactSync1';
        pool.ingestTraits(trackUri, <String, Trait>{
          '$VisualIdentityTrait': const VisualIdentityTrait(
            higherContrast: VisualColorSet(
              backgroundBase: 0xFF1A2838,
              backgroundTintedBase: 0xFF111A24,
              textBase: 0xFFFFFFFF,
              textSubdued: 0xFF707880,
              textBrightAccent: 0xFF1ED760,
            ),
          ),
        });

        final lyrics = LineSyncedLyrics(
          metadata: _buildMetadata(
            capStatus: LyricsCapStatus.capped,
            provider: const LyricsProviderInfo(
              provider: 'musixmatch',
              providerLyricsId: '1',
              displayName: 'Musixmatch',
            ),
            alternatives: <LyricsAlternative>[
              LyricsAlternative(
                language: 'ja-Latn',
                lines: const <String>['Hajime no uta', 'Tsugi no uta'],
                isRtlLanguage: false,
              ),
            ],
          ),
          lines: <SyncedLyricLine>[
            SyncedLyricLine(
              startTime: const Duration(milliseconds: 1000),
              words: '最初の歌',
            ),
            SyncedLyricLine(
              startTime: const Duration(milliseconds: 5000),
              words: '次の歌',
            ),
          ],
        );

        final posNotifier = ValueNotifier<Duration>(
          const Duration(milliseconds: 1500),
        );
        addTearDown(posNotifier.dispose);

        int expandTapped = 0;

        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: PlayerLyricsSection(
                trackUri: trackUri,
                dataPool: pool,
                lyrics: lyrics,
                positionListenable: posNotifier,
                onTapHeader: () => expandTapped++,
                onShowFullscreen: () => expandTapped++,
              ),
            ),
          ),
        );

        await tester.pumpAndSettle();
        expect(find.text('Lyrics preview'), findsOneWidget);
        expect(find.byIcon(Icons.open_in_full_rounded), findsNothing);
        expect(find.text('Orig'), findsNothing);
        expect(find.text('Lyrics provided by Musixmatch'), findsNothing);

        final line1Before = tester.widget<Text>(find.text('最初の歌'));
        final line2Before = tester.widget<Text>(find.text('次の歌'));
        expect(
          DefaultTextStyle.of(
            tester.element(find.text('最初の歌')),
          ).style.color,
          equals(const Color(0xFFFFFFFF)),
        );
        expect(
          DefaultTextStyle.of(
            tester.element(find.text('次の歌')),
          ).style.color,
          equals(const Color(0xFF707880)),
        );
        expect(line1Before.data, equals('最初の歌'));
        expect(line2Before.data, equals('次の歌'));

        // Advance playback position cleanly via ValueNotifier without rebuilding parent.
        posNotifier.value = const Duration(milliseconds: 5100);
        await tester.pumpAndSettle();
        expect(
          DefaultTextStyle.of(
            tester.element(find.text('次の歌')),
          ).style.color,
          equals(const Color(0xFFFFFFFF)),
        );

        await tester.tap(find.text('Show lyrics'));
        await tester.pumpAndSettle();
        expect(expandTapped, equals(1));
      },
    );
  });

  group('FullscreenLyricsScreen', () {
    testWidgets(
      'supports tap-to-seek, manual scroll Sync button, RTL directionality, and live track updates',
      (tester) async {
        final lyrics1 = LineSyncedLyrics(
          metadata: _buildMetadata(
            language: 'ar',
            isRtlLanguage: true,
            provider: const LyricsProviderInfo(
              provider: 'musixmatch',
              providerLyricsId: 'ar-1',
              displayName: 'Musixmatch',
            ),
            alternatives: <LyricsAlternative>[
              LyricsAlternative(
                language: 'ar-Latn',
                lines: <String>[for (int i = 0; i < 30; i++) 'Romanized line $i'],
                isRtlLanguage: false,
              ),
            ],
          ),
          lines: <SyncedLyricLine>[
            for (int i = 0; i < 30; i++)
              SyncedLyricLine(
                startTime: Duration(seconds: (i + 1) * 3),
                words: i == 0 ? '' : 'السطر العربي رقم $i',
              ),
          ],
        );

        final lyrics2 = UnsyncedLyrics(
          metadata: _buildMetadata(language: 'en'),
          lines: const <UnsyncedLyricLine>[
            UnsyncedLyricLine(words: 'Second track unsynced line'),
          ],
        );

        final viewData = ValueNotifier<FullscreenLyricsViewData>(
          FullscreenLyricsViewData(
            trackUri: 'spotify:track:rtlTrack1',
            title: 'Arabic Song',
            artist: 'Test Artist',
            duration: const Duration(minutes: 3),
            transportPhase: NowPlayingTransportPhase.playing,
            canSkipNext: true,
            canSkipPrevious: true,
            lyrics: lyrics1,
          ),
        );
        final pos = ValueNotifier<Duration>(const Duration(seconds: 6));
        final drag = ValueNotifier<Duration?>(null);
        addTearDown(() {
          viewData.dispose();
          pos.dispose();
          drag.dispose();
        });

        final seeks = <Duration>[];

        await tester.pumpWidget(
          MaterialApp(
            home: FullscreenLyricsScreen(
              viewDataListenable: viewData,
              positionListenable: pos,
              dragPositionListenable: drag,
              onDragPositionChanged: (d) => drag.value = d,
              onSeek: seeks.add,
              onPlayPause: () {},
              onNext: () {},
              onPrevious: () {},
            ),
          ),
        );
        await tester.pumpAndSettle();

        expect(find.text('Arabic Song'), findsOneWidget);
        expect(find.text(LyricLine.instrumentalGlyph), findsOneWidget);

        // Verify RTL rendering on Arabic lyric line.
        final rtlText = tester.widget<Text>(find.text('السطر العربي رقم 2'));
        expect(rtlText.textDirection, equals(TextDirection.rtl));

        // Tapping a synced line triggers seek to that line's startTime.
        await tester.tap(find.text('السطر العربي رقم 2'));
        await tester.pump();
        expect(seeks, equals(const <Duration>[Duration(seconds: 9)]));

        // User drag reveals the Sync recovery button.
        await tester.drag(find.byType(ListView), const Offset(0, -300));
        await tester.pumpAndSettle();
        expect(find.text('Sync'), findsOneWidget);

        await tester.tap(find.text('Sync'));
        await tester.pumpAndSettle();
        expect(find.text('Sync'), findsNothing);

        // Switch script via translate sheet to Interlinear Both.
        await tester.tap(find.byTooltip('Switch lyrics script'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('Original + ar-Latn'));
        await tester.pumpAndSettle();
        expect(find.text('Romanized line 1'), findsOneWidget);

        // Track changes mid-fullscreen cleanly update title and lines.
        viewData.value = FullscreenLyricsViewData(
          trackUri: 'spotify:track:track2',
          title: 'Next Unsynced Song',
          artist: 'Artist 2',
          duration: const Duration(minutes: 4),
          transportPhase: NowPlayingTransportPhase.paused,
          canSkipNext: false,
          canSkipPrevious: true,
          lyrics: lyrics2,
        );
        await tester.pumpAndSettle();
        expect(find.text('Next Unsynced Song'), findsOneWidget);
        expect(find.text('Second track unsynced line'), findsOneWidget);
      },
    );

    testWidgets(
      'PlayerScreen opens FullscreenLyricsScreen from compact card and pops back cleanly',
      (tester) async {
        tester.view.physicalSize = const Size(390, 844);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(() {
          tester.view.resetPhysicalSize();
          tester.view.resetDevicePixelRatio();
        });

        final pool = DataPoolImpl(dataSource: ExtendedMetadataDataSourceImpl());
        addTearDown(pool.dispose);
        const trackUri = 'spotify:track:3ySVdXje5nm31d7vL3jNV3';

        final scrollRepo = _StubScrollSitaRepository(
          const <ScrollCardDescriptor>[LyricsCardDescriptor(entityUri: trackUri)],
        );
        final lyricsRepo = _StubLyricsRepository(
          LineSyncedLyrics(
            metadata: _buildMetadata(
              provider: const LyricsProviderInfo(
                provider: 'musixmatch',
                providerLyricsId: '99',
                displayName: 'Musixmatch',
              ),
            ),
            lines: <SyncedLyricLine>[
              SyncedLyricLine(
                startTime: Duration.zero,
                words: 'Opening synced line',
              ),
              SyncedLyricLine(
                startTime: const Duration(seconds: 6),
                words: 'Second synced line',
              ),
            ],
          ),
        );

        final track = ContextTrack.builder(trackUri).metadata(const {
          ContextTrackMetadata.keyTitle: 'E2E Track',
          ContextTrackMetadata.keyArtistName: 'E2E Artist',
        }).build();

        await tester.pumpWidget(
          MultiRepositoryProvider(
            providers: [
              RepositoryProvider<DataPool>.value(value: pool),
              RepositoryProvider<ScrollSitaRepository>.value(value: scrollRepo),
              RepositoryProvider<LyricsRepository>.value(value: lyricsRepo),
            ],
            child: MaterialApp(
              home: PlayerScreen(
                title: 'E2E Track',
                artist: 'E2E Artist',
                duration: const Duration(minutes: 3),
                currentTrack: track,
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        expect(find.text('Opening synced line'), findsOneWidget);
        await tester.ensureVisible(find.text('Show lyrics'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('Show lyrics'));
        await tester.pumpAndSettle();

        expect(find.byType(FullscreenLyricsScreen), findsOneWidget);
        expect(
          find.descendant(
            of: find.byType(FullscreenLyricsScreen),
            matching: find.text('Second synced line'),
          ),
          findsOneWidget,
        );

        await tester.tap(find.byTooltip('Close lyrics'));
        await tester.pumpAndSettle();
        expect(find.byType(FullscreenLyricsScreen), findsNothing);
      },
    );

    testWidgets(
      'FullscreenLyricsScreen seekbar and active lyric advance continuously with playing clock without user taps',
      (tester) async {
        tester.view.physicalSize = const Size(390, 844);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(() {
          tester.view.resetPhysicalSize();
          tester.view.resetDevicePixelRatio();
        });

        final pool = DataPoolImpl(dataSource: ExtendedMetadataDataSourceImpl());
        addTearDown(pool.dispose);
        const trackUri = 'spotify:track:3ySVdXje5nm31d7vL3jNV3';

        int fakeEpochMs = 10000;
        final track = ContextTrack.builder(trackUri).uid('t1').metadata(const {
          ContextTrackMetadata.keyTitle: 'Live Sync Track',
          ContextTrackMetadata.keyArtistName: 'Sync Artist',
        }).build();

        final queueController = PlayerQueueMobiusController(
          initialModel: const QueueModel(isLoading: false),
        );
        addTearDown(queueController.close);

        queueController.dispatch(
          PlayerStateChangedEvent(
            PlayerState(
              contextUri: 'spotify:playlist:sync1',
              playOrigin: const PlayOrigin(featureIdentifier: 'playlist'),
              track: track,
              timestamp: 10000,
              positionAsOfTimestamp: 0,
              duration: 120000,
              isPlaying: true,
              isPaused: false,
            ),
          ),
        );

        final scrollRepo = _StubScrollSitaRepository(
          const <ScrollCardDescriptor>[LyricsCardDescriptor(entityUri: trackUri)],
        );
        final lyricsRepo = _StubLyricsRepository(
          LineSyncedLyrics(
            metadata: _buildMetadata(
              colorScheme: const LyricsColorScheme(
                background: Color(0xFF202020),
                text: Color(0xFF707880),
                highlightText: Color(0xFFFFFFFF),
              ),
              provider: const LyricsProviderInfo(
                provider: 'musixmatch',
                providerLyricsId: 'mx-live',
                displayName: 'Musixmatch',
              ),
            ),
            lines: <SyncedLyricLine>[
              SyncedLyricLine(
                startTime: Duration.zero,
                words: 'Live line zero',
              ),
              SyncedLyricLine(
                startTime: const Duration(milliseconds: 3000),
                words: 'Live line three seconds',
              ),
              SyncedLyricLine(
                startTime: const Duration(milliseconds: 6000),
                words: 'Live line six seconds',
              ),
            ],
          ),
        );

        await tester.pumpWidget(
          MultiRepositoryProvider(
            providers: [
              RepositoryProvider<DataPool>.value(value: pool),
              RepositoryProvider<ScrollSitaRepository>.value(value: scrollRepo),
              RepositoryProvider<LyricsRepository>.value(value: lyricsRepo),
            ],
            child: MaterialApp(
              home: PlayerScreen(
                title: 'Live Sync Track',
                artist: 'Sync Artist',
                duration: const Duration(minutes: 2),
                queueBloc: queueController,
                nowEpochMsProvider: () => fakeEpochMs,
              ),
            ),
          ),
        );
        // Pump bounded frames because PlayerScreen's active playing Ticker runs continuously.
        for (int i = 0; i < 6; i++) {
          await tester.pump(const Duration(milliseconds: 50));
        }

        await tester.ensureVisible(find.text('Show lyrics'));
        for (int i = 0; i < 6; i++) {
          await tester.pump(const Duration(milliseconds: 50));
        }
        await tester.tap(find.text('Show lyrics'));
        // Pump past the 280ms route transition (would mute ticker if route were opaque).
        for (int i = 0; i < 8; i++) {
          await tester.pump(const Duration(milliseconds: 50));
        }

        expect(find.byType(FullscreenLyricsScreen), findsOneWidget);
        expect(find.text('Lyrics provided by Musixmatch'), findsOneWidget);

        // Advance clock by 3.2 seconds and pump 100ms ticker ticks without user taps.
        fakeEpochMs = 13200;
        for (int i = 0; i < 6; i++) {
          await tester.pump(const Duration(milliseconds: 80));
        }

        final sliderAfter3s = tester.widget<Slider>(
          find.descendant(
            of: find.byType(FullscreenLyricsScreen),
            matching: find.byType(Slider),
          ),
        );
        expect(sliderAfter3s.value, equals(3200.0));
        expect(
          DefaultTextStyle.of(
            tester.element(
              find.descendant(
                of: find.byType(FullscreenLyricsScreen),
                matching: find.text('Live line three seconds'),
              ),
            ),
          ).style.color,
          equals(const Color(0xFFFFFFFF)),
        );

        // Advance clock by another 3.0 seconds and verify both seekbar and line 2 update.
        fakeEpochMs = 16200;
        for (int i = 0; i < 6; i++) {
          await tester.pump(const Duration(milliseconds: 80));
        }

        final sliderAfter6s = tester.widget<Slider>(
          find.descendant(
            of: find.byType(FullscreenLyricsScreen),
            matching: find.byType(Slider),
          ),
        );
        expect(sliderAfter6s.value, equals(6200.0));
        expect(
          DefaultTextStyle.of(
            tester.element(
              find.descendant(
                of: find.byType(FullscreenLyricsScreen),
                matching: find.text('Live line six seconds'),
              ),
            ),
          ).style.color,
          equals(const Color(0xFFFFFFFF)),
        );
      },
    );
  });
}

final class _StubScrollSitaRepository implements ScrollSitaRepository {
  final List<ScrollCardDescriptor> _cards;

  _StubScrollSitaRepository(this._cards);

  @override
  Future<List<ScrollCardDescriptor>> getScrollCards([
    String? trackId,
    String? artistUri,
  ]) async => _cards;
}

final class _StubLyricsRepository implements LyricsRepository {
  final TrackLyrics? _lyrics;

  _StubLyricsRepository(this._lyrics);

  @override
  Future<TrackLyrics?> getLyrics(String trackId) async => _lyrics;
}
