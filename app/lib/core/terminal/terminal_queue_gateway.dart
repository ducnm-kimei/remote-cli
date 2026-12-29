import '../bridge/models.dart';

/// Terminal queue wire operations for one backend session client.
abstract interface class TerminalQueueGateway {
  Future<TerminalQueueSnapshot> fetchTerminalQueue(String sessionId);

  Future<void> enqueueTerminalQueue(
    String sessionId, {
    required String id,
    required String text,
    required TerminalQueueMode mode,
    String? model,
  });

  Future<void> cancelTerminalQueueItem(String sessionId, String itemId);
}
