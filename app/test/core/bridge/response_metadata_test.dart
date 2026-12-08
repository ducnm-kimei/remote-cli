import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cli/core/agents/agent_backend_id.dart';
import 'package:remote_cli/core/bridge/bridge_session_client.dart';
import 'package:remote_cli/core/bridge/rc_bridge_client.dart';
import 'package:remote_cli/core/opencode/models.dart';
import 'package:remote_cli/features/lanes/lane_reducer.dart';
import 'package:remote_cli/features/lanes/lane_state.dart';

void main() {
  final original = DateTime.utc(2026, 12, 8);
  for (final backend in [
    AgentBackendId.claude,
    AgentBackendId.antigravity,
    AgentBackendId.codex,
  ]) {
    test(
      '${backend.name} preserves final/interrupted metadata without inventing historical completion',
      () {
        final wire = RcBridgeClient(
          baseUrl: Uri.parse('http://127.0.0.1:1'),
          password: 'fixture',
        );
        addTearDown(wire.close);
        final adapter = BridgeSessionClient(
          wire,
          backend,
          BridgeBackendInfo.fromJson({'id': backend.name, 'installed': true}),
        );
        final session = adapter.normalizeSession(
          BridgeSession.fromJson({
            'id': 'fixture',
            'backend': backend.name,
            'title': 'Fixture',
            'directory': '/fixture',
            'createdAt': original.toIso8601String(),
            'updatedAt': original.toIso8601String(),
            'status': 'idle',
            'lastAssistantResponseId': 'older',
            'lastAssistantResponseAt': original.toIso8601String(),
          }),
        );
        expect(
          OpencodeSession.fromJson(session.toJson()).lastAssistantResponse?.id,
          'older',
        );
        final historical = adapter.normalizeMessage(
          BridgeMessage.fromJson({
            'id': 'old',
            'role': 'assistant',
            'createdAt': original.toIso8601String(),
            'parts': [
              {'id': 'text', 'type': 'text', 'text': 'I will inspect it'},
            ],
          }),
          session.id,
          history: true,
        );
        expect(historical.info.completedAt, isNull);
        expect(historical.info.turnComplete, isFalse);
        var state = laneSnapshot(
          projects: [],
          sessions: [session],
          statuses: {},
          permissions: [],
          questions: [],
          previous: LaneState(),
        );
        var sequence = 0;
        void receive(String type, Map<String, dynamic> data) {
          for (final event in adapter.normalizeEvent(
            BridgeEvent.fromJson({
              'id': '${++sequence}',
              'type': type,
              'backend': backend.name,
              'sessionId': 'fixture',
              'at': original.add(const Duration(days: 1)).toIso8601String(),
              'data': data,
            }),
          )) {
            state = apply(state, event);
          }
        }

        receive('message.created', {
          'id': 'intro',
          'role': 'assistant',
          'createdAt': original.toIso8601String(),
          'parts': [
            {'id': 'intro-text', 'type': 'text', 'text': 'I will inspect it'},
          ],
        });
        receive('message.completed', {
          'messageId': 'intro',
          'completedAt': original
              .add(const Duration(seconds: 10))
              .toIso8601String(),
        });
        expect(state.lanes[session.id]!.lastAssistantResponse?.id, 'older');
        for (final failure in [true, false]) {
          final id = failure ? 'aborted' : 'final';
          receive('message.created', {
            'id': id,
            'role': 'assistant',
            'createdAt': original.toIso8601String(),
            'parts': [
              {'id': '$id-text', 'type': 'text', 'text': 'Done'},
            ],
          });
          final at = original.add(const Duration(seconds: 20));
          receive('message.completed', {
            'messageId': id,
            'completedAt': at.toIso8601String(),
            'turnComplete': true,
            'finish': 'end_turn',
            'interrupted': failure,
          });
          expect(
            state.lanes[session.id]!.lastAssistantResponse?.id,
            failure ? 'older' : 'final',
          );
          if (!failure) {
            receive('message.completed', {
              'messageId': id,
              'completedAt': original
                  .add(const Duration(hours: 1))
                  .toIso8601String(),
              'turnComplete': true,
              'finish': 'end_turn',
            });
            expect(state.lanes[session.id]!.lastAssistantResponse?.at, at);
          }
        }
      },
    );
  }
}
