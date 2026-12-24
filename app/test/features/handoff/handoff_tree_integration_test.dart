import 'dart:convert';
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cli/core/agents/agent_backend_id.dart';
import 'package:remote_cli/core/bridge/rc_bridge_client.dart';
import 'package:remote_cli/core/opencode/opencode_client.dart';
import 'package:remote_cli/core/storage/secure_store.dart';
import 'package:remote_cli/features/handoff/account_handoff_models.dart';
import 'package:remote_cli/features/handoff/handoff_controller.dart';
import 'package:remote_cli/features/handoff/handoff_service.dart';
import 'package:remote_cli/features/lanes/lane_state.dart';
import 'package:remote_cli/features/lanes/lanes_controller.dart';
import 'package:remote_cli/features/lanes/session_tree_guard.dart';

import '../../support/fake_lanes.dart';
import '../../support/fake_secure_store.dart';
import 'fake_account_handoff.dart';

class _TreeWire extends AccountHandoffWire {
  bool siblingOpen = false;
  final checks = <Map<String, dynamic>>[];

  @override
  Future<Object?> request(
    String method,
    String path, {
    Map<String, String> query = const {},
    Map<String, dynamic>? body,
    void Function(HttpHeaders)? onResponse,
  }) {
    if (path == '/session-links/check') {
      checks.add(body!);
      return Future.value({'blocked': siblingOpen, 'readyAt': null});
    }
    if (method == 'PATCH' && path == '/sessions/source') {
      archiveError = siblingOpen
          ? const RcBridgeException(
              'session_children_open',
              'Open sibling',
              status: 409,
            )
          : null;
    }
    return super.request(
      method,
      path,
      query: query,
      body: body,
      onResponse: onResponse,
    );
  }
}

class _TreeNative extends AccountHandoffNativeClient {
  _TreeNative(super.wire);

  @override
  Future<Object?> request(
    String method,
    String path, {
    Map<String, String> query = const {},
    Map<String, dynamic>? body,
    Duration? requestTimeout,
    Future<void>? cancelWhen,
    void Function(HttpHeaders)? onResponse,
  }) async {
    final id = Uri.decodeComponent(path.split('/')[2]);
    if (path.endsWith('/children')) {
      return rows
          .where((row) => row.parentId == id)
          .map((row) => row.toJson())
          .toList();
    }
    return rows.singleWhere((row) => row.id == id).toJson();
  }
}

void main() {
  for (final remote in [AgentBackendId.claude, AgentBackendId.antigravity]) {
    for (final nativeSource in [true, false]) {
      for (final direct in [false, true]) {
        for (final sibling in [false, true]) {
          final from = nativeSource ? AgentBackendId.opencode : remote;
          final to = nativeSource ? remote : AgentBackendId.opencode;
          test(
            '${from.name} → ${to.name}, direct=$direct sibling=$sibling uses one accepted target through both guards',
            () async {
              final wire = _TreeWire()..siblingOpen = sibling;
              wire.rows['source'] = AccountHandoffWire.sessionRow(
                'source',
                from.name,
                account: 'claude1',
              );
              final native = _TreeNative(wire);
              final shared = accountHandoffClient(wire, native);
              final sourceId = nativeSource
                  ? 'native-source'
                  : '${from.name}:source';
              final source = Lane(
                id: sourceId,
                backend: from,
                title: 'Source',
                directory: '/project',
                projectId: 'p',
                updatedAt: DateTime.utc(2026, 12, 7),
              );
              String? stored;
              final guard = SessionTreeGuard(
                read: () async => stored,
                write: (value) async {
                  stored = value;
                },
                now: () => DateTime.utc(2026, 12, 7),
              );
              final container = ProviderContainer(
                overrides: [
                  secureStoreProvider.overrideWithValue(FakeSecureStore()),
                  laneClientProvider('server').overrideWithValue(shared),
                  lanesControllerProvider('server').overrideWith(
                    () => FakeLanesController(
                      'server',
                      LaneState(lanes: {sourceId: source}),
                    ),
                  ),
                  sessionTreeGuardProvider('server').overrideWithValue(guard),
                ],
              );
              addTearDown(() async {
                container.dispose();
                shared.close();
                await wire.bus.close();
                await wire.close();
              });
              final ref = container.read(Provider((ref) => ref));
              guardSessionTransport(
                shared,
                (id, directory) =>
                    guardAutomaticArchive(ref, 'server', id, directory),
              );
              LaneLink? saved;
              Future<void> save(LaneLink link) async {
                saved = LaneLink.fromJson(
                  jsonDecode(jsonEncode(link.toJson())) as Map<String, dynamic>,
                );
                // Relationship fixtures are independent from handoff_links.
                if (link.newId.isNotEmpty && wire.edges.isEmpty) {
                  final opener = {
                    'backend': from.name,
                    'id': nativeSource ? sourceId : 'source',
                  };
                  if (direct) {
                    wire.edges.add({
                      'opener': opener,
                      'opened': {
                        'backend': to.name,
                        'id': nativeSource ? 'destination-1' : 'native-1',
                      },
                    });
                  }
                  if (sibling) {
                    wire.edges.add({
                      'opener': opener,
                      'opened': {
                        'backend': 'antigravity',
                        'id': 'other-sibling',
                      },
                    });
                  }
                }
              }

              final service = container.read(handoffServiceProvider);
              expect(service.canArchiveNativeSource, isNotNull);
              final link = await service.transfer(
                client: shared,
                bridge: wire,
                serverId: 'server',
                lane: OpencodeSession(
                  id: sourceId,
                  backend: from,
                  directory: '/project',
                ),
                target: HandoffTarget(
                  backend: to,
                  label: to.label,
                  account: to == AgentBackendId.claude ? 'claude2' : null,
                  model: to == AgentBackendId.opencode
                      ? accountHandoffModel
                      : null,
                ),
                reason: 'manual',
                saveLink: save,
              );
              expect(link.accepted, isTrue);
              expect(
                link.sourceArchive,
                sibling
                    ? SourceArchiveStatus.waiting
                    : SourceArchiveStatus.completed,
              );
              if (sibling) {
                expect(
                  wire.calls.where((call) => call == 'archive-native'),
                  isEmpty,
                );
                wire.siblingOpen = false;
                final retried = await service.resume(
                  client: shared,
                  bridge: wire,
                  link: saved!,
                  saveLink: save,
                );
                expect(retried.sourceArchive, SourceArchiveStatus.completed);
              }
              expect(native.creates + wire.creates, 1);
              expect(native.prompts + wire.promptPosts, 1);
              final expectedTarget = {
                'backend': to.name,
                'id': nativeSource ? 'destination-1' : 'native-1',
              };
              if (nativeSource) {
                // Preflight and decorator both refresh the ledger using the same
                // accepted link, even though it has not been saved in a provider.
                expect(wire.checks.length, greaterThanOrEqualTo(2));
                for (final check in wire.checks) {
                  expect(check['session'], {
                    'backend': 'opencode',
                    'id': sourceId,
                  });
                  expect(check['takeover'], direct ? expectedTarget : isNull);
                }
                expect(
                  wire.calls.where((call) => call == 'archive-native'),
                  hasLength(1),
                );
              } else {
                expect(
                  wire.bodies['/sessions/source'],
                  hasLength(sibling ? 2 : 1),
                );
                for (final body in wire.bodies['/sessions/source']!) {
                  expect(body, {
                    'archived': true,
                    'reason': 'handoff',
                    if (direct) 'takeover': expectedTarget,
                  });
                }
              }
              expect(
                wire.edges,
                hasLength((direct ? 1 : 0) + (sibling ? 1 : 0)),
              );
            },
          );
        }
      }
    }
  }
}
