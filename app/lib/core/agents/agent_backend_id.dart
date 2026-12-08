enum AgentBackendId {
  opencode,
  claude,
  antigravity,
  codex;

  String get label => switch (this) {
    opencode => 'opencode',
    claude => 'Claude Code',
    antigravity => 'Antigravity',
    codex => 'Codex',
  };

  // Codex is drawn as a vector by CliLogo; the other assets stay bundled.
  String? get asset => this == codex ? null : 'assets/cli/$name.png';

  static AgentBackendId? parse(Object? value) =>
      values.where((id) => id.name == value).firstOrNull;
}
