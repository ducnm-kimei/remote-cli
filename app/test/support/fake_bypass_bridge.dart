import 'package:remote_cli/core/bridge/bootstrap.dart';
import 'package:remote_cli/core/bridge/rc_bridge_client.dart';
import 'package:remote_cli/core/ssh/local_forwarder.dart';

/// Bridge that only answers the permission bypass switch.
class BypassBridgeClient extends RcBridgeClient {
  BypassBridgeClient(this.enabled)
    : super(baseUrl: Uri.parse('http://127.0.0.1:1'), password: '');

  /// Null imitates a bridge that predates the switch.
  bool? enabled;
  bool failWrites = false;
  final writes = <bool>[];

  Map<String, dynamic> get _info => {
    'version': '1.0.0',
    'pid': 1,
    'backends': <Object>[],
    'bypassPermissions': ?enabled,
  };

  @override
  Future<BridgeInfo> info({bool checkAuth = false}) async =>
      BridgeInfo.fromJson(_info);

  @override
  Future<bool> setBypassPermissions(bool value) async {
    writes.add(value);
    if (failWrites) throw const FormatException('fixture failure');
    return enabled = value;
  }

  RcBridgeConnection get connection =>
      RcBridgeConnection(this, _Forwarder(), BridgeInfo.fromJson(_info));
}

class _Forwarder implements PortForwarder {
  @override
  int get localPort => 1;

  @override
  Future<int> start(int remotePort) async => 1;

  @override
  Future<void> close() async {}
}
