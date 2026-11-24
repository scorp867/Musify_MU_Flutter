import 'package:flutter_test/flutter_test.dart';
import 'package:musify_mu/features/musicvideos/musicvideos.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  group('SharedPrefsVideoFirstStateRepository', () {
    test('initializes with stickyVideoOnly default behaviour', () async {
      SharedPreferences.setMockInitialValues(<String, Object>{});
      final prefs = await SharedPreferences.getInstance();
      final repo = SharedPrefsVideoFirstStateRepository(prefs);
      addTearDown(repo.dispose);

      expect(repo.currentState.behaviour, VideoFirstBehaviour.stickyVideoOnly);
      expect(repo.currentState.preferVideoMode, isFalse);
      expect(repo.currentState.shouldAnimateSwitchIntro, isTrue);
      expect(
        repo.currentState.isVideoFirstEnabledForList('spotify:playlist:123'),
        isFalse,
      );
    });

    test('persists and rehydrates behaviour, list toggles, and intro counts', () async {
      SharedPreferences.setMockInitialValues(<String, Object>{});
      final prefs = await SharedPreferences.getInstance();
      final repo = SharedPrefsVideoFirstStateRepository(prefs);

      final streamEvents = <VideoFirstUserState>[];
      final sub = repo.stateStream.listen(streamEvents.add);

      await repo.setBehaviour(VideoFirstBehaviour.alwaysVideo);
      await repo.setListVideoFirstEnabled('spotify:playlist:abc', false);
      await repo.setPreferVideoMode(true);
      await repo.recordSwitchIntroShown();
      await repo.recordSwitchIntroShown();
      await repo.recordSwitchIntroShown();
      expect(repo.currentState.shouldAnimateSwitchIntro, isFalse);

      await repo.recordSwitchToVideoTap();
      await Future<void>.delayed(Duration.zero);
      await sub.cancel();
      repo.dispose();

      expect(streamEvents.length, equals(7));

      // Rehydrate fresh instance from same SharedPreferences backing store.
      final reloaded = SharedPrefsVideoFirstStateRepository(prefs);
      addTearDown(reloaded.dispose);

      expect(reloaded.currentState.behaviour, VideoFirstBehaviour.alwaysVideo);
      expect(
        reloaded.currentState.isVideoFirstEnabledForList('spotify:playlist:abc'),
        isFalse,
      );
      expect(
        reloaded.currentState.isVideoFirstEnabledForList('spotify:playlist:other'),
        isTrue,
      );
      expect(reloaded.currentState.preferVideoMode, isTrue);
      expect(reloaded.currentState.switchButtonIntroShownCount, equals(3));
      expect(reloaded.currentState.hasTappedSwitchToVideo, isTrue);

      await reloaded.clear();
      expect(reloaded.currentState, equals(VideoFirstUserState.initial));
    });

    test('reports corruption callback loudly and resets to initial state on invalid JSON', () async {
      SharedPreferences.setMockInitialValues(<String, Object>{
        VideoFirstStateRepository.storageKey: '{not valid json',
      });
      final prefs = await SharedPreferences.getInstance();

      Object? capturedError;
      final repo = SharedPrefsVideoFirstStateRepository(
        prefs,
        onCorruption: (Object error, StackTrace _) {
          capturedError = error;
        },
      );
      addTearDown(repo.dispose);

      expect(capturedError, isA<FormatException>());
      expect(repo.currentState, equals(VideoFirstUserState.initial));
    });
  });
}
