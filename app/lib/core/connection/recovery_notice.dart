import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'connection_manager.dart';

class ResumeGrace extends Notifier<DateTime?> {
  @override
  DateTime? build() => null;

  void start() {
    state = DateTime.now().add(const Duration(seconds: 10));
  }

  void expire(DateTime deadline) {
    if (state == deadline) state = null;
  }
}

final resumeGraceProvider = NotifierProvider<ResumeGrace, DateTime?>(
  ResumeGrace.new,
);

// Retain the resume deadline across navigation, but schedule its UI refresh
// only while a connection screen is listening. Settings needs no grace timer.
final _resumeGraceActiveProvider = Provider.autoDispose<bool>((ref) {
  final deadline = ref.watch(resumeGraceProvider);
  if (deadline == null) return false;
  final remaining = deadline.difference(DateTime.now());
  if (remaining <= Duration.zero) return false;
  Timer? timer;
  void scheduleExpiry() {
    timer?.cancel();
    timer = Timer(
      deadline.difference(DateTime.now()),
      () => ref.read(resumeGraceProvider.notifier).expire(deadline),
    );
  }

  scheduleExpiry();
  ref.onCancel(() => timer?.cancel());
  ref.onResume(scheduleExpiry);
  ref.onDispose(() => timer?.cancel());
  return true;
});

final recoveryNoticeProvider = Provider.autoDispose.family<bool, String>((
  ref,
  serverId,
) {
  final connection = ref.watch(connectionManagerProvider)[serverId];
  // Authentication/configuration failures must never be hidden by resume.
  if (connection?.status == ConnectionStatus.failed ||
      connection?.status == ConnectionStatus.verifyingHostKey) {
    return false;
  }
  return ref.watch(_resumeGraceActiveProvider) ||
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
