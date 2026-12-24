import '../opencode/opencode_client.dart';
import '../opencode/opencode_v2_client.dart';

const historyReadTimeout = Duration(seconds: 30);
final _historyClients = Expando<OpencodeClient>();
final _controlClients = Expando<OpencodeClient>();

// Keep user decisions pending through the complete transport race. Individual
// history reads retain their own budget and never authorize a reconnect.
OpencodeClient controlClient(OpencodeClient source) =>
    _controlClients[source] ??= switch (source) {
      OpencodeV2Client() when source.runtimeType == OpencodeV2Client =>
        _HistoryV2Client(source, budget: const Duration(seconds: 90)),
      _
          when source.runtimeType == OpencodeClient ||
              source.runtimeType == OpencodeV1Client =>
        _HistoryV1Client(source, budget: const Duration(seconds: 90)),
      _ => source,
    };

// Use the native protocol's existing parsers, headers and tunnel scope with a
// separate read budget. Custom adapters retain their own history implementation;
// rc-bridge applies this budget directly to its /messages requests.
OpencodeClient historyClient(OpencodeClient source) =>
    _historyClients[source] ??= switch (source) {
      _HistoryV2Client() => _HistoryV2Client(source.source),
      _HistoryV1Client() => _HistoryV1Client(source.source),
      OpencodeV2Client() when source.runtimeType == OpencodeV2Client =>
        _HistoryV2Client(source),
      _
          when source.runtimeType == OpencodeClient ||
              source.runtimeType == OpencodeV1Client =>
        _HistoryV1Client(source),
      _ => source,
    };

class _HistoryV1Client extends OpencodeClient {
  _HistoryV1Client(this.source, {Duration budget = historyReadTimeout})
    : super(baseUrl: source.baseUrl, timeout: budget);
  final OpencodeClient source;
  @override
  Map<String, String> get requestHeaders => source.requestHeaders;
}

class _HistoryV2Client extends OpencodeV2Client {
  _HistoryV2Client(this.source, {Duration budget = historyReadTimeout})
    : super(baseUrl: source.baseUrl, password: '', timeout: budget);
  final OpencodeV2Client source;
  @override
  Map<String, String> get requestHeaders => source.requestHeaders;
}
