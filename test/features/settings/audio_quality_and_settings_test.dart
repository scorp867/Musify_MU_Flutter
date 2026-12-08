import 'package:flutter/material.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:musify_mu/app/di/mode_persistence.dart';
import 'package:musify_mu/features/settings/application/settings_cubit.dart';
import 'package:musify_mu/features/settings/data/repositories/shared_prefs_audio_quality_repository.dart';
import 'package:musify_mu/features/settings/domain/entities/audio_quality_settings.dart';
import 'package:musify_mu/features/settings/presentation/screens/settings_screen.dart';

class _InMemoryModePersistence implements ModePersistence {
  bool? _value;

  _InMemoryModePersistence({bool? initialMode}) : _value = initialMode;

  @override
  Future<bool?> loadMode() async => _value;

  @override
  Future<void> saveMode(bool isOnline) async {
    _value = isOnline;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues(<String, Object>{});
  });

  group('AudioQualitySettings & Repository', () {
    test('persists and restores Wi-Fi, Cellular, auto-adjust, and bg caching flags', () async {
      final repo = SharedPrefsAudioQualityRepository();
      final initial = await repo.load();
      expect(initial.wifiQuality, StreamQualityTier.auto);
      expect(initial.cellularQuality, StreamQualityTier.auto);
      expect(initial.allowAutoAdjust, isTrue);
      expect(initial.backgroundCompleteActiveTrack, isTrue);

      const updated = AudioQualitySettings(
        wifiQuality: StreamQualityTier.veryHigh,
        cellularQuality: StreamQualityTier.normal,
        allowAutoAdjust: false,
        backgroundCompleteActiveTrack: false,
      );
      await repo.update(updated);

      final repo2 = SharedPrefsAudioQualityRepository();
      final reloaded = await repo2.load();
      expect(reloaded, updated);

      await repo.dispose();
      await repo2.dispose();
    });

    test('identifies Premium vs Free catalogues accurately', () {
      expect(AudioQualitySettings.isPremiumCatalogue('premium'), isTrue);
      expect(AudioQualitySettings.isPremiumCatalogue('premium-student'), isTrue);
      expect(AudioQualitySettings.isPremiumCatalogue('duo'), isTrue);
      expect(AudioQualitySettings.isPremiumCatalogue('family'), isTrue);
      expect(AudioQualitySettings.isPremiumCatalogue('free'), isFalse);
      expect(AudioQualitySettings.isPremiumCatalogue(null), isFalse);
    });
  });

  group('SettingsScreen Mode Banner & Premium Gating', () {
    testWidgets('shows Online Mode Settings banner and gates Very high on free account',
        (tester) async {
      final repo = SharedPrefsAudioQualityRepository();
      final modeCtrl = AppModeController(
        persistence: _InMemoryModePersistence(initialMode: true),
        initialOnlineMode: true,
      );
      final cubit = SettingsCubit(
        qualityRepository: repo,
        modeController: modeCtrl,
        fallbackCatalogue: 'free',
      );
      addTearDown(() async {
        await cubit.close();
        modeCtrl.dispose();
        await repo.dispose();
      });
      await cubit.init();

      await tester.pumpWidget(
        MaterialApp(
          home: BlocProvider<SettingsCubit>.value(
            value: cubit,
            child: const SettingsScreen(),
          ),
        ),
      );
      await tester.pump();

      expect(
        find.byKey(const ValueKey<String>('settings_mode_banner_online')),
        findsOneWidget,
      );
      expect(find.text('Online Mode Settings'), findsOneWidget);
      expect(find.text('Requires Premium'), findsOneWidget);

      // Tapping locked Very high on free account does not select it.
      await tester.tap(find.byKey(const ValueKey<String>('Wi-Fi streaming_veryHigh')));
      await tester.pump();
      expect(repo.current.wifiQuality, StreamQualityTier.auto);

      // Selecting High works normally and persists.
      await tester.tap(find.byKey(const ValueKey<String>('Wi-Fi streaming_high')));
      await tester.pumpAndSettle();
      expect(repo.current.wifiQuality, StreamQualityTier.high);

      // Scroll Cellular Very high into view and verify it is also gated.
      await tester.scrollUntilVisible(
        find.byKey(const ValueKey<String>('Cellular streaming_veryHigh')),
        200,
      );
      await tester.pump();
      expect(find.text('Requires Premium'), findsAtLeastNWidgets(1));
      await tester.tap(find.byKey(const ValueKey<String>('Cellular streaming_veryHigh')));
      await tester.pump();
      expect(repo.current.cellularQuality, StreamQualityTier.auto);
    });

    testWidgets('shows Offline Mode Settings banner and allows Very high when online+premium',
        (tester) async {
      final repo = SharedPrefsAudioQualityRepository();
      final modeCtrl = AppModeController(
        persistence: _InMemoryModePersistence(initialMode: false),
        initialOnlineMode: false,
      );
      final cubit = SettingsCubit(
        qualityRepository: repo,
        modeController: modeCtrl,
        fallbackCatalogue: 'premium',
      );
      addTearDown(() async {
        await cubit.close();
        modeCtrl.dispose();
        await repo.dispose();
      });
      await cubit.init();

      await tester.pumpWidget(
        MaterialApp(
          home: BlocProvider<SettingsCubit>.value(
            value: cubit,
            child: const SettingsScreen(),
          ),
        ),
      );
      await tester.pump();

      expect(
        find.byKey(const ValueKey<String>('settings_mode_banner_offline')),
        findsOneWidget,
      );
      expect(find.text('Offline Mode Settings'), findsOneWidget);
      expect(
        find.byKey(const ValueKey<String>('wifi_quality_group')),
        findsNothing,
      );

      // Switch to Online Mode dynamically updates SettingsScreen banner & quality options.
      await modeCtrl.setOnlineMode(true);
      await tester.pump();
      expect(find.text('Online Mode Settings'), findsOneWidget);
      expect(find.text('Requires Premium'), findsNothing);

      await tester.scrollUntilVisible(
        find.byKey(const ValueKey<String>('Wi-Fi streaming_veryHigh')),
        120,
      );
      await tester.pump();
      await tester.tap(find.byKey(const ValueKey<String>('Wi-Fi streaming_veryHigh')));
      await tester.pumpAndSettle();
      expect(repo.current.wifiQuality, StreamQualityTier.veryHigh);
    });
  });
}
