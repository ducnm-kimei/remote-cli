import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'connection_manager.dart';

class ResumeGrace extends Notifier<bool> {
  Timer? _timer;
  @override
  bool build() {
    ref.onDispose(() => _timer?.cancel());
    return false;
  }

  void start() {
    _timer?.cancel();
    state = true;
    _timer = Timer(const Duration(seconds: 10), () => state = false);
  }
}

final resumeGraceProvider = NotifierProvider<ResumeGrace, bool>(
  ResumeGrace.new,
);

final recoveryNoticeProvider = Provider.family<bool, String>((ref, serverId) {
  final grace = ref.watch(resumeGraceProvider);
  final connection = ref.watch(connectionManagerProvider)[serverId];
  // Authentication/configuration failures must never be hidden by resume.
  if (connection?.status == ConnectionStatus.failed ||
      connection?.status == ConnectionStatus.verifyingHostKey) {
    return false;
  }
  return grace ||
      connection?.isBusy == true ||
      connection?.status == ConnectionStatus.reconnecting ||
      connection?.transportRecovering == true;
});

// Match only the known transient list/SSE errors, not arbitrary auth/config
// failures. The underlying error remains in state and reappears after grace.
bool hideRecoveryError(String? error, bool recovering) {
  if (!recovering || error == null) return false;
  final lower = error.toLowerCase();
  if ([
    'xác thực',
    'đăng nhập',
    'unauthorized',
    '401',
    '403',
    'cấu hình',
    'protocol',
    'python',
    'port_occupied',
    'upload',
    'start_failed',
  ].any(lower.contains)) {
    return false;
  }
  return [
    'luồng sự kiện',
    'không tải được danh sách',
    'chưa chuẩn bị được bridge qua ssh',
  ].any(lower.contains);
}
