import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cli/core/opencode/semver.dart';

void main() {
  test('compares numeric semver components instead of strings', () {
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
