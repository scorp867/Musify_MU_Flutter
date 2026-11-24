import 'package:equatable/equatable.dart';
import 'package:meta/meta.dart';

import 'betamax_error_code.dart';

/// Sealed root exception mirroring `com.spotify.betamax.player.exception.BetamaxException`.
@immutable
sealed class BetamaxException extends Equatable implements Exception {
  const BetamaxException({
    required this.errorCode,
    required this.message,
    this.cause,
  });

  final BetamaxErrorCode errorCode;
  final String message;
  final Object? cause;

  @override
  List<Object?> get props => <Object?>[errorCode, message, cause];

  @override
  String toString() =>
      '$runtimeType(errorCode: ${errorCode.wireName}[${errorCode.code}], message: $message, cause: $cause)';
}

/// Mirrors `com.spotify.betamax.common.drm.DrmException`.
@immutable
final class DrmException extends BetamaxException {
  const DrmException({
    required super.errorCode,
    required super.message,
    super.cause,
    this.diagnosticCode,
  });

  final int? diagnosticCode;

  @override
  List<Object?> get props => <Object?>[...super.props, diagnosticCode];
}

/// Mirrors `com.spotify.betamax.player.exception.BetamaxPlaybackException`.
@immutable
final class BetamaxPlaybackException extends BetamaxException {
  const BetamaxPlaybackException({
    required super.errorCode,
    required super.message,
    super.cause,
    this.diagnosticCode,
  });

  final int? diagnosticCode;

  @override
  List<Object?> get props => <Object?>[...super.props, diagnosticCode];
}

/// Mirrors `com.spotify.betamax.player.exception.ManifestLoadException`.
@immutable
final class ManifestLoadException extends BetamaxException {
  const ManifestLoadException({
    required super.errorCode,
    required super.message,
    super.cause,
    this.httpStatusCode,
    this.reasonCode,
  });

  final int? httpStatusCode;
  final String? reasonCode;

  @override
  List<Object?> get props => <Object?>[...super.props, httpStatusCode, reasonCode];
}

/// Mirrors `com.spotify.betamax.player.exception.PlaybackKilledException`.
@immutable
final class PlaybackKilledException extends BetamaxException {
  const PlaybackKilledException({
    super.errorCode = BetamaxErrorCode.errorPlaybackKilled,
    required super.message,
    super.cause,
  });
}

/// Mirrors `com.spotify.betamax.player.exception.UnplayablePlaybackException`.
@immutable
final class UnplayablePlaybackException extends BetamaxException {
  const UnplayablePlaybackException({
    required super.errorCode,
    required super.message,
    super.cause,
  });
}

/// Mirrors `com.spotify.betamax.transcoder.BetamaxTranscoderException`.
@immutable
final class BetamaxTranscoderException extends BetamaxException {
  const BetamaxTranscoderException({
    required super.errorCode,
    required super.message,
    super.cause,
  });
}
