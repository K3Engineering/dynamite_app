import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:fake_async/fake_async.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:universal_ble/universal_ble.dart';

import 'package:dynamite_app/services/bt_device_config.dart';
import 'package:dynamite_app/services/kvs_client.dart';
import 'package:dynamite_app/services/kvs_protocol.dart';

import 'helpers/mockble.dart';

/// Tests for [KvsClient] against [MockBlePlatform]'s KVS emulation, driven
/// deterministically with [fakeAsync]. The mock answers KVS writes
/// synchronously, so ordinary commands resolve within a microtask flush;
/// timing paths (timeout, abort) use explicit elapses.
void main() {
  const deviceId = '2';

  KvsClient wire({void Function()? onBrokenLink}) {
    UniversalBle.setInstance(MockBlePlatform.instance);
    MockBlePlatform.instance.resetKnobs();
    final client = KvsClient(
      write: (bytes) =>
          UniversalBle.write(deviceId, btServiceId, btChrKvs, bytes),
      onBrokenLink: onBrokenLink ?? () {},
    );
    UniversalBle.onValueChange = (update) {
      if (update.characteristicId == btChrKvs) {
        client.handleNotification(update.value);
      }
    };
    return client;
  }

  final mock = MockBlePlatform.instance;

  /// Capture a command future's error into [errors] (its value is dropped).
  void track(Future<Object?> f, List<Object> errors) {
    unawaited(f.then((_) {}, onError: (Object e) => errors.add(e)));
  }

  /// Put the mock into the firmware's locked state: KVS commands are
  /// answered 'B' (busy) while the ADC feed subscription is held.
  void lockDevice() {
    mock.kvsLockWhenStreaming = true;
    unawaited(
      MockBlePlatform.instance.setNotifiable(
        deviceId,
        btServiceId,
        btChrAdcFeedId,
        BleInputProperty.notification,
      ),
    );
  }

  void unlockDevice() {
    unawaited(
      MockBlePlatform.instance.setNotifiable(
        deviceId,
        btServiceId,
        btChrAdcFeedId,
        BleInputProperty.disabled,
      ),
    );
  }

  /// A dead link: KVS commands go unanswered, so they ride out the command
  /// timeout.
  void silenceDevice() {
    mock.kvsDropCommands = true;
  }

  test('get returns the stored value; a missing key returns null', () {
    fakeAsync((async) {
      final client = wire();
      String? value;
      Object? missing = 'unset';
      unawaited(client.get(kvsFolderFactory, 'ch0.r').then((v) => value = v));
      unawaited(client.get(kvsFolderFactory, 'nope').then((v) => missing = v));
      async.flushMicrotasks();

      expect(value, mock.kvsStore[kvsFolderFactory]!['ch0.r']);
      expect(missing, isNull);
    });
  });

  test('concurrent commands are serialized and all resolve', () {
    fakeAsync((async) {
      final client = wire();
      final values = <String?>[];
      unawaited(
        Future.wait([
          client.get(kvsFolderFactory, 'ch0.raw'),
          client.get(kvsFolderFactory, 'ch1.raw'),
          client.get(kvsFolderUser, 'lc0.name'),
        ]).then(values.addAll),
      );
      async.flushMicrotasks();

      expect(values, [
        mock.kvsStore[kvsFolderFactory]!['ch0.raw'],
        mock.kvsStore[kvsFolderFactory]!['ch1.raw'],
        'Thrust cell',
      ]);
    });
  });

  test('set stores the value; client-side validation rejects bad input', () {
    fakeAsync((async) {
      final client = wire();
      bool? ok;
      unawaited(client.set(kvsFolderUser, 'lc9.cap', '50').then((v) => ok = v));
      async.flushMicrotasks();

      expect(ok, isTrue);
      expect(mock.kvsStore[kvsFolderUser]!['lc9.cap'], '50');

      final errors = <Object>[];
      track(client.set(kvsFolderUser, 'lc9.cap', ''), errors);
      track(client.set(kvsFolderUser, 'key-that-is-too-long', '1'), errors);
      async.flushMicrotasks();
      expect(errors, hasLength(2));
      expect(errors, everyElement(isA<ArgumentError>()));
    });
  });

  test('delete removes a key; deleting a missing key answers false', () {
    fakeAsync((async) {
      final client = wire();
      bool? existed;
      bool? again = true;
      unawaited(
        client.delete(kvsFolderUser, 'lc4.cap').then((v) => existed = v),
      );
      async.flushMicrotasks();

      expect(existed, isTrue);
      expect(mock.kvsStore[kvsFolderUser]!.containsKey('lc4.cap'), isFalse);

      unawaited(client.delete(kvsFolderUser, 'lc4.cap').then((v) => again = v));
      async.flushMicrotasks();
      expect(again, isFalse);
    });
  });

  test('listKeys enumerates a folder and stops at the first rejection', () {
    fakeAsync((async) {
      final client = wire();
      Map<String, int>? keys;
      unawaited(client.listKeys(kvsFolderUser).then((v) => keys = v));
      async.flushMicrotasks();

      expect(keys, isNotNull);
      expect(keys!.keys, unorderedEquals(mock.kvsStore[kvsFolderUser]!.keys));
      expect(keys!.values, everyElement(0x21));
      // Iteration ends with one rejected IDX past the last entry.
      final idxCommands = mock.kvsCommandLog
          .where((c) => c.startsWith(kvsCmdIndex))
          .toList();
      expect(idxCommands, hasLength(mock.kvsStore[kvsFolderUser]!.length + 1));
      expect(
        idxCommands.last,
        encodeKvsIndex(kvsFolderUser, mock.kvsStore[kvsFolderUser]!.length),
      );
    });
  });

  test('an unanswered command aborts the client and reports a broken link', () {
    fakeAsync((async) {
      var timeouts = 0;
      final client = wire(onBrokenLink: () => timeouts++);
      silenceDevice();

      final errors = <Object>[];
      track(client.get(kvsFolderFactory, 'ch0.r'), errors);
      track(client.get(kvsFolderFactory, 'ch1.r'), errors);
      async.elapse(const Duration(seconds: 4));

      expect(timeouts, 1);
      expect(errors, hasLength(2));
      expect(errors[0], isA<TimeoutException>());
      expect(errors[1], isA<StateError>());

      // No later command can touch the wire or consume a late response.
      mock.kvsDropCommands = false;
      mock.kvsCommandLog.clear();
      track(client.get(kvsFolderFactory, 'ch0.r'), errors);
      async.flushMicrotasks();
      expect(errors, hasLength(3));
      expect(errors.last, isA<StateError>());
      expect(mock.kvsCommandLog, isEmpty);
    });
  });

  test('command timeout includes a write that never completes', () {
    fakeAsync((async) {
      var timeouts = 0;
      final client = KvsClient(
        write: (_) => Completer<void>().future,
        onBrokenLink: () => timeouts++,
      );
      final errors = <Object>[];
      track(client.get(kvsFolderFactory, 'ch0.r'), errors);

      async.elapse(const Duration(seconds: 4));

      expect(timeouts, 1);
      expect(errors.single, isA<TimeoutException>());
    });
  });

  test('a busy answer fails fast; unlocked, the command resolves', () {
    fakeAsync((async) {
      final client = wire();
      lockDevice();

      // No 3 s ride-out: the 'B' answer settles the command immediately.
      final errors = <Object>[];
      track(client.get(kvsFolderFactory, 'ch0.r'), errors);
      async.flushMicrotasks();

      expect(errors, hasLength(1));
      expect(errors.single, isA<KvsBusyException>());

      unlockDevice();
      String? value;
      unawaited(client.get(kvsFolderFactory, 'ch0.r').then((v) => value = v));
      async.flushMicrotasks();
      expect(value, mock.kvsStore[kvsFolderFactory]!['ch0.r']);
    });
  });

  test('a device-error answer fails the command with KvsDeviceException', () {
    fakeAsync((async) {
      final client = wire();
      // Hold the write window open so the 'E' frame can be injected.
      mock.kvsCommandDelay = const Duration(seconds: 1);

      final errors = <Object>[];
      track(client.get(kvsFolderFactory, 'ch0.r'), errors);
      async.flushMicrotasks();
      client.handleNotification(Uint8List.fromList(utf8.encode('EGETFch0.r')));
      // The early response is held until the ATT write settles too.
      async.elapse(const Duration(seconds: 2));

      expect(errors, hasLength(1));
      expect(errors.single, isA<KvsDeviceException>());
      // The mock's own late answer drops quietly.
      async.elapse(const Duration(seconds: 2));
    });
  });

  test('abort fails pending and queued commands, then refuses new ones', () {
    fakeAsync((async) {
      final client = wire();
      silenceDevice();

      final errors = <Object>[];
      track(
        client.get(kvsFolderFactory, 'ch0.r'),
        errors,
      ); // stuck awaiting a response
      track(client.set(kvsFolderUser, 'lc9.cap', '1'), errors); // queued
      async.flushMicrotasks();

      client.abort();
      async.flushMicrotasks();
      expect(errors, hasLength(2));

      // The client is spent: later commands fail immediately instead of
      // touching the wire.
      mock.kvsCommandLog.clear();
      track(client.get(kvsFolderFactory, 'ch0.r'), errors);
      async.flushMicrotasks();
      expect(errors, hasLength(3));
      expect(mock.kvsCommandLog, isEmpty);
    });
  });

  test('stale frames for other commands are dropped; the live command '
      'resolves', () {
    fakeAsync((async) {
      final client = wire();
      // The mock answers when the write completes 1 s out, leaving a window
      // where 'GETFch0.r' is live and foreign frames can be injected.
      mock.kvsCommandDelay = const Duration(seconds: 1);

      String? value;
      unawaited(client.get(kvsFolderFactory, 'ch0.r').then((v) => value = v));
      async.flushMicrotasks();

      // None of these answers the live command: a shorter reject, a longer
      // reject, a different key's success, the prefix trap (the strict
      // prefix's late success frame), and another command's busy/error.
      client.handleNotification(Uint8List.fromList(utf8.encode('0GETFch0')));
      client.handleNotification(Uint8List.fromList(utf8.encode('0GETFch0.rX')));
      client.handleNotification(
        Uint8List.fromList(utf8.encode('1GETFch1.r=9')),
      );
      client.handleNotification(Uint8List.fromList(utf8.encode('1GETFch0=9')));
      client.handleNotification(Uint8List.fromList(utf8.encode('BGETFch1.r')));
      client.handleNotification(Uint8List.fromList(utf8.encode('EGETFch1.r')));
      async.elapse(const Duration(seconds: 2));

      expect(value, mock.kvsStore[kvsFolderFactory]!['ch0.r']);
    });
  });

  test('a duplicate frame in the write window does not throw', () {
    fakeAsync((async) {
      final client = wire();
      // The firmware notifies before the ATT write response, so a frame can
      // land while the write is still awaited; a duplicate must be dropped,
      // not double-complete the completer.
      mock.kvsCommandDelay = const Duration(seconds: 1);

      String? value;
      unawaited(client.get(kvsFolderFactory, 'ch0.r').then((v) => value = v));
      async.flushMicrotasks();

      final f = Uint8List.fromList(utf8.encode('1GETFch0.r=1,2,3'));
      client.handleNotification(f);
      expect(() => client.handleNotification(f), returnsNormally);
      // The early frame does not release the caller before the ATT ack.
      async.elapse(const Duration(seconds: 1));
      expect(value, '1,2,3');
      // The mock's own frame drops quietly as a duplicate.
      async.flushMicrotasks();
    });
  });

  test('frames arriving after abort are dropped without error', () {
    fakeAsync((async) {
      final client = wire();
      silenceDevice();
      final errors = <Object>[];
      track(client.get(kvsFolderFactory, 'ch0.r'), errors);
      async.flushMicrotasks();

      client.abort();
      final f = Uint8List.fromList(utf8.encode('1GETFch0.r=1'));
      expect(() => client.handleNotification(f), returnsNormally);
      async.flushMicrotasks();
      expect(errors, hasLength(1));
    });
  });

  test(
    'an early response cannot release a later command while the write hangs',
    () {
      fakeAsync((async) {
        final writeGate = Completer<void>();
        final requests = <Uint8List>[];
        var brokenLinks = 0;
        final client = KvsClient(
          write: (bytes) {
            requests.add(bytes);
            return writeGate.future;
          },
          onBrokenLink: () => brokenLinks++,
        );
        final errors = <Object>[];
        track(client.get(kvsFolderFactory, 'ch0.r'), errors);
        track(client.get(kvsFolderFactory, 'ch1.r'), errors);
        async.flushMicrotasks();

        // The response is valid but the ATT write never settles. Together the
        // two halves must still time out as one unfinished round trip.
        client.handleNotification(
          Uint8List.fromList(utf8.encode('1GETFch0.r=1')),
        );
        async.elapse(const Duration(seconds: 4));
        expect(brokenLinks, 1);
        expect(errors, hasLength(2));
        expect(errors[0], isA<TimeoutException>());
        expect(errors[1], isA<StateError>());
        expect(requests, hasLength(1));
      });
    },
  );

  test(
    'a platform operation timeout spends the client and fails the queue',
    () {
      fakeAsync((async) {
        var writes = 0;
        var brokenLinks = 0;
        final client = KvsClient(
          write: (_) {
            writes++;
            return Future<void>.error(
              UniversalBleException(
                code: UniversalBleErrorCode.operationTimeout,
                message: 'operation timed out',
              ),
            );
          },
          onBrokenLink: () => brokenLinks++,
        );
        final errors = <Object>[];
        track(client.get(kvsFolderFactory, 'ch0.r'), errors);
        track(client.get(kvsFolderFactory, 'ch1.r'), errors);
        async.flushMicrotasks();

        expect(errors, hasLength(2));
        expect(errors.first, isA<UniversalBleException>());
        expect(errors.last, isA<StateError>());
        expect(brokenLinks, 1);
        expect(writes, 1);
        track(client.get(kvsFolderFactory, 'ch2.r'), errors);
        async.flushMicrotasks();
        expect(errors, hasLength(3));
        expect(writes, 1);
      });
    },
  );

  test('abort cancels the command timeout when the write never completes', () {
    fakeAsync((async) {
      var brokenLinks = 0;
      final client = KvsClient(
        write: (_) => Completer<void>().future,
        onBrokenLink: () => brokenLinks++,
      );
      final errors = <Object>[];
      track(client.get(kvsFolderFactory, 'ch0.r'), errors);
      track(client.get(kvsFolderFactory, 'ch1.r'), errors);
      async.flushMicrotasks();
      expect(async.pendingTimers, hasLength(1));

      client.abort();
      async.flushMicrotasks();

      expect(errors, hasLength(2));
      expect(errors, everyElement(isA<StateError>()));
      expect(async.pendingTimers, isEmpty);
      async.elapse(const Duration(seconds: 4));
      expect(brokenLinks, 0);
      expect(async.pendingTimers, isEmpty);
    });
  });

  test('abort consumes a late write error without reporting a broken link', () {
    fakeAsync((async) {
      final writeGate = Completer<void>();
      var brokenLinks = 0;
      final client = KvsClient(
        write: (_) => writeGate.future,
        onBrokenLink: () => brokenLinks++,
      );
      final errors = <Object>[];
      track(client.get(kvsFolderFactory, 'ch0.r'), errors);
      async.flushMicrotasks();

      client.abort();
      async.flushMicrotasks();
      expect(errors.single, isA<StateError>());

      expect(async.pendingTimers, isEmpty);
      writeGate.completeError(StateError('late platform failure'));
      async.elapse(const Duration(seconds: 4));
      expect(errors.single, isA<StateError>());
      expect(brokenLinks, 0);
      expect(async.pendingTimers, isEmpty);
    });
  });
}
