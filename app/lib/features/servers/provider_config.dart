import 'dart:convert';

import 'package:uuid/uuid.dart';

import '../../core/opencode/opencode_client.dart';
import '../../core/ssh/ssh_connector.dart';
import 'provider_apply.dart';
import 'provider_profile.dart';

export 'provider_apply.dart';

class ProviderConfigMerger {
  static Map<String, dynamic> install(
    Map<String, dynamic> config,
    ProviderProfile profile,
  ) {
    validate(profile);
    final result = Map<String, dynamic>.from(config);
    final existing = result['provider'];
    if (existing != null && existing is! Map) {
      throw const FormatException(
        'Khoá provider trong opencode.json không phải object.',
      );
    }
    final providers = existing == null
        ? <String, dynamic>{}
        : Map<String, dynamic>.from(existing as Map);
    providers[profile.providerKey] = providerEntry(
      profile,
      existing: providers[profile.providerKey],
    );
    result['provider'] = providers;
    if (!result.containsKey('compaction')) {
      result['compaction'] = {'auto': true, 'prune': true};
    }
    if (profile.setAsDefault) {
      result['model'] = '${profile.providerKey}/${profile.defaultModel}';
    }
    return result;
  }

  static Map<String, dynamic> remove(
    Map<String, dynamic> config,
    String providerKey,
  ) {
    if (!RegExp(ProviderProfile.providerKeyPattern).hasMatch(providerKey)) {
      throw ArgumentError.value(providerKey, 'providerKey');
    }
    final result = Map<String, dynamic>.from(config);
    final existing = result['provider'];
    if (existing == null) return result;
    if (existing is! Map) {
      throw const FormatException(
        'Khoá provider trong opencode.json không phải object.',
      );
    }
    final providers = Map<String, dynamic>.from(existing);
    providers.remove(providerKey);
    result['provider'] = providers;
    return result;
  }

  static Map<String, dynamic> providerEntry(
    ProviderProfile profile, {
    Object? existing,
  }) {
    final entry = existing is Map
        ? Map<String, dynamic>.from(existing)
        : <String, dynamic>{};
    final options = entry['options'] is Map
        ? Map<String, dynamic>.from(entry['options'] as Map)
        : <String, dynamic>{};
    options['baseURL'] = profile.baseURL;
    options['apiKey'] = '{file:~/.config/opencode/${profile.providerKey}.key}';
    options['headers'] = profile.headers;

    final previousModels = entry['models'] is Map
        ? Map<String, dynamic>.from(entry['models'] as Map)
        : <String, dynamic>{};
    final models = <String, dynamic>{};
    for (final model in profile.models) {
      final previous = previousModels[model];
      if (previous is Map) {
        final modelEntry = Map<String, dynamic>.from(previous);
        modelEntry.putIfAbsent('name', () => model);
        modelEntry.putIfAbsent('limit', () => _modelLimit(profile));
        models[model] = modelEntry;
      } else {
        models[model] = {'name': model, 'limit': _modelLimit(profile)};
      }
    }

    entry['npm'] = profile.npm;
    entry['name'] = profile.name;
    entry['options'] = options;
    entry['models'] = models;
    return entry;
  }

  static String preview(
    ProviderProfile profile, {
    Map<String, dynamic>? config,
  }) {
    final merged = install(config ?? <String, dynamic>{}, profile);
    final preview = const JsonEncoder.withIndent('  ').convert(merged);
    return ProviderProfile.looksLikeApiKey(profile.providerKey)
        ? preview.replaceAll(profile.providerKey, '<provider-id>')
        : preview;
  }

  static Map<String, int> _modelLimit(ProviderProfile profile) => {
    'context': profile.contextLimit,
    'output': profile.outputLimit,
  };

  static Map<String, dynamic> decode(String source) {
    final value = jsonDecode(source);
    if (value is! Map) {
      throw const FormatException('opencode.json phải chứa một JSON object.');
    }
    return Map<String, dynamic>.from(value);
  }

  static void validate(ProviderProfile profile) {
    final error = profile.validate();
    if (error != null) throw FormatException(error);
  }
}

class ProviderInstallResult {
  const ProviderInstallResult({
    required this.backupPath,
    required this.application,
    this.keyBackupPath,
  });

  final String? backupPath;
  final String? keyBackupPath;
  final ProviderApplyResult application;
}

class ProviderInstaller {
  ProviderInstaller({DateTime Function()? now}) : _now = now ?? DateTime.now;

  final DateTime Function() _now;

  Future<String> preview(SshConnection ssh, ProviderProfile profile) async {
    final home = await _homeDirectory(ssh);
    final directory = '$home/.config/opencode';
    final configPath = '$directory/opencode.json';
    final sftp = await ssh.openRemoteSftp();
    try {
      final source = await _readOptional(sftp, configPath);
      final current = source == null
          ? <String, dynamic>{}
          : ProviderConfigMerger.decode(source);
      return ProviderConfigMerger.preview(profile, config: current);
    } finally {
      await sftp.close();
    }
  }

  Future<List<String>> fetchModels(
    SshConnection ssh,
    ProviderProfile profile,
    String secret,
  ) async {
    final uri = Uri.tryParse(profile.baseURL.trim());
    if (uri == null ||
        !uri.hasAuthority ||
        (uri.scheme != 'http' && uri.scheme != 'https')) {
      throw ArgumentError('Base URL phải bắt đầu bằng http:// hoặc https://.');
    }
    if (secret.isEmpty || RegExp(r'[\r\n]').hasMatch(secret)) {
      throw ArgumentError('API key trống hoặc có định dạng không hợp lệ.');
    }
    final headerError = ProviderProfile.validateHeaders(profile.headers);
    if (headerError != null) throw ArgumentError(headerError);
    final keyReference = '{file:~/.config/opencode/${profile.providerKey}.key}';
    final headers = <String, String>{
      for (final entry in profile.headers.entries)
        entry.key: entry.value.replaceAll(keyReference, secret),
    };
    headers['Authorization'] = 'Bearer $secret';
    final config = StringBuffer()
      ..writeln(
        'url = ${_curlConfig('${profile.baseURL.replaceFirst(RegExp(r'/+$'), '')}/models')}',
      );
    for (final entry in headers.entries) {
      if (RegExp(r'[\r\n\x00]').hasMatch(entry.key) ||
          RegExp(r'[\r\n\x00]').hasMatch(entry.value)) {
        throw ArgumentError('Header có ký tự không hợp lệ.');
      }
      config.writeln('header = ${_curlConfig('${entry.key}: ${entry.value}')}');
    }
    final result = await ssh.execStreaming(
      r"curl -sS --write-out '\nREMOTE_CLI_HTTP:%{http_code}' --config -",
      timeout: const Duration(seconds: 30),
      stdin: utf8.encode(config.toString()),
      onOutput: (_) {},
    );
    if (result.exitCode != 0) {
      throw StateError(
        'Không lấy được model. Kiểm tra URL, API key và log server.',
      );
    }
    final status = RegExp(r'\nREMOTE_CLI_HTTP:(\d{3})$')
        .firstMatch(result.stdout);
    if (status != null && int.parse(status.group(1)!) >= 400) {
      throw StateError(
        'Không lấy được model: HTTP ${status.group(1)}. Kiểm tra URL, key và header.',
      );
    }
    final decoded = jsonDecode(
      status == null ? result.stdout : result.stdout.substring(0, status.start),
    );
    final rows = decoded is List
        ? decoded
        : decoded is Map
        ? decoded['data'] ?? decoded['models']
        : null;
    if (rows is! List) {
      throw const FormatException('Phản hồi /models không có danh sách model.');
    }
    final models = <String>{};
    for (final row in rows) {
      if (row is Map && row['id'] is String) {
        final id = (row['id'] as String).trim();
        if (id.isNotEmpty) models.add(id);
      }
    }
    if (models.isEmpty) {
      throw const FormatException('Server không trả về model nào.');
    }
    return models.toList()..sort();
  }

  Future<ProviderInstallResult> install({
    required SshConnection ssh,
    required OpencodeClient client,
    required ProviderProfile profile,
    required String secret,
    void Function(String chunk)? onOutput,
  }) async {
    ProviderConfigMerger.validate(profile);
    if (secret.isEmpty) throw ArgumentError('Thiếu API key của provider.');
    final home = await _homeDirectory(ssh);
    final directory = '$home/.config/opencode';
    final configPath = '$directory/opencode.json';
    final keyPath = '$directory/${profile.providerKey}.key';
    final sftp = await ssh.openRemoteSftp();
    String? backupPath;
    String? keyBackupPath;
    try {
      await sftp.createDirectory(directory, recursive: true);
      final source = await _readOptional(sftp, configPath);
      final current = source == null
          ? <String, dynamic>{}
          : ProviderConfigMerger.decode(source);
      final merged = ProviderConfigMerger.install(current, profile);
      if (source != null) {
        backupPath = await _backup(sftp, directory, source);
      }
      final oldKey = await _readOptional(sftp, keyPath);
      if (oldKey != null) {
        keyBackupPath = await _backup(
          sftp,
          directory,
          oldKey,
          filename: '${profile.providerKey}.key',
        );
      }
      await sftp.writeText(keyPath, secret, mode: 0x180);
      try {
        await _writeAtomically(
          sftp,
          configPath,
          const JsonEncoder.withIndent('  ').convert(merged),
        );
      } catch (_) {
        if (oldKey == null) {
          await sftp.delete(keyPath);
        } else {
          await sftp.writeText(keyPath, oldKey, mode: 0x180);
        }
        rethrow;
      }
    } finally {
      await sftp.close();
    }
    final application = await const ProviderApplier().apply(
      ssh: ssh,
      client: client,
      changes: [
        ProviderChange(
          providerKey: profile.providerKey,
          modelIds: profile.models.toSet(),
          shouldExist: true,
        ),
      ],
      onOutput: onOutput,
    );
    return ProviderInstallResult(
      backupPath: backupPath,
      keyBackupPath: keyBackupPath,
      application: application,
    );
  }

  Future<ProviderInstallResult> remove({
    required SshConnection ssh,
    required OpencodeClient client,
    required String providerKey,
    void Function(String chunk)? onOutput,
  }) async {
    if (!RegExp(ProviderProfile.providerKeyPattern).hasMatch(providerKey)) {
      throw ArgumentError.value(providerKey, 'providerKey');
    }
    final home = await _homeDirectory(ssh);
    final directory = '$home/.config/opencode';
    final configPath = '$directory/opencode.json';
    final keyPath = '$directory/$providerKey.key';
    final sftp = await ssh.openRemoteSftp();
    String? backupPath;
    String? keyBackupPath;
    try {
      final source = await _readOptional(sftp, configPath);
      if (source == null) {
        throw const FormatException(
          'Không tìm thấy ~/.config/opencode/opencode.json.',
        );
      }
      final current = ProviderConfigMerger.decode(source);
      final merged = ProviderConfigMerger.remove(current, providerKey);
      backupPath = await _backup(sftp, directory, source);
      final oldKey = await _readOptional(sftp, keyPath);
      if (oldKey != null) {
        keyBackupPath = await _backup(
          sftp,
          directory,
          oldKey,
          filename: '$providerKey.key',
        );
      }
      await _writeAtomically(
        sftp,
        configPath,
        const JsonEncoder.withIndent('  ').convert(merged),
      );
      if (await sftp.exists(keyPath)) await sftp.delete(keyPath);
    } finally {
      await sftp.close();
    }
    final application = await const ProviderApplier().apply(
      ssh: ssh,
      client: client,
      changes: [ProviderChange(providerKey: providerKey, shouldExist: false)],
      onOutput: onOutput,
    );
    return ProviderInstallResult(
      backupPath: backupPath,
      keyBackupPath: keyBackupPath,
      application: application,
    );
  }

  Future<String> _homeDirectory(SshConnection ssh) async {
    final result = await ssh.exec('printf %s "\$HOME"');
    final home = result.stdout.trim();
    if (result.exitCode != 0 || !home.startsWith('/') || home.contains('\n')) {
      throw const FormatException(
        'Không xác định được thư mục home trên server.',
      );
    }
    return home;
  }

  Future<String?> _readOptional(RemoteSftp sftp, String path) async =>
      await sftp.exists(path) ? sftp.readText(path) : null;

  Future<String> _backup(
    RemoteSftp sftp,
    String directory,
    String contents, {
    String filename = 'opencode.json',
  }) async {
    var stamp = _timestamp(_now());
    var path = '$directory/$filename.bak-$stamp';
    var collision = 0;
    while (await sftp.exists(path)) {
      collision++;
      stamp = _timestamp(_now().add(Duration(seconds: collision)));
      path = '$directory/$filename.bak-$stamp';
    }
    await sftp.writeText(path, contents, mode: 0x180);
    return path;
  }

  Future<void> _writeAtomically(
    RemoteSftp sftp,
    String path,
    String contents,
  ) async {
    final temporary = '$path.tmp-${const Uuid().v4()}';
    await sftp.writeText(temporary, contents, mode: 0x180);
    try {
      await sftp.rename(temporary, path);
    } catch (_) {
      if (await sftp.exists(path)) {
        // SFTP servers without POSIX rename cannot replace an existing target.
        final previous = '$path.previous-${const Uuid().v4()}';
        await sftp.rename(path, previous);
        try {
          await sftp.rename(temporary, path);
        } catch (_) {
          if (!(await sftp.exists(path)) && await sftp.exists(previous)) {
            await sftp.rename(previous, path);
          }
          rethrow;
        }
        if (await sftp.exists(previous)) await sftp.delete(previous);
      } else {
        if (await sftp.exists(temporary)) await sftp.delete(temporary);
        rethrow;
      }
    }
  }

  String _timestamp(DateTime date) {
    String two(int value) => value.toString().padLeft(2, '0');
    return '${date.year}${two(date.month)}${two(date.day)}'
        '${two(date.hour)}${two(date.minute)}${two(date.second)}';
  }

  String _curlConfig(String value) =>
      '"${value.replaceAll('\\', '\\\\').replaceAll('"', '\\"')}"';
}
