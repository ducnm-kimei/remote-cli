import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'ephemeral_session_registry.dart';

final ephemeralSessionRegistryProvider =
    Provider.family<EphemeralSessionRegistry, String>((ref, serverId) {
      final registry = EphemeralSessionRegistry(onChanged: ref.notifyListeners);
      ref.onDispose(registry.dispose);
      return registry;
    });
