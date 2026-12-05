import 'package:remote_cli/features/servers/server_profile.dart';
import 'package:remote_cli/features/servers/server_repository.dart';

const testPasswordSecret = ServerSecret(password: 'test-password');
const testPrivateKey =
    '-----BEGIN TEST PRIVATE KEY-----\n'
    'not-a-real-private-key\n'
    '-----END TEST PRIVATE KEY-----';

ServerProfile testServer({
  String id = '00000000-0000-4000-8000-000000000001',
  String name = 'Server thử nghiệm',
  String host = 'test.example.com',
  int port = 22,
  ServerAuthType authType = ServerAuthType.password,
  String? hostKeyFingerprint,
}) => ServerProfile(
  id: id,
  name: name,
  host: host,
  port: port,
  username: 'test-user',
  authType: authType,
  hostKeyFingerprint: hostKeyFingerprint,
  createdAt: DateTime.utc(2026, 12, 4, 10),
  cliChoiceVersion: 1,
);
