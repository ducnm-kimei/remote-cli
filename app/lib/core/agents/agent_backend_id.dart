enum AgentBackendId {
  opencode,
  claude,
  antigravity;

  String get label => switch (this) {
    opencode => 'opencode',
    claude => 'Claude Code',
    antigravity => 'Antigravity',
  };

  String get asset => 'assets/cli/$name.png';

  static AgentBackendId? parse(Object? value) =>
      values.where((id) => id.name == value).firstOrNull;
}
