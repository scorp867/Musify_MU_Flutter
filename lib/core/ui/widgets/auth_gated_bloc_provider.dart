import 'package:flutter/material.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:musify_mu/features/auth/application/auth_bloc.dart';
import 'package:musify_mu/features/auth/domain/entities/auth_state.dart';

/// Provides a user-scoped BLoC only when the user is [Authenticated].
///
/// Keys the underlying [BlocProvider] by `ValueKey(user.id)` so switching from
/// `Authenticated(A)` to `Authenticated(B)` deterministically disposes Account
/// A's BLoC and constructs a fresh instance for Account B.
class AuthGatedBlocProvider<B extends BlocBase<Object>>
    extends StatelessWidget {
  /// Factory that receives the authenticated user's canonical ID and returns a BLoC.
  final B Function(String userId) createBloc;

  /// Widget shown when the user is not authenticated.
  final Widget placeholder;

  /// Widget rendered inside the [BlocProvider] when authenticated.
  final Widget child;

  const AuthGatedBlocProvider({
    super.key,
    required this.createBloc,
    required this.placeholder,
    required this.child,
  });

  static String? _extractUserId(AuthState state) => switch (state) {
        Authenticated(:final user) => user.id,
        Unauthenticated() ||
        Authenticating() ||
        SwitchingAccount() ||
        AuthError() =>
          null,
      };

  @override
  Widget build(BuildContext context) {
    return BlocBuilder<AuthBloc, AuthState>(
      buildWhen: (prev, curr) =>
          _extractUserId(prev) != _extractUserId(curr),
      builder: (context, authState) {
        if (authState case Authenticated(:final user)) {
          return BlocProvider<B>(
            key: ValueKey<String>(user.id),
            create: (_) => createBloc(user.id),
            child: child,
          );
        }
        return placeholder;
      },
    );
  }
}
