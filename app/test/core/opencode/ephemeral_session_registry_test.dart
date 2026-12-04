import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cli/core/opencode/ephemeral_session_provider.dart';
import 'package:remote_cli/core/opencode/ephemeral_session_registry.dart';

void main() {
  test('known temporary titles and newly used prefixes remain hidden', () {
    final registry = EphemeralSessionRegistry();
    addTearDown(registry.dispose);
    for (final prefix in temporarySessionTitlePrefixes) {
      expect(registry.isEphemeral('unregistered', title: '$prefix-123'), true);
    }
    registry.beginTemporary('another-temporary-prompt');
    registry.beginTemporary('another-temporary-prompt');
    registry.endTemporary('another-temporary-prompt');
    expect(registry.pendingPrefixes, {'another-temporary-prompt'});
    registry.endTemporary('another-temporary-prompt');
    expect(registry.pendingPrefixes, isEmpty);
    expect(
      registry.isEphemeral(
        'unregistered',
        title: 'another-temporary-prompt-123',
      ),
      true,
    );
    expect(registry.isEphemeral('normal', title: 'Work on API keys'), false);
  });

  testWidgets('registered IDs survive renaming and expire 30s after deletion', (
    tester,
  ) async {
    final registry = EphemeralSessionRegistry();
    registry.register('tmp');
    expect(registry.isEphemeral('tmp', title: 'Renamed by the model'), true);
    await tester.pump(const Duration(minutes: 1));
    expect(registry.sessionIds, {'tmp'});
    registry.unregister('tmp');
    await tester.pump(const Duration(seconds: 29));
    expect(registry.sessionIds, {'tmp'});
    await tester.pump(const Duration(seconds: 1));
    expect(registry.sessionIds, isEmpty);
    registry.dispose();
  });

  testWidgets(
    'registering again cancels retirement; providers isolate servers',
    (tester) async {
      final container = ProviderContainer();
      final a = container.read(ephemeralSessionRegistryProvider('a'));
      final b = container.read(ephemeralSessionRegistryProvider('b'));
      a.register('same-id');
      a.markHandoffTarget('next');
      a.unregister('same-id');
      await tester.pump(const Duration(seconds: 20));
      a.register('same-id');
      await tester.pump(const Duration(seconds: 20));
      expect(a.sessionIds, {'same-id'});
      expect(a.handoffTargetIds, {'next'});
      expect(b.sessionIds, isEmpty);
      expect(b.handoffTargetIds, isEmpty);
      expect(a.isEphemeral('next', title: 'Lane (tiếp 1)'), false);
      container.dispose();
    },
  );
}
