import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'notification_intent.dart';

/// Optional build-time default Push Relay URL for App Store releases:
/// `flutter build ipa --dart-define=RC_PUSH_RELAY_URL=https://push.example.com`
const kDefaultPushRelayUrl = String.fromEnvironment('RC_PUSH_RELAY_URL');

final apnsServiceProvider = Provider<ApnsService>((ref) {
  final service = ApnsService();
  ref.onDispose(service.dispose);
  return service;
});

class ApnsService {
  ApnsService({MethodChannel? channel})
    : _channel = channel ?? const MethodChannel('rc.apns') {
    if (supported) {
      _channel.setMethodCallHandler(_handleNativeCall);
    }
  }

  final MethodChannel _channel;
  final _tokens = StreamController<String>.broadcast();
  final _taps = StreamController<NotificationPayload>.broadcast();
  String? _token;
  bool _disposed = false;

  bool get supported => !kIsWeb && Platform.isIOS;
  String? get token => _token;
  Stream<String> get onToken => _tokens.stream;
  Stream<NotificationPayload> get onTap => _taps.stream;

  Future<String?> register() async {
    if (!supported || _disposed) return null;
    try {
      final token = await _channel.invokeMethod<String>('register');
      if (token != null && token.isNotEmpty) {
        _setToken(token);
      }
      return _token;
    } catch (_) {
      return _token;
    }
  }

  Future<NotificationPayload?> takeInitialTap() async {
    if (!supported || _disposed) return null;
    try {
      final raw = await _channel.invokeMapMethod<String, String>(
        'getInitialTap',
      );
      return _parseTarget(raw);
    } catch (_) {
      return null;
    }
  }

  Future<void> _handleNativeCall(MethodCall call) async {
    if (_disposed) return;
    if (call.method == 'onToken' && call.arguments is String) {
      final token = (call.arguments as String).trim();
      if (token.isNotEmpty) _setToken(token);
    } else if (call.method == 'onTap' && call.arguments is Map) {
      final payload = _parseTarget(call.arguments as Map);
      if (payload != null) _taps.add(payload);
    }
  }

  void _setToken(String token) {
    if (_disposed || _token == token) return;
    _token = token;
    _tokens.add(token);
  }

  static NotificationPayload? _parseTarget(Map<Object?, Object?>? raw) {
    if (raw == null) return null;
    final serverId = raw['serverId'];
    final sessionId = raw['sessionId'];
    if (serverId is! String ||
        serverId.isEmpty ||
        sessionId is! String ||
        sessionId.isEmpty) {
      return null;
    }
    return NotificationPayload(serverId: serverId, sessionId: sessionId);
  }

  void dispose() {
    if (_disposed) return;
    _disposed = true;
    if (supported) {
      _channel.setMethodCallHandler(null);
    }
    unawaited(_tokens.close());
    unawaited(_taps.close());
  }
}
