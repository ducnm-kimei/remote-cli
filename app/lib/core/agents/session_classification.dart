enum SessionOrigin {
  app,
  terminal,
  desktop,
  workflow,
  background;

  static SessionOrigin? parse(Object? value) =>
      values.where((item) => item.name == value).firstOrNull;
}

enum AgentSessionState {
  running,
  waiting,
  stopped,
  finished,
  idle;

  static AgentSessionState? parse(Object? value) =>
      values.where((item) => item.name == value).firstOrNull;
}
