import 'package:flutter/cupertino.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../features/lanes/session_preferences.dart';

final selectedSessionProvider = NotifierProvider<SessionSelection, SessionKey?>(
  SessionSelection.new,
);

class SessionSelection extends Notifier<SessionKey?> {
  @override
  SessionKey? build() => null;

  void select(SessionKey? key) => state = key;
}

final autoFocusSessionProvider =
    NotifierProvider<SessionFocusSelection, SessionKey?>(
      SessionFocusSelection.new,
    );

class SessionFocusSelection extends Notifier<SessionKey?> {
  @override
  SessionKey? build() => null;

  void request(SessionKey key) => state = key;
  void clear(SessionKey key) {
    if (state == key) state = null;
  }
}

bool usesSplitLayout(BuildContext context) =>
    (MediaQuery.maybeSizeOf(context)?.width ?? 0) >= 768;

void openSession(
  BuildContext context,
  WidgetRef ref,
  SessionKey key, {
  bool focusInput = false,
}) {
  if (usesSplitLayout(context)) {
    ref.read(selectedSessionProvider.notifier).select(key);
    if (focusInput) {
      ref.read(autoFocusSessionProvider.notifier).request(key);
    }
  } else {
    context.go(
      '/servers/${Uri.encodeComponent(key.serverId)}/lanes/${Uri.encodeComponent(key.sessionId)}'
      '${focusInput ? '?focus=1' : ''}',
    );
  }
}
