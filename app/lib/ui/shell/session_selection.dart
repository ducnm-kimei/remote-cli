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

bool usesSplitLayout(BuildContext context) =>
    (MediaQuery.maybeSizeOf(context)?.width ?? 0) >= 768;

void openSession(BuildContext context, WidgetRef ref, SessionKey key) {
  if (usesSplitLayout(context)) {
    ref.read(selectedSessionProvider.notifier).select(key);
  } else {
    context.go(
      '/servers/${Uri.encodeComponent(key.serverId)}/lanes/${Uri.encodeComponent(key.sessionId)}',
    );
  }
}
