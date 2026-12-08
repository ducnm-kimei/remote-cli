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
  });

  const BackendCapabilities.opencode({this.imageInput = true})
    : sessions = true,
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
      imageInputReason = null;

  factory BackendCapabilities.bridge(
    AgentBackendId backend,
    Map<String, dynamic>? values,
  ) {
    if (backend == AgentBackendId.codex) {
      if (values?['protocol'] != 'app-server-v2-0.161.0') {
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
        imageInput: values?['imageInput'] == true,
        imageInputReason: values?['imageInputReason'] is String
            ? values!['imageInputReason'] as String
            : 'Codex chưa báo hỗ trợ nhận ảnh. Hãy kết nối lại để cập nhật.',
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
    );
  }

  final bool sessions, history, prompt, interrupt, permissions, models;
  final bool agents, handoff, rename, delete;
  final bool imageInput;
  final bool archive;
  final String? imageInputReason;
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
