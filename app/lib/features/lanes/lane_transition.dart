import '../../core/opencode/opencode_event.dart';
import 'lane_state.dart';

class LaneTransition {
  const LaneTransition({
    required this.event,
    required this.before,
    required this.after,
  });
  final OpencodeEvent event;
  final LaneState before;
  final LaneState after;
}
