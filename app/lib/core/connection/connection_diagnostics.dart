import 'dart:developer' as developer;

import 'package:flutter_riverpod/flutter_riverpod.dart';

export 'connection_timing.dart';

// Only controlled step/result identifiers and timings belong in this log.
// Never pass response bodies, URLs, commands, credentials or exception messages.
final connectionDiagnosticsProvider = Provider<void Function(String)>(
  (ref) =>
      (message) => developer.log(message, name: 'rc.connection'),
);
