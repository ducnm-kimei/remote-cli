import 'package:remote_cli/core/opencode/onboarding_models.dart';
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
  final connected = <String>{};
  final failedDirectories = <String?>{};
  final failedPermissions = <String?>{};
  final failedQuestions = <String?>{};
  bool failDiscovery = false;
  bool failGlobalDiscovery = false;
  bool failVerification = false;
  bool failDispose = false;
  int disposeCalls = 0;
  void Function()? onDispose;

  @override
  Future<List<OpencodeProject>> projects() async {
    if (failDiscovery) throw StateError('Fixture discovery failed');
    return projectList;
  }

  @override
  Future<List<OpencodeSession>?> globalSessions() async {
    if (failGlobalDiscovery) throw StateError('Fixture discovery failed');
    return globalList;
  }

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
  Future<List<PendingRequest>> pendingPermissions({String? directory}) async {
    if (failedPermissions.contains(directory)) {
      throw StateError('Fixture permissions unavailable');
    }
    return permissions[directory] ?? [];
  }

  @override
  Future<List<PendingRequest>> pendingQuestions({String? directory}) async {
    if (failedQuestions.contains(directory)) {
      throw StateError('Fixture questions unavailable');
    }
    return questions[directory] ?? [];
  }

  @override
  Future<ProviderCatalog> providerCatalog() async =>
      ProviderCatalog.fromJson({'connected': connected.toList(), 'all': []});

  @override
  Future<void> disposeProviders() async {
    disposeCalls++;
    if (failDispose) throw StateError('Fixture reload failed');
    onDispose?.call();
  }

  @override
  Future<Map<String, Set<String>>> configuredProviders() async {
    if (failVerification) throw StateError('Fixture verification failed');
    return providers;
  }
}
