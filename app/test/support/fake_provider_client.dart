import 'package:remote_cli/core/opencode/opencode_client.dart';

class FakeProviderClient extends OpencodeClient {
  FakeProviderClient() : super(baseUrl: Uri.parse('http://127.0.0.1:1'));

  List<OpencodeProject> projectList = [
    OpencodeProject(id: 'p', worktree: '/fixture/project'),
  ];
  List<OpencodeSession>? globalList = [];
  final directorySessions = <String, List<OpencodeSession>>{};
  final statuses = <String?, Map<String, OpencodeSessionStatus>>{};
  final permissions = <String?, List<PendingRequest>>{};
  final questions = <String?, List<PendingRequest>>{};
  final checkedDirectories = <String?>[];
  final providers = <String, Set<String>>{};
  final failedDirectories = <String?>{};
  bool failDiscovery = false;
  int disposeCalls = 0;
  void Function()? onDispose;

  @override
  Future<List<OpencodeProject>> projects() async {
    if (failDiscovery) throw StateError('Fixture discovery failed');
    return projectList;
  }

  @override
  Future<List<OpencodeSession>?> globalSessions() async => globalList;

  @override
  Future<List<OpencodeSession>> sessions(String directory) async =>
      directorySessions[directory] ?? [];

  @override
  Future<Map<String, OpencodeSessionStatus>> sessionStatus({
    String? directory,
  }) async {
    checkedDirectories.add(directory);
    if (failedDirectories.contains(directory)) {
      throw StateError('Fixture status unavailable');
    }
    return statuses[directory] ?? {};
  }

  @override
  Future<List<PendingRequest>> pendingPermissions({String? directory}) async =>
      permissions[directory] ?? [];

  @override
  Future<List<PendingRequest>> pendingQuestions({String? directory}) async =>
      questions[directory] ?? [];

  @override
  Future<void> disposeProviders() async {
    disposeCalls++;
    onDispose?.call();
  }

  @override
  Future<Map<String, Set<String>>> configuredProviders() async => providers;
}
