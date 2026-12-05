import 'package:flutter/widgets.dart';

import 'connection_screen.dart';

class ServerCliSettings extends StatelessWidget {
  const ServerCliSettings({super.key, required this.serverId});
  final String serverId;

  @override
  Widget build(BuildContext context) => ConnectionScreen(
    serverId: serverId,
    autoLeaveOnReady: false,
    manageCli: true,
  );
}
