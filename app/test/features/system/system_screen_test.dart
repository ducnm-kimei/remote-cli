import 'package:flutter/cupertino.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:remote_cli/core/bridge/models.dart';
import 'package:remote_cli/core/connection/connection_manager.dart';
import 'package:remote_cli/features/servers/server_profile.dart';
import 'package:remote_cli/features/servers/server_repository.dart';
import 'package:remote_cli/features/system/system_screen.dart';

class _FakeServerRepo extends ServerRepository {
  _FakeServerRepo(this._servers);
  final List<ServerProfile> _servers;

  @override
  Future<List<ServerProfile>> build() async => _servers;
}

class _FakeConnectionManager extends ConnectionManager {
  _FakeConnectionManager(this._initial);
  final Map<String, ServerConnection> _initial;

  @override
  Map<String, ServerConnection> build() => _initial;
}

SystemStats _sampleStats() => SystemStats.fromJson({
  'hostname': 'ThanhGarden',
  'os': 'Ubuntu 22.04.5 LTS',
  'kernel': '6.8.0-generic',
  'arch': 'x86_64',
  'uptimeSeconds': 90000,
  'battery': {'percent': 92, 'status': 'Charging'},
  'cpu': {
    'percent': 34.5,
    'cores': 16,
    'loadAvg': [0.42, 0.55, 0.61],
    'temperatureC': 56.0,
  },
  'memory': {
    'totalBytes': 16 * 1024 * 1024 * 1024,
    'usedBytes': 8 * 1024 * 1024 * 1024,
    'availableBytes': 8 * 1024 * 1024 * 1024,
    'percent': 50.0,
    'swapTotalBytes': 4 * 1024 * 1024 * 1024,
    'swapUsedBytes': 512 * 1024 * 1024,
    'swapPercent': 12.5,
  },
  'disks': [
    {
      'mount': '/',
      'totalBytes': 100 * 1024 * 1024 * 1024,
      'usedBytes': 70 * 1024 * 1024 * 1024,
      'freeBytes': 30 * 1024 * 1024 * 1024,
      'percent': 70.0,
    },
  ],
  'topCpu': [
    {
      'pid': 101,
      'name': 'python3',
      'cpuPercent': 40.0,
      'memoryBytes': 200 * 1024 * 1024,
    },
  ],
  'topMemory': [
    {
      'pid': 202,
      'name': 'chrome',
      'cpuPercent': 5.0,
      'memoryBytes': 1024 * 1024 * 1024,
    },
  ],
  'collectedAt': 1700000000000,
});

void main() {
  test('formatters format bytes, uptime, and battery status', () {
    expect(formatSystemBytes(0), '0 B');
    expect(formatSystemBytes(512 * 1024 * 1024), '512 MB');
    expect(formatSystemBytes(8 * 1024 * 1024 * 1024), '8.0 GB');
    expect(formatSystemUptime(null), '—');
    expect(formatSystemUptime(3660), '1 giờ 1 phút');
    expect(formatSystemUptime(90000), '1 ngày 1 giờ');
    expect(formatBatteryStatus('Charging'), 'Đang sạc');
    expect(formatBatteryStatus('Not charging'), 'Cắm nguồn');
  });

  testWidgets('shows empty state when no server is connected', (tester) async {
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          serverRepositoryProvider.overrideWith(() => _FakeServerRepo([])),
          connectionManagerProvider.overrideWith(
            () => _FakeConnectionManager({}),
          ),
        ],
        child: const CupertinoApp(home: SystemScreen()),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.byKey(const ValueKey('system-empty')), findsOneWidget);
    expect(find.text('Chưa kết nối server nào'), findsOneWidget);
  });

  testWidgets('renders host metrics and switches top process sort', (
    tester,
  ) async {
    final server = ServerProfile(
      id: 'srv-1',
      name: 'PC',
      host: '127.0.0.1',
      port: 22,
      username: 'thanh',
      authType: ServerAuthType.privateKey,
      createdAt: DateTime(2026),
    );
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          serverRepositoryProvider.overrideWith(
            () => _FakeServerRepo([server]),
          ),
          connectionManagerProvider.overrideWith(
            () => _FakeConnectionManager({
              'srv-1': const ServerConnection(status: ConnectionStatus.ready),
            }),
          ),
        ],
        child: CupertinoApp(
          home: SystemScreen(
            pollInterval: const Duration(hours: 1),
            statsFetcher: (_) async => _sampleStats(),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('ThanhGarden'), findsOneWidget);
    expect(find.text('34.5%'), findsOneWidget);
    expect(find.text('56°C'), findsOneWidget);
    expect(find.text('8.0 GB / 16.0 GB'), findsOneWidget);
    expect(find.text('python3'), findsOneWidget);

    await tester.tap(find.text('RAM').last);
    await tester.pumpAndSettle();
    expect(find.text('chrome'), findsOneWidget);
  });
}
