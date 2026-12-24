import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cli/core/opencode/semver.dart';

void main() {
  test('compares installed and running releases, ignoring build metadata', () {
    for (final (installed, running, state) in [
      ('v2.5.1+build.5', '2.5.1', OpencodeUpdateState.current),
      ('2.5.1', '1.19.6', OpencodeUpdateState.stale),
      ('1.19.6', '2.5.1', OpencodeUpdateState.stale),
      ('2.5.1-rc.2', '2.5.1-rc.2', OpencodeUpdateState.current),
      ('2.5.1-rc.2', '2.5.1', OpencodeUpdateState.stale),
      (null, '2.5.1', OpencodeUpdateState.unknown),
      ('2.5.1', 'not a version', OpencodeUpdateState.unknown),
    ]) {
      expect(
        compareOpencodeVersions(installed: installed, running: running),
        state,
      );
    }
    expect(
      OpencodeUpdateStatus.compare(
        installed: '2.5.1-rc.10',
        running: '2.5.1-rc.2',
      ).upgrade,
      isTrue,
    );
    expect(
      OpencodeUpdateStatus.compare(
        installed: '1.19.6',
        running: '2.5.1',
      ).upgrade,
      isFalse,
    );
  });
  test('compares numeric semver components instead of strings', () {
    expect(compareSemver('1.5.9', '1.5.10'), lessThan(0));
    expect(compareSemver('1.5.10', '1.5.9'), greaterThan(0));
    expect(compareSemver('1.9.0', '1.19.0'), lessThan(0));
    expect(compareSemver('1.20.0', '1.19.0'), greaterThan(0));
    expect(compareSemver('1.19.0', '1.19.0'), 0);
  });

  test('release versions are newer than prereleases', () {
    expect(compareSemver('1.19.0-rc.2', '1.19.0-rc.10'), lessThan(0));
    expect(compareSemver('1.19.0-rc.10', '1.19.0'), lessThan(0));
    expect(compareSemver('v1.19.0+build.5', '1.19.0'), 0);
  });

  test('rejects malformed version strings', () {
    expect(
      () => compareSemver('1.19', minSupportedOpencode),
      throwsFormatException,
    );
  });

  test('parses CLI version output and selects protocol by major version', () {
    final v2 = OpencodeVersion.parseOutput('opencode v2.4.4');
    expect(v2?.value, '2.4.4');
    expect(v2?.protocol, OpencodeProtocol.v2);

    final v1 = OpencodeVersion.parseOutput('1.19.6');
    expect(v1?.value, '1.19.6');
    expect(v1?.protocol, OpencodeProtocol.v1);
    expect(OpencodeVersion.parseOutput('version unknown'), isNull);
  });
}
