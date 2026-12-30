import 'dart:async';
import 'dart:convert';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../storage/secure_store.dart';
import 'ssh_path.dart';

const _reasons = {
  'silent_30s',
  'probe_ok',
  'socket_closed',
  'network_changed',
  'old_recovered',
  'replacement_ready',
  'replacement_timeout',
  'manual_retry',
  'app_resumed',
  'server_reconnect',
  'transport_lost',
  'http_path_failed',
  'opencode_lost',
  'opencode_back',
  'bridge_lost',
  'bridge_back',
  'stream_closed',
  'stream_stalled',
};

class AppForeground extends Notifier<bool> {
  @override
  bool build() => true;
  void set(bool value) => state = value;
}

final appForegroundProvider = NotifierProvider<AppForeground, bool>(
  AppForeground.new,
);

final reconnectHistoryProvider =
    NotifierProvider.family<ReconnectHistory, List<SshPathEvent>, String>(
      ReconnectHistory.new,
    );

class ReconnectHistory extends Notifier<List<SshPathEvent>> {
  ReconnectHistory(this.serverId);
  final String serverId;
  late Future<void> _restored;
  Future<void> _writing = Future.value();
  String get _key => 'rc.connection.history.$serverId';

  @override
  List<SshPathEvent> build() {
    _restored = _restore();
    return const [];
  }

  List<SshPathEvent> _bounded(Iterable<SshPathEvent> events) {
    final sorted = events.toList()..sort((a, b) => a.at.compareTo(b.at));
    return List.unmodifiable(
      sorted.length > 100 ? sorted.sublist(sorted.length - 100) : sorted,
    );
  }

  Future<void> _restore() async {
    try {
      final raw = await ref.read(secureStoreProvider).read(_key);
      if (!ref.mounted || raw == null) return;
      final rows = jsonDecode(raw) as List;
      final restored = <SshPathEvent>[];
      for (final row in rows) {
        if (row is! Map || !_reasons.contains(row['reason'])) continue;
        final path = SshPathKind.values
            .where((path) => path.name == row['path'])
            .firstOrNull;
        final at = DateTime.tryParse('${row['at']}');
        if (path != null && at != null) {
          restored.add(
            SshPathEvent(
              path,
              row['reason'] as String,
              at,
              inForeground: row['foreground'] is bool
                  ? row['foreground'] as bool
                  : null,
              backgroundMilliseconds:
                  row['backgroundMs'] is int &&
                      (row['backgroundMs'] as int) >= 0
                  ? row['backgroundMs'] as int
                  : null,
              trigger: _reasons.contains(row['trigger'])
                  ? row['trigger'] as String
                  : null,
            ),
          );
        }
      }
      state = _bounded([...restored, ...state]);
    } catch (_) {
      // Diagnostic storage cannot block transport recovery.
    }
  }

  void record(SshPathEvent event) {
    if (!_reasons.contains(event.reason)) return;
    event = SshPathEvent(
      event.path,
      event.reason,
      event.at,
      inForeground: event.inForeground ?? ref.read(appForegroundProvider),
      backgroundMilliseconds: event.backgroundMilliseconds?.clamp(0, 1 << 53),
      trigger: _reasons.contains(event.trigger) ? event.trigger : null,
    );
    state = _bounded([...state, event]);
    _writing = _writing
        .then((_) async {
          await _restored;
          if (!ref.mounted) return;
          await ref
              .read(secureStoreProvider)
              .write(
                _key,
                jsonEncode([
                  for (final row in state)
                    {
                      'path': row.path.name,
                      'reason': row.reason,
                      'at': row.at.toUtc().toIso8601String(),
                      if (row.inForeground != null)
                        'foreground': row.inForeground,
                      if (row.backgroundMilliseconds != null)
                        'backgroundMs': row.backgroundMilliseconds,
                      if (row.trigger != null) 'trigger': row.trigger,
                    },
                ]),
              );
        })
        .catchError((Object _) {});
  }

  Future<void> get saved => _writing;
}
