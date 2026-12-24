import 'package:flutter/cupertino.dart';

enum SessionAction { rename, pin, summarize, archive, forceClose, delete }

Future<SessionAction?> showSessionActions(
  BuildContext context, {
  required String title,
  required String detail,
  required bool pinned,
  required bool archived,
  bool canRename = true,
  bool canSummarize = true,
  bool canDelete = true,
  bool canArchive = true,
  bool canForceClose = false,
}) => showCupertinoModalPopup<SessionAction>(
  context: context,
  builder: (context) => CupertinoActionSheet(
    title: Text(title),
    message: Text(detail),
    actions: [
      for (final entry in <SessionAction, String>{
        if (canRename) SessionAction.rename: 'Đổi tên',
        SessionAction.pin: pinned ? 'Bỏ ghim' : 'Ghim lên đầu',
        if (canSummarize)
          SessionAction.summarize: 'Tóm tắt & tiếp tục ở session mới',
        if (canArchive)
          SessionAction.archive: archived ? 'Bỏ lưu trữ' : 'Lưu trữ',
        if (canForceClose) SessionAction.forceClose: 'Đóng phiên',
        if (canDelete) SessionAction.delete: 'Xoá session',
      }.entries)
        CupertinoActionSheetAction(
          isDestructiveAction:
              entry.key == SessionAction.delete ||
              entry.key == SessionAction.forceClose,
          onPressed: () => Navigator.pop(context, entry.key),
          child: Text(entry.value),
        ),
    ],
    cancelButton: CupertinoActionSheetAction(
      onPressed: () => Navigator.pop(context),
      child: const Text('Huỷ'),
    ),
  ),
);

Future<bool> confirmSessionDeletion(BuildContext context, int count) async =>
    await showCupertinoModalPopup<bool>(
      context: context,
      builder: (context) => CupertinoActionSheet(
        title: Text(
          count == 1 ? 'Xoá session này?' : 'Xoá $count session đã chọn?',
        ),
        message: const Text(
          'Lịch sử trò chuyện sẽ bị xoá khỏi máy chủ. Thao tác này không thể hoàn tác.',
        ),
        actions: [
          CupertinoActionSheetAction(
            isDestructiveAction: true,
            onPressed: () => Navigator.pop(context, true),
            child: Text(count == 1 ? 'Xoá session' : 'Xoá $count session'),
          ),
        ],
        cancelButton: CupertinoActionSheetAction(
          onPressed: () => Navigator.pop(context, false),
          child: const Text('Huỷ'),
        ),
      ),
    ) ==
    true;

Future<bool> confirmArchiveTree(
  BuildContext context, {
  required int total,
  required int running,
  required int waiting,
}) async =>
    await showCupertinoModalPopup<bool>(
      context: context,
      builder: (context) => CupertinoActionSheet(
        title: const Text('Lưu trữ cả cây phiên?'),
        message: Text(
          'Sẽ đóng $total phiên con ($running đang chạy, $waiting chờ bạn). '
          'Cha vẫn giữ lịch sử. Phiên con đang chạy có thể không đóng được '
          'nếu server chưa hỗ trợ.',
        ),
        actions: [
          CupertinoActionSheetAction(
            isDestructiveAction: true,
            onPressed: () => Navigator.pop(context, true),
            child: Text('Lưu trữ $total phiên con'),
          ),
        ],
        cancelButton: CupertinoActionSheetAction(
          onPressed: () => Navigator.pop(context, false),
          child: const Text('Huỷ'),
        ),
      ),
    ) ==
    true;

Future<bool> confirmForceArchive(BuildContext context) async =>
    await showCupertinoModalPopup<bool>(
      context: context,
      builder: (context) => CupertinoActionSheet(
        title: const Text('Đóng phiên?'),
        message: const Text(
          'Tiến trình của phiên sẽ bị dừng, việc đang chạy dở bị cắt. Lịch sử trò chuyện vẫn được giữ.',
        ),
        actions: [
          CupertinoActionSheetAction(
            isDestructiveAction: true,
            onPressed: () => Navigator.pop(context, true),
            child: const Text('Đóng phiên'),
          ),
        ],
        cancelButton: CupertinoActionSheetAction(
          onPressed: () => Navigator.pop(context, false),
          child: const Text('Huỷ'),
        ),
      ),
    ) ==
    true;

Future<String?> renameSessionDialog(BuildContext context, String title) async {
  final controller = TextEditingController(text: title);
  final result = await showCupertinoDialog<String>(
    context: context,
    builder: (context) => StatefulBuilder(
      builder: (context, setState) => CupertinoAlertDialog(
        title: const Text('Đổi tên session'),
        content: Padding(
          padding: const EdgeInsets.only(top: 12),
          child: CupertinoTextField(
            key: const ValueKey('session-title'),
            controller: controller,
            autofocus: true,
            placeholder: 'Tên session',
            onChanged: (_) => setState(() {}),
          ),
        ),
        actions: [
          CupertinoDialogAction(
            onPressed: () => Navigator.pop(context),
            child: const Text('Huỷ'),
          ),
          CupertinoDialogAction(
            isDefaultAction: true,
            onPressed: controller.text.trim().isEmpty
                ? null
                : () => Navigator.pop(context, controller.text.trim()),
            child: const Text('Lưu'),
          ),
        ],
      ),
    ),
  );
  // The dialog's reverse transition still uses the controller after it pops.
  await Future<void>.delayed(const Duration(milliseconds: 250));
  controller.dispose();
  return result;
}
