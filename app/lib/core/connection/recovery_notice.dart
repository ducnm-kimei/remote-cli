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

final _retriedListErrors = RegExp(
  r'(OpenCode: luồng sự kiện bị gián đoạn\. Đang thử lại…'
  r'|rc-bridge: luồng sự kiện của CLI bị gián đoạn\. Đang thử lại…'
  r'|\S+ \([^)]*\): không tải được danh sách\. Hãy thử lại\.'
  r'|Không quét được danh sách\. Kéo xuống để thử lại\.'
  r'|rc-bridge hoặc opencode tải danh sách quá thời gian chờ\. Kéo xuống để thử lại\.'
  r'|Không tải được danh sách lane\. Kéo xuống để thử lại\.)',
);

/// What is left of a lane-list error once the connection failures the app
/// retries by itself are taken out; null when nothing needs reading.
String? readableListError(String error) {
  final rest = error.replaceAll(_retriedListErrors, '').trim();
  return rest.isEmpty ? null : rest;
}
