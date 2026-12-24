import 'package:flutter/material.dart';

import 'connection_manager.dart';

class SlowNetworkNotice extends StatelessWidget {
  const SlowNetworkNotice({super.key, required this.connection});
  final ServerConnection connection;

  @override
  Widget build(BuildContext context) {
    if (!connection.slowNetwork && connection.lostPaths.isEmpty) {
      return const SizedBox.shrink();
    }
    return Padding(
      key: const ValueKey('slow-network-notice'),
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
      child: Text(
        connection.lostPaths.isNotEmpty
            ? 'Mất kết nối đường ${connection.lostPaths.map((path) => path.name == 'urgent' ? 'gấp' : 'tải').join(', ')}. Đang thử lại…'
            : 'mạng chậm',
        style: Theme.of(context).textTheme.bodySmall,
      ),
    );
  }
}

class ReconnectingBanner extends StatelessWidget {
  const ReconnectingBanner({
    super.key,
    required this.connection,
    required this.onRetry,
  });

  final ServerConnection connection;
  final VoidCallback onRetry;

  @override
  Widget build(BuildContext context) => Material(
    color: Theme.of(context).colorScheme.tertiaryContainer,
    child: Padding(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
      child: Row(
        children: [
          const ConnectionStatusDot(size: 10),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              'Đang kết nối lại… (lần ${connection.reconnectAttempt})',
            ),
          ),
          TextButton(onPressed: onRetry, child: const Text('Thử ngay')),
        ],
      ),
    ),
  );
}

class ConnectionStatusDot extends StatefulWidget {
  const ConnectionStatusDot({super.key, this.size = 14, this.iconKey});

  final double size;
  final Key? iconKey;

  @override
  State<ConnectionStatusDot> createState() => _ConnectionStatusDotState();
}

class _ConnectionStatusDotState extends State<ConnectionStatusDot>
    with SingleTickerProviderStateMixin {
  late final AnimationController _animation = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 650),
    lowerBound: 0.35,
    upperBound: 1,
  )..repeat(reverse: true);

  @override
  void dispose() {
    _animation.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => FadeTransition(
    opacity: _animation,
    child: Icon(
      Icons.circle,
      key: widget.iconKey,
      color: Colors.amber,
      size: widget.size,
      semanticLabel: 'Đang kết nối lại',
    ),
  );
}
