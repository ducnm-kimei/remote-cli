import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';

bool shouldOfferBgAttach({
  required bool supported,
  required String? liveKind,
  required bool terminalSynced,
  required bool? injectable,
}) => supported && liveKind == 'bg' && terminalSynced && injectable != true;

class BgAttachControl extends StatefulWidget {
  const BgAttachControl({super.key, required this.attach});

  final Future<Map<String, dynamic>> Function() attach;

  @override
  State<BgAttachControl> createState() => _BgAttachControlState();
}

class _BgAttachControlState extends State<BgAttachControl> {
  bool _busy = false;
  bool _attached = false;

  Future<void> _run() async {
    final confirmed = await showCupertinoDialog<bool>(
      context: context,
      builder: (context) => CupertinoAlertDialog(
        title: const Text('Gắn điều khiển?'),
        content: const Text(
          'Thao tác này dựng thêm một tiến trình attach trên server và tốn thêm '
          'khoảng 130 MB bộ nhớ. Tiếp tục?',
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
    if (confirmed != true || !mounted) return;
    setState(() => _busy = true);
    try {
      await widget.attach();
      if (!mounted) return;
      setState(() {
        _busy = false;
        _attached = true;
      });
      ScaffoldMessenger.of(context)
        ..hideCurrentSnackBar()
        ..showSnackBar(
          const SnackBar(content: Text('Đã gắn điều khiển phiên nền.')),
        );
    } catch (_) {
      if (!mounted) return;
      setState(() => _busy = false);
      ScaffoldMessenger.of(context)
        ..hideCurrentSnackBar()
        ..showSnackBar(
          const SnackBar(
            content: Text('Không gắn được điều khiển. Hãy thử lại.'),
          ),
        );
    }
  }

  @override
  Widget build(BuildContext context) {
    if (_attached) {
      return const Padding(
        key: ValueKey('bg-attached-label'),
        padding: EdgeInsets.symmetric(vertical: 8),
        child: Text('Đã gắn điều khiển'),
      );
    }
    return Align(
      alignment: Alignment.centerLeft,
      child: CupertinoButton(
        key: const ValueKey('bg-attach-button'),
        padding: EdgeInsets.zero,
        onPressed: _busy ? null : _run,
        child: Text(_busy ? 'Đang gắn…' : 'Gắn điều khiển'),
      ),
    );
  }
}
