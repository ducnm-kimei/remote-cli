import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../settings/settings_controller.dart';
import 'progress_state.dart';

final progressPromptProvider = FutureProvider<String?>((ref) async {
  final settings = await ref.watch(settingsControllerProvider.future);
  return settings.agentStepProgress ? progressSystemPrompt : null;
});
