import 'dart:convert';

import '../../core/opencode/models.dart';

typedef UsageModelKey = ({String providerId, String modelId});

String usagePriceKey(UsageModelKey model) =>
    jsonEncode([model.providerId, model.modelId]);

enum UsagePeriod {
  today(1, 'Hôm nay'),
  week(7, '7 ngày'),
  month(30, '30 ngày');

  const UsagePeriod(this.days, this.label);
  final int days;
  final String label;
}

int _tokens(Object? value) =>
    value is num && value.isFinite && value > 0 ? value.toInt() : 0;

double? _cost(Object? value) =>
    value is num && value.isFinite && value >= 0 ? value.toDouble() : null;

class UsageTokens {
  const UsageTokens({
    this.input = 0,
    this.output = 0,
    this.reasoning = 0,
    this.cacheRead = 0,
    this.cacheWrite = 0,
  });

  final int input, output, reasoning, cacheRead, cacheWrite;
  int get total => input + output + reasoning + cacheRead + cacheWrite;
  int get context => input + cacheRead + cacheWrite;
  double get cacheRatio => context == 0 ? 0 : cacheRead / context;

  UsageTokens operator +(UsageTokens other) => UsageTokens(
    input: input + other.input,
    output: output + other.output,
    reasoning: reasoning + other.reasoning,
    cacheRead: cacheRead + other.cacheRead,
    cacheWrite: cacheWrite + other.cacheWrite,
  );

  factory UsageTokens.fromJson(Map<String, dynamic> json) {
    final cache = jsonObject(json['cache']);
    return UsageTokens(
      input: _tokens(json['input']),
      output: _tokens(json['output']),
      reasoning: _tokens(json['reasoning']),
      cacheRead: _tokens(cache['read']),
      cacheWrite: _tokens(cache['write']),
    );
  }

  Map<String, dynamic> toJson() => {
    'input': input,
    'output': output,
    'reasoning': reasoning,
    'cache': {'read': cacheRead, 'write': cacheWrite},
  };
}

class UsagePrice {
  const UsagePrice({
    required this.input,
    required this.output,
    required this.cacheRead,
    required this.cacheWrite,
  });

  final double input, output, cacheRead, cacheWrite;
  bool get isValid => [
    input,
    output,
    cacheRead,
    cacheWrite,
  ].every((value) => value.isFinite && value >= 0);

  // Reasoning is a separate counter in the session usage payload.
  double estimate(UsageTokens tokens) =>
      (tokens.input * input +
          (tokens.output + tokens.reasoning) * output +
          tokens.cacheRead * cacheRead +
          tokens.cacheWrite * cacheWrite) /
      1000000;

  static double? parse(String value) =>
      _cost(double.tryParse(value.trim().replaceAll(',', '.')));

  factory UsagePrice.fromJson(Map<String, dynamic> json) => UsagePrice(
    input: _cost(json['input']) ?? 0,
    output: _cost(json['output']) ?? 0,
    cacheRead: _cost(json['cacheRead']) ?? 0,
    cacheWrite: _cost(json['cacheWrite']) ?? 0,
  );

  Map<String, dynamic> toJson() => {
    'input': input,
    'output': output,
    'cacheRead': cacheRead,
    'cacheWrite': cacheWrite,
  };
}

class UsageSession {
  const UsageSession({
    required this.serverId,
    required this.id,
    required this.model,
    this.updatedAt,
    this.createdAt,
    this.tokens = const UsageTokens(),
    this.cost,
    this.free = false,
    this.providerName,
    this.accountId,
    this.accountLabel,
  });

  final String serverId, id;
  final UsageModelKey model;
  final String? providerName;
  final String? accountId;
  final String? accountLabel;
  final DateTime? updatedAt, createdAt;
  final UsageTokens tokens;
  final double? cost;
  final bool free;

  String get effectiveAccountId =>
      accountId ?? 'provider:${model.providerId}';

  String get effectiveAccountLabel =>
      accountLabel ?? providerName ?? model.providerId;

  double? estimatedCost(Map<String, UsagePrice> prices) {
    if (cost != null && cost! > 0) return cost;
    if (free) return 0;
    final price = prices[usagePriceKey(model)];
    return price?.isValid == true ? price!.estimate(tokens) : null;
  }

  factory UsageSession.fromJson(
    String serverId,
    Map<String, dynamic> json, {
    bool free = false,
    String? providerName,
  }) {
    final model = jsonObject(json['model']);
    final time = jsonObject(json['time']);
    final account = jsonObject(json['account']);
    return UsageSession(
      serverId: serverId,
      id: jsonString(json['id']) ?? '',
      model: (
        providerId: jsonString(model['providerID']) ?? 'unknown',
        modelId:
            jsonString(model['id']) ??
            jsonString(model['modelID']) ??
            'Model chưa rõ',
      ),
      updatedAt: jsonTime(time['updated']) ?? jsonTime(time['created']),
      createdAt: jsonTime(time['created']),
      tokens: UsageTokens.fromJson(jsonObject(json['tokens'])),
      cost: _cost(json['cost']),
      free: free || json['usageFree'] == true,
      providerName: providerName ?? jsonString(json['usageProviderName']),
      accountId: jsonString(account['id']) ?? jsonString(json['accountId']),
      accountLabel:
          jsonString(account['label']) ?? jsonString(json['accountLabel']),
    );
  }

  Map<String, dynamic> toJson() => {
    'id': id,
    'model': {'providerID': model.providerId, 'id': model.modelId},
    'time': {
      if (updatedAt != null) 'updated': updatedAt!.millisecondsSinceEpoch,
      if (createdAt != null) 'created': createdAt!.millisecondsSinceEpoch,
    },
    'tokens': tokens.toJson(),
    'cost': cost,
    'usageFree': free,
    'usageProviderName': providerName,
    if (accountId != null) 'accountId': accountId,
    if (accountLabel != null) 'accountLabel': accountLabel,
  };
}

class UsageTotal {
  const UsageTotal({
    this.tokens = const UsageTokens(),
    this.sessions = 0,
    this.knownCost = 0,
    this.unpriced = 0,
  });

  final UsageTokens tokens;
  final int sessions, unpriced;
  final double knownCost;
  double? get cost => unpriced == 0 ? knownCost : null;

  UsageTotal add(UsageSession session, Map<String, UsagePrice> prices) {
    final cost = session.estimatedCost(prices);
    return UsageTotal(
      tokens: tokens + session.tokens,
      sessions: sessions + 1,
      knownCost: knownCost + (cost ?? 0),
      unpriced: unpriced + (cost == null ? 1 : 0),
    );
  }
}

class UsageDay {
  const UsageDay(this.date, this.tokens);
  final DateTime date;
  final int tokens;
}

class UsageSaving {
  const UsageSaving({required this.at, required this.tokens});
  final DateTime at;
  final int tokens;
}

class UsageSummary {
  const UsageSummary({
    required this.total,
    required this.byServer,
    required this.byAccount,
    this.accountLabels = const {},
    required this.byModel,
    required this.days,
    required this.savedTokens,
  });

  final UsageTotal total;
  final Map<String, UsageTotal> byServer;
  final Map<String, UsageTotal> byAccount;
  final Map<String, String> accountLabels;
  final Map<UsageModelKey, UsageTotal> byModel;
  final List<UsageDay> days;
  final int savedTokens;
}

/// Calendar days in the caller's timezone, including today. Future timestamps
/// are excluded; the latest snapshot wins for a server/session identity.
UsageSummary aggregateUsage(
  Iterable<UsageSession> sessions, {
  required UsagePeriod period,
  required DateTime now,
  Map<String, UsagePrice> prices = const {},
  Iterable<UsageSaving> savings = const [],
}) {
  DateTime day(DateTime value, [int offset = 0]) {
    final local = now.isUtc ? value.toUtc() : value.toLocal();
    return now.isUtc
        ? DateTime.utc(local.year, local.month, local.day + offset)
        : DateTime(local.year, local.month, local.day + offset);
  }

  final buckets = {for (var i = period.days - 1; i >= 0; i--) day(now, -i): 0};
  final start = buckets.keys.first;
  bool includes(DateTime at) => !at.isBefore(start) && !at.isAfter(now);
  final unique = <(String, String), UsageSession>{};
  for (final session in sessions) {
    if (session.id.isEmpty) continue;
    final key = (session.serverId, session.id);
    final previous = unique[key];
    if (previous == null ||
        (session.updatedAt != null &&
            (previous.updatedAt == null ||
                !session.updatedAt!.isBefore(previous.updatedAt!)))) {
      unique[key] = session;
    }
  }
  var total = const UsageTotal();
  final servers = <String, UsageTotal>{};
  final accounts = <String, UsageTotal>{};
  final accountLabels = <String, String>{};
  final models = <UsageModelKey, UsageTotal>{};
  for (final session in unique.values) {
    final at = session.updatedAt;
    if (at == null || !includes(at)) continue;
    total = total.add(session, prices);
    servers.update(
      session.serverId,
      (value) => value.add(session, prices),
      ifAbsent: () => const UsageTotal().add(session, prices),
    );
    final accountKey = session.effectiveAccountId;
    accountLabels.putIfAbsent(accountKey, () => session.effectiveAccountLabel);
    accounts.update(
      accountKey,
      (value) => value.add(session, prices),
      ifAbsent: () => const UsageTotal().add(session, prices),
    );
    models.update(
      session.model,
      (value) => value.add(session, prices),
      ifAbsent: () => const UsageTotal().add(session, prices),
    );
    buckets.update(day(at), (value) => value + session.tokens.total);
  }
  return UsageSummary(
    total: total,
    byServer: Map.unmodifiable(servers),
    byAccount: Map.unmodifiable(accounts),
    accountLabels: Map.unmodifiable(accountLabels),
    byModel: Map.unmodifiable(models),
    days: [
      for (final entry in buckets.entries) UsageDay(entry.key, entry.value),
    ],
    savedTokens: savings
        .where((saving) => includes(saving.at) && saving.tokens > 0)
        .fold(0, (sum, saving) => sum + saving.tokens),
  );
}
