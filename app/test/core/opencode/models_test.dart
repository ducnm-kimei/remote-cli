import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cli/core/opencode/models.dart';
import 'package:remote_cli/core/opencode/opencode_event.dart';

void main() {
  test('workflow worktrees retain the repository root and name', () {
    final project = OpencodeProject(
      id: 'repo',
      worktree: '/workspace/remote-cli/.worktrees/001',
      sandboxes: ['/workspace/remote-cli/.worktrees/081'],
    );
    expect(project.rootDirectory, '/workspace/remote-cli');
    expect(project.name, 'remote-cli');
    expect(OpencodeProject(id: 'p', worktree: '/repo').rootDirectory, '/repo');
  });

  test('models ignore new fields and tolerate missing or mistyped fields', () {
    final project = OpencodeProject.fromJson({
      'id': 'p1',
      'worktree': '/workspace/backend/',
      'sandboxes': ['/workspace/branch', null, 42],
      'future': {'enabled': true},
    });
    expect(project.name, 'backend');
    expect(project.sandboxes, ['/workspace/branch']);
    expect(OpencodeProject.fromJson({}).worktree, '');
    expect(OpencodeProject.fromJson({'directory': '/web'}).name, 'web');
    final session = OpencodeSession.fromJson({
      'id': 'ses_1',
      'projectID': 'p1',
      'directory': '/workspace/backend',
      'parentID': 'ses_parent',
      'title': 'Hello',
      'time': {'created': 1000, 'updated': 2000, 'new': []},
      'new': true,
    });
    expect(session.id, 'ses_1');
    expect(session.parentId, 'ses_parent');
    expect(session.updatedAt?.millisecondsSinceEpoch, 2000);
    expect(OpencodeSession.fromJson(session.toJson()).title, 'Hello');
    expect(
      OpencodeSession.fromJson({'title': false, 'time': [], 'parentID': 4})
          .title,
      'Lane chưa có tiêu đề',
    );
    expect(OpencodeSession.fromJson({}).id, '');
    expect(
      OpencodeSession.fromJson({
        'time': {'updated': double.infinity, 'created': -1e30},
      }).updatedAt,
      isNull,
    );
    expect(
      OpencodeSessionStatus.fromJson({'type': 'retry', 'unknown': 1}).isBusy,
      isTrue,
    );
    expect(OpencodeSessionStatus.fromJson({'type': 'future'}).isBusy, isFalse);
    expect(OpencodeSessionStatus.fromJson({}).type, 'idle');
    expect(
      PendingRequest.fromJson({
        'id': 'per_1',
        'sessionID': 'ses_1',
        'unknown': [],
      }).sessionId,
      'ses_1',
    );
    expect(PendingRequest.fromJson({'id': 1}).id, '');
    expect(jsonObject([1, 2]), isEmpty);
  });

  test('unwraps plain, enveloped, and versioned sync events', () {
    final now = DateTime.utc(2026, 12, 4);
    final plain = {
      'type': 'session.created',
      'properties': {
        'info': {'id': 'ses_1'},
      },
    };
    expect(OpencodeEvent.fromJson(plain).sessionID, 'ses_1');
    final wrapped = OpencodeEvent.fromJson({
      'directory': '/backend',
      'payload': plain,
    }, receivedAt: now);
    expect(wrapped.type, 'session.created');
    expect(wrapped.directory, '/backend');
    expect(wrapped.receivedAt, now);
    final sync = OpencodeEvent.fromJson({
      'directory': '/branch',
      'payload': {
        'type': 'sync',
        'syncEvent': {
          'type': 'session.updated.1',
          'data': {
            'sessionID': 'ses_2',
            'info': {'title': 'Renamed'},
          },
        },
      },
    });
    expect(sync.type, 'session.updated');
    expect(sync.sessionID, 'ses_2');
    expect(sync.properties['info']['title'], 'Renamed');
    expect(
      OpencodeEvent.fromJson({
        'type': 'message.updated',
        'properties': {
          'info': {'sessionID': 'ses_3'},
        },
      }).sessionID,
      'ses_3',
    );
    expect(
      OpencodeEvent.fromJson({
        'type': 'message.part.updated',
        'properties': {
          'part': {'sessionID': 'ses_4'},
        },
      }).sessionID,
      'ses_4',
    );
    expect(
      OpencodeEvent.fromJson({
        'payload': {'type': 'server.connected'},
      }).type,
      'server.connected',
    );
    expect(
      OpencodeEvent.fromJson({'payload': [], 'properties': false}).type,
      '',
    );
  });
}
