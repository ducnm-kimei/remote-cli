import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:image_picker/image_picker.dart';

abstract interface class ChatImagePicker {
  Future<List<XFile>> pickGallery();
  Future<XFile?> pickCamera();
}

final chatImagePickerProvider = Provider<ChatImagePicker>(
  (ref) => PlatformChatImagePicker(),
);

class PlatformChatImagePicker implements ChatImagePicker {
  PlatformChatImagePicker([ImagePicker? picker]) : _picker = picker ?? ImagePicker();

  final ImagePicker _picker;

  @override
  Future<List<XFile>> pickGallery() => _picker.pickMultiImage(
    imageQuality: 85,
    maxWidth: 2048,
    maxHeight: 2048,
  );

  @override
  Future<XFile?> pickCamera() => _picker.pickImage(
    source: ImageSource.camera,
    imageQuality: 85,
    maxWidth: 2048,
    maxHeight: 2048,
  );
}

String? imageMimeType(String filename) {
  final extension = filename.split('.').last.toLowerCase();
  return switch (extension) {
    'jpg' || 'jpeg' => 'image/jpeg',
    'png' => 'image/png',
    'webp' => 'image/webp',
    'gif' => 'image/gif',
    'heic' || 'heif' => 'image/heic',
    _ => null,
  };
}

String imageFileName(XFile image) {
  final name = image.name;
  if (imageMimeType(name) != null) return name;
  final extension = switch (image.mimeType) {
    'image/jpeg' => 'jpg',
    'image/png' => 'png',
    'image/webp' => 'webp',
    'image/gif' => 'gif',
    'image/heic' => 'heic',
    _ => null,
  };
  if (extension == null) return name;
  return name.isEmpty ? 'image.$extension' : '$name.$extension';
}
