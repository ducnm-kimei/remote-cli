import 'dart:async';

import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:webview_flutter/webview_flutter.dart';

import '../../core/agents/ios_browser.dart';
import '../../core/preview/port_parser.dart';
import '../../core/preview/port_preview_manager.dart';
import '../servers/server_repository.dart';

const _maxCapturedLogs = 200;

const _consoleHookJs = r'''
(function() {
  if (window.__rcPreviewHooked) return;
  window.__rcPreviewHooked = true;
  function send(level, args) {
    try {
      var parts = Array.prototype.slice.call(args).map(function(a) {
        if (a instanceof Error) return a.stack || a.message || String(a);
        if (typeof a === 'object' && a !== null) {
          try { return JSON.stringify(a); } catch (_) { return String(a); }
        }
        return String(a);
      });
      if (window.rcPreviewLog && window.rcPreviewLog.postMessage) {
        window.rcPreviewLog.postMessage('[' + level + '] ' + parts.join(' '));
      }
    } catch (_) {}
  }
  var origErr = console.error;
  console.error = function() { send('error', arguments); return origErr.apply(console, arguments); };
  var origWarn = console.warn;
  console.warn = function() { send('warn', arguments); return origWarn.apply(console, arguments); };
  window.addEventListener('error', function(e) {
    send('onerror', [e.message || 'Script error', (e.filename || '') + ':' + (e.lineno || 0)]);
  });
  window.addEventListener('unhandledrejection', function(e) {
    send('unhandledrejection', [e.reason]);
  });
})();
''';

class PortPreviewScreen extends ConsumerStatefulWidget {
  const PortPreviewScreen({
    super.key,
    required this.serverId,
    required this.remotePort,
    this.sessionId,
    this.createWebView = true,
  });

  final String serverId;
  final int remotePort;
  final String? sessionId;
  final bool createWebView;

  @override
  ConsumerState<PortPreviewScreen> createState() => _PortPreviewScreenState();
}

class _PortPreviewScreenState extends ConsumerState<PortPreviewScreen> {
  WebViewController? _webView;
  final _logs = <String>[];
  String? _currentUrl;
  String? _error;
  bool _loading = true;
  int _lastReloadToken = -1;
  late final PortPreviewManager _manager;

  @override
  void initState() {
    super.initState();
    _manager = ref.read(portPreviewProvider(widget.serverId).notifier);
    if (widget.createWebView) {
      _webView = WebViewController()
        ..setJavaScriptMode(JavaScriptMode.unrestricted)
        ..addJavaScriptChannel(
          'rcPreviewLog',
          onMessageReceived: (message) {
            if (!mounted) return;
            setState(() {
              _logs.add(message.message);
              if (_logs.length > _maxCapturedLogs) {
                _logs.removeRange(0, _logs.length - _maxCapturedLogs);
              }
            });
          },
        )
        ..setNavigationDelegate(
          NavigationDelegate(
            onPageStarted: (url) {
              if (mounted) {
                setState(() {
                  _loading = true;
                  _currentUrl = url;
                });
              }
            },
            onPageFinished: (url) {
              if (mounted) {
                setState(() {
                  _loading = false;
                  _currentUrl = url;
                });
              }
              unawaited(_webView?.runJavaScript(_consoleHookJs));
            },
            onWebResourceError: (err) {
              if (mounted) {
                setState(() {
                  _logs.add('[resource] ${err.description}');
                  if (_logs.length > _maxCapturedLogs) {
                    _logs.removeRange(0, _logs.length - _maxCapturedLogs);
                  }
                });
              }
            },
          ),
        );
    }
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) unawaited(_ensureTunnel());
    });
  }

  Future<void> _ensureTunnel() async {
    try {
      final tunnel = await _manager.openTunnel(widget.remotePort);
      if (!mounted) return;
      _lastReloadToken = tunnel.reloadToken;
      setState(() {
        _error = null;
        _currentUrl = tunnel.localUri.toString();
      });
      await _webView?.loadRequest(tunnel.localUri);
    } catch (error) {
      if (mounted) {
        setState(() {
          _loading = false;
          _error = error.toString().replaceFirst('Bad state: ', '');
        });
      }
    }
  }

  void _sendLogsToAgent() {
    final sessionId = widget.sessionId;
    if (sessionId == null || sessionId.isEmpty) return;
    final tunnel = ref
        .read(portPreviewProvider(widget.serverId))
        .tunnels[widget.remotePort];
    final url =
        _currentUrl ??
        tunnel?.localUri.toString() ??
        'http://127.0.0.1:${widget.remotePort}';
    final text = formatPreviewErrorsForAgent(url: url, logs: _logs);
    ref
        .read(pendingPreviewFeedbackProvider.notifier)
        .setFeedback(widget.serverId, sessionId, text);
    if (mounted) Navigator.of(context).pop();
  }

  void _showLogsSheet() {
    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      builder: (sheetContext) => SafeArea(
        child: DraggableScrollableSheet(
          expand: false,
          initialChildSize: 0.55,
          minChildSize: 0.3,
          maxChildSize: 0.9,
          builder: (_, controller) => Column(
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 12, 8, 8),
                child: Row(
                  children: [
                    Text(
                      'Lỗi console (${_logs.length})',
                      style: Theme.of(context).textTheme.titleMedium,
                    ),
                    const Spacer(),
                    if (widget.sessionId != null && _logs.isNotEmpty)
                      FilledButton.icon(
                        key: const ValueKey('preview-send-to-agent'),
                        onPressed: () {
                          Navigator.pop(sheetContext);
                          _sendLogsToAgent();
                        },
                        icon: const Icon(Icons.send, size: 16),
                        label: const Text('Gửi cho agent'),
                      ),
                    IconButton(
                      tooltip: 'Xoá log',
                      onPressed: () {
                        setState(() => _logs.clear());
                        Navigator.pop(sheetContext);
                      },
                      icon: const Icon(Icons.delete_outline),
                    ),
                  ],
                ),
              ),
              const Divider(height: 1),
              Expanded(
                child: _logs.isEmpty
                    ? const Center(
                        child: Text('Chưa ghi nhận lỗi console nào.'),
                      )
                    : ListView.separated(
                        controller: controller,
                        padding: const EdgeInsets.all(12),
                        itemCount: _logs.length,
                        separatorBuilder: (_, _) => const Divider(height: 12),
                        itemBuilder: (_, index) => SelectableText(
                          _logs[index],
                          style: const TextStyle(
                            fontFamily: 'Menlo',
                            fontSize: 12,
                          ),
                        ),
                      ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final tunnel = ref.watch(
      portPreviewProvider(widget.serverId)
          .select((s) => s.tunnels[widget.remotePort]),
    );
    final profile = ref
        .watch(serverRepositoryProvider)
        .asData
        ?.value
        .where((p) => p.id == widget.serverId)
        .firstOrNull;
    final serverName = profile?.name ?? widget.serverId;

    // Auto-reload WebView when tunnel is rebuilt after SSH reconnect.
    if (tunnel != null &&
        tunnel.status == PreviewTunnelStatus.active &&
        _lastReloadToken >= 0 &&
        tunnel.reloadToken != _lastReloadToken) {
      _lastReloadToken = tunnel.reloadToken;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) unawaited(_webView?.loadRequest(tunnel.localUri));
      });
    }

    final titleText = tunnel != null && !tunnel.samePort
        ? '$serverName:${widget.remotePort} (:${tunnel.localPort})'
        : '$serverName:${widget.remotePort}';

    return Scaffold(
      appBar: AppBar(
        title: Text(titleText, overflow: TextOverflow.ellipsis),
        actions: [
          IconButton(
            tooltip: 'Quay lại',
            onPressed: () async {
              if (await _webView?.canGoBack() == true) {
                await _webView?.goBack();
              }
            },
            icon: const Icon(Icons.arrow_back_ios_new, size: 18),
          ),
          IconButton(
            tooltip: 'Tiến tới',
            onPressed: () async {
              if (await _webView?.canGoForward() == true) {
                await _webView?.goForward();
              }
            },
            icon: const Icon(Icons.arrow_forward_ios, size: 18),
          ),
          IconButton(
            tooltip: 'Tải lại',
            onPressed: () => unawaited(_webView?.reload()),
            icon: const Icon(Icons.refresh),
          ),
          TextButton(
            key: const ValueKey('preview-errors-button'),
            onPressed: _showLogsSheet,
            child: Text('Lỗi (${_logs.length})'),
          ),
          PopupMenuButton<String>(
            tooltip: 'Tùy chọn preview',
            onSelected: (action) async {
              if (action == 'copy' && tunnel != null) {
                await Clipboard.setData(
                  ClipboardData(text: tunnel.localUri.toString()),
                );
                if (context.mounted) {
                  ScaffoldMessenger.of(context).showSnackBar(
                    SnackBar(content: Text('Đã sao chép ${tunnel.localUri}')),
                  );
                }
              } else if (action == 'safari' && tunnel != null) {
                try {
                  IosBrowser.open(tunnel.localUri);
                } catch (_) {
                  await Clipboard.setData(
                    ClipboardData(text: tunnel.localUri.toString()),
                  );
                }
              } else if (action == 'close') {
                await _manager.closeTunnel(widget.remotePort);
                if (context.mounted) Navigator.of(context).pop();
              }
            },
            itemBuilder: (_) => const [
              PopupMenuItem(value: 'copy', child: Text('Copy URL')),
              PopupMenuItem(value: 'safari', child: Text('Mở bằng Safari')),
              PopupMenuItem(value: 'close', child: Text('Đóng tunnel')),
            ],
          ),
        ],
      ),
      body: Column(
        children: [
          if (tunnel?.status == PreviewTunnelStatus.disconnected)
            Container(
              width: double.infinity,
              color: Colors.orange.withValues(alpha: 0.15),
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
              child: const Text(
                'Mất kết nối SSH — sẽ tự dựng lại tunnel và tải lại trang khi nối lại.',
              ),
            ),
          if (_loading && _error == null) const LinearProgressIndicator(),
          Expanded(
            child: _error != null
                ? Center(
                    child: Padding(
                      padding: const EdgeInsets.all(24),
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Text(_error!, textAlign: TextAlign.center),
                          const SizedBox(height: 12),
                          FilledButton(
                            onPressed: () => unawaited(_ensureTunnel()),
                            child: const Text('Thử lại'),
                          ),
                        ],
                      ),
                    ),
                  )
                : _webView != null
                ? WebViewWidget(controller: _webView!)
                : const Center(child: CupertinoActivityIndicator()),
          ),
        ],
      ),
    );
  }
}
