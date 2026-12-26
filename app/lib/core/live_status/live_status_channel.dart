import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

/// Native bridge for iOS ActivityKit Live Activity (`rc.liveactivity`).
/// On unsupported platforms (Android, iOS < 16.2, or disabled by user),
/// methods silently return null/false without throwing.
abstract interface class LiveActivityChannel {
  Future<String?> current();
  Future<String?> start(Map<String, dynamic> payload);
  Future<bool> update(String activityId, Map<String, dynamic> payload);
  Future<void> end(String activityId, Map<String, dynamic> payload);
}

class MethodChannelLiveActivityChannel implements LiveActivityChannel {
  MethodChannelLiveActivityChannel([
    MethodChannel channel = const MethodChannel('rc.liveactivity'),
  ]) : _channel = channel;

  final MethodChannel _channel;

  @override
  Future<String?> current() async {
    try {
      final res = await _channel.invokeMethod<Object?>('current');
      if (res is String && res.isNotEmpty) return res;
      if (res is Map &&
          res['id'] is String &&
          (res['id'] as String).isNotEmpty) {
        return res['id'] as String;
      }
      return null;
    } on PlatformException {
      return null;
    } on MissingPluginException {
      return null;
    }
  }

  @override
  Future<String?> start(Map<String, dynamic> payload) async {
    try {
      final res = await _channel.invokeMethod<Object?>('start', payload);
      if (res is String && res.isNotEmpty) return res;
      if (res is Map &&
          res['id'] is String &&
          (res['id'] as String).isNotEmpty) {
        return res['id'] as String;
      }
      return null;
    } on PlatformException {
      return null;
    } on MissingPluginException {
      return null;
    }
  }

  @override
  Future<bool> update(String activityId, Map<String, dynamic> payload) async {
    try {
      final res = await _channel.invokeMethod<Object?>('update', {
        'id': activityId,
        ...payload,
      });
      return res == true;
    } on PlatformException {
      return false;
    } on MissingPluginException {
      return false;
    }
  }

  @override
  Future<void> end(String activityId, Map<String, dynamic> payload) async {
    try {
      await _channel.invokeMethod<void>('end', {'id': activityId, ...payload});
    } on PlatformException {
      // Unsupported or already ended; ignore silently.
    } on MissingPluginException {
      // Unsupported platform; ignore silently.
    }
  }
}

final liveActivityChannelProvider = Provider<LiveActivityChannel>(
  (ref) => MethodChannelLiveActivityChannel(),
);
