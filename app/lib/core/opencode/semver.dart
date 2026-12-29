const minSupportedOpencode = '1.19.0';

/// Newest opencode release whose v2 protocol the app's tests cover.
const maxTestedOpencode = '2.4.4';

enum OpencodeProtocol { v1, v2 }

/// `installed` is the CLI on disk, `running` the server on port 4096.
enum OpencodeUpdateState { current, stale, unknown }

class OpencodeUpdateStatus {
  const OpencodeUpdateStatus({
    this.installed,
    this.running,
    required this.state,
  });

  final String? installed;
  final String? running;
  final OpencodeUpdateState state;

  static const unknown = OpencodeUpdateStatus(
    state: OpencodeUpdateState.unknown,
  );

  bool get stale => state == OpencodeUpdateState.stale;

  /// Only an upgrade is applied automatically. When the running server is
  /// newer than the installed binary, a restart would downgrade it.
  bool get upgrade => stale && newerSemver(installed, running);

  factory OpencodeUpdateStatus.compare({String? installed, String? running}) =>
      OpencodeUpdateStatus(
        installed: installed,
        running: running,
        state: compareOpencodeVersions(installed: installed, running: running),
      );
}

/// Pure comparison of the installed CLI version and the running server's.
OpencodeUpdateState compareOpencodeVersions({
  required String? installed,
  required String? running,
}) {
  if (installed == null || running == null) return OpencodeUpdateState.unknown;
  try {
    final order = SemanticVersion.parse(installed)
        .compareTo(SemanticVersion.parse(running));
    return order == 0 ? OpencodeUpdateState.current : OpencodeUpdateState.stale;
  } on FormatException {
    return OpencodeUpdateState.unknown;
  }
}

/// True when [value] parses and is strictly newer than [other].
bool newerSemver(String? value, String? other) {
  if (value == null || other == null) return false;
  try {
    return SemanticVersion.parse(value)
            .compareTo(SemanticVersion.parse(other)) >
        0;
  } on FormatException {
    return false;
  }
}

class OpencodeVersion {
  OpencodeVersion(this.value, this.semanticVersion)
    : protocol = semanticVersion.major >= 2
          ? OpencodeProtocol.v2
          : OpencodeProtocol.v1;

  final String value;
  final SemanticVersion semanticVersion;
  final OpencodeProtocol protocol;

  static final _outputPattern = RegExp(
    r'(?<![0-9A-Za-z])v?(0|[1-9]\d*)\.(0|[1-9]\d*)\.(0|[1-9]\d*)'
    r'(?:-([0-9A-Za-z.-]+))?(?:\+[0-9A-Za-z.-]+)?(?![0-9A-Za-z])',
  );

  static OpencodeVersion? parseOutput(String output) {
    final match = _outputPattern.firstMatch(output.trim());
    if (match == null) return null;
    final rawVersion = match.group(0)!.replaceFirst(RegExp(r'^v'), '');
    final semanticVersion = SemanticVersion.parse(rawVersion);
    return OpencodeVersion(rawVersion, semanticVersion);
  }
}

class SemanticVersion implements Comparable<SemanticVersion> {
  const SemanticVersion({
    required this.major,
    required this.minor,
    required this.patch,
    this.prerelease = const [],
  });

  final int major;
  final int minor;
  final int patch;
  final List<String> prerelease;

  static final _pattern = RegExp(
    r'^v?(0|[1-9]\d*)\.(0|[1-9]\d*)\.(0|[1-9]\d*)'
    r'(?:-([0-9A-Za-z.-]+))?(?:\+[0-9A-Za-z.-]+)?$',
  );

  factory SemanticVersion.parse(String value) {
    final match = _pattern.firstMatch(value.trim());
    if (match == null) throw FormatException('Semver không hợp lệ: $value');
    final prerelease = match.group(4);
    return SemanticVersion(
      major: int.parse(match.group(1)!),
      minor: int.parse(match.group(2)!),
      patch: int.parse(match.group(3)!),
      prerelease: prerelease == null ? const [] : prerelease.split('.'),
    );
  }

  @override
  int compareTo(SemanticVersion other) {
    for (final pair in [
      (major, other.major),
      (minor, other.minor),
      (patch, other.patch),
    ]) {
      final order = pair.$1.compareTo(pair.$2);
      if (order != 0) return order;
    }
    if (prerelease.isEmpty || other.prerelease.isEmpty) {
      if (prerelease.isEmpty && other.prerelease.isEmpty) return 0;
      return prerelease.isEmpty ? 1 : -1;
    }
    final sharedLength = prerelease.length < other.prerelease.length
        ? prerelease.length
        : other.prerelease.length;
    for (var index = 0; index < sharedLength; index++) {
      final left = prerelease[index];
      final right = other.prerelease[index];
      if (left == right) continue;
      final leftNumber = int.tryParse(left);
      final rightNumber = int.tryParse(right);
      if (leftNumber != null && rightNumber != null) {
        return leftNumber.compareTo(rightNumber);
      }
      if (leftNumber != null) return -1;
      if (rightNumber != null) return 1;
      return left.compareTo(right);
    }
    return prerelease.length.compareTo(other.prerelease.length);
  }
}

int compareSemver(String left, String right) =>
    SemanticVersion.parse(left).compareTo(SemanticVersion.parse(right));
