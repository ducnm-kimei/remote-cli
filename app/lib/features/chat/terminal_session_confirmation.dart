import 'dart:async';

import 'package:flutter/cupertino.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../router.dart';

final terminalTakeoverConfirmationProvider =
    Provider<Future<bool> Function(String)>((ref) {
      return (_) async {
        final context = ref
            .read(routerProvider)
            .routerDelegate
            .navigatorKey
            .currentContext;
        if (context == null ||
            !context.mounted ||
            WidgetsBinding.instance.lifecycleState ==
                AppLifecycleState.paused) {
          return false;
        }
        return confirmTerminalTakeover(context);
      };
    });

Future<bool> confirmTerminalTakeover(BuildContext context) async {
  Timer? deadline;
  try {
    return await showCupertinoDialog<bool>(
          context: context,
          builder: (context) {
            deadline ??= Timer(const Duration(seconds: 20), () {
              if (context.mounted) Navigator.of(context).pop(false);
            });
            return CupertinoAlertDialog(
              title: const Text('Tiếp quản phiên đang mở ở terminal?'),
              content: const Text(
                'App sẽ tiếp tục phiên này. Terminal cũ có thể lệch trạng thái vì '
                'không nhận được các tin nhắn gửi từ app. Hãy tiếp tục chat trong app '
                'sau khi tiếp quản.',
              ),
              actions: [
                CupertinoDialogAction(
                  onPressed: () => Navigator.pop(context, false),
                  child: const Text('Huỷ'),
                ),
                CupertinoDialogAction(
                  isDestructiveAction: true,
                  onPressed: () => Navigator.pop(context, true),
                  child: const Text('Tiếp quản'),
                ),
              ],
            );
          },
        ) ==
        true;
  } finally {
    deadline?.cancel();
  }
}
