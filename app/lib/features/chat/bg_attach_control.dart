import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';

import '../../core/bridge/models.dart';

bool shouldOfferBgAttach({
  required bool supported,
  required String? liveKind,
  required bool terminalSynced,
  required bool? injectable,
}) => supported && liveKind == 'bg' && terminalSynced && injectable != true;

class BgAttachControl extends StatefulWidget {
  const BgAttachControl({
    super.key,
    required this.attach,
    this.background = true,
  });

  final Future<Map<String, dynamic>> Function() attach;
  final bool background;

  @override
  State<BgAttachControl> createState() => _BgAttachControlState();
}

class _BgAttachControlState extends State<BgAttachControl> {
  bool _busy = false;
  bool _attached = false;

  Future<void> _run() async {
    setState(() => _busy = true);
    final confirmed = await showCupertinoDialog<bool>(
      context: context,
      builder: (context) => CupertinoAlertDialog(
        title: const Text('Gắn điều khiển?'),
        content: Text(
          widget.background
              ? 'App sẽ mở thêm một tiến trình để điều khiển phiên nền này.'
              : 'Cho phép app điều khiển phiên đang chọn.',
        ),
        actions: [
          CupertinoDialogAction(
            onPressed: () => Navigator.of(context).pop(false),
            child: const Text('Huỷ'),
          ),
          CupertinoDialogAction(
            isDefaultAction: true,
            onPressed: () => Navigator.of(context).pop(true),
            child: const Text('Gắn'),
          ),
        ],
      ),
    );
    if (!mounted) return;
    if (confirmed != true) {
      setState(() => _busy = false);
      return;
    }
    try {
      final result = await widget.attach();
      if (result['attached'] != true) {
        throw StateError('Server chưa xác nhận quyền điều khiển.');
      }
      if (!mounted) return;
      setState(() {
        _busy = false;
        _attached = widget.background;
      });
      ScaffoldMessenger.of(context)
        ..hideCurrentSnackBar()
        ..showSnackBar(
          const SnackBar(content: Text('Đã gắn điều khiển phiên.')),
        );
    } catch (error) {
      if (!mounted) return;
      setState(() => _busy = false);
      ScaffoldMessenger.of(context)
        ..hideCurrentSnackBar()
        ..showSnackBar(
          SnackBar(
            content: Text(switch (error) {
              RcBridgeException(code: 'terminal_busy' || 'session_active') =>
                'Phiên này đang do terminal điều khiển.',
              RcBridgeException(code: 'terminal_owner_unknown') => 'Có Codex chạy cùng thư mục. Chưa xác minh được terminal đang giữ phiên nào.',
              RcBridgeException(code: 'session_busy') =>
                'Phiên đang chạy. Hãy chờ lượt kết thúc.',
              _ => 'Không gắn được điều khiển. Hãy thử lại.',
            }),
          ),
        );
    }
  }

  @override
  Widget build(BuildContext context) {
    final label = _attached
        ? 'Đã gắn'
        : _busy
        ? 'Đang gắn…'
        : 'Gắn điều khiển';
    return CupertinoButton(
      key: _attached
          ? const ValueKey('bg-attached-label')
          : const ValueKey('bg-attach-button'),
      padding: const EdgeInsets.symmetric(horizontal: 3),
      minimumSize: const Size(44, 44),
      onPressed: _busy || _attached ? null : _run,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
        decoration: BoxDecoration(
          color: CupertinoColors.activeBlue.withValues(alpha: .12),
          borderRadius: BorderRadius.circular(14),
        ),
        child: Text(label, style: const TextStyle(fontSize: 13)),
      ),
    );
  }
}
