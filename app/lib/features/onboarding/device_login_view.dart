import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart' show Icons, SelectableText;
import 'package:flutter/services.dart';

import '../../core/opencode/onboarding_models.dart';
import '../../ui/theme/ios_theme.dart';
import '../../ui/widgets/widgets.dart';
import 'onboarding_logic.dart';

/// Device authorization UI; OAuth callbacks and cancellation stay in the screen.
class DeviceLoginView extends StatelessWidget {
  const DeviceLoginView({
    super.key,
    required this.providerId,
    required this.providerName,
    required this.authorization,
    required this.waiting,
    required this.completing,
    required this.onOpen,
    required this.onCancel,
    this.verificationForm,
    this.error,
  });

  final String providerId;
  final String providerName;
  final OAuthAuthorization authorization;
  final bool waiting;
  final bool completing;
  final VoidCallback onOpen;
  final VoidCallback onCancel;
  final Widget? verificationForm;
  final String? error;

  @override
  Widget build(BuildContext context) {
    final code = findDeviceCode(authorization.instructions);
    final copilot = providerId.contains('copilot');
    final uri = Uri.tryParse(authorization.url);
    final address = uri != null && uri.host.isNotEmpty
        ? '${uri.host}${uri.path == '/' ? '' : uri.path}'
        : 'trang xác nhận';
    return ListView(
      padding: const EdgeInsets.only(bottom: 24),
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(24, 16, 24, 0),
          child: Column(
            children: [
              Container(
                width: 64,
                height: 64,
                decoration: BoxDecoration(
                  color: copilot
                      ? const Color(0xFF24292F)
                      : const Color(0xFF10A37F),
                  borderRadius: BorderRadius.circular(15),
                ),
                child: Icon(
                  copilot ? Icons.code_rounded : Icons.person_outline_rounded,
                  size: 32,
                  color: CupertinoColors.white,
                ),
              ),
              const SizedBox(height: 16),
              Text(
                providerName,
                textAlign: TextAlign.center,
                style: const TextStyle(
                  fontSize: 28,
                  fontWeight: FontWeight.w700,
                ),
              ),
              const SizedBox(height: 8),
              Text(
                code == null
                    ? authorization.instructions
                    : 'Mở trang ${copilot ? 'GitHub' : 'xác nhận'}, đăng nhập và nhập mã dưới đây. App sẽ tự nhận khi xong.',
                textAlign: TextAlign.center,
                style: const TextStyle(fontSize: 16, height: 1.38),
              ),
            ],
          ),
        ),
        if (code != null)
          Container(
            margin: const EdgeInsets.fromLTRB(16, 28, 16, 0),
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 20),
            decoration: BoxDecoration(
              color: IosColors.resolve(IosColors.cell, context),
              borderRadius: BorderRadius.circular(14),
            ),
            child: Column(
              children: [
                Text(
                  'MÃ THIẾT BỊ',
                  style: TextStyle(
                    fontSize: 13,
                    letterSpacing: .3,
                    color: IosColors.resolve(IosColors.secondaryLabel, context),
                  ),
                ),
                const SizedBox(height: 8),
                FittedBox(
                  fit: BoxFit.scaleDown,
                  child: SelectableText(
                    code,
                    key: const ValueKey('oauth-device-code'),
                    style: const TextStyle(
                      fontFamily: 'Menlo',
                      fontSize: 36,
                      fontWeight: FontWeight.w600,
                      letterSpacing: 4,
                    ),
                  ),
                ),
                const SizedBox(height: 10),
                CupertinoButton(
                  color: IosColors.resolve(
                    IosColors.groupedBackground,
                    context,
                  ),
                  foregroundColor: IosColors.resolve(IosColors.accent, context),
                  borderRadius: BorderRadius.circular(10),
                  padding: const EdgeInsets.symmetric(
                    horizontal: 18,
                    vertical: 10,
                  ),
                  onPressed: () => Clipboard.setData(ClipboardData(text: code)),
                  child: const Text(
                    'Sao chép mã',
                    style: TextStyle(fontSize: 15, fontWeight: FontWeight.w600),
                  ),
                ),
              ],
            ),
          ),
        if (authorization.url.isNotEmpty)
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 16, 16, 0),
            child: PrimaryButton(
              onPressed: onOpen,
              child: Text(
                'Mở $address',
                textAlign: TextAlign.center,
                style: const TextStyle(
                  fontSize: 17,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ),
          ),
        if (verificationForm != null)
          Padding(padding: const EdgeInsets.all(16), child: verificationForm),
        GroupedSection(
          footer: const Text(
            'Mã có thời hạn; hãy xác nhận trước thời gian ghi trên trang đăng nhập. Token chỉ lưu trên server, app không giữ.',
          ),
          children: [
            _LoginStep(label: 'Đã lấy mã từ server', complete: true),
            _LoginStep(
              label: waiting
                  ? 'Đang chờ bạn xác nhận trên ${copilot ? 'GitHub' : providerName}…'
                  : error != null
                  ? 'Xác nhận chưa hoàn tất'
                  : completing
                  ? 'Đã nhận xác nhận đăng nhập'
                  : 'Chờ bạn hoàn tất xác nhận',
              active: waiting,
              complete: !waiting && error == null && completing,
            ),
            _LoginStep(
              label: 'Cập nhật danh sách model',
              active: completing,
              complete: false,
            ),
          ],
        ),
        if (error != null)
          Padding(
            padding: const EdgeInsets.fromLTRB(32, 12, 32, 0),
            child: Text(
              error!,
              style: TextStyle(
                color: IosColors.resolve(IosColors.destructive, context),
              ),
            ),
          ),
        if (authorization.method == 'auto')
          CupertinoButton(onPressed: onCancel, child: const Text('Huỷ')),
      ],
    );
  }
}

class _LoginStep extends StatelessWidget {
  const _LoginStep({
    required this.label,
    this.complete = false,
    this.active = false,
  });
  final String label;
  final bool complete;
  final bool active;

  @override
  Widget build(BuildContext context) {
    final color = IosColors.resolve(
      complete
          ? IosColors.success
          : active
          ? IosColors.accent
          : IosColors.secondaryLabel,
      context,
    );
    return GroupedRow(
      leading: active
          ? const CupertinoActivityIndicator(radius: 10)
          : Icon(
              complete
                  ? Icons.check_circle_outline_rounded
                  : Icons.circle_outlined,
              size: 20,
              color: color,
            ),
      title: Text(
        label,
        style: TextStyle(
          fontSize: 15,
          color: complete ? IosColors.resolve(IosColors.label, context) : color,
        ),
      ),
    );
  }
}
