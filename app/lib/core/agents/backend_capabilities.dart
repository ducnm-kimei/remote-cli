import 'agent_backend_id.dart';

class BackendCapabilities {
  const BackendCapabilities({
    this.sessions = false,
    this.history = false,
    this.prompt = false,
    this.interrupt = false,
    this.permissions = false,
    this.models = false,
    this.agents = false,
    this.handoff = false,
    this.rename = false,
    this.delete = false,
    this.imageInput = false,
    this.imageInputReason,
    this.archive = false,
    this.forceArchive = false,
    this.compact = false,
    this.compactReason,
    this.terminalQueue = false,
    this.messageQueue = false,
    this.bgAttach = false,
    this.sessionTree = false,
    this.permissionAutomation = false,
  });

  const BackendCapabilities.opencode({
    this.imageInput = true,
    this.compact = true,
    this.compactReason,
  }) : sessions = true,
       history = true,
       prompt = true,
       interrupt = true,
       permissions = true,
       models = true,
       agents = true,
       handoff = true,
       rename = true,
       delete = true,
       archive = true,
       forceArchive = true,
       terminalQueue = false,
       messageQueue = false,
       bgAttach = true,
       sessionTree = false,
       permissionAutomation = false,
       imageInputReason = null;

  factory BackendCapabilities.bridge(
    AgentBackendId backend,
    Map<String, dynamic>? values,
  ) {
    if (backend == AgentBackendId.codex) {
      if (!const {
        'app-server-v2-0.161.0',
        'app-server-v2-0.174.0',
      }.contains(values?['protocol'])) {
        return const BackendCapabilities();
      }
      return BackendCapabilities(
        sessions: values?['sessions'] == true,
        history: values?['history'] == true,
        prompt: values?['prompt'] == true,
        interrupt: values?['interrupt'] == true,
        permissions: values?['permissions'] == true,
        models: values?['models'] == true,
        rename: values?['rename'] == true,
        delete: values?['delete'] == true,
        archive: values?['archive'] == true,
        forceArchive: values?['forceArchive'] == true,
        imageInput: values?['imageInput'] == true,
        imageInputReason: values?['imageInputReason'] is String
            ? values!['imageInputReason'] as String
            : 'Codex chưa báo hỗ trợ nhận ảnh. Hãy kết nối lại để cập nhật.',
        compact: values?['compact'] == true,
        compactReason: values?['compact'] == true
            ? null
            : 'Chưa xác minh được nén context qua giao thức Codex trên server.',
        messageQueue: values?['messageQueue'] == true,
        bgAttach: values?['bgAttach'] == true,
        sessionTree: values?['sessionTree'] == true,
        permissionAutomation: values?['permissionAutomation'] == true,
      );
    }
    final claude = backend == AgentBackendId.claude;
    bool supported(String key) => values == null ? claude : values[key] == true;
    return BackendCapabilities(
      sessions: supported('sessions'),
      history: supported('history'),
      prompt: supported('prompt'),
      interrupt: supported('interrupt'),
      permissions: supported('permissions'),
      models: supported('models'),
      handoff:
          (backend == AgentBackendId.claude ||
              backend == AgentBackendId.antigravity) &&
          supported('sessions') &&
          supported('prompt') &&
          supported('history'),
      imageInput: values?['imageInput'] == true,
      imageInputReason: values?['imageInputReason'] is String
          ? values!['imageInputReason'] as String
          : null,
      forceArchive: values?['forceArchive'] == true,
      compact: values?['compact'] == true,
      compactReason: values?['compact'] == true
          ? null
          : values?['compactReason'] as String? ?? 'Bridge chưa xác minh CLI hỗ trợ nén context. Hãy cập nhật bridge/CLI.',
      terminalQueue: values?['terminalQueue'] == true,
      messageQueue: values?['messageQueue'] == true,
      bgAttach: values?['bgAttach'] == true,
      sessionTree: values?['sessionTree'] == true,
      permissionAutomation: values?['permissionAutomation'] == true,
    );
  }

  final bool sessions, history, prompt, interrupt, permissions, models;
  final bool agents, handoff, rename, delete;
  final bool imageInput;
  final bool archive;
  final bool forceArchive;
  final String? imageInputReason;
  final bool compact;
  final String? compactReason;
  final bool terminalQueue;

  /// The bridge queues messages for every active session (task 173). Older
  /// bridges only report [terminalQueue], which covers live terminals only.
  final bool messageQueue;

  /// Whether the bridge exposes `/sessions/{id}/queue` at all.
  bool get hasQueueEndpoint => terminalQueue || messageQueue;
  final bool bgAttach;
  final bool sessionTree;
  final bool permissionAutomation;
}

AgentBackendId backendForSession(String id) {
  for (final backend in AgentBackendId.values) {
    if (backend != AgentBackendId.opencode &&
        id.startsWith('${backend.name}:')) {
      return backend;
    }
  }
  return AgentBackendId.opencode;
}

String bridgeLocalId(String id) => id.substring(id.indexOf(':') + 1);
String backendSessionId(AgentBackendId backend, String id) =>
    '${backend.name}:$id';
