import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cli/features/usage/usage_summary.dart';

const custom = (providerId: 'xingchi', modelId: 'gpt');
const freeModel = (providerId: 'opencode', modelId: 'free');

void main() {
  final now = DateTime.utc(2026, 12, 4, 12);
  UsageSession row(
    String id,
    DateTime? at, {
    String server = 'mac',
    UsageModelKey model = custom,
    int input = 100,
    double? cost = 1,
    bool free = false,
  }) => UsageSession(
    serverId: server,
    id: id,
    model: model,
    updatedAt: at,
    tokens: UsageTokens(input: input),
    cost: cost,
    free: free,
  );

  test(
    'calendar ranges use updated time and include exact start boundaries',
    () {
      final rows = [
        row('today', DateTime.utc(2026, 12, 4)),
        row('yesterday', DateTime.utc(2026, 12, 3, 23, 59)),
        row('week-start', DateTime.utc(2026, 11, 28)),
        row('before-week', DateTime.utc(2026, 11, 27, 23, 59, 59, 999)),
        row('month-start', DateTime.utc(2026, 11, 5)),
        row('too-old', DateTime.utc(2026, 11, 4, 23, 59)),
        row('future', DateTime.utc(2026, 12, 4, 13)),
        row('missing-time', null),
      ];
      for (final (period, count) in [
        (UsagePeriod.today, 1),
        (UsagePeriod.week, 3),
        (UsagePeriod.month, 5),
      ]) {
        final result = aggregateUsage(rows, period: period, now: now);
        expect(result.total.sessions, count);
        expect(result.total.tokens.total, count * 100);
        expect(result.days.length, period.days);
        expect(
          result.days.fold(0, (sum, day) => sum + day.tokens),
          count * 100,
        );
      }
      final parsed = UsageSession.fromJson('mac', {
        'id': 'old-created',
        'time': {'created': 0, 'updated': now.millisecondsSinceEpoch},
      });
      expect(
        aggregateUsage(
          [parsed],
          period: UsagePeriod.today,
          now: now,
        ).total.sessions,
        1,
      );
    },
  );

  test('groups by server and provider/model; latest duplicate wins', () {
    final result = aggregateUsage(
      [
        row('same', now.subtract(const Duration(minutes: 1)), input: 50),
        row('same', now, input: 150),
        row('same', now, server: 'vps', input: 200),
        row('free', now, model: freeModel, input: 50, cost: 0, free: true),
        row(
          'other-provider',
          now,
          model: (providerId: 'other', modelId: 'gpt'),
          input: 30,
        ),
      ],
      period: UsagePeriod.week,
      now: now,
    );
    expect(result.total.sessions, 4);
    expect(result.total.tokens.total, 430);
    expect(result.byServer['mac']!.tokens.total, 230);
    expect(result.byServer['vps']!.sessions, 1);
    expect(result.byModel[custom]!.tokens.total, 350);
    expect(result.byModel.length, 3);
    expect(result.total.cost, 3);
  });

  test(
    'unknown zero cost stays unpriced; manual rates include every token kind',
    () {
      const tokens = UsageTokens(
        input: 1000000,
        output: 200000,
        reasoning: 50000,
        cacheRead: 2000000,
        cacheWrite: 100000,
      );
      const price = UsagePrice(
        input: 2,
        output: 8,
        cacheRead: .2,
        cacheWrite: 3,
      );
      final rows = [
        UsageSession(
          serverId: 'mac',
          id: 'custom',
          model: custom,
          updatedAt: now,
          tokens: tokens,
          cost: 0,
        ),
        row('reported', now, cost: 7),
        row('free', now, model: freeModel, cost: 0, free: true),
      ];
      final unknown = aggregateUsage(rows, period: UsagePeriod.today, now: now);
      expect(unknown.total.cost, isNull);
      expect(unknown.total.knownCost, 7);
      expect(unknown.byModel[custom]!.unpriced, 1);
      final priced = aggregateUsage(
        rows,
        period: UsagePeriod.today,
        now: now,
        prices: {usagePriceKey(custom): price},
      );
      expect(price.estimate(tokens), closeTo(4.7, .000001));
      expect(priced.total.cost, closeTo(11.7, .000001));
      expect(
        priced.total.tokens.cacheRatio,
        closeTo(2000000 / 3100200, .000001),
      );
      expect(priced.byModel[freeModel]!.cost, 0);
      expect(const UsageTokens().cacheRatio, 0);
    },
  );

  test('savings respect the same range and prices reject invalid numbers', () {
    final result = aggregateUsage(
      [],
      period: UsagePeriod.week,
      now: now,
      savings: [
        UsageSaving(at: now, tokens: 900),
        UsageSaving(at: DateTime.utc(2026, 11, 28), tokens: 100),
        UsageSaving(at: DateTime.utc(2026, 11, 27), tokens: 800),
        UsageSaving(at: now.add(const Duration(seconds: 1)), tokens: 100),
        UsageSaving(at: now, tokens: -1),
      ],
    );
    expect(result.savedTokens, 1000);
    expect(UsagePrice.parse('1,25'), 1.25);
    for (final value in ['', '-1', 'NaN', 'Infinity', 'abc']) {
      expect(UsagePrice.parse(value), isNull);
    }
    expect(
      const UsagePrice(
        input: -1,
        output: 0,
        cacheRead: 0,
        cacheWrite: 0,
      ).isValid,
      isFalse,
    );
    final parsed = UsageTokens.fromJson({
      'input': -1,
      'output': double.nan,
      'reasoning': 'bad',
    });
    expect(parsed.total, 0);
  });
}
