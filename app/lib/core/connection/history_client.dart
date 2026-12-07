import '../opencode/opencode_client.dart';
import '../opencode/opencode_v2_client.dart';

const historyReadTimeout = Duration(seconds: 30);
final _historyClients = Expando<OpencodeClient>();

// Use the native protocol's existing parsers, headers and tunnel scope with a
// separate read budget. Custom adapters retain their own history implementation;
// rc-bridge applies this budget directly to its /messages requests.
OpencodeClient historyClient(OpencodeClient source) =>
    _historyClients[source] ??= switch (source) {
      OpencodeV2Client() when source.runtimeType == OpencodeV2Client =>
        _HistoryV2Client(source),
      _
          when source.runtimeType == OpencodeClient ||
              source.runtimeType == OpencodeV1Client =>
        _HistoryV1Client(source),
      _ => source,
    };

class _HistoryV1Client extends OpencodeClient {
  _HistoryV1Client(this.source)
    : super(baseUrl: source.baseUrl, timeout: historyReadTimeout);
  final OpencodeClient source;
  @override
  Map<String, String> get requestHeaders => source.requestHeaders;
}

class _HistoryV2Client extends OpencodeV2Client {
  _HistoryV2Client(this.source)
    : super(baseUrl: source.baseUrl, password: '', timeout: historyReadTimeout);
  final OpencodeV2Client source;
  @override
  Map<String, String> get requestHeaders => source.requestHeaders;
}
