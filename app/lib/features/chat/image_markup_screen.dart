import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';

import 'image_markup_geometry.dart';

/// Full-screen pure-Flutter image markup editor.
///
/// Supports freehand brush, rectangle, arrow, 3 high-contrast colors
/// (red, yellow, blue), undo, clear, and full-resolution PNG export.
class ImageMarkupScreen extends StatefulWidget {
  const ImageMarkupScreen({super.key, required this.imagePath});

  final String imagePath;

  @override
  State<ImageMarkupScreen> createState() => _ImageMarkupScreenState();
}

class _ImageMarkupScreenState extends State<ImageMarkupScreen> {
  ui.Image? _decodedImage;
  String? _loadError;
  bool _exporting = false;

  MarkupTool _tool = MarkupTool.freehand;
  MarkupColor _color = MarkupColor.red;
  final List<MarkupStroke> _strokes = [];
  MarkupStroke? _activeStroke;
  Size _canvasSize = Size.zero;

  @override
  void initState() {
    super.initState();
    _loadImage();
  }

  Future<void> _loadImage() async {
    try {
      final bytes = await File(widget.imagePath).readAsBytes();
      final codec = await ui.instantiateImageCodec(bytes);
      final frame = await codec.getNextFrame();
      if (!mounted) {
        frame.image.dispose();
        return;
      }
      setState(() => _decodedImage = frame.image);
    } catch (_) {
      if (mounted) {
        setState(() => _loadError = 'Không tải được ảnh để chỉnh sửa.');
      }
    }
  }

  @override
  void dispose() {
    _decodedImage?.dispose();
    super.dispose();
  }

  Size get _imageSize {
    final img = _decodedImage;
    if (img == null) return Size.zero;
    return Size(img.width.toDouble(), img.height.toDouble());
  }

  void _onPanStart(DragStartDetails details) {
    final img = _decodedImage;
    if (img == null || _exporting) return;
    final pt = screenToImagePoint(
      details.localPosition,
      canvasSize: _canvasSize,
      imageSize: _imageSize,
    );
    if (pt == null) return;
    setState(() {
      _activeStroke = MarkupStroke(
        tool: _tool,
        color: _color,
        points: [pt],
        strokeWidth: defaultImageStrokeWidth(_imageSize),
      );
    });
  }

  void _onPanUpdate(DragUpdateDetails details) {
    final active = _activeStroke;
    if (active == null || _exporting) return;
    final pt = screenToImagePoint(
      details.localPosition,
      canvasSize: _canvasSize,
      imageSize: _imageSize,
    );
    if (pt == null) return;
    setState(() {
      final nextPoints = active.tool == MarkupTool.freehand
          ? [...active.points, pt]
          : [active.points.first, pt];
      _activeStroke = MarkupStroke(
        tool: active.tool,
        color: active.color,
        points: nextPoints,
        strokeWidth: active.strokeWidth,
      );
    });
  }

  void _onPanEnd(DragEndDetails details) {
    final active = _activeStroke;
    if (active == null) return;
    setState(() {
      _strokes.add(active);
      _activeStroke = null;
    });
  }

  void _undo() {
    if (_strokes.isEmpty || _exporting) return;
    setState(() => _strokes.removeLast());
  }

  void _clear() {
    if (_strokes.isEmpty || _exporting) return;
    setState(() => _strokes.clear());
  }

  Future<void> _exportAndPop() async {
    final img = _decodedImage;
    if (img == null || _exporting) return;
    setState(() => _exporting = true);
    try {
      final bytes = await renderAnnotatedPng(img, _strokes);
      if (!mounted) return;
      Navigator.of(context).pop<Uint8List>(bytes);
    } catch (_) {
      if (!mounted) return;
      setState(() => _exporting = false);
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Không xuất được ảnh đã đánh dấu.')),
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: Colors.black,
      appBar: AppBar(
        backgroundColor: Colors.black,
        foregroundColor: Colors.white,
        leading: TextButton(
          key: const ValueKey('markup-cancel'),
          onPressed: _exporting ? null : () => Navigator.of(context).pop(),
          child: const Text('Huỷ', style: TextStyle(color: Colors.white)),
        ),
        leadingWidth: 72,
        title: const Text('Đánh dấu ảnh', style: TextStyle(fontSize: 16)),
        actions: [
          IconButton(
            key: const ValueKey('markup-undo'),
            tooltip: 'Hoàn tác',
            onPressed: _strokes.isEmpty || _exporting ? null : _undo,
            icon: const Icon(Icons.undo_rounded),
          ),
          IconButton(
            key: const ValueKey('markup-clear'),
            tooltip: 'Xoá hết',
            onPressed: _strokes.isEmpty || _exporting ? null : _clear,
            icon: const Icon(Icons.delete_outline_rounded),
          ),
          TextButton(
            key: const ValueKey('markup-done'),
            onPressed: _decodedImage == null || _exporting
                ? null
                : _exportAndPop,
            child: _exporting
                ? const CupertinoActivityIndicator(color: Colors.white)
                : const Text(
                    'Xong',
                    style: TextStyle(
                      color: Color(0xFF0A84FF),
                      fontWeight: FontWeight.w600,
                      fontSize: 16,
                    ),
                  ),
          ),
        ],
      ),
      body: SafeArea(
        child: Column(
          children: [
            Expanded(
              child: _loadError != null
                  ? Center(
                      child: Text(
                        _loadError!,
                        style: const TextStyle(color: Colors.white70),
                      ),
                    )
                  : _decodedImage == null
                  ? const Center(
                      child: CupertinoActivityIndicator(color: Colors.white),
                    )
                  : LayoutBuilder(
                      builder: (context, constraints) {
                        _canvasSize = constraints.biggest;
                        return GestureDetector(
                          behavior: HitTestBehavior.opaque,
                          onPanStart: _onPanStart,
                          onPanUpdate: _onPanUpdate,
                          onPanEnd: _onPanEnd,
                          child: CustomPaint(
                            size: constraints.biggest,
                            painter: _ImageMarkupPainter(
                              image: _decodedImage!,
                              strokes: _strokes,
                              activeStroke: _activeStroke,
                            ),
                          ),
                        );
                      },
                    ),
            ),
            Container(
              color: const Color(0xFF1C1C1E),
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
              child: Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      _ToolButton(
                        key: const ValueKey('markup-tool-freehand'),
                        icon: Icons.edit_rounded,
                        label: 'Bút',
                        selected: _tool == MarkupTool.freehand,
                        onTap: () =>
                            setState(() => _tool = MarkupTool.freehand),
                      ),
                      const SizedBox(width: 8),
                      _ToolButton(
                        key: const ValueKey('markup-tool-rectangle'),
                        icon: Icons.crop_square_rounded,
                        label: 'Khung',
                        selected: _tool == MarkupTool.rectangle,
                        onTap: () =>
                            setState(() => _tool = MarkupTool.rectangle),
                      ),
                      const SizedBox(width: 8),
                      _ToolButton(
                        key: const ValueKey('markup-tool-arrow'),
                        icon: Icons.north_east_rounded,
                        label: 'Mũi tên',
                        selected: _tool == MarkupTool.arrow,
                        onTap: () => setState(() => _tool = MarkupTool.arrow),
                      ),
                    ],
                  ),
                  Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      for (final color in MarkupColor.values)
                        Padding(
                          padding: const EdgeInsets.only(left: 10),
                          child: GestureDetector(
                            key: ValueKey('markup-color-${color.name}'),
                            onTap: () => setState(() => _color = color),
                            child: Semantics(
                              label: color.label,
                              selected: _color == color,
                              child: Container(
                                width: 28,
                                height: 28,
                                decoration: BoxDecoration(
                                  color: color.color,
                                  shape: BoxShape.circle,
                                  border: Border.all(
                                    color: _color == color
                                        ? Colors.white
                                        : Colors.white24,
                                    width: _color == color ? 3 : 1,
                                  ),
                                ),
                              ),
                            ),
                          ),
                        ),
                    ],
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _ToolButton extends StatelessWidget {
  const _ToolButton({
    super.key,
    required this.icon,
    required this.label,
    required this.selected,
    required this.onTap,
  });

  final IconData icon;
  final String label;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(10),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
        decoration: BoxDecoration(
          color: selected ? const Color(0xFF0A84FF) : Colors.white12,
          borderRadius: BorderRadius.circular(10),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(icon, size: 18, color: Colors.white),
            const SizedBox(width: 4),
            Text(
              label,
              style: const TextStyle(
                color: Colors.white,
                fontSize: 12,
                fontWeight: FontWeight.w500,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _ImageMarkupPainter extends CustomPainter {
  const _ImageMarkupPainter({
    required this.image,
    required this.strokes,
    required this.activeStroke,
  });

  final ui.Image image;
  final List<MarkupStroke> strokes;
  final MarkupStroke? activeStroke;

  @override
  void paint(Canvas canvas, Size size) {
    final imageSize = Size(image.width.toDouble(), image.height.toDouble());
    final dst = computeContainedImageRect(size, imageSize);
    if (dst.isEmpty) return;
    final src = Rect.fromLTWH(0, 0, imageSize.width, imageSize.height);
    canvas.drawImageRect(image, src, dst, Paint());

    final scale = dst.width / imageSize.width;
    canvas.save();
    canvas.clipRect(dst);
    for (final stroke in strokes) {
      paintMarkupStroke(canvas, stroke, scale: scale, offset: dst.topLeft);
    }
    if (activeStroke != null) {
      paintMarkupStroke(
        canvas,
        activeStroke!,
        scale: scale,
        offset: dst.topLeft,
      );
    }
    canvas.restore();
  }

  @override
  bool shouldRepaint(covariant _ImageMarkupPainter oldDelegate) => true;
}

/// Renders [image] and [strokes] at the image's original pixel resolution and
/// returns PNG bytes without mutating the original source file.
Future<Uint8List> renderAnnotatedPng(
  ui.Image image,
  List<MarkupStroke> strokes,
) async {
  final recorder = ui.PictureRecorder();
  final canvas = Canvas(recorder);
  canvas.drawImage(image, Offset.zero, Paint());
  for (final stroke in strokes) {
    paintMarkupStroke(canvas, stroke, scale: 1.0);
  }
  final picture = recorder.endRecording();
  final rendered = await picture.toImage(image.width, image.height);
  try {
    final byteData = await rendered.toByteData(format: ui.ImageByteFormat.png);
    if (byteData == null) {
      throw StateError('Failed to encode annotated image as PNG');
    }
    return byteData.buffer.asUint8List();
  } finally {
    rendered.dispose();
    picture.dispose();
  }
}
