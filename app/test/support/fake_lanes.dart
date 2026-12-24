import 'dart:async';
import 'dart:io';

import 'package:remote_cli/core/agents/agent_backend_id.dart';

import 'package:remote_cli/core/opencode/opencode_client.dart';
import 'package:remote_cli/core/opencode/opencode_event.dart';
import 'package:remote_cli/core/opencode/sse_client.dart';
import 'package:remote_cli/core/opencode/semver.dart';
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
  Map<String, List<OpencodeTodo>> todoLists = {};
  final todoRequests = <({String sessionId, String directory})>[];
  final statusDirectories = <String?>[];
  final permissionDirectories = <String?>[];
  final questionDirectories = <String?>[];
  int snapshots = 0;
  bool failSnapshot = false;
  bool archiveSupported = true;
  final updates =
      <
        ({
          String id,
          String directory,
          String? title,
          DateTime? archivedAt,
          bool restore,
        })
      >[];
  final deletions = <({String id, String directory})>[];
  final creations = <({String directory, String? title})>[];
  final sessionPostRequests =
      <({String method, String path, String directory, String? title})>[];
  final sentPrompts = <Map<String, dynamic>>[];
  Completer<List<OpencodeProject>>? nextProjects;

  @override
  Future<Object?> request(
    String method,
    String path, {
    Map<String, String> query = const {},
    Map<String, dynamic>? body,
    Duration? requestTimeout,
    Future<void>? cancelWhen,
    void Function(HttpHeaders)? onResponse,
  }) async {
    final all = sessionLists.values.expand((rows) => rows).toList();
    Object? value;
    if (method == 'GET' && path == '/session') {
      value = all
          .where((row) => row.parentId == query['parentID'])
          .map((row) => row.toJson())
          .toList();
    } else if (method == 'GET' && path.endsWith('/children')) {
      value = all
          .where((row) => row.parentId == path.split('/')[2])
          .map((row) => row.toJson())
          .toList();
    } else if (method == 'GET' && path.startsWith('/session/')) {
      final id = path.split('/')[2];
      final row = all.where((row) => row.id == id).firstOrNull;
      if (row == null) throw OpencodeHttpException(404, method, path);
      value = row.toJson();
    } else {
      throw StateError('Unexpected metadata request: $method $path');
    }
    return protocol == OpencodeProtocol.v1 ? value : {'data': value};
  }

  @override
  Future<List<OpencodeProject>> projects() async {
    snapshots++;
    if (failSnapshot) throw StateError('Offline');
    final pending = nextProjects;
    nextProjects = null;
    return pending == null ? projectList : pending.future;
  }

  @override
  Future<List<OpencodeSession>?> globalSessions() async => null;

  @override
  Future<List<OpencodeSession>> sessions(String directory) async =>
      sessionLists[directory] ?? [];

  @override
  Future<MessagePage> messagePage(
    String sessionId, {
    required String directory,
    int? limit = 100,
    String? before,
  }) async => MessagePage(messages: const []);

  @override
  Future<Map<String, OpencodeSessionStatus>> sessionStatus({
    String? directory,
  }) async {
    statusDirectories.add(directory);
    return statuses;
  }

  @override
  Future<List<OpencodeTodo>> todos(
    String sessionId, {
    required String directory,
  }) async {
    todoRequests.add((sessionId: sessionId, directory: directory));
    return todoLists[sessionId] ?? const [];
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
  }) async {
    creations.add((directory: directory, title: title));
    sessionPostRequests.add((
      method: 'POST',
      path: '/session',
      directory: directory,
      title: title,
    ));
    return OpencodeSession(
      id: 'ses_created',
      projectId: projectList.firstOrNull?.id ?? 'global',
      directory: directory,
      title: title ?? 'Default title',
    );
  }

  @override
  Future<bool> supportsSessionArchive() async => archiveSupported;

  @override
  Future<OpencodeSession> updateSession(
    String id, {
    required String directory,
    String? title,
    DateTime? archivedAt,
    bool restore = false,
  }) async {
    updates.add((
      id: id,
      directory: directory,
      title: title,
      archivedAt: archivedAt,
      restore: restore,
    ));
    final current = sessionLists[directory]
        ?.where((session) => session.id == id)
        .firstOrNull;
    return OpencodeSession(
      id: id,
      projectId: current?.projectId ?? projectList.first.id,
      directory: directory,
      title: title ?? current?.title ?? 'Session',
      updatedAt: DateTime.now().toUtc(),
      archivedAt: restore ? null : archivedAt ?? current?.archivedAt,
    );
  }

  @override
  Future<void> deleteSession(String id, {required String directory}) async {
    deletions.add((id: id, directory: directory));
  }

  @override
  Future<void> promptAsync(
    String sessionId, {
    required String directory,
    required String text,
    String? messageId,
    ChatModel? model,
    String? agent,
    String? system,
    Map<String, bool>? tools,
    bool noReply = false,
  }) async {
    sentPrompts.add({
      'sessionId': sessionId,
      'directory': directory,
      'text': text,
      'model': model?.toJson(),
      'agent': agent,
      'system': system,
    });
  }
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
  Future<void> refresh({bool silent = false}) async => refreshCalls++;

  @override
  Future<OpencodeSession> createLane(
    String directory, {
    String? title,
    AgentBackendId backend = AgentBackendId.opencode,
    String? account,
  }) async {
    if (failCreate) throw StateError('Offline');
    creations.add((directory: directory, title: title));
    final session = OpencodeSession(
      id: 'ses_created',
      projectId: initial.projects
          .firstWhere((p) => state.normalizeDirectory(p.worktree) == directory)
          .id,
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
