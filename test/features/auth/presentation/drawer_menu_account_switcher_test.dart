import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:musify_mu/app/di/mode_persistence.dart';
import 'package:musify_mu/core/network/status/bloc/network_status_bloc.dart';
import 'package:musify_mu/core/network/status/network_monitor_service.dart';
import 'package:musify_mu/core/network/status/network_status.dart';
import 'package:musify_mu/features/auth/application/auth_bloc.dart';
import 'package:musify_mu/features/auth/application/auth_event.dart';
import 'package:musify_mu/features/auth/domain/entities/auth_state.dart';
import 'package:musify_mu/features/auth/domain/entities/saved_account.dart';
import 'package:musify_mu/features/auth/domain/entities/spotify_user.dart';
import 'package:musify_mu/features/browse/application/browse_bloc.dart';
import 'package:musify_mu/features/home_feed/application/home_feed_bloc.dart';
import 'package:musify_mu/features/library/application/library_bloc.dart';
import 'package:musify_mu/features/local_music/presentation/bloc/local_music_bloc.dart';
import 'package:musify_mu/features/local_music/presentation/bloc/local_music_state.dart';
import 'package:musify_mu/features/shell/presentation/main_screen.dart';
import 'package:musify_mu/features/shell/presentation/widgets/drawer_menu.dart';
import 'package:musify_mu/features/shell/presentation/widgets/spotify_face_pile.dart';
import 'package:musify_mu/features/vault/data/gesture/default_gesture_template.dart';
import 'package:musify_mu/features/vault/domain/entities/gesture_sample.dart';
import 'package:musify_mu/features/vault/domain/entities/gesture_template.dart';
import 'package:musify_mu/features/vault/domain/entities/recognition_score.dart';
import 'package:musify_mu/features/vault/domain/entities/vault_result.dart';
import 'package:musify_mu/features/vault/domain/interfaces/i_gesture_recognizer.dart';
import 'package:musify_mu/features/vault/domain/policies/gesture_sensitivity_tier.dart';
import 'package:musify_mu/features/vault/presentation/widgets/stealth_gesture_pad.dart';

class _RecordingAuthBloc extends Bloc<AuthEvent, AuthState>
    implements AuthBloc {
  final List<AuthEvent> recordedEvents = <AuthEvent>[];

  _RecordingAuthBloc(super.initialState) {
    on<AuthEvent>((event, emit) {
      recordedEvents.add(event);
    });
  }

  void emitState(AuthState nextState) {
    // ignore: invalid_use_of_visible_for_testing_member
    emit(nextState);
  }
}

class _FakeNetworkMonitorService implements NetworkMonitorService {
  final StreamController<NetworkStatus> _controller =
      StreamController<NetworkStatus>.broadcast();
  NetworkStatus _current;

  _FakeNetworkMonitorService([this._current = NetworkStatus.online]);

  @override
  NetworkStatus get currentStatus => _current;

  @override
  Stream<NetworkStatus> get statusStream => _controller.stream;

  void setStatus(NetworkStatus status) {
    _current = status;
    _controller.add(status);
  }

  @override
  void recordLatency(Duration latency) {}

  @override
  void recordTimeout() {}

  @override
  void recordConnectionError() {}

  @override
  void recordSuccess() {}

  @override
  void dispose() {
    _controller.close();
  }
}

class _MatchingGestureRecognizer implements IGestureRecognizer {
  @override
  Future<VaultResult<RecognitionScore>> evaluateStroke({
    required GestureSample liveStroke,
    required GestureTemplate template,
    required GestureSensitivityTierEnum sensitivityTier,
  }) async {
    return VaultResult.success(
      RecognitionScore(
        dollarOneScore: 0.95,
        dtwScore: 0.92,
        featureScore: 0.91,
        ensembleScore: 0.93,
        decision: GestureMatchDecisionEnum.matched,
      ),
    );
  }

  @override
  Future<VaultResult<GestureTemplate>> synthesizeMasterTemplate({
    required List<GestureSample> samples,
  }) async =>
      VaultResult.success(DefaultGestureTemplate.canonicalVShape);

  @override
  Future<VaultResult<void>> validateSampleConsistency({
    required List<GestureSample> samples,
  }) async =>
      const VaultResult.success(null);
}

class _MemoryModePersistence implements ModePersistence {
  bool? _mode;

  _MemoryModePersistence({bool? initialMode}) : _mode = initialMode;

  @override
  Future<bool?> loadMode() async => _mode;

  @override
  Future<void> saveMode(bool isOnline) async {
    _mode = isOnline;
  }
}

class _StubHomeFeedBloc extends Fake implements HomeFeedBloc {
  @override
  Stream<HomeFeedState> get stream => const Stream<HomeFeedState>.empty();

  @override
  HomeFeedState get state => const HomeFeedLoading();

  @override
  void add(HomeFeedEvent event) {}

  @override
  Future<void> close() async {}
}

class _StubBrowseBloc extends Fake implements BrowseBloc {
  @override
  Stream<BrowseState> get stream => const Stream<BrowseState>.empty();

  @override
  BrowseState get state => const BrowseLoading();

  @override
  void add(BrowseEvent event) {}

  @override
  Future<void> close() async {}
}

class _StubLibraryBloc extends Fake implements LibraryBloc {
  @override
  Stream<LibraryState> get stream => const Stream<LibraryState>.empty();

  @override
  LibraryState get state => const LibraryLoading();

  @override
  void add(LibraryEvent event) {}

  @override
  Future<void> close() async {}
}

class _StubLocalMusicBloc extends Fake implements LocalMusicBloc {
  @override
  Stream<LocalMusicState> get stream => const Stream<LocalMusicState>.empty();

  @override
  LocalMusicState get state => const LocalMusicInitial();

  @override
  Future<void> close() async {}
}

void main() {
  const userAlice = SpotifyUser(id: 'u_alice', displayName: 'Alice');
  const userBob = SpotifyUser(id: 'u_bob', displayName: 'Bob');
  const savedBob = SavedAccount(
    userId: 'u_bob',
    displayName: 'Bob',
    lastAccessTimestampMs: 4000,
  );
  const savedCarol = SavedAccount(
    userId: 'u_carol',
    displayName: 'Carol',
    lastAccessTimestampMs: 3000,
  );
  const savedDave = SavedAccount(
    userId: 'u_dave',
    displayName: 'Dave',
    lastAccessTimestampMs: 2000,
  );

  group('DrawerMenu Spotify-Parity Profile & Account Switcher', () {
    testWidgets(
      'renders FacePile capped at 2 avatars + "And N more accounts", expands carousel in MRU order, switches & adds account, and forbids Remove/Log-out-all',
      (tester) async {
        final authBloc = _RecordingAuthBloc(
          Authenticated.fromAccounts(
            user: userAlice,
            otherAccounts: const <SavedAccount>[savedBob, savedCarol, savedDave],
          ),
        );
        final monitor = _FakeNetworkMonitorService(NetworkStatus.online);
        final networkBloc = NetworkStatusBloc(monitorService: monitor);
        int closeDrawerCount = 0;

        addTearDown(() async {
          await authBloc.close();
          await networkBloc.close();
          monitor.dispose();
        });

        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: SizedBox(
                width: 360,
                height: 780,
                child: MultiBlocProvider(
                  providers: [
                    BlocProvider<AuthBloc>.value(value: authBloc),
                    BlocProvider<NetworkStatusBloc>.value(value: networkBloc),
                  ],
                  child: DrawerMenu(
                    onCloseDrawer: () => closeDrawerCount++,
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.pump();

        // Profile header matches live Frida Spotify card spec.
        expect(find.text('Alice'), findsOneWidget);
        expect(find.text('View profile'), findsOneWidget);

        // Collapsed FacePile shows max 2 avatars (Bob & Carol, NOT Dave) + Plus badge.
        expect(find.byType(SpotifyFacePile), findsOneWidget);
        expect(find.byKey(const ValueKey<String>('facepile_u_bob')), findsOneWidget);
        expect(
          find.byKey(const ValueKey<String>('facepile_u_carol')),
          findsOneWidget,
        );
        expect(find.byKey(const ValueKey<String>('facepile_u_dave')), findsNothing);
        expect(
          find.byKey(const ValueKey<String>('facepile_plus_badge')),
          findsOneWidget,
        );
        expect(find.text('And 3 more accounts'), findsOneWidget);

        // Strict parity: NO "Log out of all accounts", NO "Remove account".
        expect(find.textContaining('Log out of all'), findsNothing);
        expect(find.textContaining('Remove account'), findsNothing);

        // Expand switcher via chevron toggle.
        await tester.tap(
          find.byKey(const ValueKey<String>('drawer_account_switcher_toggle')),
        );
        await tester.pump();

        expect(
          find.byKey(const ValueKey<String>('drawer_account_carousel')),
          findsOneWidget,
        );
        expect(find.byKey(const ValueKey<String>('drawer_account_u_bob')), findsOneWidget);
        expect(
          find.byKey(const ValueKey<String>('drawer_account_u_carol')),
          findsOneWidget,
        );
        expect(
          find.byKey(const ValueKey<String>('drawer_account_u_dave')),
          findsOneWidget,
        );
        expect(
          find.byKey(const ValueKey<String>('drawer_add_account_tile')),
          findsOneWidget,
        );

        // Verify horizontal ordering matches sorted otherAccounts (Bob < Carol < Dave).
        final bobX = tester
            .getTopLeft(find.byKey(const ValueKey<String>('drawer_account_u_bob')))
            .dx;
        final carolX = tester
            .getTopLeft(
              find.byKey(const ValueKey<String>('drawer_account_u_carol')),
            )
            .dx;
        final daveX = tester
            .getTopLeft(
              find.byKey(const ValueKey<String>('drawer_account_u_dave')),
            )
            .dx;
        expect(bobX, lessThan(carolX));
        expect(carolX, lessThan(daveX));

        // Tap Bob -> closes drawer + dispatches AuthSwitchAccountRequested.
        await tester.tap(
          find.byKey(const ValueKey<String>('drawer_account_u_bob')),
        );
        await tester.pump();
        expect(closeDrawerCount, equals(1));
        expect(
          authBloc.recordedEvents.last,
          equals(const AuthSwitchAccountRequested(targetUserId: 'u_bob')),
        );

        // Re-expand and tap Add account -> closes drawer + dispatches AuthAddAccountRequested.
        await tester.tap(
          find.byKey(const ValueKey<String>('drawer_account_switcher_toggle')),
        );
        await tester.pump();
        await tester.tap(
          find.byKey(const ValueKey<String>('drawer_add_account_tile')),
        );
        await tester.pump();
        expect(closeDrawerCount, equals(2));
        expect(
          authBloc.recordedEvents.last,
          equals(const AuthAddAccountRequested()),
        );

        // Tap single-account "Log out" -> closes drawer + dispatches AuthLogoutRequested.
        await tester.tap(find.byKey(const ValueKey<String>('drawer_logout_row')));
        await tester.pump();
        expect(closeDrawerCount, equals(3));
        expect(
          authBloc.recordedEvents.last,
          equals(const AuthLogoutRequested()),
        );
      },
    );

    testWidgets(
      'shows "No internet connection" and disables account switch & Add account tiles when offline',
      (tester) async {
        final authBloc = _RecordingAuthBloc(
          Authenticated.fromAccounts(
            user: userAlice,
            otherAccounts: const <SavedAccount>[savedBob],
          ),
        );
        final monitor = _FakeNetworkMonitorService(NetworkStatus.offline);
        final networkBloc = NetworkStatusBloc(monitorService: monitor);

        addTearDown(() async {
          await authBloc.close();
          await networkBloc.close();
          monitor.dispose();
        });

        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: SizedBox(
                width: 360,
                height: 780,
                child: MultiBlocProvider(
                  providers: [
                    BlocProvider<AuthBloc>.value(value: authBloc),
                    BlocProvider<NetworkStatusBloc>.value(value: networkBloc),
                  ],
                  child: const DrawerMenu(),
                ),
              ),
            ),
          ),
        );
        await tester.pump();

        // Singular subtitle check: "And 1 more account".
        expect(find.text('And 1 more account'), findsOneWidget);

        // Expand switcher.
        await tester.tap(
          find.byKey(const ValueKey<String>('drawer_account_switcher_toggle')),
        );
        await tester.pump();

        expect(find.text('No internet connection'), findsOneWidget);

        // Tapping disabled account or Add account must NOT dispatch events.
        await tester.tap(
          find.byKey(const ValueKey<String>('drawer_account_u_bob')),
        );
        await tester.tap(
          find.byKey(const ValueKey<String>('drawer_add_account_tile')),
        );
        await tester.pump();

        expect(authBloc.recordedEvents, isEmpty);
      },
    );

    testWidgets(
      'rebuilds immediately on Authenticated(A) -> Authenticated(B) and logged-out Connect Spotify triggers login',
      (tester) async {
        final authBloc = _RecordingAuthBloc(
          const Authenticated(user: userAlice),
        );
        int closeCount = 0;
        addTearDown(authBloc.close);

        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: SizedBox(
                width: 360,
                height: 780,
                child: BlocProvider<AuthBloc>.value(
                  value: authBloc,
                  child: DrawerMenu(
                    onCloseDrawer: () => closeCount++,
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.pump();
        expect(find.text('Alice'), findsOneWidget);

        // Authenticated(A) -> Authenticated(B) MUST rebuild (fixes runtimeType trap).
        authBloc.emitState(
          Authenticated.fromAccounts(
            user: userBob,
            otherAccounts: const <SavedAccount>[
              SavedAccount(
                userId: 'u_alice',
                displayName: 'Alice',
                lastAccessTimestampMs: 1000,
              ),
            ],
          ),
        );
        await tester.pump();
        await tester.pump();
        expect(find.text('Bob'), findsOneWidget);
        expect(find.text('And 1 more account'), findsOneWidget);

        // Transition to Unauthenticated -> Connect Spotify row must close drawer & dispatch AuthLoginRequested.
        authBloc.emitState(const Unauthenticated());
        await tester.pump();
        await tester.pump();
        expect(find.text('Connect Spotify'), findsOneWidget);

        await tester.tap(
          find.byKey(const ValueKey<String>('drawer_connect_spotify_row')),
        );
        await tester.pump();
        expect(closeCount, equals(1));
        expect(
          authBloc.recordedEvents.last,
          equals(const AuthLoginRequested()),
        );
      },
    );

    testWidgets(
      'preserves Vault StealthGesturePad interaction while switcher is expanded',
      (tester) async {
        final authBloc = _RecordingAuthBloc(
          Authenticated.fromAccounts(
            user: userAlice,
            otherAccounts: const <SavedAccount>[savedBob],
          ),
        );
        int vaultTriggeredCount = 0;
        addTearDown(authBloc.close);

        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: SizedBox(
                width: 360,
                height: 780,
                child: BlocProvider<AuthBloc>.value(
                  value: authBloc,
                  child: DrawerMenu(
                    gestureRecognizer: _MatchingGestureRecognizer(),
                    onVaultGestureMatched: () => vaultTriggeredCount++,
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.pump();

        // Expand switcher first, then verify StealthGesturePad still captures V-stroke.
        await tester.tap(
          find.byKey(const ValueKey<String>('drawer_account_switcher_toggle')),
        );
        await tester.pump();

        final padFinder = find.byType(StealthGesturePad);
        expect(padFinder, findsOneWidget);

        final center = tester.getCenter(padFinder);
        final gesture = await tester.startGesture(center);
        await gesture.moveBy(const Offset(30, 50));
        await gesture.moveBy(const Offset(30, -50));
        await gesture.up();
        await tester.pumpAndSettle();

        expect(vaultTriggeredCount, equals(1));
      },
    );
  });

  group('MainScreen AuthBloc transitions & snackbars', () {
    testWidgets(
      'closes drawer, resets tab to Home, and displays Spotify post-switch and error snackbars',
      (tester) async {
        final authBloc = _RecordingAuthBloc(
          const Authenticated(user: userAlice),
        );
        final monitor = _FakeNetworkMonitorService(NetworkStatus.online);
        final networkBloc = NetworkStatusBloc(monitorService: monitor);
        final localMusicBloc = _StubLocalMusicBloc();
        int closeDrawerCalls = 0;

        addTearDown(() async {
          await authBloc.close();
          await networkBloc.close();
          await localMusicBloc.close();
          monitor.dispose();
        });

        await tester.pumpWidget(
          MultiBlocProvider(
            providers: [
              BlocProvider<AuthBloc>.value(value: authBloc),
              BlocProvider<NetworkStatusBloc>.value(value: networkBloc),
              BlocProvider<LocalMusicBloc>.value(value: localMusicBloc),
            ],
            child: MaterialApp(
              home: MainScreen(
                onMenuPressed: () {},
                onCloseDrawer: () => closeDrawerCalls++,
                isDrawerOpen: false,
                modePersistence: _MemoryModePersistence(initialMode: true),
                createHomeFeedBloc: _StubHomeFeedBloc.new,
                createBrowseBloc: _StubBrowseBloc.new,
                createLibraryBloc: (_) => _StubLibraryBloc(),
              ),
            ),
          ),
        );
        await tester.pump();
        await tester.pump();

        // Switch from Home (0) to Search (1) tab first.
        await tester.tap(find.text('Search'));
        await tester.pump();
        expect(
          tester.widget<IndexedStack>(find.byType(IndexedStack)).index,
          equals(1),
        );

        // Transition to SwitchingAccount -> closes drawer & resets to Home (0).
        authBloc.emitState(
          const SwitchingAccount(targetAccount: savedBob, previousUser: userAlice),
        );
        await tester.pump();
        await tester.pump();
        expect(closeDrawerCalls, equals(1));
        expect(
          tester.widget<IndexedStack>(find.byType(IndexedStack)).index,
          equals(0),
        );

        // Complete switch -> displays Spotify snackbar "You’re now logged in as Bob".
        authBloc.emitState(
          const Authenticated(
            user: userBob,
            switchAnnouncementName: 'Bob',
            switchAnnouncementId: 1,
          ),
        );
        await tester.pump();
        await tester.pump();
        expect(find.text('You\u2019re now logged in as Bob'), findsOneWidget);

        // Transient switch failure -> displays error snackbar.
        authBloc.emitState(
          const Authenticated(
            user: userBob,
            switchAnnouncementName: 'Bob',
            switchAnnouncementId: 1,
            transientErrorMessage: 'Could not switch accounts',
            transientErrorId: 1,
          ),
        );
        await tester.pump();
        await tester.pump();
        expect(find.text('Could not switch accounts'), findsOneWidget);
      },
    );
  });
}
