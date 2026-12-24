import 'dart:async';

import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'local_notifier.dart';

final notificationPermissionProvider =
    AsyncNotifierProvider<
      NotificationPermissionController,
      NotificationPermissionState
    >(NotificationPermissionController.new);

class NotificationPermissionController
    extends AsyncNotifier<NotificationPermissionState>
    with WidgetsBindingObserver {
  Future<void> _tail = Future.value();
  Future<NotificationPermissionState?>? _automaticAttempt;
  late Future<NotificationPermissionState> _initialState;
  bool _automaticFinished = false;
  bool _foreground = true;

  NotificationGateway get _gateway => ref.read(notificationGatewayProvider);

  @override
  Future<NotificationPermissionState> build() {
    WidgetsBinding.instance.addObserver(this);
    ref.onDispose(() => WidgetsBinding.instance.removeObserver(this));
    _initialState = _readState();
    return _initialState;
  }

  Future<NotificationPermissionState> _readState() async => _gateway.supported
      ? await _gateway.checkPermissionState()
      : NotificationPermissionState.unsupported;

  bool get _canPrompt {
    final lifecycle = WidgetsBinding.instance.lifecycleState;
    return ref.mounted &&
        _foreground &&
        (lifecycle == null || lifecycle == AppLifecycleState.resumed);
  }

  void setForeground(bool value) => _foreground = value;

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    setForeground(state == AppLifecycleState.resumed);
    if (state == AppLifecycleState.resumed) {
      unawaited(
        refresh().then<void>((_) {}, onError: (Object _, StackTrace _) {}),
      );
    }
  }

  // BackgroundKeeper and both notification entry points share this queue.
  Future<T> serialize<T>(Future<T> Function() operation) {
    final result = _tail.then((_) => operation());
    _tail = result.then<void>((_) {}, onError: (Object _, StackTrace _) {});
    return result;
  }

  Future<NotificationPermissionState> _refresh() async {
    // Let AsyncNotifier finish its first read before publishing later results.
    try {
      await _initialState;
    } catch (_) {
      // A failed initial read must not prevent a later retry.
    }
    try {
      final value = await _readState();
      if (ref.mounted) state = AsyncData(value);
      return value;
    } catch (error, stack) {
      if (ref.mounted) state = AsyncError(error, stack);
      rethrow;
    }
  }

  Future<NotificationPermissionState> refresh() => serialize(_refresh);

  Future<NotificationPermissionState?> requestAutomatically({
    required bool Function() canRequest,
  }) async {
    if (_automaticFinished || !_canPrompt || !canRequest()) return null;
    if (_automaticAttempt case final pending?) return pending;
    final attempt = serialize<NotificationPermissionState?>(() async {
      if (_automaticFinished || !_canPrompt || !canRequest()) return null;
      final current = await _refresh();
      if (!_canPrompt || !canRequest()) return null;
      if (current != NotificationPermissionState.unknown) {
        _automaticFinished = true;
        return current;
      }
      return _request();
    });
    _automaticAttempt = attempt;
    try {
      return await attempt;
    } finally {
      _automaticAttempt = null;
    }
  }

  Future<NotificationPermissionState?> enable() => serialize(() async {
    if (!_canPrompt) return null;
    final current = await _refresh();
    if (!_canPrompt) return null;
    if (current == NotificationPermissionState.denied) {
      await _gateway.openNotificationSettings();
      return current;
    }
    if (current != NotificationPermissionState.unknown) return current;
    return _request();
  });

  Future<NotificationPermissionState> _request() async {
    try {
      await _gateway.requestPermission();
      final actual = await _refresh();
      // A cancelled/inactive OS request can return without changing permission.
      // Keep that attempt retryable instead of persisting a Keychain flag.
      _automaticFinished = actual != NotificationPermissionState.unknown;
      return actual;
    } catch (error, stack) {
      if (ref.mounted) state = AsyncError(error, stack);
      rethrow;
    }
  }
}
