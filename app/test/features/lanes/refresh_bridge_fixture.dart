import 'dart:async';

import 'package:remote_cli/core/bridge/rc_bridge_client.dart';

class DormantRefreshTimer implements Timer {
  @override
  bool get isActive => false;

  @override
  int get tick => 0;

  @override
  void cancel() {}
}

class RefreshBridgeClient extends RcBridgeClient {
  RefreshBridgeClient()
    : super(baseUrl: Uri.parse('http://127.0.0.1:1'), password: 'fixture');

  int scans = 0;
  Completer<void>? nextScan;

  @override
  Stream<BridgeEvent> get events => const Stream.empty();

  @override
  Future<void> scanSessions() async {
    scans++;
    final pending = nextScan;
    nextScan = null;
    await pending?.future;
  }
}
