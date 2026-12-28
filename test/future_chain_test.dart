import 'package:flutter_test/flutter_test.dart';

import 'package:dynamite_app/utils/future_chain.dart';

void main() {
  group('FutureChain', () {
    test(
      'rejects same-chain re-entrancy without poisoning the queue',
      () async {
        final chain = FutureChain();

        await expectLater(
          chain.run(() async {
            await chain.run(() async {});
          }),
          throwsStateError,
        );

        var laterOperationRan = false;
        await chain.run(() async {
          laterOperationRan = true;
        });
        expect(laterOperationRan, isTrue);
      },
    );

    test('allows an operation to await another chain', () async {
      final outer = FutureChain();
      final inner = FutureChain();
      final events = <String>[];

      await outer.run(() async {
        events.add('outer start');
        await inner.run(() async {
          events.add('inner');
        });
        events.add('outer end');
      });

      expect(events, ['outer start', 'inner', 'outer end']);
    });
  });
}
