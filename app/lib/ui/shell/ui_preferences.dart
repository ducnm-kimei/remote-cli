import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/storage/secure_store.dart';

final backgroundHintDismissedProvider =
    AsyncNotifierProvider<BackgroundHintDismissed, bool>(
      BackgroundHintDismissed.new,
    );

class BackgroundHintDismissed extends AsyncNotifier<bool> {
  static const storageKey = 'ui.background_hint_dismissed.v1';

  @override
  Future<bool> build() async =>
      await ref.read(secureStoreProvider).read(storageKey) == 'true';

  Future<void> dismiss() async {
    await ref.read(secureStoreProvider).write(storageKey, 'true');
    if (ref.mounted) state = const AsyncData(true);
  }
}
