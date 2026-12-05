import 'server_profile.dart';

class ServerSecret {
  const ServerSecret({
    this.password,
    this.privateKey,
    this.passphrase,
    this.opencodePassword,
  });

  final String? password;
  final String? privateKey;
  final String? passphrase;
  final String? opencodePassword;

  ServerSecret withOpencodePassword(String? value) => ServerSecret(
    password: password,
    privateKey: privateKey,
    passphrase: passphrase,
    opencodePassword: value,
  );

  Map<String, dynamic> toJson() => {
    if (password != null) 'password': password,
    if (privateKey != null) 'privateKey': privateKey,
    if (passphrase != null) 'passphrase': passphrase,
    if (opencodePassword != null) 'opencodePassword': opencodePassword,
  };

  factory ServerSecret.fromJson(Map<String, dynamic> json) => ServerSecret(
    password: json['password'] as String?,
    privateKey: json['privateKey'] as String?,
    passphrase: json['passphrase'] as String?,
    opencodePassword: json['opencodePassword'] as String?,
  );

  bool matches(ServerAuthType type) => switch (type) {
    ServerAuthType.password =>
      password != null &&
          password!.isNotEmpty &&
          privateKey == null &&
          passphrase == null,
    ServerAuthType.privateKey =>
      privateKey?.trim().startsWith('-----BEGIN') == true && password == null,
  };
}
