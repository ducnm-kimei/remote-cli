import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

class ClipboardImageData {
  const ClipboardImageData({
    required this.bytes,
    required this.filename,
    required this.mimeType,
  });

  final Uint8List bytes;
  final String filename;
  final String mimeType;
}

abstract interface class ClipboardImageService {
  Future<bool> hasImage();
  Future<ClipboardImageData?> readImage();
}

final clipboardImageServiceProvider = Provider<ClipboardImageService>(
  (ref) => MethodChannelClipboardImageService(),
);

class MethodChannelClipboardImageService implements ClipboardImageService {
  MethodChannelClipboardImageService([
    MethodChannel channel = const MethodChannel('rc.clipboard'),
  ]) : _channel = channel;

  final MethodChannel _channel;

  @override
  Future<bool> hasImage() async {
    try {
      final result = await _channel.invokeMethod<bool>('hasImage');
      return result == true;
    } on PlatformException {
      return false;
    } on MissingPluginException {
      return false;
    }
  }

  @override
  Future<ClipboardImageData?> readImage() async {
    try {
      final raw = await _channel.invokeMethod<Object?>('readImage');
      if (raw is! Map) return null;
      final bytes = raw['bytes'];
      if (bytes is! Uint8List || bytes.isEmpty) return null;
      final filename =
          raw['filename'] is String && (raw['filename'] as String).isNotEmpty
          ? raw['filename'] as String
          : 'clipboard.jpg';
      final mimeType =
          raw['mimeType'] is String && (raw['mimeType'] as String).isNotEmpty
          ? raw['mimeType'] as String
          : 'image/jpeg';
      return ClipboardImageData(
        bytes: bytes,
        filename: filename,
        mimeType: mimeType,
      );
    } on PlatformException {
      return null;
    } on MissingPluginException {
      return null;
    }
  }
}
