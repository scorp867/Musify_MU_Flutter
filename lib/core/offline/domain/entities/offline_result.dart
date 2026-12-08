import 'package:equatable/equatable.dart';
import 'package:meta/meta.dart';

/// Dart 3 algebraic sealed result type representing either a successful domain
/// payload [T] or a typed failure [E].
@immutable
sealed class Result<T, E> extends Equatable {
  const Result();

  const factory Result.success(T data) = ResultSuccess<T, E>;

  const factory Result.failure(E error) = ResultFailure<T, E>;

  bool get isSuccess => this is ResultSuccess<T, E>;
  bool get isFailure => this is ResultFailure<T, E>;

  T? get dataOrNull => switch (this) {
        ResultSuccess<T, E>(data: final d) => d,
        ResultFailure<T, E>() => null,
      };

  E? get errorOrNull => switch (this) {
        ResultSuccess<T, E>() => null,
        ResultFailure<T, E>(error: final e) => e,
      };

  R fold<R>({
    required R Function(T data) onSuccess,
    required R Function(E error) onFailure,
  });
}

/// Successful variant of [Result] carrying [data].
final class ResultSuccess<T, E> extends Result<T, E> {
  final T data;

  const ResultSuccess(this.data);

  @override
  R fold<R>({
    required R Function(T data) onSuccess,
    required R Function(E error) onFailure,
  }) =>
      onSuccess(data);

  @override
  List<Object?> get props => [data];
}

/// Failed variant of [Result] carrying typed [error].
final class ResultFailure<T, E> extends Result<T, E> {
  final E error;

  const ResultFailure(this.error);

  @override
  R fold<R>({
    required R Function(T data) onSuccess,
    required R Function(E error) onFailure,
  }) =>
      onFailure(error);

  @override
  List<Object?> get props => [error];
}
