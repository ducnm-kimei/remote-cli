import 'dart:math';

class ReconnectBackoff {
  const ReconnectBackoff({this.jitterFraction = 0.2});

  static const _seconds = [1, 2, 5, 10, 30];
  final double jitterFraction;

  Duration delayFor(int attempt, {Random? random}) {
    if (attempt < 1) throw ArgumentError.value(attempt, 'attempt');
    final base = _seconds[(attempt - 1).clamp(0, _seconds.length - 1)];
    final variation = (random ?? Random()).nextDouble() * 2 - 1;
    return Duration(
      milliseconds: (base * 1000 * (1 + variation * jitterFraction))
          .round()
          .clamp(0, 30000),
    );
  }
}
