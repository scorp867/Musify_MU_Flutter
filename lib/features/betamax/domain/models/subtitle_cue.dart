import 'package:equatable/equatable.dart';
import 'package:meta/meta.dart';

/// Immutable subtitle cue forwarded from Media3 text output.
@immutable
final class SubtitleCue extends Equatable {
  const SubtitleCue({
    required this.text,
    this.line,
    this.position,
    this.size,
    this.alignment,
  });

  final String text;
  final double? line;
  final double? position;
  final double? size;
  final String? alignment;

  @override
  List<Object?> get props => <Object?>[text, line, position, size, alignment];
}
