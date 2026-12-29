import 'dart:async';

import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../core/agents/ios_browser.dart';
import '../../core/preview/port_parser.dart';
import '../../core/preview/port_preview_manager.dart';
import '../servers/server_repository.dart';

class PortsScreen extends ConsumerStatefulWidget {
  const PortsScreen({super.key, required this.serverId, this.sessionId});

  final String serverId;
  final String? sessionId;

  @override
  ConsumerState<PortsScreen> createState() => _PortsScreenState();
}

class _PortsScreenState extends ConsumerState<PortsScreen> {
  final _manualPort = TextEditingController();
  String? _error;
  bool _opening = false;
  late final PortPreviewManager _manager;

  @override
  void initState() {
    super.initState();
    _manager = ref.read(portPreviewProvider(widget.serverId).notifier);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _manager.addWatcher();
    });
  }

  @override
  void dispose() {
    _manager.removeWatcher();
    _manualPort.dispose();
    super.dispose();
  }

  Future<void> _openPort(
    int port, {
    String? bindAddress,
    String? process,
    String? cwd,
    bool openWebView = true,
  }) async {
    if (_opening) return;
    setState(() {
      _opening = true;
      _error = null;
    });
    try {
      await _manager.openTunnel(
        port,
        bindAddress: bindAddress,
        process: process,
        cwd: cwd,
      );
      if (!mounted) return;
      if (openWebView) {
        final query = widget.sessionId == null
            ? ''
            : '?sessionId=${Uri.encodeQueryComponent(widget.sessionId!)}';
        context.push(
          '/servers/${Uri.encodeComponent(widget.serverId)}/ports/$port$query',
        );
      }
    } catch (error) {
      if (mounted) {
        setState(
          () => _error = error.toString().replaceFirst('Bad state: ', ''),
        );
      }
    } finally {
      if (mounted) setState(() => _opening = false);
    }
  }

  Future<void> _openInSafari(PreviewTunnel tunnel) async {
    try {
      IosBrowser.open(tunnel.localUri);
    } catch (_) {
      await Clipboard.setData(ClipboardData(text: tunnel.localUri.toString()));
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text(
            'Đã sao chép URL preview (thiết bị không hỗ trợ mở Safari).',
          ),
        ),
      );
    }
  }

  Future<void> _copyUrl(PreviewTunnel tunnel) async {
    await Clipboard.setData(ClipboardData(text: tunnel.localUri.toString()));
    if (!mounted) return;
    ScaffoldMessenger.of(
      context,
    ).showSnackBar(SnackBar(content: Text('Đã sao chép ${tunnel.localUri}')));
  }

  void _openManual() {
    final port = int.tryParse(_manualPort.text.trim());
    if (port == null || port < 1 || port > 65535) {
      setState(() => _error = 'Số cổng phải nằm trong khoảng 1–65535.');
      return;
    }
    _manualPort.clear();
    unawaited(_openPort(port));
  }

  String _projectLabel(String? cwd) {
    if (cwd == null || cwd.isEmpty) return '';
    final cleaned = cwd.endsWith('/') && cwd.length > 1
        ? cwd.substring(0, cwd.length - 1)
        : cwd;
    final slash = cleaned.lastIndexOf('/');
    return slash >= 0 ? cleaned.substring(slash + 1) : cleaned;
  }

  String _tunnelStatusLabel(PreviewTunnel? tunnel) {
    if (tunnel == null) return 'Chưa mở tunnel';
    return switch (tunnel.status) {
      PreviewTunnelStatus.active =>
        tunnel.samePort
            ? 'Đang mở (127.0.0.1:${tunnel.localPort})'
            : 'Đang mở (local :${tunnel.localPort})',
      PreviewTunnelStatus.disconnected => 'Mất kết nối',
      PreviewTunnelStatus.error => tunnel.error ?? 'Lỗi tunnel',
    };
  }

  @override
  Widget build(BuildContext context) {
    final preview = ref.watch(portPreviewProvider(widget.serverId));
    final profile = ref
        .watch(serverRepositoryProvider)
        .asData
        ?.value
        .where((p) => p.id == widget.serverId)
        .firstOrNull;

    final allPorts = <int>{
      ...preview.ports.map((p) => p.port),
      ...preview.tunnels.keys,
    }.toList()..sort();
    final portMap = <int, ListeningPort>{
      for (final p in preview.ports) p.port: p,
    };

    return Scaffold(
      appBar: AppBar(
        title: Text('Cổng · ${profile?.name ?? widget.serverId}'),
        actions: [
          IconButton(
            key: const ValueKey('ports-refresh'),
            tooltip: 'Quét lại cổng',
            onPressed: preview.scanning
                ? null
                : () => unawaited(_manager.scanPorts()),
            icon: preview.scanning
                ? const SizedBox(
                    width: 18,
                    height: 18,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  )
                : const Icon(Icons.refresh),
          ),
        ],
      ),
      body: ListView(
        padding: const EdgeInsets.all(16),
        children: [
          Row(
            children: [
              Expanded(
                child: TextField(
                  key: const ValueKey('manual-port-input'),
                  controller: _manualPort,
                  keyboardType: TextInputType.number,
                  decoration: const InputDecoration(
                    labelText: 'Mở cổng thủ công (1–65535)',
                    hintText: 'Ví dụ: 5173, 3000, 8080',
                    border: OutlineInputBorder(),
                    isDense: true,
                  ),
                  onSubmitted: (_) => _openManual(),
                ),
              ),
              const SizedBox(width: 8),
              FilledButton(
                key: const ValueKey('manual-port-open'),
                onPressed: _opening ? null : _openManual,
                child: const Text('Mở'),
              ),
            ],
          ),
          if (_error != null || preview.lastError != null) ...[
            const SizedBox(height: 12),
            Text(
              _error ?? preview.lastError!,
              style: TextStyle(color: Theme.of(context).colorScheme.error),
            ),
          ],
          const SizedBox(height: 16),
          if (allPorts.isEmpty)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 32),
              child: Center(
                child: Text(
                  preview.scanning
                      ? 'Đang quét các cổng đang nghe trên máy chủ…'
                      : 'Chưa phát hiện dev server nào đang nghe. Bạn có thể nhập số cổng thủ công ở trên.',
                  textAlign: TextAlign.center,
                ),
              ),
            )
          else
            for (final port in allPorts) ...[
              _PortTile(
                port: port,
                discovered: portMap[port],
                tunnel: preview.tunnels[port],
                projectName: _projectLabel(
                  portMap[port]?.cwd ?? preview.tunnels[port]?.cwd,
                ),
                statusLabel: _tunnelStatusLabel(preview.tunnels[port]),
                busy: _opening,
                onOpen: () => _openPort(
                  port,
                  bindAddress: portMap[port]?.bindAddress,
                  process: portMap[port]?.process,
                  cwd: portMap[port]?.cwd,
                ),
                onSafari: preview.tunnels[port] == null
                    ? null
                    : () => _openInSafari(preview.tunnels[port]!),
                onCopy: preview.tunnels[port] == null
                    ? null
                    : () => _copyUrl(preview.tunnels[port]!),
                onClose: preview.tunnels[port] == null
                    ? null
                    : () => unawaited(_manager.closeTunnel(port)),
              ),
              const SizedBox(height: 8),
            ],
        ],
      ),
    );
  }
}

class _PortTile extends StatelessWidget {
  const _PortTile({
    required this.port,
    required this.discovered,
    required this.tunnel,
    required this.projectName,
    required this.statusLabel,
    required this.busy,
    required this.onOpen,
    required this.onSafari,
    required this.onCopy,
    required this.onClose,
  });

  final int port;
  final ListeningPort? discovered;
  final PreviewTunnel? tunnel;
  final String projectName;
  final String statusLabel;
  final bool busy;
  final VoidCallback onOpen;
  final VoidCallback? onSafari;
  final VoidCallback? onCopy;
  final VoidCallback? onClose;

  @override
  Widget build(BuildContext context) {
    final process = discovered?.process ?? tunnel?.process;
    final subtitleParts = <String>[
      if (process != null && process.isNotEmpty) process,
      if (projectName.isNotEmpty) projectName,
      statusLabel,
    ];
    return Card(
      key: ValueKey('port-row-$port'),
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Text(
                  ':$port',
                  style: Theme.of(context).textTheme.titleMedium
                      ?.copyWith(fontWeight: FontWeight.w700),
                ),
                const Spacer(),
                FilledButton.tonal(
                  key: ValueKey('port-open-$port'),
                  onPressed: busy ? null : onOpen,
                  child: const Text('Mở'),
                ),
              ],
            ),
            if (subtitleParts.isNotEmpty) ...[
              const SizedBox(height: 4),
              Text(
                subtitleParts.join(' · '),
                style: Theme.of(context).textTheme.bodySmall,
              ),
            ],
            if (tunnel != null) ...[
              const SizedBox(height: 8),
              Wrap(
                spacing: 8,
                runSpacing: 4,
                children: [
                  OutlinedButton.icon(
                    onPressed: onSafari,
                    icon: const Icon(CupertinoIcons.compass, size: 16),
                    label: const Text('Mở bằng Safari'),
                  ),
                  OutlinedButton.icon(
                    onPressed: onCopy,
                    icon: const Icon(Icons.copy, size: 16),
                    label: const Text('Copy URL'),
                  ),
                  TextButton.icon(
                    onPressed: onClose,
                    icon: const Icon(Icons.close, size: 16),
                    label: const Text('Đóng tunnel'),
                  ),
                ],
              ),
            ],
          ],
        ),
      ),
    );
  }
}
