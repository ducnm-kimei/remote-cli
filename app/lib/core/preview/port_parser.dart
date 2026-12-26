/// Pure parsers and matching utilities for discovering dev server ports over SSH.
library;

class ListeningPort {
  const ListeningPort({
    required this.port,
    required this.bindAddress,
    this.pid,
    this.process,
    this.cwd,
  });

  final int port;
  final String bindAddress;
  final int? pid;
  final String? process;
  final String? cwd;

  ListeningPort copyWith({
    int? port,
    String? bindAddress,
    int? pid,
    String? process,
    String? cwd,
  }) => ListeningPort(
    port: port ?? this.port,
    bindAddress: bindAddress ?? this.bindAddress,
    pid: pid ?? this.pid,
    process: process ?? this.process,
    cwd: cwd ?? this.cwd,
  );

  @override
  bool operator ==(Object other) =>
      other is ListeningPort &&
      other.port == port &&
      other.bindAddress == bindAddress &&
      other.pid == pid &&
      other.process == process &&
      other.cwd == cwd;

  @override
  int get hashCode => Object.hash(port, bindAddress, pid, process, cwd);
}

final _ssProcessPattern = RegExp(r'\(\("([^"]+)"\s*,\s*pid=(\d+)');
final _ssAnyPidPattern = RegExp(r'pid=(\d+)');
final _localUrlPattern = RegExp(
  r'''(?:https?://)?(?:\[::1\]|localhost|127\.0\.0\.1|0\.0\.0\.0):(\d+)(?=[/\s?#"'<>)\],;\-]|$)''',
  caseSensitive: false,
);

/// Splits an address:port string from `ss` or `lsof`, handling IPv6 brackets,
/// bare IPv6 (`::1:5173`, `:::3000`), and `*:8080`.
({String address, int port})? splitHostPort(String raw) {
  final value = raw.trim();
  if (value.isEmpty) return null;
  final colon = value.lastIndexOf(':');
  if (colon <= 0 || colon >= value.length - 1) return null;
  final port = int.tryParse(value.substring(colon + 1));
  if (port == null || port < 1 || port > 65535) return null;
  var address = value.substring(0, colon).trim();
  if (address.startsWith('[') && address.endsWith(']')) {
    address = address.substring(1, address.length - 1);
  }
  final pct = address.indexOf('%');
  if (pct > 0) address = address.substring(0, pct);
  return (address: address, port: port);
}

/// True when the listening address is reachable via loopback (`127.0.0.1` / `::1`)
/// or wildcard (`0.0.0.0`, `*`, `::`). External-only interface binds are excluded.
bool isLocalOrAnyBind(String bindAddress) {
  final normalized = bindAddress.trim().toLowerCase();
  return normalized == '127.0.0.1' ||
      normalized == '::1' ||
      normalized == '0.0.0.0' ||
      normalized == '*' ||
      normalized == '::' ||
      normalized == 'localhost' ||
      normalized == '::ffff:127.0.0.1';
}

/// Target host for SSH `direct-tcpip` forwarding.
String remoteTargetHostForBind(String? bindAddress) {
  if (bindAddress == null) return '127.0.0.1';
  return bindAddress.trim().toLowerCase() == '::1' ? '::1' : '127.0.0.1';
}

/// Parses Linux `ss -ltnpH` output.
List<ListeningPort> parseSsOutput(String stdout) {
  final results = <ListeningPort>[];
  for (final rawLine in stdout.split('\n')) {
    final line = rawLine.trim();
    if (line.isEmpty) continue;
    final parts = line.split(RegExp(r'\s+'));
    // Standard ss -ltnpH columns: State Recv-Q Send-Q Local Peer [Process...]
    if (parts.length < 4) continue;
    final state = parts[0].toUpperCase();
    if (state != 'LISTEN' && state != 'UNCONN') {
      // Skip header lines if present.
      if (state == 'STATE') continue;
    }
    final localColumn = parts[3];
    final hostPort = splitHostPort(localColumn);
    if (hostPort == null) continue;

    int? pid;
    String? process;
    final procMatch = _ssProcessPattern.firstMatch(line);
    if (procMatch != null) {
      process = procMatch.group(1)?.trim();
      pid = int.tryParse(procMatch.group(2) ?? '');
    } else {
      final pidMatch = _ssAnyPidPattern.firstMatch(line);
      if (pidMatch != null) {
        pid = int.tryParse(pidMatch.group(1) ?? '');
      }
    }
    results.add(
      ListeningPort(
        port: hostPort.port,
        bindAddress: hostPort.address,
        pid: pid,
        process: process?.isEmpty == true ? null : process,
      ),
    );
  }
  return results;
}

/// Parses macOS `lsof -nP -iTCP -sTCP:LISTEN -F pcn` output.
List<ListeningPort> parseLsofOutput(String stdout) {
  final results = <ListeningPort>[];
  int? currentPid;
  String? currentProcess;

  for (final rawLine in stdout.split('\n')) {
    if (rawLine.isEmpty) continue;
    final tag = rawLine[0];
    final value = rawLine.substring(1).trim();
    switch (tag) {
      case 'p':
        currentPid = int.tryParse(value);
        currentProcess = null;
      case 'c':
        currentProcess = value.isEmpty ? null : value;
      case 'n':
        final endpoint = value.split('->').first.trim();
        final hostPort = splitHostPort(endpoint);
        if (hostPort != null) {
          results.add(
            ListeningPort(
              port: hostPort.port,
              bindAddress: hostPort.address,
              pid: currentPid,
              process: currentProcess,
            ),
          );
        }
    }
  }
  return results;
}

/// Parses `docker ps --format '{{.Names}}\t{{.Ports}}\t{{.Label "com.docker.compose.project.working_dir"}}'`
/// into listening TCP ports published on the host.
List<ListeningPort> parseDockerPsOutput(String stdout) {
  final results = <ListeningPort>[];
  for (final rawLine in stdout.split('\n')) {
    final line = rawLine.trim();
    if (line.isEmpty) continue;
    final cols = line.split('\t');
    if (cols.length < 2) continue;
    final name = cols[0].trim();
    final portsField = cols[1].trim();
    final workingDir = cols.length >= 3 ? cols[2].trim() : '';
    if (portsField.isEmpty) continue;
    for (final entry in portsField.split(',')) {
      final segment = entry.trim();
      final arrow = segment.indexOf('->');
      if (arrow <= 0) continue;
      final target = segment.substring(arrow + 2).toLowerCase();
      if (target.contains('/udp')) continue;
      final hostPart = segment.substring(0, arrow).trim();
      final hostPort = splitHostPort(hostPart);
      if (hostPort == null) continue;
      results.add(
        ListeningPort(
          port: hostPort.port,
          bindAddress: hostPort.address,
          process: name.isNotEmpty ? 'docker:$name' : 'docker',
          cwd: workingDir.isNotEmpty ? workingDir : null,
        ),
      );
    }
  }
  return results;
}

/// Known non-dev-server processes (AI CLIs, IDEs, system daemons, databases)
/// that should be excluded from automatic port discovery.
const Set<String> ignoredPreviewProcesses = {
  'agy',
  'antigravity',
  'antigravity-ide',
  'claude',
  'opencode',
  'codex',
  'ollama',
  'sshd',
  'cupsd',
  'postgres',
  'mysqld',
  'mariadbd',
  'mongod',
  'redis-server',
  'systemd-resolve',
  'systemd-resolved',
  'dnsmasq',
  'tailscaled',
  'dockerd',
  'containerd',
  'code',
  'cursor',
  'windsurf',
};

/// Well-known system/database ports excluded from automatic port discovery
/// (users can still open any port manually via the custom port input).
const Set<int> ignoredSystemPorts = {
  22,
  53,
  631,
  3306,
  5432,
  5433,
  6379,
  11434,
  27017,
  33060,
};

bool isIgnoredPreviewProcess(String? process) {
  if (process == null) return false;
  final name = process.trim().toLowerCase();
  if (name.isEmpty) return false;
  return ignoredPreviewProcesses.contains(name);
}

/// Filters out SSH (22), opencode, bridge, internal CLI/IDE/DB processes,
/// well-known system/DB ports, and external-only binds, and deduplicates ports
/// (preferring entries with PID/process info and IPv4 over IPv6).
List<ListeningPort> filterListeningPorts(
  List<ListeningPort> ports, {
  Set<int> excludedPorts = const {22},
  bool excludeInternalProcesses = true,
}) {
  final byPort = <int, ListeningPort>{};
  for (final item in ports) {
    if (item.port < 1 || item.port > 65535) continue;
    if (excludedPorts.contains(item.port)) continue;
    if (excludeInternalProcesses &&
        (ignoredSystemPorts.contains(item.port) ||
            isIgnoredPreviewProcess(item.process))) {
      continue;
    }
    if (!isLocalOrAnyBind(item.bindAddress)) continue;
    final existing = byPort[item.port];
    if (existing == null) {
      byPort[item.port] = item;
      continue;
    }
    final isDockerNew = item.process?.startsWith('docker:') == true;
    final isDockerProxyOld = existing.process?.toLowerCase() == 'docker-proxy';
    final preferNew =
        (existing.pid == null && item.pid != null) ||
        (existing.process == null && item.process != null) ||
        (existing.cwd == null && item.cwd != null) ||
        (isDockerNew && isDockerProxyOld) ||
        (existing.bindAddress == '::1' && item.bindAddress != '::1');
    if (preferNew) {
      byPort[item.port] = ListeningPort(
        port: item.port,
        bindAddress: existing.bindAddress != '::1'
            ? existing.bindAddress
            : item.bindAddress,
        pid: item.pid ?? existing.pid,
        process: (isDockerNew && (existing.process == null || isDockerProxyOld))
            ? item.process
            : (item.process ?? existing.process),
        cwd: item.cwd ?? existing.cwd,
      );
    }
  }
  final list = byPort.values.toList()..sort((a, b) => a.port.compareTo(b.port));
  return list;
}

/// Extracts valid localhost/loopback port numbers from agent messages/tool outputs.
Set<int> extractLocalhostPortsFromText(String text) {
  final found = <int>{};
  for (final match in _localUrlPattern.allMatches(text)) {
    final raw = match.group(1);
    if (raw == null) continue;
    final port = int.tryParse(raw);
    if (port != null && port >= 1 && port <= 65535) {
      found.add(port);
    }
  }
  return found;
}

String _normalizeDir(String dir) {
  var value = dir.trim();
  while (value.length > 1 && value.endsWith('/')) {
    value = value.substring(0, value.length - 1);
  }
  return value;
}

/// True when [port]'s working directory belongs to [projectDirectory].
bool portMatchesProject(ListeningPort port, String? projectDirectory) {
  if (port.cwd == null || projectDirectory == null) return false;
  final cwd = _normalizeDir(port.cwd!);
  final proj = _normalizeDir(projectDirectory);
  if (cwd.isEmpty || proj.isEmpty) return false;
  if (cwd == proj) return true;
  if (cwd.startsWith('$proj/')) return true;
  return false;
}

/// Formats preview URL + captured console/page errors for "Gửi cho agent",
/// truncated to [maxLength] characters.
String formatPreviewErrorsForAgent({
  required String url,
  required List<String> logs,
  int maxLength = 4000,
}) {
  final buffer = StringBuffer('Lỗi khi xem preview tại $url:\n');
  for (final line in logs) {
    buffer.writeln('- $line');
  }
  final text = buffer.toString().trimRight();
  if (text.length <= maxLength) return text;
  return '${text.substring(0, maxLength - 1)}…';
}
