import 'dart:async';

const temporarySessionTitlePrefixes = {
  'handoff (tạm)',
  'api-key-test',
  'setup-assistant',
  'custom-provider-test',
  'onboarding-free-smoke',
  'setup-assistant-smoke',
};

bool isTemporarySessionTitle(
  String? title, {
  Set<String> prefixes = temporarySessionTitlePrefixes,
}) => title != null && prefixes.any(title.startsWith);

/// One instance per server, shared by prompt runners, notifications and lists.
/// Kept independent of Flutter so temporary prompts also work in CLI smokes.
class EphemeralSessionRegistry {
  EphemeralSessionRegistry({this.onChanged});

  final void Function()? onChanged;
  final _ids = <String>{};
  final _retiring = <String, Timer>{};
  final _prefixes = {...temporarySessionTitlePrefixes};
  final _pendingPrefixes = <String, int>{};
  final _pendingHandoffTitles = <String, int>{};
  final _handoffTargets = <String>{};
  bool _disposed = false;

  Set<String> get sessionIds => Set.unmodifiable(_ids);
  Set<String> get titlePrefixes => Set.unmodifiable(_prefixes);
  Set<String> get pendingPrefixes => Set.unmodifiable(_pendingPrefixes.keys);
  Set<String> get handoffTargetIds => Set.unmodifiable(_handoffTargets);

  bool isEphemeral(String id, {String? title}) =>
      _ids.contains(id) || isTemporarySessionTitle(title, prefixes: _prefixes);

  void beginTemporary(String prefix) {
    _prefixes.add(prefix);
    _pendingPrefixes.update(prefix, (count) => count + 1, ifAbsent: () => 1);
    _notify();
  }

  void endTemporary(String prefix) => _endPending(_pendingPrefixes, prefix);

  void register(String id) {
    _retiring.remove(id)?.cancel();
    if (_ids.add(id)) _notify();
  }

  /// Call only after DELETE succeeds. Late SSE events still belong to this run.
  void unregister(String id) {
    if (_disposed || !_ids.contains(id)) return;
    _retiring.remove(id)?.cancel();
    _retiring[id] = Timer(const Duration(seconds: 30), () {
      _retiring.remove(id);
      _ids.remove(id);
      _notify();
    });
  }

  void beginHandoffTarget(String title) {
    _pendingHandoffTitles.update(
      title,
      (count) => count + 1,
      ifAbsent: () => 1,
    );
  }

  void endHandoffTarget(String title) =>
      _endPending(_pendingHandoffTitles, title);

  void markHandoffTarget(String id) {
    if (_handoffTargets.add(id)) _notify();
  }

  bool shouldDeferCreated(String id, String? title) =>
      title != null &&
      !_ids.contains(id) &&
      !_handoffTargets.contains(id) &&
      (isTemporarySessionTitle(title, prefixes: pendingPrefixes) ||
          _pendingHandoffTitles.containsKey(title));

  void _endPending(Map<String, int> pending, String title) {
    final count = pending[title];
    if (count == null) return;
    if (count == 1) {
      pending.remove(title);
    } else {
      pending[title] = count - 1;
    }
  }

  void dispose() {
    _disposed = true;
    for (final timer in _retiring.values) {
      timer.cancel();
    }
    _retiring.clear();
  }

  void _notify() {
    if (!_disposed) onChanged?.call();
  }
}
