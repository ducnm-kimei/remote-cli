import 'package:flutter/widgets.dart';

import 'agent_backend_id.dart';

class CliLogo extends StatelessWidget {
  const CliLogo(this.backend, {super.key, this.size = 24});
  final AgentBackendId backend;
  final double size;

  @override
  Widget build(BuildContext context) => Image.asset(
    backend.asset,
    key: ValueKey('cli-logo-${backend.name}'),
    width: size,
    height: size,
    semanticLabel: backend.label,
  );
}
