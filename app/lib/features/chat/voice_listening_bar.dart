import 'dart:math' as math;

import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';

import '../../core/speech/speech_service.dart';
import '../../ui/theme/ios_theme.dart';

/// Compact dictation status bar shown above the chat composer while listening.
class VoiceListeningBar extends StatelessWidget {
  const VoiceListeningBar({
    super.key,
    required this.state,
    required this.onToggleLocale,
    required this.onCancel,
    required this.onStop,
  });

  final SpeechSessionState state;
  final VoidCallback onToggleLocale;
  final VoidCallback onCancel;
  final VoidCallback onStop;

  String _formatElapsed(Duration d) {
    final minutes = d.inMinutes.toString().padLeft(2, '0');
    final seconds = (d.inSeconds % 60).toString().padLeft(2, '0');
    return '$minutes:$seconds';
  }

  @override
  Widget build(BuildContext context) {
    final accent = IosColors.resolve(IosColors.accent, context);
    final secondary = IosColors.resolve(IosColors.secondaryLabel, context);
    final bg = IosColors.resolve(IosColors.groupedBackground, context);

    return Container(
      key: const ValueKey('voice-listening-bar'),
      margin: const EdgeInsets.only(bottom: 6),
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
      decoration: BoxDecoration(
        color: bg,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(
          color: IosColors.resolve(IosColors.separator, context),
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          Row(
            children: [
              _WaveformIndicator(level: state.soundLevel, color: accent),
              const SizedBox(width: 8),
              Text(
                _formatElapsed(state.elapsed),
                key: const ValueKey('voice-elapsed'),
                style: TextStyle(
                  fontSize: 13,
                  fontWeight: FontWeight.w600,
                  fontFeatures: const [FontFeature.tabularFigures()],
                  color: accent,
                ),
              ),
              const SizedBox(width: 8),
              CupertinoButton(
                key: const ValueKey('voice-locale-toggle'),
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
                minimumSize: const Size(0, 26),
                color: accent.withValues(alpha: 0.14),
                borderRadius: BorderRadius.circular(8),
                onPressed: onToggleLocale,
                child: Text(
                  state.localeId == 'vi-VN' ? 'VI' : 'EN',
                  style: TextStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.w700,
                    color: accent,
                  ),
                ),
              ),
              const Spacer(),
              CupertinoButton(
                key: const ValueKey('voice-cancel'),
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
                minimumSize: const Size(0, 28),
                onPressed: onCancel,
                child: Text(
                  'Huỷ',
                  style: TextStyle(fontSize: 13, color: secondary),
                ),
              ),
              CupertinoButton(
                key: const ValueKey('voice-stop'),
                padding: const EdgeInsets.symmetric(
                  horizontal: 10,
                  vertical: 2,
                ),
                minimumSize: const Size(0, 28),
                color: const Color(0xFFFF3B30),
                borderRadius: BorderRadius.circular(14),
                onPressed: onStop,
                child: const Text(
                  'Dừng',
                  style: TextStyle(
                    fontSize: 13,
                    fontWeight: FontWeight.w600,
                    color: Colors.white,
                  ),
                ),
              ),
            ],
          ),
          if (state.partialText.trim().isNotEmpty)
            Padding(
              padding: const EdgeInsets.only(top: 6),
              child: Text(
                state.partialText,
                key: const ValueKey('voice-partial-preview'),
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 13,
                  fontStyle: FontStyle.italic,
                  color: secondary.withValues(alpha: 0.78),
                ),
              ),
            ),
        ],
      ),
    );
  }
}

class _WaveformIndicator extends StatelessWidget {
  const _WaveformIndicator({required this.level, required this.color});

  final double level;
  final Color color;

  @override
  Widget build(BuildContext context) {
    final clamped = level.clamp(0.0, 1.0);
    const multipliers = [0.45, 0.85, 1.0, 0.7, 0.5];
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        for (var i = 0; i < multipliers.length; i++)
          AnimatedContainer(
            duration: const Duration(milliseconds: 90),
            margin: const EdgeInsets.symmetric(horizontal: 1.5),
            width: 3,
            height: 5 + math.max(2, clamped * 15 * multipliers[i]),
            decoration: BoxDecoration(
              color: color,
              borderRadius: BorderRadius.circular(2),
            ),
          ),
      ],
    );
  }
}
