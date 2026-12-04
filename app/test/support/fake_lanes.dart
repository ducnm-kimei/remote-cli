import 'dart:async';

import 'package:remote_cli/core/opencode/opencode_client.dart';
import 'package:remote_cli/core/opencode/opencode_event.dart';
import 'package:remote_cli/core/opencode/sse_client.dart';
import 'package:remote_cli/features/lanes/lane_reducer.dart';
import 'package:remote_cli/features/lanes/lane_state.dart';
import 'package:remote_cli/features/lanes/lanes_controller.dart';

class FakeLaneClient extends OpencodeClient {
  FakeLaneClient() : super(baseUrl: Uri.parse('http://127.0.0.1:12345'));

  List<OpencodeProject> projectList = [];
  Map<String, List<OpencodeSession>> sessionLists = {};
  Map<String, OpencodeSessionStatus> statuses = {};
  List<PendingRequest> permissions = [];
  List<PendingRequest> questions = [];
  final statusDirectories = <String?>[];
  final permissionDirectories = <String?>[];
  final questionDirectories = <String?>[];
  int snapshots = 0;
  bool failSnapshot = false;
  Completer<List<OpencodeProject>>? nextProjects;

  @override
  Future<List<OpencodeProject>> projects() async {
    snapshots++;
    if (failSnapshot) throw StateError('Offline');
    final pending = nextProjects;
    nextProjects = null;
    return pending == null ? projectList : pending.future;
  }

  @override
  Future<List<OpencodeSession>> sessions(String directory) async =>
      sessionLists[directory] ?? [];

  @override
  Future<Map<String, OpencodeSessionStatus>> sessionStatus({
    String? directory,
  }) async {
    statusDirectories.add(directory);
    return statuses;
  }

  @override
  Future<List<PendingRequest>> pendingPermissions({String? directory}) async {
    permissionDirectories.add(directory);
    return permissions;
  }

  @override
  Future<List<PendingRequest>> pendingQuestions({String? directory}) async {
    questionDirectories.add(directory);
    return questions;
  }

  @override
  Future<OpencodeSession> createSession(
    String directory, {
    String? title,
    bool askToolPermission = false,
  }) async => OpencodeSession(
    id: 'ses_created',
    projectId: projectList.first.id,
    directory: directory,
    title: title ?? 'Default title',
  );
}

class FakeSseClient extends SseClient {
  FakeSseClient(Uri uri) : super(baseUrl: uri);

  final controller = StreamController<OpencodeEvent>(sync: true);
  bool closed = false;

  @override
  Stream<OpencodeEvent> get events => controller.stream;

  void emit(OpencodeEvent event) => controller.add(event);

  @override
  Future<void> close() async {
    closed = true;
    await controller.close();
  }
}

class FakeLanesController extends LanesController {
  FakeLanesController(super.serverId, this.initial);

  final LaneState initial;
  int refreshCalls = 0;
  bool failCreate = false;
  final creations = <({String directory, String? title})>[];
  final eventController = StreamController<OpencodeEvent>.broadcast(sync: true);

  @override
  Stream<OpencodeEvent> get events => eventController.stream;

  void emitEvent(OpencodeEvent event) => eventController.add(event);

  @override
  LaneState build() {
    ref.onDispose(() => unawaited(eventController.close()));
    return initial;
  }

  void emit(LaneState next) => state = next;

  @override
  Future<void> refresh() async => refreshCalls++;

  @override
  Future<OpencodeSession> createLane(String directory, {String? title}) async {
    if (failCreate) throw StateError('Offline');
    creations.add((directory: directory, title: title));
    final session = OpencodeSession(
      id: 'ses_created',
      projectId: initial.projects.firstWhere((p) => p.worktree == directory).id,
      directory: directory,
      title: title ?? 'Default title',
    );
    state = apply(
      state,
      OpencodeEvent(
        type: 'session.created',
        properties: {'info': session.toJson()},
      ),
    );
    return session;
  }
}
