import 'dart:async';

import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../core/agents/multi_agent_client.dart';
import '../../core/bridge/bridge_session_client.dart';
import '../lanes/lanes_controller.dart';

/// Presence contains only the open session ID. Never fetch history for a heartbeat.
class SessionViewHeartbeat extends ConsumerStatefulWidget {
  const SessionViewHeartbeat({
    super.key,
    required this.serverId,
    required this.sessionId,
    required this.child,
  });

  final String serverId;
  final String sessionId;
  final Widget child;

  @override
  ConsumerState<SessionViewHeartbeat> createState() =>
      _SessionViewHeartbeatState();
}

class _SessionViewHeartbeatState extends ConsumerState<SessionViewHeartbeat>
    with WidgetsBindingObserver {
  Timer? _timer;
  GoRouteInformationProvider? _route;
  bool _active = false;
  bool _sending = false;
  BridgeSessionClient? _client;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final route = GoRouter.maybeOf(context)?.routeInformationProvider;
    if (!identical(route, _route)) {
      _route?.removeListener(_sync);
      _route = route;
      _route?.addListener(_sync);
    }
    _sync();
  }

  @override
  void didUpdateWidget(SessionViewHeartbeat oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.serverId != widget.serverId ||
        oldWidget.sessionId != widget.sessionId) {
      _timer?.cancel();
      _timer = null;
      _active = false;
    }
    _sync();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) => _sync();

  void _sync() {
    if (!mounted) return;
    final lifecycle = WidgetsBinding.instance.lifecycleState;
    final path = _route?.value.uri.path;
    final visible =
        path == null ||
        path == '/chat' ||
        path.startsWith('/chat/') ||
        RegExp(r'^/servers/[^/]+/lanes/').hasMatch(path);
    final active =
        _client != null &&
        (_client!.bridge.autoArchiveMinutes ?? 0) > 0 &&
        (lifecycle == null || lifecycle == AppLifecycleState.resumed) &&
        TickerMode.valuesOf(context).enabled &&
        visible;
    if (_active == active) return;
    _active = active;
    _timer?.cancel();
    _timer = null;
    if (active) {
      scheduleMicrotask(_send);
      _timer = Timer.periodic(const Duration(minutes: 2), (_) => _send());
    }
  }

  Future<void> _send() async {
    if (!mounted || !_active || _sending) return;
    final client = _client;
    if (client == null) return;
    _sending = true;
    try {
      await client.bridge.viewSession(client.local(widget.sessionId));
    } catch (_) {
      // Presence is best effort; reconnect/open and the next tick retry it.
    } finally {
      _sending = false;
    }
  }

  @override
  Widget build(BuildContext context) {
    final client = sessionClient(
      ref.watch(laneClientProvider(widget.serverId)),
      widget.sessionId,
    );
    final bridge = client is BridgeSessionClient ? client : null;
    if (!identical(bridge, _client)) {
      _timer?.cancel();
      _timer = null;
      _client = bridge;
      _active = false;
    }
    _sync();
    return widget.child;
  }

  @override
  void dispose() {
    _active = false;
    _timer?.cancel();
    _route?.removeListener(_sync);
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }
}
