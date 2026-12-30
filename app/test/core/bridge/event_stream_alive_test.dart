import 'package:flutter_test/flutter_test.dart';

import '../../support/fake_bridge.dart';

void main() {
  test(
    'a delivering event stream marks the bridge as alive until it ends',
    () async {
      final fake = FakeBridge();
      await fake.start();
      expect(fake.client.eventStreamAlive, isFalse);

      final subscription = fake.client.events.listen((_) {}, onError: (_) {});
      for (var i = 0; i < 100 && !fake.client.eventStreamAlive; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      expect(fake.client.eventStreamAlive, isTrue);

      await subscription.cancel();
      await fake.client.close();
      expect(fake.client.eventStreamAlive, isFalse);
      await fake.close();
    },
  );
}
