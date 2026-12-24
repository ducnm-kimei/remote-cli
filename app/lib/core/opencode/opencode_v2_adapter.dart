import 'dart:developer' as developer;

import 'chat_models.dart';
import 'models.dart';

// Audited against every alternative of components.schemas.V2Event (2.4.4).
const v2HandledEventTypes = {
  'server.connected',
  'credential.updated',
  'credential.switched',
  'integration.updated',
  'provider.updated',
  'model.updated',
  'agent.updated',
  'config.updated',
  'project.updated',
  'session.created',
  'session.agent.selected',
  'session.model.selected',
  'session.moved',
  'session.renamed',
  'session.metadata.updated',
  'session.archived',
  'session.unarchived',
  'session.deleted',
  'session.forked',
  'session.inbox.delivered',
  'session.inbox.enqueued',
  'session.inbox.cancelled',
  'session.execution.started',
  'session.execution.succeeded',
  'session.execution.failed',
  'session.execution.interrupted',
  'session.synthetic',
  'session.skill.activated',
  'session.step.started',
  'session.step.first-token',
  'session.step.streamed',
  'session.step.ended',
  'session.step.failed',
  'session.text.started',
  'session.text.delta',
  'session.text.ended',
  'session.reasoning.started',
  'session.reasoning.delta',
  'session.reasoning.ended',
  'session.tool.input.started',
  'session.tool.input.delta',
  'session.tool.input.ended',
  'session.tool.called',
  'session.tool.progress',
  'session.tool.success',
  'session.tool.failed',
  'session.retry.scheduled',
  'session.compaction.started',
  'session.compaction.delta',
  'session.compaction.ended',
  'session.compaction.failed',
  'session.revert.staged',
  'session.revert.cleared',
  'session.revert.committed',
  'permission.asked',
  'permission.replied',
  'form.created',
  'form.replied',
  'form.cancelled',
  'session.status',
  'session.idle',
};

const v2IgnoredEventTypes = {
  'location.shutdown',
  'models-dev.refreshed',
  'session.permissions',
  'session.viewed',
  'session.usage.updated',
  'session.inbox.delivery.changed',
  'session.instructions.updated',
  'session.shell.started',
  'session.shell.ended',
  'filesystem.changed',
  'reference.updated',
  'plugin.updated',
  'worktree.updated',
  'worktree.resolved',
  'command.updated',
  'skill.updated',
  'pty.created',
  'pty.updated',
  'pty.exited',
  'pty.deleted',
  'persistent-pty.added',
  'persistent-pty.removed',
  'persistent-pty.updated',
  'shell.created',
  'shell.exited',
  'shell.deleted',
  'experimental.job.updated',
  'websearch.updated',
  'experimental.push.updated',
  'artifact.updated',
  'tui.prompt.append',
  'tui.command.execute',
  'tui.toast.show',
  'tui.session.select',
  'installation.updated',
  'installation.update-available',
  'vcs.branch.updated',
  'mcp.status.changed',
  'mcp.resources.changed',
  'experimental.mcp.event',
  'experimental.space.resync',
  'experimental.space.updated',
  'experimental.space.deleted',
};

Map<String, dynamic> v2Model(Map<String, dynamic> model) => {
  ...model,
  // Model.Ref.id is the selection ID; Model.Info.modelID is the upstream ID.
  'modelID': model['id'],
};

Map<String, dynamic> v2Error(Object? value) {
  final error = jsonObject(value);
  return {
    'name': error['type'],
    'data': {'message': error['message'], 'statusCode': error['status']},
  };
}

String _partId(String messageId, String type, Object ordinal) =>
    'prt_${messageId}_${type}_$ordinal';

Map<String, dynamic> v2Part(
  Map<String, dynamic> content,
  String sessionId,
  String messageId,
  int ordinal,
) {
  final type = jsonString(content['type']) ?? 'text';
  final state = jsonObject(content['state']);
  final tool = type == 'tool';
  final time = jsonObject(content['time']);
  return {
    ...content,
    'id': _partId(messageId, type, tool ? content['id'] : ordinal),
    'sessionID': sessionId,
    'messageID': messageId,
    if (tool) ...{
      'tool': content['name'],
      'callID': content['id'],
      'state': {
        ...state,
        'status': state['status'] == 'streaming' ? 'pending' : state['status'],
        if (state['input'] is String) 'input': <String, dynamic>{},
        'output': jsonObjects(state['content'])
            .where((part) => part['type'] == 'text')
            .map((part) => part['text'] ?? '')
            .join('\n'),
        if (state['error'] != null)
          'error': opencodeError(v2Error(state['error'])),
        'time': {
          'start': time['ran'] ?? time['created'],
          'end': time['completed'],
        },
      },
    },
  };
}

Map<String, dynamic> v2MessageJson(
  Map<String, dynamic> message,
  String sessionId,
) {
  final id = jsonString(message['id']) ?? '';
  final type = jsonString(message['type']) ?? '';
  final content = jsonObjects(message['content']);
  final ordinals = <String, int>{};
  final user = type == 'user' || type == 'synthetic';
  final assistant =
      type == 'assistant' || (type == 'idle' && message['error'] != null);
  return {
    'info': {
      ...message,
      'sessionID': sessionId,
      'role': user ? 'user' : (assistant ? 'assistant' : 'system'),
      if (message['model'] is Map)
        'model': v2Model(jsonObject(message['model'])),
      if (message['error'] != null) 'error': v2Error(message['error']),
    },
    'parts': [
      if (message['text'] is String)
        v2Part({'type': 'text', 'text': message['text']}, sessionId, id, 0),
      for (final part in content)
        v2Part(
          part,
          sessionId,
          id,
          part['_ordinal'] as int? ??
              ordinals.update(
                part['type'] as String,
                (value) => value + 1,
                ifAbsent: () => 0,
              ),
        ),
      for (final (i, file) in jsonObjects(message['files']).indexed)
        {
          'id': _partId(id, 'file', i),
          'sessionID': sessionId,
          'messageID': id,
          'type': 'file',
          'url': file['uri'],
          'filename': file['name'],
        },
      if (message['summary'] is String)
        v2Part({'type': 'text', 'text': message['summary']}, sessionId, id, 0),
      if (message['finish'] != null)
        {
          'id': _partId(id, 'finish', 0),
          'sessionID': sessionId,
          'messageID': id,
          'type': 'step-finish',
          'reason': message['finish'],
        },
    ],
  };
}

Map<String, dynamic> v2Permission(Map<String, dynamic> request) {
  final source = jsonObject(request['source']);
  return {
    ...request,
    'permission': request['action'],
    'patterns': request['resources'],
    'always': request['save'],
    if (source['type'] == 'tool')
      'tool': {'messageID': source['messageID'], 'callID': source['id']},
  };
}

List<Map<String, dynamic>> _v2FieldOptions(Map<String, dynamic> field) {
  final raw = field['options'] ?? field['choices'] ?? field['enum'];
  if (raw is! List) return const [];
  final result = <Map<String, dynamic>>[];
  for (final item in raw) {
    if (item is String && item.trim().isNotEmpty) {
      final text = item.trim();
      result.add({'label': text, 'value': text});
    } else if (item is Map) {
      final map = jsonObject(item);
      final label =
          jsonString(map['label']) ??
          jsonString(map['title']) ??
          jsonString(map['name']) ??
          (map['value']?.toString() ?? '');
      if (label.isNotEmpty) {
        result.add({...map, 'label': label});
      }
    }
  }
  return result;
}

Map<String, dynamic> v2Form(Map<String, dynamic> form) => {
  ...form,
  if (form['sessionID'] == null && form['sessionId'] != null)
    'sessionID': form['sessionId'],
  'questions': [
    for (final field in jsonObjects(form['fields']))
      () {
        final options = field['type'] == 'boolean'
            ? [
                {'label': 'Có', 'value': true},
                {'label': 'Không', 'value': false},
              ]
            : _v2FieldOptions(field);
        return {
          'header': form['title'],
          'question': [
            field['title'] ?? field['key'],
            if (field['description'] != null) field['description'],
            if (field['type'] == 'external')
              'Thực hiện tại ${field['url']} rồi quay lại.',
          ].join('\n'),
          'options': options,
          'multiple': field['type'] == 'multiselect',
          'custom':
              field['type'] != 'external' &&
              field['type'] != 'boolean' &&
              (options.isEmpty || field['custom'] == true),
          'v2Field': field,
        };
      }(),
  ],
};

Object? _fieldValue(Map<String, dynamic> field, List<String> answers) {
  if (answers.isEmpty) return field['default'];
  final options = jsonObjects(field['options']);
  String value(String label) =>
      jsonString(
        options.where((o) => o['label'] == label).firstOrNull?['value'],
      ) ??
      label;
  return switch (field['type']) {
    'multiselect' => answers.map(value).toList(),
    'boolean' => answers.single == 'Có',
    'integer' => int.tryParse(answers.single),
    'number' => num.tryParse(answers.single),
    'external' => null,
    _ => value(answers.single),
  };
}

bool v2FieldVisible(
  List<QuestionInfo> questions,
  List<List<String>> answers,
  int index,
) {
  final field = questions[index].v2Field;
  if (field['hidden'] == true) return false;
  return jsonObjects(field['when']).every((condition) {
    final other = questions.indexWhere(
      (q) => q.v2Field['key'] == condition['key'],
    );
    final actual = other < 0
        ? null
        : _fieldValue(questions[other].v2Field, answers[other]);
    return condition['op'] == 'neq'
        ? actual != condition['value']
        : actual == condition['value'];
  });
}

Map<String, dynamic> v2FormAnswer(
  QuestionRequest request,
  List<List<String>> answers,
) {
  if (answers.length != request.questions.length) {
    throw const FormatException('Số câu trả lời không khớp biểu mẫu.');
  }
  final result = <String, dynamic>{};
  for (var i = 0; i < answers.length; i++) {
    final field = request.questions[i].v2Field;
    if (field['type'] == 'external') continue;
    final value = _fieldValue(field, answers[i]);
    final visible = v2FieldVisible(request.questions, answers, i);
    if (!visible && field['hidden'] != true) continue;
    if (value == null) {
      if (visible && (field['required'] == true || answers[i].isNotEmpty)) {
        throw const FormatException('Hãy nhập câu trả lời đúng kiểu dữ liệu.');
      }
      continue;
    }
    if (value is num &&
        (!value.isFinite ||
            (field['minimum'] is num && value < (field['minimum'] as num)) ||
            (field['maximum'] is num && value > (field['maximum'] as num)))) {
      throw const FormatException('Giá trị nằm ngoài giới hạn biểu mẫu.');
    }
    if (value is List &&
        ((field['minItems'] is int &&
                value.length < (field['minItems'] as int)) ||
            (field['maxItems'] is int &&
                value.length > (field['maxItems'] as int)))) {
      throw const FormatException('Số lựa chọn không hợp lệ.');
    }
    result[field['key'] as String] = value;
  }
  return {'answer': result};
}

/// One adapter per SSE connection. Keep absolute prefixes and tool identities
/// between native deltas; reconnect starts clean and the app repairs via GET.
class OpencodeV2EventAdapter {
  final _messages = <String, Map<String, dynamic>>{};
  final _sessions = <String, Map<String, dynamic>>{};

  List<Map<String, dynamic>> convert(Map<String, dynamic> event) {
    final type = jsonString(event['type']) ?? '';
    if (v2IgnoredEventTypes.contains(type) || type.startsWith('rpc.')) {
      return [];
    }
    if (!v2HandledEventTypes.contains(type) &&
        type != 'session.message.content.updated') {
      _ignore(type);
      return [];
    }
    final data = jsonObject(event['data']);
    final rawForm = jsonObject(data['form']);
    final form = rawForm.isNotEmpty ? rawForm : data;
    final sessionId =
        jsonString(data['sessionID']) ??
        jsonString(data['sessionId']) ??
        jsonString(form['sessionID']) ??
        jsonString(form['sessionId']);
    final location = jsonObject(data['location'] ?? event['location']);
    final directory = jsonString(location['directory']);
    final created = event['created'];
    Map<String, dynamic> emit(String type, Map<String, dynamic> properties) => {
      'type': type,
      'directory': directory,
      'properties': {'sessionID': ?sessionId, ...properties},
    };
    List<Map<String, dynamic>> messageEvents(Map<String, dynamic> message) {
      final mapped = v2MessageJson(message, sessionId!);
      return [
        emit('message.updated', {'info': mapped['info']}),
        for (final part in jsonObjects(mapped['parts']))
          emit('message.part.updated', {'part': part}),
      ];
    }

    // Bound connection-local state on long-running servers.
    if (_messages.length > 512) _messages.remove(_messages.keys.first);
    if (_sessions.length > 512) _sessions.remove(_sessions.keys.first);
    if (type == 'server.connected') return [emit(type, data)];
    if (const {
      'credential.updated',
      'credential.switched',
      'integration.updated',
      'model.updated',
      'agent.updated',
      'provider.updated',
      'config.updated',
    }.contains(type)) {
      return [emit('options.updated', const {})];
    }
    if (type == 'permission.asked') return [emit(type, v2Permission(data))];
    if (type == 'permission.replied') return [emit(type, data)];
    if (type == 'form.created') return [emit('question.asked', v2Form(form))];
    if (type == 'form.replied' || type == 'form.cancelled') {
      return [
        emit(
          type == 'form.replied' ? 'question.replied' : 'question.rejected',
          {...data, 'requestID': data['id']},
        ),
      ];
    }
    if (sessionId == null) {
      if (type == 'project.updated') {
        return [
          emit(type, {...data, 'worktree': data['canonical']}),
        ];
      }
      _ignore(type);
      return [];
    }
    if (type == 'session.status' || type == 'session.idle') {
      return [emit(type, data)];
    }
    if (type == 'session.execution.started') {
      return [
        emit('session.status', {
          'status': {'type': 'busy'},
        }),
      ];
    }
    if (type == 'session.execution.interrupted') {
      return [
        emit('session.status', {
          'status': {'type': 'idle', 'state': 'stopped'},
        }),
      ];
    }
    if (type == 'session.execution.succeeded') {
      return [emit('session.idle', const {})];
    }
    if (type == 'session.execution.failed') {
      return [
        emit('session.error', {'error': v2Error(data['error'])}),
      ];
    }
    if (type == 'session.retry.scheduled') {
      return [
        emit('session.status', {
          'status': {
            'type': 'retry',
            'attempt': data['attempt'],
            'next': data['at'],
            'message': jsonObject(data['error'])['message'],
          },
        }),
      ];
    }
    if (type == 'session.deleted') {
      _sessions.remove(sessionId);
      _messages.removeWhere((_, message) => message['sessionID'] == sessionId);
      return [emit(type, data)];
    }
    if (const {
      'session.created',
      'session.renamed',
      'session.metadata.updated',
      'session.archived',
      'session.unarchived',
      'session.moved',
      'session.agent.selected',
      'session.model.selected',
      'session.forked',
    }.contains(type)) {
      final previous = _sessions[sessionId] ?? const <String, dynamic>{};
      final info = <String, dynamic>{
        ...previous,
        ...data,
        'id': sessionId,
        'directory': ?directory,
        if (data['model'] is Map) 'model': v2Model(jsonObject(data['model'])),
        if (type == 'session.created')
          'time': {'created': created, 'updated': created},
        if (type == 'session.archived' || type == 'session.unarchived')
          'time': {'archived': type == 'session.archived' ? created : 0},
      };
      _sessions[sessionId] = info;
      return [
        emit(type == 'session.created' ? type : 'session.updated', {
          'info': info,
        }),
      ];
    }
    if (type == 'session.inbox.cancelled') {
      _messages.remove(data['inboxID']);
      return [
        emit('message.removed', {'messageID': data['inboxID']}),
      ];
    }
    if (type == 'session.inbox.enqueued') {
      final item = jsonObject(data['item']);
      final message = {
        ...jsonObject(item['payload']),
        'id': data['inboxID'],
        'sessionID': sessionId,
        'type': item['type'],
        'time': {'created': created},
      };
      _messages[data['inboxID'] as String] = message;
      return messageEvents(message);
    }
    if (type == 'session.inbox.delivered') {
      final message = _messages[data['inboxID']];
      if (message == null) return [emit('message.refresh', const {})];
      message['time'] = {'created': created};
      return messageEvents(message);
    }
    final messageId = jsonString(data['assistantMessageID']);
    if (messageId != null) {
      final message = _messages.putIfAbsent(
        messageId,
        () => {
          'id': messageId,
          'sessionID': sessionId,
          'type': 'assistant',
          'time': {'created': data['started'] ?? created},
          'content': <Map<String, dynamic>>[],
        },
      );
      final content = message['content'] as List<Map<String, dynamic>>;
      if (const {
        'session.step.started',
        'session.step.first-token',
        'session.step.streamed',
        'session.step.ended',
        'session.step.failed',
      }.contains(type)) {
        final time = jsonObject(message['time']);
        message['time'] = {
          ...time,
          if (type == 'session.step.started') 'created': data['started'],
          if (type == 'session.step.first-token') 'firstToken': created,
          if (type == 'session.step.streamed') 'streamed': created,
          if (type == 'session.step.ended' || type == 'session.step.failed')
            'completed': created,
        };
        for (final key in [
          'agent',
          'model',
          'finish',
          'error',
          'cost',
          'tokens',
        ]) {
          if (data.containsKey(key)) message[key] = data[key];
        }
        return messageEvents(message);
      }
      if (const {
        'session.text.started',
        'session.text.delta',
        'session.text.ended',
        'session.reasoning.started',
        'session.reasoning.delta',
        'session.reasoning.ended',
      }.contains(type)) {
        final kind = type.split('.')[1];
        final ordinal = data['ordinal'];
        if (ordinal is! int || ordinal < 0 || ordinal > 10000) return [];
        // Native ordinals are per content type: reasoning[0] and text[0]
        // may coexist in one message. Keep arrival order separately.
        var index = content.indexWhere(
          (part) => part['type'] == kind && part['_ordinal'] == ordinal,
        );
        if (index < 0) {
          index = content.length;
          content.add(<String, dynamic>{});
        }
        final previous = content[index];
        final text = type.endsWith('.delta')
            ? '${previous['text'] ?? ''}${data['delta'] ?? ''}'
            : (data['text'] ?? previous['text'] ?? '');
        content[index] = {
          ...previous,
          'type': kind,
          '_ordinal': ordinal,
          'text': text,
          'time': {
            ...jsonObject(previous['time']),
            if (type.endsWith('.started')) 'created': created,
            if (type.endsWith('.ended')) 'completed': created,
          },
        };
        if (type.endsWith('.delta')) {
          return [
            emit('message.part.delta', {
              'messageID': messageId,
              'partID': _partId(messageId, kind, ordinal),
              'field': 'text',
              'delta': data['delta'],
            }),
          ];
        }
        return [
          emit('message.part.updated', {
            'part': v2Part(content[index], sessionId, messageId, ordinal),
          }),
        ];
      }
      if (const {
        'session.tool.input.started',
        'session.tool.input.delta',
        'session.tool.input.ended',
        'session.tool.called',
        'session.tool.progress',
        'session.tool.success',
        'session.tool.failed',
      }.contains(type)) {
        final callId = data['id'];
        var index = content.indexWhere(
          (part) => part['type'] == 'tool' && part['id'] == callId,
        );
        if (index < 0) {
          index = content.length;
          content.add({
            'id': callId,
            'type': 'tool',
            'time': {'created': created},
          });
        }
        final part = content[index];
        if (data['name'] != null) part['name'] = data['name'];
        final state = jsonObject(part['state']);
        switch (type) {
          case 'session.tool.input.started':
            part['state'] = {'status': 'streaming', 'input': ''};
          case 'session.tool.input.delta':
            part['state'] = {
              ...state,
              'input': '${state['input'] ?? ''}${data['delta'] ?? ''}',
            };
          case 'session.tool.input.ended':
            part['state'] = {...state, 'input': data['text']};
          case 'session.tool.called':
            part['state'] = {
              ...state,
              'status': 'running',
              'input': data['input'],
            };
            part['time'] = {...jsonObject(part['time']), 'ran': created};
          case 'session.tool.progress':
            part['state'] = {
              ...state,
              'metadata': {
                ...jsonObject(state['metadata']),
                ...jsonObject(data['metadata']),
              },
            };
          case 'session.tool.success':
          case 'session.tool.failed':
            part['state'] = {
              ...state,
              'status': type.endsWith('.success') ? 'completed' : 'error',
              'content': data['content'],
              'metadata': data['metadata'],
              'error': ?data['error'],
            };
            part['time'] = {...jsonObject(part['time']), 'completed': created};
        }
        return [
          emit('message.part.updated', {
            'part': v2Part(part, sessionId, messageId, index),
          }),
        ];
      }
    }
    if (type.startsWith('session.compaction.') ||
        const {
          'session.synthetic',
          'session.skill.activated',
          'session.revert.staged',
          'session.revert.cleared',
          'session.revert.committed',
          'session.message.content.updated',
        }.contains(type)) {
      return [emit('message.refresh', const {})];
    }
    _ignore(type);
    return [];
  }

  void _ignore(String type) {
    // Log names only: event payloads can contain credentials or tool output.
    developer.log('Ignoring v2 event: $type', name: 'opencode.v2', level: 500);
  }
}
