import 'dart:async';
import 'dart:developer' as developer;

import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../features/servers/server_repository.dart';
import '../connection/connection_forwarder.dart';
import '../connection/connection_manager.dart';
import '../ssh/ssh_connector.dart';
import 'port_parser.dart';

const maxPreviewTunnelsPerServer = 5;
const previewScanInterval = Duration(seconds: 15);
const previewMentionRetryDelay = Duration(seconds: 3);
const previewMentionMaxRetries = 3;

enum PreviewTunnelStatus { active, disconnected, error }

class PreviewTunnel {
  const PreviewTunnel({
    required this.remotePort,
    required this.localPort,
    required this.remoteHost,
    required this.status,
    this.process,
    this.cwd,
    this.error,
    this.reloadToken = 0,
  });

  final int remotePort;
  final int localPort;
  final String remoteHost;
  final PreviewTunnelStatus status;
  final String? process;
  final String? cwd;
  final String? error;
  final int reloadToken;

  Uri get localUri => Uri.parse('http://127.0.0.1:$localPort');
  bool get samePort => localPort == remotePort;

  PreviewTunnel copyWith({
    int? localPort,
    String? remoteHost,
    PreviewTunnelStatus? status,
    String? process,
    String? cwd,
    String? error,
    bool clearError = false,
    int? reloadToken,
  }) => PreviewTunnel(
    remotePort: remotePort,
    localPort: localPort ?? this.localPort,
    remoteHost: remoteHost ?? this.remoteHost,
    status: status ?? this.status,
    process: process ?? this.process,
    cwd: cwd ?? this.cwd,
    error: clearError ? null : error ?? this.error,
    reloadToken: reloadToken ?? this.reloadToken,
  );
}

class PortPreviewState {
  const PortPreviewState({
    this.ports = const [],
    this.tunnels = const {},
    this.scanning = false,
    this.lastError,
  });

  final List<ListeningPort> ports;
  final Map<int, PreviewTunnel> tunnels;
  final bool scanning;
  final String? lastError;

  PortPreviewState copyWith({
    List<ListeningPort>? ports,
    Map<int, PreviewTunnel>? tunnels,
    bool? scanning,
    String? lastError,
    bool clearError = false,
  }) => PortPreviewState(
    ports: ports ?? this.ports,
    tunnels: tunnels ?? this.tunnels,
    scanning: scanning ?? this.scanning,
    lastError: clearError ? null : lastError ?? this.lastError,
  );
}

typedef PreviewForwarderFactory = ConnectionForwarder Function(
  SshConnection ssh,
);

final previewForwarderFactoryProvider = Provider<PreviewForwarderFactory>(
  (ref) =>
      (ssh) => ConnectionForwarder(ssh, raw: true),
);

/// Holds formatted preview error text to insert into a specific lane's chat input.
class PendingPreviewFeedback extends Notifier<Map<String, String>> {
  @override
  Map<String, String> build() => const {};

  void setFeedback(String serverId, String sessionId, String text) {
    state = {...state, '$serverId|$sessionId': text};
  }

  String? takeFeedback(String serverId, String sessionId) {
    final key = '$serverId|$sessionId';
    final value = state[key];
    if (value == null) return null;
    final next = {...state}..remove(key);
    state = next;
    return value;
  }
}

final pendingPreviewFeedbackProvider =
    NotifierProvider<PendingPreviewFeedback, Map<String, String>>(
      PendingPreviewFeedback.new,
    );

final portPreviewProvider =
    NotifierProvider.family<PortPreviewManager, PortPreviewState, String>(
      PortPreviewManager.new,
    );

class PortPreviewManager extends Notifier<PortPreviewState>
    with WidgetsBindingObserver {
  PortPreviewManager(this.serverId);

  final String serverId;
  final _forwarders = <int, ConnectionForwarder>{};
  final _desiredRemotePorts =
      <int, ({int preferredLocalPort, String remoteHost})>{};
  Timer? _periodicTimer;
  Timer? _mentionRetryTimer;
  int _watchers = 0;
  bool _inBackground = false;
  bool _scanning = false;
  bool _disposed = false;
  ConnectionStatus? _lastConnectionStatus;

  @override
  PortPreviewState build() {
    _disposed = false;
    WidgetsBinding.instance.addObserver(this);
    final initialStatus = ref.read(
      connectionManagerProvider.select((m) => m[serverId]?.status),
    );
    _lastConnectionStatus = initialStatus;

    ref.listen<ConnectionStatus?>(
      connectionManagerProvider.select((m) => m[serverId]?.status),
      (previous, next) {
        _handleConnectionStatus(previous ?? _lastConnectionStatus, next);
        _lastConnectionStatus = next;
      },
    );

    ref.onDispose(() {
      _disposed = true;
      WidgetsBinding.instance.removeObserver(this);
      _periodicTimer?.cancel();
      _mentionRetryTimer?.cancel();
      unawaited(_closeAllForwarders());
    });
    return const PortPreviewState();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (_disposed) return;
    final background =
        state == AppLifecycleState.paused ||
        state == AppLifecycleState.hidden ||
        state == AppLifecycleState.detached;
    if (background == _inBackground) return;
    _inBackground = background;
    if (_inBackground) {
      _periodicTimer?.cancel();
      _periodicTimer = null;
      _mentionRetryTimer?.cancel();
      _mentionRetryTimer = null;
    } else if (_watchers > 0) {
      _startPeriodicScan();
      unawaited(scanPorts());
    }
  }

  /// Registers an active UI screen (chat lane or Ports screen) so periodic
  /// 15s scans only run while relevant UI is open and in foreground.
  void addWatcher() {
    _watchers++;
    if (_watchers == 1 && !_inBackground) {
      _startPeriodicScan();
      unawaited(scanPorts());
    }
  }

  void removeWatcher() {
    if (_watchers > 0) _watchers--;
    if (_watchers == 0) {
      _periodicTimer?.cancel();
      _periodicTimer = null;
    }
  }

  void _startPeriodicScan() {
    _periodicTimer?.cancel();
    _periodicTimer = Timer.periodic(previewScanInterval, (_) {
      if (!_disposed && !_inBackground && _watchers > 0) {
        unawaited(scanPorts());
      }
    });
  }

  void _handleConnectionStatus(
    ConnectionStatus? previous,
    ConnectionStatus? next,
  ) {
    if (_disposed) return;
    if (next == null || next == ConnectionStatus.idle) {
      // Server was manually disconnected or deleted: tear down all tunnels.
      unawaited(closeAll());
      return;
    }
    if (next == ConnectionStatus.reconnecting ||
        next == ConnectionStatus.failed) {
      unawaited(_markAllDisconnected());
      return;
    }
    if (next == ConnectionStatus.ready &&
        previous != ConnectionStatus.ready &&
        _desiredRemotePorts.isNotEmpty) {
      unawaited(_rebuildTunnelsAfterReconnect());
    }
  }

  Future<void> _markAllDisconnected() async {
    await _closeAllForwarders();
    if (_disposed || state.tunnels.isEmpty) return;
    final updated = <int, PreviewTunnel>{};
    for (final entry in state.tunnels.entries) {
      updated[entry.key] = entry.value.copyWith(
        status: PreviewTunnelStatus.disconnected,
        error: 'Mất kết nối SSH',
      );
    }
    state = state.copyWith(tunnels: updated);
  }

  Future<void> _rebuildTunnelsAfterReconnect() async {
    final ssh = ref.read(connectionManagerProvider.notifier).sshFor(serverId);
    if (ssh == null || _disposed) return;
    final desired =
        Map<int, ({int preferredLocalPort, String remoteHost})>.from(
          _desiredRemotePorts,
        );
    for (final entry in desired.entries) {
      if (_disposed) return;
      final remotePort = entry.key;
      final existing = state.tunnels[remotePort];
      try {
        final forwarder = ref.read(previewForwarderFactoryProvider)(ssh);
        final localPort = await forwarder.start(
          remotePort,
          remoteHost: entry.value.remoteHost,
          preferredLocalPort: entry.value.preferredLocalPort,
        );
        if (_disposed) {
          await forwarder.close();
          return;
        }
        await _forwarders.remove(remotePort)?.close();
        _forwarders[remotePort] = forwarder;
        _desiredRemotePorts[remotePort] = (
          preferredLocalPort: localPort,
          remoteHost: entry.value.remoteHost,
        );
        final next = {...state.tunnels};
        next[remotePort] =
            (existing ??
                    PreviewTunnel(
                      remotePort: remotePort,
                      localPort: localPort,
                      remoteHost: entry.value.remoteHost,
                      status: PreviewTunnelStatus.active,
                    ))
                .copyWith(
                  localPort: localPort,
                  status: PreviewTunnelStatus.active,
                  clearError: true,
                  reloadToken: (existing?.reloadToken ?? 0) + 1,
                );
        state = state.copyWith(tunnels: next);
        developer.log(
          'event=preview_rebuilt port=$remotePort local=$localPort count=${_forwarders.length}',
          name: 'rc.preview',
        );
      } catch (_) {
        if (_disposed) return;
        final next = {...state.tunnels};
        if (existing != null) {
          next[remotePort] = existing.copyWith(
            status: PreviewTunnelStatus.error,
            error: 'Không dựng lại được tunnel sau khi nối lại.',
          );
          state = state.copyWith(tunnels: next);
        }
      }
    }
  }

  Set<int> _excludedPorts() {
    final excluded = <int>{22, 4096, 4097};
    final profile = ref
        .read(serverRepositoryProvider)
        .asData
        ?.value
        .where((p) => p.id == serverId)
        .firstOrNull;
    if (profile != null && profile.port > 0) {
      excluded.add(profile.port);
    }
    return excluded;
  }

  /// Scans listening TCP ports on the server via SSH exec.
  Future<List<ListeningPort>> scanPorts() async {
    if (_disposed || _scanning) return state.ports;
    final ssh = ref.read(connectionManagerProvider.notifier).sshFor(serverId);
    if (ssh == null) return state.ports;

    _scanning = true;
    state = state.copyWith(scanning: true, clearError: true);
    try {
      final result = await ssh.exec(
        'if command -v ss >/dev/null 2>&1; then echo "__SS__"; ss -ltnpH 2>/dev/null; '
        'elif command -v lsof >/dev/null 2>&1; then echo "__LSOF__"; lsof -nP -iTCP -sTCP:LISTEN -F pcn 2>/dev/null; fi; '
        'if command -v docker >/dev/null 2>&1; then echo "__DOCKER__"; '
        'docker ps --format \'{{.Names}}\\t{{.Ports}}\\t{{.Label "com.docker.compose.project.working_dir"}}\' 2>/dev/null; fi',
        timeout: const Duration(seconds: 6),
      );
      if (_disposed) return state.ports;
      final out = result.stdout;
      final dockerSplit = out.split('__DOCKER__');
      final hostSection = dockerSplit.first;
      final dockerSection = dockerSplit.length > 1 ? dockerSplit[1] : '';
      List<ListeningPort> parsed;
      final isSs = hostSection.contains('__SS__');
      if (isSs) {
        parsed = parseSsOutput(hostSection.replaceFirst('__SS__', ''));
      } else if (hostSection.contains('__LSOF__')) {
        parsed = parseLsofOutput(hostSection.replaceFirst('__LSOF__', ''));
      } else {
        parsed = const [];
      }
      if (dockerSection.isNotEmpty) {
        parsed = [...parsed, ...parseDockerPsOutput(dockerSection)];
      }
      var filtered = filterListeningPorts(
        parsed,
        excludedPorts: _excludedPorts(),
      );

      final pids = filtered.map((p) => p.pid).whereType<int>().toSet().toList()
        ..sort();
      if (pids.isNotEmpty) {
        final cwds = await _resolveCwds(ssh, pids, isLinux: isSs);
        if (_disposed) return state.ports;
        filtered = [
          for (final item in filtered)
            item.pid != null && cwds.containsKey(item.pid)
                ? item.copyWith(cwd: cwds[item.pid])
                : item,
        ];
      }

      // Update tunnel metadata if process/cwd changed.
      final updatedTunnels = <int, PreviewTunnel>{...state.tunnels};
      for (final p in filtered) {
        final t = updatedTunnels[p.port];
        if (t != null) {
          updatedTunnels[p.port] = t.copyWith(
            process: p.process ?? t.process,
            cwd: p.cwd ?? t.cwd,
          );
        }
      }

      state = state.copyWith(
        ports: filtered,
        tunnels: updatedTunnels,
        scanning: false,
      );
      return filtered;
    } catch (_) {
      if (!_disposed) {
        state = state.copyWith(
          scanning: false,
          lastError: 'Không quét được danh sách cổng trên máy chủ.',
        );
      }
      return state.ports;
    } finally {
      _scanning = false;
    }
  }

  Future<Map<int, String>> _resolveCwds(
    SshConnection ssh,
    List<int> pids, {
    required bool isLinux,
  }) async {
    final map = <int, String>{};
    final safePids = pids.where((p) => p > 0).take(32).toList();
    if (safePids.isEmpty) return map;
    try {
      final command = isLinux
          ? 'for p in ${safePids.join(' ')}; do d=\$(readlink "/proc/\$p/cwd" 2>/dev/null); [ -n "\$d" ] && printf "%s\\t%s\\n" "\$p" "\$d"; done'
          : 'lsof -a -p ${safePids.join(',')} -d cwd -Fn 2>/dev/null';
      final res = await ssh.exec(command, timeout: const Duration(seconds: 5));
      if (isLinux) {
        for (final line in res.stdout.split('\n')) {
          final tab = line.indexOf('\t');
          if (tab <= 0) continue;
          final pid = int.tryParse(line.substring(0, tab).trim());
          final dir = line.substring(tab + 1).trim();
          if (pid != null && dir.isNotEmpty) map[pid] = dir;
        }
      } else {
        int? currentPid;
        for (final line in res.stdout.split('\n')) {
          if (line.isEmpty) continue;
          if (line[0] == 'p') {
            currentPid = int.tryParse(line.substring(1).trim());
          } else if (line[0] == 'n' && currentPid != null) {
            final dir = line.substring(1).trim();
            if (dir.isNotEmpty) map[currentPid] = dir;
          }
        }
      }
    } catch (_) {
      // Missing permission for /proc/<pid>/cwd is non-fatal.
    }
    return map;
  }

  /// Called when new agent output mentions `localhost:<port>`. Scans immediately
  /// and retries up to 3 times every 3 seconds until the port is listening.
  void notifyMentionedPorts(Iterable<int> ports) {
    final candidates = ports
        .where((p) => p >= 1 && p <= 65535 && !_excludedPorts().contains(p))
        .toSet();
    if (candidates.isEmpty || _disposed || _inBackground) return;
    final known = state.ports.map((p) => p.port).toSet();
    final missing = candidates.difference(known);
    if (missing.isEmpty) return;

    _mentionRetryTimer?.cancel();
    var remaining = previewMentionMaxRetries;
    Future<void> probe() async {
      if (_disposed || _inBackground) return;
      final found = await scanPorts();
      final nowKnown = found.map((p) => p.port).toSet();
      if (missing.every(nowKnown.contains) || remaining <= 0) return;
      remaining--;
      _mentionRetryTimer = Timer(previewMentionRetryDelay, () {
        unawaited(probe());
      });
    }

    unawaited(probe());
  }

  /// Opens (or returns existing active) loopback SSH tunnel for [remotePort].
  Future<PreviewTunnel> openTunnel(
    int remotePort, {
    String? bindAddress,
    String? process,
    String? cwd,
  }) async {
    if (remotePort < 1 || remotePort > 65535) {
      throw ArgumentError('Số cổng phải nằm trong khoảng 1–65535.');
    }
    final existing = state.tunnels[remotePort];
    if (existing != null &&
        existing.status == PreviewTunnelStatus.active &&
        _forwarders.containsKey(remotePort)) {
      return existing;
    }
    final activeCount = state.tunnels.keys.where((p) => p != remotePort).length;
    if (activeCount >= maxPreviewTunnelsPerServer) {
      throw StateError(
        'Đã đạt giới hạn tối đa $maxPreviewTunnelsPerServer tunnel trên máy chủ này. Hãy đóng bớt tunnel cũ trước.',
      );
    }
    final ssh = ref.read(connectionManagerProvider.notifier).sshFor(serverId);
    if (ssh == null) {
      throw StateError('Chưa kết nối SSH tới máy chủ.');
    }

    final discovered = state.ports
        .where((p) => p.port == remotePort)
        .firstOrNull;
    final effectiveBind = bindAddress ?? discovered?.bindAddress;
    final remoteHost = remoteTargetHostForBind(effectiveBind);
    final preferredLocal = remotePort >= 1024 ? remotePort : 0;

    final forwarder = ref.read(previewForwarderFactoryProvider)(ssh);
    final localPort = await forwarder.start(
      remotePort,
      remoteHost: remoteHost,
      preferredLocalPort: preferredLocal,
    );
    if (_disposed) {
      await forwarder.close();
      throw const ConnectionCancelled();
    }
    await _forwarders.remove(remotePort)?.close();
    _forwarders[remotePort] = forwarder;
    _desiredRemotePorts[remotePort] = (
      preferredLocalPort: localPort,
      remoteHost: remoteHost,
    );

    final tunnel = PreviewTunnel(
      remotePort: remotePort,
      localPort: localPort,
      remoteHost: remoteHost,
      status: PreviewTunnelStatus.active,
      process: process ?? discovered?.process,
      cwd: cwd ?? discovered?.cwd,
      reloadToken: (existing?.reloadToken ?? 0) + 1,
    );
    state = state.copyWith(
      tunnels: {...state.tunnels, remotePort: tunnel},
      clearError: true,
    );
    developer.log(
      'event=preview_open port=$remotePort local=$localPort count=${_forwarders.length}',
      name: 'rc.preview',
    );
    return tunnel;
  }

  Future<void> closeTunnel(int remotePort) async {
    _desiredRemotePorts.remove(remotePort);
    await _forwarders.remove(remotePort)?.close();
    if (_disposed) return;
    final next = {...state.tunnels}..remove(remotePort);
    state = state.copyWith(tunnels: next);
    developer.log(
      'event=preview_close port=$remotePort count=${_forwarders.length}',
      name: 'rc.preview',
    );
  }

  Future<void> closeAll() async {
    _desiredRemotePorts.clear();
    _mentionRetryTimer?.cancel();
    _mentionRetryTimer = null;
    await _closeAllForwarders();
    if (_disposed) return;
    state = state.copyWith(tunnels: const {}, ports: const []);
  }

  Future<void> _closeAllForwarders() async {
    final list = _forwarders.values.toList();
    _forwarders.clear();
    await Future.wait([for (final f in list) f.close()]);
  }
}
