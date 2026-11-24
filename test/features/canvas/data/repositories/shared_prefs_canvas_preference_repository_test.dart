import 'package:flutter_test/flutter_test.dart';
import 'package:musify_mu/features/canvas/canvas.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  group('SharedPrefsCanvasPreferenceRepository', () {
    test('defaults to enabled=true when canvas_enabled key is absent', () async {
      SharedPreferences.setMockInitialValues(<String, Object>{});
      final prefs = await SharedPreferences.getInstance();
      final repo = SharedPrefsCanvasPreferenceRepository(prefs);
      addTearDown(repo.dispose);

      expect(repo.isCanvasEnabled, isTrue);
      expect(repo.isCanvasEnabledListenable.value, isTrue);
    });

    test('hydrates persisted false value on construction', () async {
      SharedPreferences.setMockInitialValues(<String, Object>{
        CanvasPreferenceRepository.preferenceKey: false,
      });
      final prefs = await SharedPreferences.getInstance();
      final repo = SharedPrefsCanvasPreferenceRepository(prefs);
      addTearDown(repo.dispose);

      expect(repo.isCanvasEnabled, isFalse);
      expect(repo.isCanvasEnabledListenable.value, isFalse);
    });

    test('persists toggle updates and notifies listenable and stream', () async {
      SharedPreferences.setMockInitialValues(<String, Object>{});
      final prefs = await SharedPreferences.getInstance();
      final repo = SharedPrefsCanvasPreferenceRepository(prefs);
      addTearDown(repo.dispose);

      final listenableEvents = <bool>[];
      repo.isCanvasEnabledListenable.addListener(() {
        listenableEvents.add(repo.isCanvasEnabledListenable.value);
      });

      final streamEvents = <bool>[];
      final sub = repo.isCanvasEnabledStream.listen(streamEvents.add);
      addTearDown(sub.cancel);

      await repo.setCanvasEnabled(false);
      await repo.setCanvasEnabled(false); // no duplicate event
      await repo.setCanvasEnabled(true);
      await Future<void>.delayed(Duration.zero);

      expect(prefs.getBool('canvas_enabled'), isTrue);
      expect(repo.isCanvasEnabled, isTrue);
      expect(listenableEvents, equals(<bool>[false, true]));
      expect(streamEvents, equals(<bool>[false, true]));
    });

    test('throws StateError if mutated after dispose', () async {
      SharedPreferences.setMockInitialValues(<String, Object>{});
      final prefs = await SharedPreferences.getInstance();
      final repo = SharedPrefsCanvasPreferenceRepository(prefs);
      repo.dispose();

      await expectLater(
        () => repo.setCanvasEnabled(false),
        throwsStateError,
      );
    });
  });
}
