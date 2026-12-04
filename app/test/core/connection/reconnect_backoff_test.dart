import 'dart:math';

import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cli/core/connection/reconnect_backoff.dart';

void main() {
  test('retry schedule grows through 1/2/5/10/30 and caps at 30 seconds', () {
    const backoff = ReconnectBackoff(jitterFraction: 0);
    expect(List.generate(8, (index) => backoff.delayFor(index + 1).inSeconds), [
      1,
      2,
      5,
      10,
      30,
      30,
      30,
      30,
    ]);
    expect(() => backoff.delayFor(0), throwsArgumentError);
  });

  test('jitter varies by at most 20 percent and never exceeds the cap', () {
    const backoff = ReconnectBackoff();
    final random = Random(7);
    for (final (index, seconds) in [1, 2, 5, 10, 30].indexed) {
      final delays = List.generate(
        100,
        (_) => backoff.delayFor(index + 1, random: random).inMilliseconds,
      );
      expect(delays.toSet().length, greaterThan(10));
      for (final delay in delays) {
        expect(
          delay,
          inInclusiveRange(seconds * 800, min(seconds * 1200, 30000)),
        );
      }
    }
  });
}
