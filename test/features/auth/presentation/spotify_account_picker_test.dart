import 'package:flutter/material.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:musify_mu/core/ui/widgets/auth_gated_bloc_provider.dart';
import 'package:musify_mu/features/auth/application/auth_bloc.dart';
import 'package:musify_mu/features/auth/application/auth_event.dart';
import 'package:musify_mu/features/auth/domain/entities/auth_state.dart';
import 'package:musify_mu/features/auth/domain/entities/saved_account.dart';
import 'package:musify_mu/features/auth/domain/entities/spotify_user.dart';
import 'package:musify_mu/features/auth/presentation/widgets/account_switcher_overlay.dart';
import 'package:musify_mu/features/auth/presentation/widgets/spotify_account_picker.dart';
import 'package:musify_mu/features/auth/presentation/widgets/spotify_welcome_landing.dart';
import 'package:musify_mu/features/home/presentation/online_home_screen.dart';
import 'package:musify_mu/features/home_feed/application/home_feed_bloc.dart';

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

class _CountingUserCubit extends Cubit<String> {
  final String userId;
  bool isClosedFlag = false;

  _CountingUserCubit(this.userId) : super(userId);

  @override
  Future<void> close() {
    isClosedFlag = true;
    return super.close();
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

void main() {
  const accountAlice = SavedAccount(
    userId: 'alice_id',
    displayName: 'Alice',
    lastAccessTimestampMs: 3000,
    avatarColor: 0x1ED760,
  );
  const accountBob = SavedAccount(
    userId: 'bob_id',
    displayName: 'Bob Musician',
    lastAccessTimestampMs: 2000,
  );

  group('SpotifyAccountPicker', () {
    testWidgets(
      'renders exact Spotify AccountPickerActivity copy, geometry, order, and zero remove buttons',
      (tester) async {
        SavedAccount? selectedAccount;
        int addTappedCount = 0;

        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: SpotifyAccountPicker(
                accounts: const <SavedAccount>[accountAlice, accountBob],
                onAccountSelected: (account) => selectedAccount = account,
                onAddAccount: () => addTappedCount++,
              ),
            ),
          ),
        );
        await tester.pump();

        expect(find.text("Who's listening?"), findsOneWidget);
        expect(
          find.text('Get personalized recommendations, playlists, and more.'),
          findsOneWidget,
        );
        expect(find.text('Alice'), findsOneWidget);
        expect(find.text('Bob Musician'), findsOneWidget);
        expect(find.text('Add account'), findsOneWidget);

        // Strict Spotify parity: no dividers, no remove/forget/logout-all buttons.
        expect(find.byType(Divider), findsNothing);
        expect(find.textContaining('Remove'), findsNothing);
        expect(find.textContaining('Forget'), findsNothing);
        expect(find.textContaining('Log out of all'), findsNothing);

        // Verify ValueKey(userId) identity and vertical order (Alice above Bob above Add).
        final aliceFinder = find.byKey(const ValueKey<String>('alice_id'));
        final bobFinder = find.byKey(const ValueKey<String>('bob_id'));
        final addFinder = find.byKey(
          const ValueKey<String>('account_picker_add_account'),
        );
        expect(aliceFinder, findsOneWidget);
        expect(bobFinder, findsOneWidget);
        expect(addFinder, findsOneWidget);

        expect(
          tester.getTopLeft(aliceFinder).dy,
          lessThan(tester.getTopLeft(bobFinder).dy),
        );
        expect(
          tester.getTopLeft(bobFinder).dy,
          lessThan(tester.getTopLeft(addFinder).dy),
        );

        // Single-word name uses maxLines = 1, multi-word uses maxLines = 2.
        final aliceText = tester.widget<Text>(find.text('Alice'));
        final bobText = tester.widget<Text>(find.text('Bob Musician'));
        expect(aliceText.maxLines, equals(1));
        expect(bobText.maxLines, equals(2));

        // Tapping account invokes callback with exact account.
        await tester.tap(find.text('Bob Musician'));
        await tester.pump();
        expect(selectedAccount, equals(accountBob));

        // Tapping Add account invokes callback.
        await tester.tap(find.text('Add account'));
        await tester.pump();
        expect(addTappedCount, equals(1));
      },
    );
  });

  group('AccountSwitcherOverlay', () {
    testWidgets(
      'renders #121212 background, centered 96dp 3-dots CustomPaint, animates, and disposes cleanly',
      (tester) async {
        await tester.pumpWidget(
          const MaterialApp(
            home: Scaffold(
              body: AccountSwitcherOverlay(),
            ),
          ),
        );

        // Advance through multiple animation keyframes (600ms..1400ms).
        await tester.pump(const Duration(milliseconds: 700));
        await tester.pump(const Duration(milliseconds: 400));

        final coloredBox = tester.widget<ColoredBox>(
          find.descendant(
            of: find.byType(AccountSwitcherOverlay),
            matching: find.byType(ColoredBox),
          ),
        );
        expect(coloredBox.color, equals(const Color(0xFF121212)));

        final loaderBox = find.descendant(
          of: find.byType(AccountSwitcherOverlay),
          matching: find.byType(CustomPaint),
        );
        expect(loaderBox, findsOneWidget);
        expect(tester.getSize(loaderBox), equals(const Size(96.0, 96.0)));

        // Unmount must dispose AnimationController without throwing ticker leaks.
        await tester.pumpWidget(const MaterialApp(home: SizedBox.shrink()));
        await tester.pump();
        expect(tester.takeException(), isNull);
      },
    );
  });

  group('OnlineHomeScreen & AuthGatedBlocProvider state routing', () {
    testWidgets(
      'routes Unauthenticated(saved) -> Picker, Unauthenticated(empty) -> Welcome, SwitchingAccount -> Overlay, AuthError -> Retry+Back',
      (tester) async {
        final authBloc = _RecordingAuthBloc(
          Unauthenticated.fromAccounts(
            savedAccounts: const <SavedAccount>[accountAlice, accountBob],
          ),
        );
        addTearDown(authBloc.close);

        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: BlocProvider<AuthBloc>.value(
                value: authBloc,
                child: OnlineHomeScreen(
                  createHomeFeedBloc: _StubHomeFeedBloc.new,
                ),
              ),
            ),
          ),
        );
        await tester.pump();

        // 1. Unauthenticated with saved accounts renders SpotifyAccountPicker.
        expect(find.byType(SpotifyAccountPicker), findsOneWidget);
        expect(find.byType(SpotifyWelcomeLanding), findsNothing);

        await tester.tap(find.text('Alice'));
        await tester.pump();
        expect(
          authBloc.recordedEvents.last,
          equals(const AuthSwitchAccountRequested(targetUserId: 'alice_id')),
        );

        await tester.tap(find.text('Add account'));
        await tester.pump();
        expect(
          authBloc.recordedEvents.last,
          equals(const AuthAddAccountRequested()),
        );

        // 2. Unauthenticated with 0 saved accounts renders SpotifyWelcomeLanding.
        authBloc.emitState(const Unauthenticated());
        await tester.pump();
        expect(find.byType(SpotifyWelcomeLanding), findsOneWidget);
        expect(find.byType(SpotifyAccountPicker), findsNothing);

        await tester.tap(find.text('Connect with Spotify'));
        await tester.pump();
        expect(
          authBloc.recordedEvents.last,
          equals(const AuthLoginRequested()),
        );

        // 3. SwitchingAccount renders AccountSwitcherOverlay.
        authBloc.emitState(
          const SwitchingAccount(targetAccount: accountAlice),
        );
        await tester.pump();
        expect(find.byType(AccountSwitcherOverlay), findsOneWidget);

        // 4. Authenticating(isExchangingTokens: true) renders AccountSwitcherOverlay.
        authBloc.emitState(
          const Authenticating(isExchangingTokens: true),
        );
        await tester.pump();
        expect(find.byType(AccountSwitcherOverlay), findsOneWidget);

        // 5. AuthError with previousUser shows Try again + Back (AuthLoginCancelled).
        authBloc.emitState(
          const AuthError(
            'Network error',
            previousUser: SpotifyUser(id: 'alice_id', displayName: 'Alice'),
          ),
        );
        await tester.pump();
        expect(find.text('Network error'), findsOneWidget);
        await tester.tap(find.text('Back'));
        await tester.pump();
        expect(
          authBloc.recordedEvents.last,
          equals(const AuthLoginCancelled()),
        );
      },
    );

    testWidgets(
      'AuthGatedBlocProvider recreates BlocProvider and closes previous user cubit on Authenticated(A) -> Authenticated(B)',
      (tester) async {
        final createdCubits = <_CountingUserCubit>[];
        final authBloc = _RecordingAuthBloc(
          const Authenticated(
            user: SpotifyUser(id: 'user_a', displayName: 'User A'),
          ),
        );
        addTearDown(authBloc.close);

        await tester.pumpWidget(
          MaterialApp(
            home: BlocProvider<AuthBloc>.value(
              value: authBloc,
              child: AuthGatedBlocProvider<_CountingUserCubit>(
                createBloc: (userId) {
                  final cubit = _CountingUserCubit(userId);
                  createdCubits.add(cubit);
                  return cubit;
                },
                placeholder: const Text('signed_out'),
                child: Builder(
                  builder: (context) => Text(
                    'active:${context.watch<_CountingUserCubit>().state}',
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.pump();

        expect(createdCubits.length, equals(1));
        expect(createdCubits.first.userId, equals('user_a'));
        expect(createdCubits.first.isClosedFlag, isFalse);
        expect(find.text('active:user_a'), findsOneWidget);

        // Direct user transition A -> B must dispose A's cubit and create B's cubit.
        authBloc.emitState(
          const Authenticated(
            user: SpotifyUser(id: 'user_b', displayName: 'User B'),
          ),
        );
        await tester.pump();
        await tester.pump();

        expect(createdCubits.length, equals(2));
        expect(createdCubits[0].isClosedFlag, isTrue);
        expect(createdCubits[1].userId, equals('user_b'));
        expect(createdCubits[1].isClosedFlag, isFalse);
        expect(find.text('active:user_b'), findsOneWidget);
      },
    );
  });
}
