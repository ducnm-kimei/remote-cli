import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cli/core/agents/agent_backend_id.dart';
import 'package:remote_cli/core/agents/backend_capabilities.dart';
import 'package:remote_cli/core/bridge/models.dart';

void main() {
  test('force archive needs the explicit new server capability', () {
    expect(const BackendCapabilities.opencode().forceArchive, isTrue);
    expect(
      BackendCapabilities.bridge(AgentBackendId.claude, {
        'archive': true,
        'forceArchive': true,
      }).forceArchive,
      isTrue,
    );
    expect(
      BackendCapabilities.bridge(AgentBackendId.claude, {
        'archive': true,
      }).forceArchive,
      isFalse,
    );
    expect(
      BackendCapabilities.bridge(AgentBackendId.claude, null).forceArchive,
      isFalse,
    );
  });

  test('Codex requires the verified protocol and keeps unsupported features disabled', () {
    for (final values in <Map<String, dynamic>?>[
      null,
      {},
      {
        'sessions': true,
        'history': true,
        'prompt': true,
        'interrupt': true,
        'permissions': true,
        'models': true,
        'imageInput': true,
      },
    ]) {
      final caps = BackendCapabilities.bridge(AgentBackendId.codex, values);
      expect([
        caps.sessions,
        caps.history,
        caps.prompt,
        caps.interrupt,
        caps.permissions,
        caps.models,
        caps.agents,
        caps.handoff,
        caps.rename,
        caps.delete,
        caps.imageInput,
      ], everyElement(isFalse));
    }
    expect(backendForSession('codex:fixture-thread'), AgentBackendId.codex);
    expect(AgentBackendId.parse('future-cli'), isNull);
    final supported = BackendCapabilities.bridge(AgentBackendId.codex, {
      'protocol': 'app-server-v2-0.161.0',
      'sessions': true,
      'history': true,
      'prompt': true,
      'interrupt': true,
      'permissions': true,
      'models': true,
      'imageInput': true,
      'rename': true,
      'delete': true,
      'agents': true,
      'handoff': true,
      'archive': true,
    });
    expect([
      supported.sessions,
      supported.history,
      supported.prompt,
      supported.interrupt,
      supported.permissions,
      supported.models,
      supported.imageInput,
      supported.rename,
      supported.delete,
      supported.archive,
    ], everyElement(isTrue));
    expect([supported.handoff, supported.agents], everyElement(isFalse));
    for (final key in [
      'sessions',
      'history',
      'prompt',
      'interrupt',
      'permissions',
      'models',
      'imageInput',
      'rename',
      'delete',
      'archive',
    ]) {
      final caps = BackendCapabilities.bridge(AgentBackendId.codex, {
        'protocol': 'app-server-v2-0.161.0',
        key: true,
      });
      expect(
        {
          'sessions': caps.sessions,
          'history': caps.history,
          'prompt': caps.prompt,
          'interrupt': caps.interrupt,
          'permissions': caps.permissions,
          'models': caps.models,
          'imageInput': caps.imageInput,
          'rename': caps.rename,
          'delete': caps.delete,
          'archive': caps.archive,
        }.entries.where((entry) => entry.value).map((entry) => entry.key),
        [key],
      );
    }
  });

  test(
    'info keeps distinct capabilities and unknown login for each backend',
    () {
      final info = BridgeInfo.fromJson({
        'version': '1.0.0',
        'pid': 42,
        'backends': [
          {
            'id': 'claude',
            'installed': true,
            'loggedIn': true,
            'capabilities': {
              'sessions': true,
              'prompt': true,
              'interrupt': true,
              'models': true,
              'stream': true,
              'resume': true,
              'permissions': true,
              'history': true,
              'permissionMode': 'interactive',
            },
          },
          {
            'id': 'antigravity',
            'installed': true,
            'version': '1.5.25',
            'capabilities': {
              'sessions': true,
              'prompt': true,
              'interrupt': true,
              'models': false,
              'stream': true,
              'resume': true,
              'permissions': true,
              'history': true,
              'permissionMode': 'interactive',
              'futureFeature': true,
            },
          },
        ],
      });
      final claude = info.backends.first;
      final agy = info.backends.last;
      expect(claude.capabilities!.permissions, isTrue);
      expect(agy.loggedIn, isNull);
      final capabilities = agy.capabilities!;
      expect(capabilities.sessions, isTrue);
      expect(capabilities.prompt, isTrue);
      expect(capabilities.interrupt, isTrue);
      expect(capabilities.models, isFalse);
      expect(capabilities.stream, isTrue);
      expect(capabilities.resume, isTrue);
      expect(capabilities.permissions, isTrue);
      expect(capabilities.history, isTrue);
      expect(capabilities.permissionMode, 'interactive');
      expect(capabilities['futureFeature'], isTrue);
      for (final backend in info.backends) {
        final app = BackendCapabilities.bridge(
          AgentBackendId.values.byName(backend.id),
          backend.capabilities,
        );
        expect(app.sessions, isTrue);
        expect(app.prompt, isTrue);
        expect(app.interrupt, isTrue);
        expect(app.permissions, isTrue);
        expect(app.history, isTrue);
        expect(app.models, backend.id == 'claude');
        expect(app.imageInput, isFalse);
        expect(app.handoff, isTrue);
        expect([app.agents, app.rename, app.delete], everyElement(isFalse));
      }
    },
  );

  test('headless fallback keeps configured rules without permission cards', () {
    final capabilities = BridgeCapabilities.fromJson({
      'sessions': true,
      'prompt': true,
      'interrupt': true,
      'models': false,
      'stream': true,
      'resume': true,
      'permissions': false,
      'history': true,
      'permissionMode': 'configured-rules',
    });
    expect(capabilities.permissions, isFalse);
    expect(capabilities.permissionMode, 'configured-rules');
    final app = BackendCapabilities.bridge(
      AgentBackendId.antigravity,
      capabilities,
    );
    expect(app.sessions, isTrue);
    expect(app.prompt, isTrue);
    expect(app.interrupt, isTrue);
    expect(app.permissions, isFalse);
    expect(app.models, isFalse);
    expect(app.imageInput, isFalse);
  });

  test(
    'absent capabilities preserve legacy Claude defaults and hide Antigravity',
    () {
      final old = BridgeBackendInfo.fromJson({
        'id': 'claude',
        'installed': false,
      });
      expect(old.capabilities, isNull);
      for (final backend in [
        AgentBackendId.claude,
        AgentBackendId.antigravity,
      ]) {
        final app = BackendCapabilities.bridge(backend, old.capabilities);
        expect([
          app.sessions,
          app.history,
          app.prompt,
          app.interrupt,
          app.permissions,
          app.models,
        ], everyElement(backend == AgentBackendId.claude ? isTrue : isFalse));
      }
    },
  );

  test(
    'present empty and partial capabilities disable unadvertised features',
    () {
      for (final values in <Map<String, dynamic>>[
        {},
        {'history': true},
      ]) {
        final info = BridgeBackendInfo.fromJson({
          'id': 'claude',
          'installed': true,
          'capabilities': values,
        });
        final capabilities = info.capabilities!;
        expect(capabilities.stream, isFalse);
        expect(capabilities.resume, isFalse);
        expect(capabilities.permissions, isFalse);
        expect(capabilities.history, values['history'] == true);
        expect(capabilities.permissionMode, isNull);
        final app = BackendCapabilities.bridge(
          AgentBackendId.claude,
          capabilities,
        );
        expect(app.history, values['history'] == true);
        expect([
          app.sessions,
          app.prompt,
          app.interrupt,
          app.permissions,
          app.models,
        ], everyElement(isFalse));
      }
    },
  );
}
