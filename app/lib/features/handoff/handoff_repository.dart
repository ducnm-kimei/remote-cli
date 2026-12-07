import 'dart:convert';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/storage/secure_store.dart';
import 'handoff_policy.dart';
import 'handoff_service.dart';

class HandoffData {
  const HandoffData({
    this.settings = const HandoffSettings(),
    this.limits = const {},
    this.links = const [],
  });
  final HandoffSettings settings;
  final Map<String, int> limits;
  final List<LaneLink> links;
  // Existing list visibility treats outgoing links as completed transfers. Keep
  // an account handoff's source visible until delivery is durable; recovery and
  // chat explicitly opt into drafts. Legacy 011 links retain their old behavior.
  LaneLink? outgoing(String server, String id, {bool includePending = false}) =>
      links
          .where(
            (l) =>
                l.serverId == server &&
                l.oldId == id &&
                (includePending || !l.accountHandoff || l.accepted),
          )
          .firstOrNull;
  LaneLink? incoming(String server, String id) =>
      links.where((l) => l.serverId == server && l.newId == id).firstOrNull;
}

final handoffRepositoryProvider =
    AsyncNotifierProvider<HandoffRepository, HandoffData>(
      HandoffRepository.new,
      retry: (retryCount, error) => null,
    );

class HandoffRepository extends AsyncNotifier<HandoffData> {
  Future<void> _tail = Future.value();
  @override
  Future<HandoffData> build() async {
    final store = ref.read(secureStoreProvider);
    final values = await Future.wait([
      store.read('handoff_settings.v1'),
      store.read('provider_limits.v1'),
      store.read('lane_links.v1'),
    ]);
    return HandoffData(
      settings: values[0] == null
          ? const HandoffSettings()
          : HandoffSettings.fromJson(
              jsonDecode(values[0]!) as Map<String, dynamic>,
            ),
      limits: values[1] == null
          ? {}
          : (jsonDecode(values[1]!) as Map<String, dynamic>).map(
              (key, value) => MapEntry(key, (value as num).toInt()),
            ),
      links: values[2] == null
          ? []
          : (jsonDecode(values[2]!) as List)
                .map((v) => LaneLink.fromJson(v as Map<String, dynamic>))
                .toList(),
    );
  }

  Future<void> _update(
    String key,
    HandoffData Function(HandoffData) change,
    Object Function(HandoffData) encode,
  ) {
    final operation = _tail.then((_) async {
      final next = change(state.asData?.value ?? await future);
      await ref.read(secureStoreProvider).write(key, jsonEncode(encode(next)));
      if (ref.mounted) state = AsyncData(next);
    });
    _tail = operation.then<void>((_) {}, onError: (Object _, StackTrace _) {});
    return operation;
  }

  Future<void> settings(HandoffSettings value) => _update(
    'handoff_settings.v1',
    (d) => HandoffData(settings: value, limits: d.limits, links: d.links),
    (d) => d.settings.toJson(),
  );
  Future<void> limit(String provider, int? value) => _update(
    'provider_limits.v1',
    (d) => HandoffData(
      settings: d.settings,
      links: d.links,
      limits: {...d.limits}
        ..remove(provider)
        ..addAll({if (value != null && value > 0) provider: value}),
    ),
    (d) => d.limits,
  );
  Future<void> link(LaneLink value) => _update(
    'lane_links.v1',
    (d) => HandoffData(
      settings: d.settings,
      limits: d.limits,
      links: [
        ...d.links.where(
          (l) => l.serverId != value.serverId || l.oldId != value.oldId,
        ),
        value,
      ],
    ),
    (d) => d.links.map((l) => l.toJson()).toList(),
  );

  Future<void> discardUncreated(String serverId, String oldId) =>
      _update('lane_links.v1', (d) {
        final link = d.outgoing(serverId, oldId, includePending: true);
        if (link == null) return d;
        if (!link.accountHandoff ||
            link.newId.isNotEmpty ||
            link.createAttempted ||
            link.accepted) {
          throw StateError(
            'Kết quả tạo phiên chưa rõ hoặc đích đã tồn tại; cần đối chiếu trước khi đổi đích.',
          );
        }
        return HandoffData(
          settings: d.settings,
          limits: d.limits,
          links: d.links
              .where((l) => l.serverId != serverId || l.oldId != oldId)
              .toList(),
        );
      }, (d) => d.links.map((l) => l.toJson()).toList());
}
