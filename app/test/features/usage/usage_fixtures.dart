import 'package:remote_cli/features/usage/usage_repository.dart';
import 'package:remote_cli/features/usage/usage_summary.dart';

const previewUsageModel = (providerId: 'xingchi', modelId: 'gpt-6.1-sol');

UsageData previewUsageData() {
  final now = DateTime.now();
  const weights = [38, 62, 45, 90, 70, 26, 54];
  final rows = <UsageSession>[];
  for (var i = 0; i < 41; i++) {
    final day = i % 7;
    final total = (8400000 * weights[day] / 385 / (day < 6 ? 6 : 5)).round();
    final free = i % 5 == 0;
    final at = DateTime(now.year, now.month, now.day - 6 + day);
    rows.add(
      UsageSession(
        serverId: i < 32 ? 'mac' : 'vps',
        id: 'usage-$i',
        model: free
            ? (providerId: 'opencode', modelId: 'deepseek-v4.1-flash')
            : previewUsageModel,
        updatedAt: at,
        createdAt: at,
        tokens: UsageTokens(
          input: (total * .23).round(),
          output: (total * .08).round(),
          cacheRead: (total * .65).round(),
          cacheWrite: (total * .04).round(),
        ),
        cost: 0,
        free: free,
        providerName: free ? 'OpenCode Zen' : 'Xingchi',
      ),
    );
  }
  return UsageData(
    byServer: {
      'mac': rows.where((row) => row.serverId == 'mac').toList(),
      'vps': rows.where((row) => row.serverId == 'vps').toList(),
    },
    updatedAt: now,
  );
}

class PreviewUsageRepository extends UsageRepository {
  int refreshes = 0;
  @override
  Future<UsageData> build() async => previewUsageData();

  @override
  Future<void> refresh() async {
    refreshes++;
  }
}
