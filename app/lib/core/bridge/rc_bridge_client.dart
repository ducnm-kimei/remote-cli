import 'dart:async';
import 'dart:convert';
import 'dart:developer' as developer;
import 'dart:io';

import '../opencode/sse_client.dart' show parseSse;
import '../opencode/tunnel_http.dart';
import '../connection/connection_timing.dart';
import '../connection/history_client.dart' show historyReadTimeout;
import 'models.dart';

export 'models.dart';

class RcBridgeClient {
  RcBridgeClient({
    required this.baseUrl,
    required String password,
    this.timeout = const Duration(seconds: 10),
    Duration connectTimeout = const Duration(seconds: 70),
    Duration idleTimeout = const Duration(days: 365),
    bool reconnectAutomatically = true,
    Duration Function(int)? retryDelay,
    void Function(String)? diagnostics,
    this.upgradeNotice,
    this.upgradePending,
    this.legacyUpgradeRequired,
    this.migrateLegacyBridge,
    this.onUnauthorized,
    this.onAuthRejected,
  }) : _authorization = 'Basic ${base64Encode(utf8.encode('rc:$password'))}',
       _log =
           diagnostics ??
           ((message) => developer.log(message, name: 'rc.connection')),
       _scope = TunnelHttpScope.forUrl(baseUrl) {
    _events = _BridgeEvents(
      this,
      connectTimeout,
      idleTimeout,
      reconnectAutomatically,
      retryDelay ??
          (attempt) =>
              Duration(seconds: [1, 2, 5, 10, 30][attempt.clamp(0, 4)]),
    );
  }

  final Uri baseUrl;
  final Duration timeout;
  final String? Function()? upgradeNotice;
  final bool Function()? upgradePending;
  final bool Function()? legacyUpgradeRequired;
  final Future<void> Function()? migrateLegacyBridge;
  // Registered once per server by the bootstrap: re-register the device password
  // over SSH, then retry the original request exactly once.
  final Future<bool> Function()? onUnauthorized;
  final void Function()? onAuthRejected;
  final String _authorization;
  final TunnelHttpScope _scope;
  final void Function(String) _log;
  final _authFailures = <(String, String), BridgeEvent>{};
  late final _BridgeEvents _events;
  DateTime? scannedAt;
  bool processSignals = false;
  bool displaySessionTree = false;

  /// The bridge keeps the last session-tree row set per `etag` ([syncSessionTree]).
  bool sessionTreeSync = false;
  bool forceCloseTree = false;
  int? autoArchiveMinutes;
  Future<void>? _scanning;
  String? _codexRecoveryRequested;
  int codexVerification = 0;
  List<BridgeAccount>? accountSnapshot;
  final _pageFlights = <String, Future<BridgeSessionPage>>{};
  final _pageCache = <String, (DateTime, BridgeSessionPage)>{};
  // Bumped by every write: a page read that started before it must not be cached or shared.
  int _pageEpoch = 0;
  final _pageQueue = <Completer<void>>[];
  int _activePages = 0;
  Future<bool>? _reauth;
  DateTime? _authBlockedUntil;
  static const _pageCacheWindow = Duration(milliseconds: 300);
  static const _maxParallelPages = 2;

  Future<void> scanSessions() =>
      _scanning ??= sessionPage(refresh: true)
          .then<void>((_) {})
          .whenComplete(() => _scanning = null);

  // After reconnecting, callers reload sessions, permissions and visible history.
  void Function()? onReconnect;
  void Function()? onConnected;
  void Function()? onTransportFailure;
  // IO failures from either HTTP or SSE. The transport owner confirms the
  // failing HTTP path independently before replacing only this bridge tunnel.
  void Function()? onConnectionFailure;
  Future<void> Function()? beforeReconnect;
  void retryEventsNow() => _events.retryNow();

  /// The event stream is open and delivered bytes recently (the bridge sends a
  /// heartbeat every 5 seconds), so a slow request does not mean a dead link.
  bool get eventStreamAlive => _events.alive;

  Future<void> checkTransport() async {
    await _request(
      'GET',
      '/info',
      query: const {'auth': 'false'},
      requestTimeout: const Duration(seconds: 8),
      reportTransport: false,
    );
  }

  Future<bool> probeHealth() async {
    try {
      await _request(
        'GET',
        '/info',
        query: const {'auth': 'false'},
        requestTimeout: const Duration(seconds: 8),
        reportTransport: false,
      );
      return true;
    } on TimeoutException {
      // Only a /info timeout counts as "bridge unresponsive".
      if (!eventStreamAlive) onConnectionFailure?.call();
      return false;
    } catch (error) {
      if (error is SocketException || error is HttpException) {
        onConnectionFailure?.call();
      }
      // HTTP errors, malformed bodies and SSH/tunnel drops mean the tunnel never
      // answered /info: reconnect handles them, they are not a hung bridge.
      return true;
    }
  }

  late final Stream<BridgeEvent> _sharedEvents = _events.stream
      .asBroadcastStream();
  Stream<BridgeEvent> get events => _sharedEvents;

  BridgeEvent? authFailure(String backend, String sessionId) =>
      _authFailures[(backend, sessionId)];

  void _rememberAuth(BridgeEvent event) {
    final key = (event.backend, event.sessionId);
    if (event.type == 'session.error' &&
        const {
          'auth_required',
          'agy_auth_required',
        }.contains(event.data['code'])) {
      _authFailures[key] = event;
    } else if (event.type == 'session.status' &&
        event.data['status'] == 'busy') {
      _authFailures.remove(key);
    }
  }

  void reportAuthRequired(String backend, String sessionId) {
    if (_events._closed || _events._controller.isClosed) return;
    final at = DateTime.now().toUtc();
    final event = BridgeEvent.fromJson({
      'id': 'auth-${at.microsecondsSinceEpoch}-$backend',
      'type': 'session.error',
      'backend': backend,
      'sessionId': sessionId,
      'at': at.toIso8601String(),
      'data': {
        'code': 'auth_required',
        'message': 'CLI trên server chưa đăng nhập',
      },
    });
    _rememberAuth(event);
    _events._controller.add(event);
  }

  void reportRecoveryRequired(String backend, String sessionId) {
    if (_events._closed || _events._controller.isClosed) return;
    final at = DateTime.now().toUtc();
    _events._controller.add(
      BridgeEvent.fromJson({
        'id': 'recovery-${at.microsecondsSinceEpoch}-$backend',
        'type': 'session.error',
        'backend': backend,
        'sessionId': sessionId,
        'at': at.toIso8601String(),
        'data': {
          'code': 'claude_resume_incomplete',
          'message':
              'Lượt chờ quyền bị gián đoạn. Hãy gửi lại hoặc tiếp tục phiên.',
        },
      }),
    );
  }

  void reportRecoveryNotice(
    String backend,
    String sessionId, {
    String? promptId,
  }) {
    if (_events._closed || _events._controller.isClosed) return;
    final at = DateTime.now().toUtc();
    _events._controller.add(
      BridgeEvent.fromJson({
        'id': 'recovered-${at.microsecondsSinceEpoch}-$backend',
        'type': 'session.recovered',
        'backend': backend,
        'sessionId': sessionId,
        'at': at.toIso8601String(),
        'data': {
          'promptId': ?promptId,
          'message': 'Đã bỏ lượt công cụ dở dang và gửi tin của bạn',
        },
      }),
    );
  }

  void reportSendBlocked(String sessionId) {
    if (_events._closed || _events._controller.isClosed) return;
    final at = DateTime.now().toUtc();
    _events._controller.add(
      BridgeEvent.fromJson({
        'id': 'send-blocked-${at.microsecondsSinceEpoch}',
        'type': 'session.send_blocked',
        'backend': 'opencode',
        'sessionId': sessionId,
        'at': at.toIso8601String(),
        'data': {
          'message': 'Phiên có thể vẫn đang chạy hoặc chờ bạn trả lời. Bạn muốn dừng lượt hiện tại hay tiếp tục chờ? Tin nhắn đã được giữ để Gửi lại.',
        },
      }),
    );
  }

  Future<SystemStats> systemStats() async {
    final json = bridgeObject(await request('GET', '/system/stats'));
    return SystemStats.fromJson(json);
  }

  Future<BridgeInfo> info({bool checkAuth = false}) async {
    final json = bridgeObject(
      await measureConnectionStep(
        _log,
        'bridge.info',
        () => request(
          'GET',
          '/info',
          query: {'auth': '$checkAuth', 'includeCodex': '1'},
        ),
      ),
    );
    processSignals = json['processSignals'] == true;
    displaySessionTree = json['displaySessionTree'] == true;
    sessionTreeSync = json['sessionTreeSync'] == true;
    forceCloseTree = json['forceCloseTree'] == true;
    var info = BridgeInfo.fromJson(json);
    final codex = info.backends.where((row) => row.id == 'codex').firstOrNull;
    if (codex?.capabilities?.prompt == true &&
        codex?.discoveryPending == false) {
      codexVerification++;
    }
    final notice = upgradeNotice?.call();
    if (notice != null && codex != null && codex.capabilities?.prompt != true) {
      info = _codexInfo(json, {
        'controlReason': notice,
        if (upgradePending?.call() == true) 'discoveryPending': true,
        if (legacyUpgradeRequired?.call() == true)
          'recoveryStatus': 'legacy_bridge',
      });
    }
    final schema = codex?.schemaSha256;
    if (codex?.compatibilityReason == 'unknown_schema' &&
        codex?.recoveryStatus == null &&
        upgradePending?.call() != true &&
        schema != null &&
        _codexRecoveryRequested != schema) {
      _codexRecoveryRequested = schema;
      try {
        final recovery = await _requestCodexRecovery(schema);
        if (recovery == 'installing') {
          info = _codexInfo(json, {
            'discoveryPending': true,
            'recoveryStatus': 'installing',
            'controlReason': 'Đang cài bản Codex tương thích cho Remote CLI.',
          });
        }
        if (recovery == 'unavailable') _codexRecoveryRequested = null;
      } on RcBridgeException {
        _codexRecoveryRequested = null;
      } on IOException {
        _codexRecoveryRequested = null;
      } on TimeoutException {
        _codexRecoveryRequested = null;
      } on FormatException {
        _codexRecoveryRequested = null;
      }
    }
    autoArchiveMinutes = info.autoArchiveMinutes;
    return info;
  }

  BridgeInfo _codexInfo(
    Map<String, dynamic> json,
    Map<String, Object?> fields,
  ) => BridgeInfo.fromJson({
    ...json,
    'backends': [
      for (final raw in json['backends'] as List)
        if (bridgeObject(raw)['id'] == 'codex')
          {...bridgeObject(raw), ...fields}
        else
          raw,
    ],
  });

  Future<String?> retryCodexRecovery(String schemaSha256) =>
      _requestCodexRecovery(schemaSha256, retry: true);

  Future<String?> _requestCodexRecovery(
    String schemaSha256, {
    bool retry = false,
  }) async {
    final json = bridgeObject(
      await _request(
        'POST',
        '/codex/recovery',
        body: {'schemaSha256': schemaSha256, if (retry) 'retry': true},
        requestTimeout: const Duration(seconds: 3),
        reportTransport: false,
      ),
    );
    return json['status'] as String?;
  }

  Future<List<BridgeAccount>> accounts({
    bool includeHidden = false,
    bool refresh = false,
  }) async {
    final rows = bridgeList(
      await request(
        'GET',
        '/accounts',
        query: {
          if (includeHidden) 'includeHidden': '1',
          if (refresh) 'refresh': '1',
        },
      ),
      BridgeAccount.fromJson,
    );
    accountSnapshot = rows;
    return rows;
  }

  /// The bridge answers within about a second while a CLI auth probe may still
  /// be running. Polls (bounded) while [waitFor] matches an unchecked account.
  Future<List<BridgeAccount>> accountsWhenChecked({
    required bool Function(BridgeAccount) waitFor,
    bool includeHidden = false,
    int attempts = 10,
    Duration delay = const Duration(seconds: 1),
  }) async {
    for (var attempt = 1; ; attempt++) {
      final rows = await accounts(includeHidden: includeHidden, refresh: true);
      if (attempt >= attempts ||
          !rows.any((row) => row.authChecking && waitFor(row))) {
        return rows;
      }
      await Future<void>.delayed(delay);
    }
  }

  Future<BridgeAccount> addAccount(String label) async =>
      BridgeAccount.fromJson(
        bridgeObject(
          await request('POST', '/accounts', body: {'label': label}),
        ),
      );

  String _accountPath(String id) => '/accounts/${Uri.encodeComponent(id)}';

  /// [force] closes the account's running sessions first.
  Future<AccountActionResult> hideAccount(String id, {bool force = false}) =>
      _accountAction(
        'DELETE',
        _accountPath(id),
        query: {'mode': 'hide', if (force) 'force': '1'},
      );

  Future<AccountActionResult> removeAccount(String id, {bool force = false}) =>
      _accountAction(
        'DELETE',
        _accountPath(id),
        query: {'mode': 'remove', if (force) 'force': '1'},
      );

  Future<AccountActionResult> closeAccountSessions(String id) =>
      _accountAction('POST', '${_accountPath(id)}/close-sessions');

  Future<AccountActionResult> _accountAction(
    String method,
    String path, {
    Map<String, String> query = const {},
  }) async => AccountActionResult.fromJson(
    bridgeObject(await request(method, path, query: query)),
  );

  Future<void> restoreAccount(String id) async {
    await request('POST', '${_accountPath(id)}/restore');
  }

  Future<AccountActionResult> logoutAccount(String id, {bool force = false}) =>
      _accountAction(
        'POST',
        '${_accountPath(id)}/logout',
        query: {if (force) 'force': '1'},
      );

  Future<ClaudeAccountQuota> claudeAccountUsage(String id) async {
    final decoded = await request('GET', '${_accountPath(id)}/usage');
    return ClaudeAccountQuota.fromJson(bridgeObject(decoded));
  }

  Future<List<AntigravityAccount>> antigravityAccounts({
    bool refresh = false,
  }) async {
    final decoded = await request(
      'GET',
      '/antigravity/accounts',
      query: {if (refresh) 'refresh': '1'},
    );
    return bridgeList(decoded, AntigravityAccount.fromJson);
  }

  Future<AntigravityAccountQuota> antigravityAccountUsage(String id) async {
    final decoded = await request(
      'GET',
      '/antigravity/accounts/${Uri.encodeComponent(id)}/usage',
    );
    return AntigravityAccountQuota.fromJson(bridgeObject(decoded));
  }

  Future<AntigravityAccount> addAntigravityAccount(String label) async =>
      AntigravityAccount.fromJson(
        bridgeObject(
          await request(
            'POST',
            '/antigravity/accounts',
            body: {'label': label},
          ),
        ),
      );

  String _antigravityAccountPath(String id) =>
      '/antigravity/accounts/${Uri.encodeComponent(id)}';

  Future<void> activateAntigravityAccount(String id) async {
    await request('POST', '${_antigravityAccountPath(id)}/activate');
  }

  Future<void> logoutAntigravityAccount(String id) async {
    await request('POST', '${_antigravityAccountPath(id)}/logout');
  }

  Future<void> deleteAntigravityAccount(String id) async {
    await request('DELETE', _antigravityAccountPath(id));
  }

  Future<List<BridgeSession>> sessions({
    String? backend,
    int? limit,
    String? before,
    String? directory,
    String? account,
  }) async => (await sessionPage(
    backend: backend,
    limit: limit,
    before: before,
    directory: directory,
    account: account,
  )).sessions;

  Future<BridgeSessionPage> sessionPage({
    String? backend,
    int? limit,
    String? before,
    String? directory,
    String? account,
    bool archived = false,
    bool refresh = false,
  }) {
    final key = [
      backend ?? '',
      '${limit ?? 50}',
      before ?? '',
      directory ?? '',
      account ?? '',
      '$archived',
      '$refresh',
    ].join('|');
    final now = DateTime.now();
    final cached = _pageCache[key];
    if (!refresh &&
        cached != null &&
        now.difference(cached.$1) < _pageCacheWindow) {
      return Future.value(cached.$2);
    }
    final pending = _pageFlights[key];
    if (pending != null) return pending;
    late final Future<BridgeSessionPage> future;
    future =
        _runSessionPage(
          key: key,
          backend: backend,
          limit: limit,
          before: before,
          directory: directory,
          account: account,
          archived: archived,
          refresh: refresh,
        ).whenComplete(() {
          if (identical(_pageFlights[key], future)) _pageFlights.remove(key);
        });
    _pageFlights[key] = future;
    return future;
  }

  /// A new refresh cycle must read fresh data: drop finished results but keep reads
  /// already in flight, so overlapping callers of one cycle still share a request.
  void expirePageCache() => _pageCache.clear();

  /// A write (archive, pin, rename, create...) makes every shared page stale.
  void _invalidatePages() {
    // A read started before a reply or rule change must not answer later callers.
    _permissionFlight = null;
    _pageEpoch++;
    _pageCache.clear();
    _pageFlights.clear();
  }

  Future<void> _acquirePage() async {
    if (_activePages < _maxParallelPages) {
      _activePages++;
      return;
    }
    final waiter = Completer<void>();
    _pageQueue.add(waiter);
    await waiter.future;
  }

  void _releasePage() {
    if (_pageQueue.isNotEmpty) {
      _pageQueue.removeAt(0).complete();
    } else {
      _activePages--;
    }
  }

  Future<BridgeSessionPage> _runSessionPage({
    required String key,
    String? backend,
    int? limit,
    String? before,
    String? directory,
    String? account,
    required bool archived,
    required bool refresh,
  }) async {
    await _acquirePage();
    final epoch = _pageEpoch;
    try {
      String? cursor;
      final result = await request(
        'GET',
        '/sessions',
        query: {
          'backend': ?backend,
          'limit': '${limit ?? 50}',
          'before': ?before,
          'directory': ?directory,
          'account': ?account,
          if (backend != 'opencode') 'order': 'assistant_response',
          if (archived) 'archived': '1',
          if (refresh) 'refresh': '1',
        },
        onResponse: (headers) {
          cursor = headers.value('x-rc-next-cursor');
          scannedAt =
              DateTime.tryParse(headers.value('x-rc-scanned-at') ?? '') ??
              scannedAt;
        },
      );
      final page = BridgeSessionPage(
        bridgeList(result, BridgeSession.fromJson),
        cursor,
        scannedAt: scannedAt,
      );
      if (epoch == _pageEpoch) _pageCache[key] = (DateTime.now(), page);
      if (_pageCache.length > 64) {
        _pageCache.removeWhere(
          (_, value) => DateTime.now().difference(value.$1) > _pageCacheWindow,
        );
      }
      return page;
    } finally {
      _releasePage();
    }
  }

  Future<BridgeSession> createSession({
    required String backend,
    required String directory,
    String? model,
    String? title,
    String? account,
    String? handoffPacketId,
    String? idempotencyKey,
    Map<String, dynamic>? permissions,
  }) async => BridgeSession.fromJson(
    bridgeObject(
      await request(
        'POST',
        '/sessions',
        body: {
          'backend': backend,
          'directory': directory,
          'model': ?model,
          'title': ?title,
          'account': ?account,
          'handoffPacketId': ?handoffPacketId,
          'idempotencyKey': ?idempotencyKey,
          'permissions': ?permissions,
        },
      ),
    ),
  );

  String _sessionPath(String id) => '/sessions/${Uri.encodeComponent(id)}';

  Future<Map<String, dynamic>> handoffPacket(
    String id, {
    required Map<String, dynamic> target,
    required String reason,
    required String depth,
  }) async => bridgeObject(
    await request(
      'POST',
      '${_sessionPath(id)}/handoff-packet',
      body: {'target': target, 'reason': reason, 'depth': depth},
    ),
  );

  Future<Map<String, dynamic>> resumeAt(
    String id, {
    required DateTime at,
    required String prompt,
  }) async => bridgeObject(
    await request(
      'POST',
      '${_sessionPath(id)}/resume-at',
      body: {'at': at.toUtc().toIso8601String(), 'prompt': prompt},
    ),
  );

  Future<void> cancelResume(String id) async {
    await request('DELETE', '${_sessionPath(id)}/resume-at');
  }

  Future<Map<String, dynamic>?> resumeStatus(String id) async {
    final response = await request('GET', '${_sessionPath(id)}/resume-at');
    return response == null ? null : bridgeObject(response);
  }

  Future<BridgeSession> session(String id) async => BridgeSession.fromJson(
    bridgeObject(await request('GET', _sessionPath(id))),
  );

  Future<void> recoverSession(String id) async {
    await request('POST', '${_sessionPath(id)}/recover');
  }

  Future<Map<String, dynamic>> attachSession(String id) async =>
      bridgeObject(await request('POST', '${_sessionPath(id)}/attach'));

  Future<Map<String, dynamic>> detachSession(String id) async =>
      bridgeObject(await request('DELETE', '${_sessionPath(id)}/attach'));

  Future<void> viewSession(String id) async {
    // Older bridges do not advertise the heartbeat endpoint.
    if (autoArchiveMinutes == null || autoArchiveMinutes == 0) return;
    await request('POST', '${_sessionPath(id)}/view');
  }

  Future<void> markSessionInteractive(String id) async {
    try {
      await request(
        'POST',
        '${_sessionPath(id)}/view',
        body: {'interactive': true},
      );
    } on RcBridgeException catch (error) {
      // Older bridges cannot grant generated-session archive eligibility.
      if (error.status != 404) rethrow;
    }
  }

  Future<BridgeSession> archiveSession(
    String id,
    bool archived, {
    String? reason,
    Map<String, dynamic>? takeover,
    bool force = false,
  }) async => BridgeSession.fromJson(
    bridgeObject(
      await request(
        'PATCH',
        _sessionPath(id),
        body: {
          'archived': archived,
          if (force) 'force': true,
          if (!force) 'reason': ?reason,
          if (!force) 'takeover': ?takeover,
        },
      ),
    ),
  );

  /// Timeout of `POST /session-links/tree`: the first sync of a large server is
  /// uploaded in small parts over a slow uplink, far beyond the shared 10 s.
  static const sessionTreeTimeout = Duration(seconds: 45);

  // One upload part stays well under 32 KB (the bridge reads a fixed byte count).
  static const _sessionTreePartBytes = 24 * 1024;
  String? _treeEtag;
  String? _treeVersion;
  List<Map<String, dynamic>> _treeParents = const [];
  // The bridge can learn new links while the app's list stays the same, so an
  // unchanged list is still confirmed (a tiny etag-only request) after this.
  static const _treeMaxAge = Duration(seconds: 60);
  DateTime _treeSyncedAt = DateTime.fromMillisecondsSinceEpoch(0);
  Map<String, Map<String, dynamic>> _treeRows = const {};
  String? _treeFingerprint;
  bool _treeStale = false;

  /// True after a failed sync: the edges shown are the last confirmed ones.
  bool get sessionTreeStale => _treeStale;

  /// Resolves display parents for [rows] (relation key -> bridge row).
  ///
  /// [fingerprint] names the app's current session list (keys and updatedAt). An
  /// unchanged list synced less than a minute ago sends nothing. Otherwise only
  /// rows the bridge does not hold under its etag travel, and a full set goes in
  /// parts below 32 KB. A bridge without [sessionTreeSync] gets the previous
  /// single request.
  ///
  /// On failure the error is logged, [sessionTreeStale] is set and it is
  /// rethrown: keeping the previous edges must never hide that the tree may be
  /// out of date.
  Future<List<Map<String, dynamic>>> syncSessionTree(
    Map<String, Map<String, dynamic>> rows,
    String fingerprint,
  ) async {
    if (!_treeStale &&
        fingerprint == _treeFingerprint &&
        DateTime.now().difference(_treeSyncedAt) < _treeMaxAge) {
      return _treeParents;
    }
    try {
      final response = sessionTreeSync
          ? await _syncTree(rows)
          : await _treeRequest({'sessions': rows.values.toList()});
      if (response['unchanged'] != true) {
        _treeParents = bridgeList(response['parents'], (row) => row);
      }
      _treeEtag = response['etag'] as String?;
      _treeVersion = response['version'] as String?;
      _treeRows = Map.unmodifiable(rows);
      _treeFingerprint = fingerprint;
      _treeSyncedAt = DateTime.now();
      _treeStale = false;
      return _treeParents;
    } catch (error) {
      _treeStale = true;
      _log(
        'step=session_tree result=error error=${error.runtimeType}'
        '${error is RcBridgeException ? ' code=${error.code}' : ''}',
      );
      rethrow;
    }
  }

  Future<Map<String, dynamic>> _syncTree(
    Map<String, Map<String, dynamic>> rows,
  ) async {
    final etag = _treeEtag;
    if (etag == null) return _uploadTree(rows.values.toList());
    final response = await _treeRequest({
      'etag': etag,
      'version': ?_treeVersion,
      'sessions': [
        for (final entry in rows.entries)
          if (!_sameTreeRow(entry.value, _treeRows[entry.key])) entry.value,
      ],
      'remove': [
        for (final key in _treeRows.keys)
          if (!rows.containsKey(key)) key,
      ],
    });
    // The bridge restarted or forgot this row set: send the whole set again.
    return response['reset'] == true
        ? _uploadTree(rows.values.toList())
        : response;
  }

  static bool _sameTreeRow(Map<String, dynamic> a, Map<String, dynamic>? b) =>
      b != null &&
      a['directory'] == b['directory'] &&
      a['title'] == b['title'] &&
      a['explicitParent'] == b['explicitParent'];

  /// The bridge stores every part but the last and resolves the set at the end.
  Future<Map<String, dynamic>> _uploadTree(
    List<Map<String, dynamic>> rows,
  ) async {
    final parts = <List<Map<String, dynamic>>>[[]];
    var bytes = 0;
    for (final row in rows) {
      final size = utf8.encode(jsonEncode(row)).length + 1;
      if (bytes + size > _sessionTreePartBytes && parts.last.isNotEmpty) {
        parts.add([]);
        bytes = 0;
      }
      parts.last.add(row);
      bytes += size;
    }
    var response = <String, dynamic>{};
    for (final (index, part) in parts.indexed) {
      response = await _treeRequest({
        if (index > 0) 'etag': response['etag'] as String,
        'sessions': part,
        if (index < parts.length - 1) 'final': false,
      });
    }
    return response;
  }

  Future<Map<String, dynamic>> _treeRequest(Map<String, dynamic> body) async {
    // A timeout aborts the connection in _request instead of leaving the
    // bridge waiting for the rest of a body the app has stopped sending.
    final response = bridgeObject(
      await request('POST', '/session-links/tree', body: body),
    );
    if (response['reset'] == true) return response;
    final valid = response['parents'] is List || response['partial'] is int;
    if (!valid || sessionTreeSync && response['etag'] is! String) {
      throw const FormatException('Cây phiên rc-bridge không hợp lệ.');
    }
    return response;
  }

  Future<Map<String, dynamic>> sessionLinks({
    Map<String, dynamic>? root,
  }) async => bridgeObject(
    await request(
      'GET',
      '/session-links',
      query: root == null
          ? const {}
          : {'backend': root['backend'] as String, 'id': root['id'] as String},
    ),
  );

  Future<bool> isDirectSessionChild({
    required Map<String, dynamic> opener,
    required Map<String, dynamic> opened,
  }) async {
    final snapshot = await sessionLinks(root: opener);
    if (snapshot['degraded'] != false || snapshot['edges'] is! List) {
      throw const FormatException('Chưa xác minh được cây phiên.');
    }
    return (snapshot['edges'] as List).any((value) {
      final edge = bridgeObject(value);
      final parent = bridgeObject(edge['opener']);
      final child = bridgeObject(edge['opened']);
      return parent['backend'] == opener['backend'] &&
          parent['id'] == opener['id'] &&
          child['backend'] == opened['backend'] &&
          child['id'] == opened['id'];
    });
  }

  Future<BridgeSession> completeSession(
    String id,
    DateTime expectedUpdatedAt,
  ) async => BridgeSession.fromJson(
    bridgeObject(
      await request(
        'PATCH',
        _sessionPath(id),
        body: {
          'archived': true,
          'reason': 'completed',
          'expectedUpdatedAt': expectedUpdatedAt.toUtc().toIso8601String(),
        },
      ),
    ),
  );

  Future<Map<String, dynamic>> diskPage({
    int hours = 24,
    String? before,
  }) async => bridgeObject(
    await request(
      'GET',
      '/sessions/disk',
      query: {'olderThanHours': '$hours', 'limit': '100', 'before': ?before},
    ),
  );

  Future<Map<String, dynamic>> deleteDisk(
    List<String> items,
    List<String> protected,
  ) async {
    final results = <Map<String, dynamic>>[];
    var count = 0;
    var freed = 0;
    int? freeBefore;
    int? freeAfter;
    for (var offset = 0; offset < items.length; offset += 50) {
      final batch = items.sublist(offset, (offset + 50).clamp(0, items.length));
      try {
        final result = bridgeObject(
          await request(
            'POST',
            '/sessions/disk/delete',
            body: {
              'items': batch,
              'protectedSessionIds': protected,
              'confirm': 'delete-permanently',
            },
          ),
        );
        results.addAll(bridgeList(result['results'], (row) => row));
        count += result['deletedCount'] as int;
        freed += result['freedBytes'] as int;
        freeBefore ??= result['freeBytesBefore'] as int?;
        freeAfter = result['freeBytesAfter'] as int?;
      } catch (_) {
        results.addAll(
          batch.map(
            (id) => <String, dynamic>{
              'id': id,
              'deleted': false,
              'freedBytes': 0,
              'error': {
                'code': 'result_unknown',
                'message': 'Chưa xác nhận được kết quả một mục; hãy quét lại trước khi thử tiếp.',
              },
            },
          ),
        );
      }
    }
    return {
      'results': results,
      'deletedCount': count,
      'freedBytes': freed,
      'freeBytesBefore': freeBefore,
      'freeBytesAfter': freeAfter,
    };
  }

  Future<List<BridgeMessage>> messages(
    String sessionId, {
    int limit = 100,
    String? before,
  }) async => bridgeList(
    await request(
      'GET',
      '${_sessionPath(sessionId)}/messages',
      query: {'limit': '$limit', 'before': ?before},
    ),
    BridgeMessage.fromJson,
  );

  Future<BridgePromptReceipt> prompt(
    String sessionId, {
    required String id,
    required String text,
    List<BridgeAttachment> attachments = const [],
    String? model,
    bool confirmActive = false,
    bool queueIfBusy = false,
  }) async => BridgePromptReceipt.fromJson(
    bridgeObject(
      await request(
        'POST',
        '${_sessionPath(sessionId)}/prompt',
        body: {
          'id': id,
          'text': text,
          if (attachments.isNotEmpty)
            'attachments': [for (final image in attachments) image.toJson()],
          'model': ?model,
          if (confirmActive) 'confirmActive': true,
          if (queueIfBusy) 'queueIfBusy': true,
        },
      ),
    ),
  );

  Future<void> interrupt(String sessionId) async {
    await request('POST', '${_sessionPath(sessionId)}/interrupt');
  }

  Future<String> openInTerminal(
    String sessionId, {
    String? backend,
    String? directory,
  }) async {
    final payload = <String, dynamic>{
      if (backend != null && backend.isNotEmpty) 'backend': backend,
      if (directory != null && directory.isNotEmpty) 'directory': directory,
    };
    final body = bridgeObject(
      await request(
        'POST',
        '${_sessionPath(sessionId)}/open-terminal',
        body: payload.isEmpty ? null : payload,
      ),
    );
    return (body['message'] as String?) ?? 'Đã mở phiên trên terminal PC.';
  }

  Future<TerminalQueueSnapshot> terminalQueue(String sessionId) async =>
      TerminalQueueSnapshot.fromJson(
        bridgeObject(await request('GET', '${_sessionPath(sessionId)}/queue')),
      );

  Future<void> enqueueTerminalQueue(
    String sessionId, {
    required String id,
    required String text,
    required TerminalQueueMode mode,
    String? model,
  }) async {
    await request(
      'POST',
      '${_sessionPath(sessionId)}/queue',
      body: {
        'id': id,
        'text': text,
        'mode': mode.name,
        if (model != null && model.isNotEmpty) 'model': model,
      },
    );
  }

  Future<void> cancelTerminalQueueItem(String sessionId, String itemId) async {
    await request(
      'DELETE',
      '${_sessionPath(sessionId)}/queue/${Uri.encodeComponent(itemId)}',
    );
  }

  Future<List<Map<String, dynamic>>> commands({
    required String backend,
    String? directory,
  }) async {
    final params = <String>[
      'backend=${Uri.encodeQueryComponent(backend)}',
      if (directory != null && directory.isNotEmpty)
        'directory=${Uri.encodeQueryComponent(directory)}',
    ];
    try {
      return bridgeList(
        await request('GET', '/commands?${params.join('&')}'),
        bridgeObject,
      );
    } on RcBridgeException catch (error) {
      if (error.status == 404) return const [];
      rethrow;
    }
  }

  Future<List<BridgePermission>>? _permissionFlight;

  /// Pending cards from every CLI. Callers that overlap share one request, so the
  /// per-backend readers of one refresh do not each poll `/permissions`.
  Future<List<BridgePermission>> permissions() {
    if (_permissionFlight case final flight?) return flight;
    late final Future<List<BridgePermission>> flight;
    flight = _readPermissions().whenComplete(() {
      if (identical(_permissionFlight, flight)) _permissionFlight = null;
    });
    return _permissionFlight = flight;
  }

  Future<List<BridgePermission>> _readPermissions() async => bridgePermissions(
    await request('GET', '/permissions'),
    onInvalid: () =>
        developer.log('Skipped invalid permission record', name: 'rc-bridge'),
  );

  Future<Map<String, dynamic>> processOpenCodePermission({
    required String sessionId,
    required String requestId,
    required String directory,
    required String tool,
    required Map<String, dynamic> input,
  }) async => bridgeObject(
    await request(
      'POST',
      '/automation/evaluate',
      body: {
        'session': {'backend': 'opencode', 'id': sessionId},
        'requestID': requestId,
        'directory': directory,
        'tool': tool,
        'input': input,
      },
    ),
  );

  Future<String?> permissionAutomationReason({
    required String backend,
    required String sessionId,
    required String tool,
    required Map<String, dynamic> input,
  }) async {
    final result = bridgeObject(
      await request(
        'POST',
        '/automation/evaluate',
        body: {
          'session': {'backend': backend, 'id': sessionId},
          'tool': tool,
          'input': input,
        },
      ),
    );
    return result['reason'] as String?;
  }

  Future<BridgeAutomationState> sessionAutomation(String sessionId) async =>
      BridgeAutomationState.fromJson(
        bridgeObject(
          await request('GET', '${_sessionPath(sessionId)}/automation'),
        ),
      );

  Future<BridgeAutomationState> setSessionAutomation(
    String sessionId, {
    required bool? autoAccess,
    required bool? autoMerge,
  }) async => BridgeAutomationState.fromJson(
    bridgeObject(
      await request(
        'POST',
        '${_sessionPath(sessionId)}/automation',
        body: {'autoAccess': ?autoAccess, 'autoMerge': ?autoMerge},
      ),
    ),
  );

  Future<bool> setBypassPermissions(bool enabled) async =>
      bridgeObject(
        await request(
          'POST',
          '/bypass-permissions',
          body: {'enabled': enabled},
        ),
      )['enabled'] ==
      true;

  Future<BridgeAutomationRulesSnapshot> automationRules() async =>
      BridgeAutomationRulesSnapshot.fromJson(
        bridgeObject(await request('GET', '/automation/rules')),
      );

  Future<BridgeAutomationRule> createAutomationRule({
    required String kind,
    required String target,
    required String pattern,
    String scope = 'server',
    String? directory,
    bool enabled = true,
  }) async => BridgeAutomationRule.fromJson(
    bridgeObject(
      await request(
        'POST',
        '/automation/rules',
        body: {
          'kind': kind,
          'target': target,
          'pattern': pattern,
          'scope': scope,
          if (directory != null && directory.isNotEmpty) 'directory': directory,
          'enabled': enabled,
        },
      ),
    ),
  );

  Future<BridgeAutomationRule> updateAutomationRule(
    String ruleId, {
    String? kind,
    String? target,
    String? pattern,
    String? scope,
    String? directory,
    bool? enabled,
  }) async => BridgeAutomationRule.fromJson(
    bridgeObject(
      await request(
        'PATCH',
        '/automation/rules/${Uri.encodeComponent(ruleId)}',
        body: {
          'kind': ?kind,
          'target': ?target,
          'pattern': ?pattern,
          'scope': ?scope,
          'directory': ?directory,
          'enabled': ?enabled,
        },
      ),
    ),
  );

  Future<void> deleteAutomationRule(String ruleId) async {
    await request('DELETE', '/automation/rules/${Uri.encodeComponent(ruleId)}');
  }

  Future<BridgeAutomationRulesSnapshot> setAutomationPreset(
    String presetId, {
    required bool enabled,
  }) async => BridgeAutomationRulesSnapshot.fromJson(
    bridgeObject(
      await request(
        'POST',
        '/automation/rules/presets/${Uri.encodeComponent(presetId)}',
        body: {'enabled': enabled},
      ),
    ),
  );

  Future<BridgeRulePreviewResult> previewAutomationRules({
    required String tool,
    required Map<String, dynamic> input,
    String? session,
    String? directory,
    bool autoAccess = false,
    bool autoMerge = false,
  }) async => BridgeRulePreviewResult.fromJson(
    bridgeObject(
      await request(
        'POST',
        '/automation/rules/preview',
        body: {
          'tool': tool,
          'input': input,
          if (session != null && session.isNotEmpty) 'session': session,
          if (directory != null && directory.isNotEmpty) 'directory': directory,
          'autoAccess': autoAccess,
          'autoMerge': autoMerge,
        },
      ),
    ),
  );

  Future<List<Map<String, dynamic>>> usageSessions() async {
    final decoded = await request('GET', '/usage');
    if (decoded is! List) return const [];
    return decoded.whereType<Map>().map(bridgeObject).toList();
  }

  Future<void> replyPermission(
    String id,
    BridgePermissionDecision decision, {
    String? message,
    List<List<String>>? answers,
  }) async {
    await request(
      'POST',
      '/permissions/${Uri.encodeComponent(id)}/reply',
      body: {
        'decision': decision.name,
        'message': ?message,
        'answers': ?answers,
      },
    );
  }

  Future<void> registerPush({
    required String deviceToken,
    required String relayUrl,
    required String serverId,
    required bool sandbox,
  }) async {
    await request(
      'POST',
      '/push/register',
      body: {
        'deviceToken': deviceToken,
        'relayUrl': relayUrl,
        'serverId': serverId,
        'sandbox': sandbox,
      },
    );
  }

  Future<void> unregisterPush({String? deviceToken}) async {
    await request(
      'POST',
      '/push/unregister',
      body: {'deviceToken': ?deviceToken},
    );
  }

  Future<Object?> request(
    String method,
    String path, {
    Map<String, String> query = const {},
    Map<String, dynamic>? body,
    void Function(HttpHeaders)? onResponse,
  }) => _request(
    method,
    path,
    query: query,
    body: body,
    onResponse: onResponse,
    requestTimeout: path == '/session-links/tree'
        ? RcBridgeClient.sessionTreeTimeout
        : path.startsWith('/permissions/') && path.endsWith('/reply')
        ? const Duration(seconds: 90)
        : path.endsWith('/handoff-packet')
        ? const Duration(seconds: 135)
        : method == 'PATCH' &&
              path.startsWith('/sessions/') &&
              body?['force'] == true
        ? const Duration(seconds: 90)
        : path.endsWith('/messages')
        ? historyReadTimeout
        : null,
  );

  Future<Object?> _request(
    String method,
    String path, {
    Map<String, String> query = const {},
    Map<String, dynamic>? body,
    void Function(HttpHeaders)? onResponse,
    Duration? requestTimeout,
    bool reportTransport = true,
    bool retried = false,
  }) async {
    final writes = method != 'GET' && path != '/session-links/tree';
    if (writes) _invalidatePages();
    final operation = _scope.open();
    try {
      final result = await operation
          .bind(() async {
            final url = baseUrl
                .resolve(path)
                .replace(queryParameters: query.isEmpty ? null : query);
            final request = await operation.open(method, url);
            request.headers.set(
              HttpHeaders.authorizationHeader,
              _authorization,
            );
            request.headers.set(HttpHeaders.acceptHeader, 'application/json');
            if (body != null) {
              final bytes = utf8.encode(jsonEncode(body));
              request.headers.contentType = ContentType.json;
              // Python's HTTP handler reads a fixed byte count, not chunked JSON.
              request.contentLength = bytes.length;
              request.add(bytes);
            }
            final response = await request.close();
            onResponse?.call(response.headers);
            final raw = await utf8.decoder.bind(response).join();
            if (response.statusCode < 200 || response.statusCode >= 300) {
              String code = 'http_error';
              String message = 'Yêu cầu rc-bridge thất bại.';
              try {
                final error = bridgeObject(
                  bridgeObject(jsonDecode(raw))['error'],
                );
                code = error['code'] as String;
                message = error['message'] as String;
              } on FormatException {
                // Never surface an unrelated HTML page or credentials from a proxy.
              }
              throw RcBridgeException(
                code,
                message,
                status: response.statusCode,
              );
            }
            return raw.isEmpty ? null : jsonDecode(raw);
          }())
          .timeout(
            requestTimeout ??
                (path == '/info' &&
                        query['auth'] == 'true' &&
                        timeout < const Duration(seconds: 25)
                    ? const Duration(seconds: 25)
                    : timeout),
          );
      return result;
    } on RcBridgeException catch (error) {
      if (error.status == 401 && !retried && onUnauthorized != null) {
        final accepted = await _authorize();
        if (accepted) {
          return _request(
            method,
            path,
            query: query,
            body: body,
            onResponse: onResponse,
            requestTimeout: requestTimeout,
            reportTransport: reportTransport,
            retried: true,
          );
        }
        onAuthRejected?.call();
        throw const RcBridgeException(
          'bridge_auth_rejected',
          'Bridge không chấp nhận mật khẩu của thiết bị này',
          status: 401,
        );
      }
      rethrow;
    } on SocketException {
      if (reportTransport && !_scope.closed) onConnectionFailure?.call();
      rethrow;
    } on HttpException {
      if (reportTransport && !_scope.closed) onConnectionFailure?.call();
      rethrow;
    } on TimeoutException {
      if (reportTransport && !_scope.closed) onConnectionFailure?.call();
      rethrow;
    } finally {
      operation.close();
      if (writes) _invalidatePages();
    }
  }

  Future<bool> _authorize() async {
    final blocked = _authBlockedUntil;
    if (blocked != null && DateTime.now().isBefore(blocked)) return false;
    var accepted = false;
    try {
      accepted = await (_reauth ??= onUnauthorized!().whenComplete(() {
        _reauth = null;
      }));
      return accepted;
    } finally {
      // A failed re-registration must also start the 60 s backoff.
      _authBlockedUntil = accepted
          ? null
          : DateTime.now().add(const Duration(seconds: 60));
    }
  }

  Future<void> close() async {
    final stopped = _events.close();
    _scope.close();
    _authFailures.clear();
    await stopped;
  }
}

class _BridgeEvents {
  _BridgeEvents(
    this.client,
    this.connectTimeout,
    this.idleTimeout,
    this.reconnectAutomatically,
    this.retryDelay,
  );

  final RcBridgeClient client;
  final Duration connectTimeout;
  final Duration idleTimeout;
  final bool reconnectAutomatically;
  final Duration Function(int) retryDelay;
  late final _controller = StreamController<BridgeEvent>(
    onListen: () => _running = _run(),
    onCancel: _stop,
  );
  Stream<BridgeEvent> get stream => _controller.stream;
  TunnelHttpOperation? _operation;
  Future<void>? _running;
  Timer? _retry;
  Completer<void>? _wake;
  bool _closed = false;
  final _stopped = Completer<void>();
  bool _lost = false;
  Stopwatch? _stable;
  Stopwatch? _heard;

  bool get alive =>
      !_closed &&
      _heard != null &&
      _heard!.elapsed < const Duration(seconds: 15);

  void _signal(String type) {
    if (_closed || _controller.isClosed) return;
    final at = DateTime.now().toUtc();
    _controller.add(
      BridgeEvent.fromJson({
        'id': 'transport-${at.microsecondsSinceEpoch}-$type',
        'type': type,
        'backend': '',
        'sessionId': '',
        'at': at.toIso8601String(),
        'data': <String, dynamic>{},
      }),
    );
  }

  void disconnected({bool checkConnection = true}) {
    if (_closed) return;
    _heard = null;
    if (checkConnection) client.onConnectionFailure?.call();
    if (_lost) return;
    _lost = true;
    _signal('reconnecting');
    client.onTransportFailure?.call();
  }

  Future<void> _run() async {
    var attempt = 0;
    var reconnecting = false;
    try {
      while (!_closed && !client._scope.closed) {
        TunnelHttpOperation? operation;
        try {
          operation = client._scope.open(exclusive: 'rc-bridge-sse');
          _operation = operation;
          operation.http.connectionTimeout = connectTimeout;
          final response = await operation
              .bind(() async {
                final request = await operation!.open(
                  'GET',
                  client.baseUrl.resolve('/events'),
                );
                request.headers.set(
                  HttpHeaders.authorizationHeader,
                  client._authorization,
                );
                request.headers.set(
                  HttpHeaders.acceptHeader,
                  'text/event-stream',
                );
                return request.close();
              }())
              .timeout(connectTimeout);
          if (response.statusCode != 200 ||
              response.headers.contentType?.mimeType != 'text/event-stream') {
            throw RcBridgeException(
              'sse_failed',
              'Không mở được luồng sự kiện rc-bridge.',
              status: response.statusCode,
            );
          }
          var received = false;
          final bytes = response.timeout(idleTimeout).map((chunk) {
            _heard = Stopwatch()..start();
            if (!received) {
              received = true;
              final recovering = reconnecting || _lost;
              _lost = false;
              _stable = Stopwatch()..start();
              if (recovering) {
                _signal('reconnected');
                client.onReconnect?.call();
              } else {
                client.onConnected?.call();
              }
              reconnecting = true;
            }
            return chunk;
          });
          await for (final frame in parseSse(bytes)) {
            if (_closed) break;
            try {
              final event = BridgeEvent.fromJson(frame);
              client._rememberAuth(event);
              if ((_stable?.elapsed ?? Duration.zero) >=
                  const Duration(seconds: 30)) {
                attempt = 0;
              }
              _controller.add(event);
            } on FormatException {
              // A damaged frame must not discard the next complete event.
            } on TypeError {
              // Ignore frames missing required v1 envelope fields.
            }
          }
          if (!_closed && !operation.superseded) {
            disconnected();
          }
        } catch (error, stack) {
          if (!_closed &&
              !client._scope.closed &&
              operation?.superseded != true) {
            _controller.addError(error, stack);
            disconnected(
              checkConnection:
                  error is SocketException ||
                  error is HttpException ||
                  error is TimeoutException,
            );
          }
        } finally {
          operation?.close();
          _operation = null;
          _heard = null;
        }
        if (_closed ||
            client._scope.closed ||
            !reconnectAutomatically ||
            operation?.superseded == true) {
          break;
        }
        final wake = Completer<void>();
        _wake = wake;
        final delay = retryDelay(attempt++);
        client._log(
          'backend=rc-bridge reason=sse retry=$attempt delayMs=${delay.inMilliseconds}',
        );
        _retry = Timer(delay, wake.complete);
        await wake.future;
        _retry = null;
        _wake = null;
        if (!_closed && !client._scope.closed) {
          await Future.any([
            client.beforeReconnect?.call() ?? Future<void>.value(),
            _stopped.future,
          ]);
        }
      }
    } finally {
      unawaited(_controller.close());
    }
  }

  void _stop() {
    _closed = true;
    if (!_stopped.isCompleted) _stopped.complete();
    _operation?.close();
    _retry?.cancel();
    if (_wake?.isCompleted == false) _wake!.complete();
  }

  void retryNow() {
    _retry?.cancel();
    if (_wake?.isCompleted == false) _wake!.complete();
  }

  Future<void> close() async {
    _stop();
    await _running;
  }
}
