import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:fake_async/fake_async.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:universal_ble/universal_ble.dart';

import 'package:dynamite_app/models/board_calibration.dart';
import 'package:dynamite_app/models/device_flash.dart';
import 'package:dynamite_app/models/device_profile.dart';
import 'package:dynamite_app/models/load_cell.dart';
import 'package:dynamite_app/services/bt_device_config.dart';
import 'package:dynamite_app/services/gatt_link_backend.dart';
import 'package:dynamite_app/services/kvs_client.dart';
import 'package:dynamite_app/services/kvs_protocol.dart';

import 'helpers/flash_docs.dart';
import 'helpers/mockble.dart';

Uint8List frame(String s) => Uint8List.fromList(utf8.encode(s));

void main() {
  group('KVS protocol', () {
    group('request encoding', () {
      test('builds the firmware command strings', () {
        expect(encodeKvsGet(kvsFolderFactory, 'ch0.raw'), 'GETFch0.raw');
        expect(
          encodeKvsSet(kvsFolderUser, 'lc0.cap', '200'),
          'SETUlc0.cap=200',
        );
        expect(encodeKvsDelete(kvsFolderUser, 'lc0.name'), 'DELUlc0.name');
        expect(encodeKvsIndex(kvsFolderFactory, 0), 'IDXF0');
        // IDX numbers are hex text (firmware parses base 16).
        expect(encodeKvsIndex(kvsFolderFactory, 26), 'IDXF1a');
      });

      test('SET/DEL refuse the Factory partition (read-only to the app)', () {
        // Board calibration belongs to factory tooling; the app reads it but
        // must never write it — enforced at the frame-build choke point.
        expect(
          () => encodeKvsSet(kvsFolderFactory, 'ch0.raw', '1'),
          throwsArgumentError,
        );
        expect(
          () => encodeKvsDelete(kvsFolderFactory, 'ch0.raw'),
          throwsArgumentError,
        );
        // Reads and the writable folders are unaffected.
        expect(encodeKvsGet(kvsFolderFactory, 'ch0.raw'), isNotEmpty);
        expect(encodeKvsSet(kvsFolderSettings, 'device_name', 'x'), isNotEmpty);
      });

      test('rejects keys/values beyond the firmware limits', () {
        expect(() => encodeKvsGet(kvsFolderFactory, ''), throwsArgumentError);
        expect(
          () => encodeKvsGet(kvsFolderFactory, 'k' * (kvsMaxKeyLength + 1)),
          throwsArgumentError,
        );
        expect(
          () => encodeKvsSet(kvsFolderUser, 'a=b', 'v'),
          throwsArgumentError,
        );
        expect(() => encodeKvsSet(kvsFolderUser, 'k', ''), throwsArgumentError);
        expect(
          () => encodeKvsSet(kvsFolderUser, 'k', 'v' * (kvsMaxValueLength + 1)),
          throwsArgumentError,
        );
        // The limits themselves are accepted.
        expect(
          encodeKvsSet(
            kvsFolderUser,
            'k' * kvsMaxKeyLength,
            'v' * kvsMaxValueLength,
          ),
          isNotEmpty,
        );
      });
    });

    group('response parsing', () {
      test('a successful GET carries the value as payload', () {
        final r = parseKvsResponse('GETFch0.raw', frame('1GETFch0.raw=1,2,3'))!;
        expect(r.status, KvsStatus.ok);
        expect(r.payload, '1,2,3');
      });

      test('a successful SET carries an empty payload', () {
        final r = parseKvsResponse('SETFk=v', frame('1SETFk=v='))!;
        expect(r.status, KvsStatus.ok);
        expect(r.payload, isEmpty);
      });

      test('a rejected command is status 0 with no payload', () {
        final r = parseKvsResponse('GETFmissing', frame('0GETFmissing'))!;
        expect(r.status, KvsStatus.rejected);
        expect(r.payload, isEmpty);
      });

      test('busy and error answers parse with no payload', () {
        // 'B': the firmware device lock while the ADC feed streams.
        final busy = parseKvsResponse('SETFa=b', frame('BSETFa=b'))!;
        expect(busy.status, KvsStatus.busy);
        expect(busy.payload, isEmpty);
        // 'E': a storage-layer failure on the device.
        final error = parseKvsResponse('IDXFa', frame('EIDXFa'))!;
        expect(error.status, KvsStatus.error);
        expect(error.payload, isEmpty);
      });

      test('busy and error answers throw; ok and rejected settle', () {
        final busy = parseKvsResponse('SETFa=b', frame('BSETFa=b'))!;
        expect(busy.throwIfBusyOrError, throwsA(isA<KvsBusyException>()));
        final error = parseKvsResponse('GETFa', frame('EGETFa'))!;
        expect(error.throwIfBusyOrError, throwsA(isA<KvsDeviceException>()));
        final ok = parseKvsResponse('GETFa', frame('1GETFa=v'))!;
        expect(ok.throwIfBusyOrError, returnsNormally);
        final rejected = parseKvsResponse('GETFa', frame('0GETFa'))!;
        expect(rejected.throwIfBusyOrError, returnsNormally);
      });

      test('payloads may contain = (values, IDX entries)', () {
        final r = parseKvsResponse('IDXF0', frame('1IDXF0=ch0.raw=21'))!;
        expect(r.status, KvsStatus.ok);
        expect(r.payload, 'ch0.raw=21');
      });

      test('SET echoes with = inside the request still match', () {
        final r = parseKvsResponse(
          'SETUlc0.cap=200',
          frame('1SETUlc0.cap=200='),
        )!;
        expect(r.status, KvsStatus.ok);
        expect(r.payload, isEmpty);
      });

      test('a well-formed frame for a different command is stale, not an error', () {
        expect(parseKvsResponse('GETFaaa', frame('1GETFbbb=x')), isNull);
        // Reject frames shorter or longer than the pending request aren't its
        // answer either (prefix-free matching, both directions).
        expect(parseKvsResponse('GETFaa', frame('0GETFa')), isNull);
        expect(parseKvsResponse('GETFaa', frame('0GETFaaX')), isNull);
        // The prefix trap that killed live commands before: a longer request's
        // late success frame while its strict prefix is pending.
        expect(parseKvsResponse('GETFabc', frame('1GETFabcX=9')), isNull);
        // Busy and error answers to other commands are stale too.
        expect(parseKvsResponse('GETFaa', frame('BGETFbb')), isNull);
        expect(parseKvsResponse('GETFaa', frame('EGETFbb')), isNull);
      });

      test(
        "a late answer to another SET is stale: its echo carries the request's "
        "'=' and must not read as a payload",
        () {
          // A pending GET must drop all three: the echo never matches, so no
          // shape of a foreign SET answer can fail the command in flight.
          expect(
            parseKvsResponse('GETFaaa', frame('0SETUlc0.cap=200')),
            isNull,
          );
          expect(
            parseKvsResponse('GETFaaa', frame('BSETUlc0.cap=200')),
            isNull,
          );
          expect(
            parseKvsResponse('GETFaaa', frame('ESETUlc0.cap=200')),
            isNull,
          );
          // The same shape against a pending SET: the non-success echo matches
          // the pending request exactly, so it settles as the live answer.
          final rejected = parseKvsResponse(
            'SETUlc0.cap=200',
            frame('0SETUlc0.cap=200'),
          )!;
          expect(rejected.status, KvsStatus.rejected);
          expect(rejected.payload, isEmpty);
        },
      );

      test('a frame that is not this command\'s answer is dropped, whatever '
          'its shape', () {
        // No transaction id exists on the wire, so an empty frame, a foreign
        // echo, or garbage are all "not this command's answer": dropping them
        // lets the live command time out rather than failing it on someone
        // else's bytes.
        expect(parseKvsResponse('GETFa', Uint8List(0)), isNull);
        expect(parseKvsResponse('GETFaa', frame('1GETF')), isNull);
        expect(parseKvsResponse('GETFaa', frame('BGETFbb=x')), isNull);
        expect(parseKvsResponse('GETFaa', frame('EGETFbb=x')), isNull);
        expect(parseKvsResponse('GETFa', frame('BGETFa=x')), isNull);
        expect(parseKvsResponse('SETUk=a', frame('BSETUk=a=b')), isNull);
        expect(
          parseKvsResponse('GETFa', Uint8List.fromList([0x32, 0x47, 0x00])),
          isNull,
        );
      });

      test(
        'an echo of this command with a malformed body is a protocol error',
        () {
          // A success echo must carry '=payload'.
          expect(
            () => parseKvsResponse('GETFa', frame('1GETFa')),
            throwsFormatException,
          );
          // An unknown status byte on a matching echo.
          expect(
            () => parseKvsResponse('GETFa', frame('2GETFa=x')),
            throwsFormatException,
          );
        },
      );

      test('undecodable payload bytes are protocol errors, not U+FFFD', () {
        // Payload bytes that aren't valid UTF-8 (here a lone 0xFF) pass every
        // frame check but must fail outright: the protocol carries ASCII text,
        // so this can only be corruption — decoding leniently would let a
        // corrupted calibration read masquerade as an uncalibrated board.
        final bytes = Uint8List.fromList([...utf8.encode('1GETFk='), 0xFF]);
        expect(() => parseKvsResponse('GETFk', bytes), throwsFormatException);
      });
    });

    group('IDX payload parsing', () {
      test('splits key and hex type at the last =', () {
        final e = parseKvsIndexPayload('ch0.raw=21');
        expect(e.$1, 'ch0.raw');
        expect(e.$2, 0x21);
      });

      test('rejects malformed payloads', () {
        expect(() => parseKvsIndexPayload(''), throwsFormatException);
        expect(() => parseKvsIndexPayload('=21'), throwsFormatException);
        expect(() => parseKvsIndexPayload('key='), throwsFormatException);
        expect(() => parseKvsIndexPayload('key=zz'), throwsFormatException);
      });
    });
  });

  /// Tests for [KvsClient] against [MockBlePlatform]'s KVS emulation, driven
  /// deterministically with [fakeAsync]. The mock answers KVS writes
  /// synchronously, so ordinary commands resolve within a microtask flush;
  /// timing paths (timeout, abort) use explicit elapses.
  group('KvsClient', () {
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
        unawaited(
          client.get(kvsFolderFactory, 'nope').then((v) => missing = v),
        );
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
        unawaited(
          client.set(kvsFolderUser, 'lc9.cap', '50').then((v) => ok = v),
        );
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

        unawaited(
          client.delete(kvsFolderUser, 'lc4.cap').then((v) => again = v),
        );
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
        expect(
          idxCommands,
          hasLength(mock.kvsStore[kvsFolderUser]!.length + 1),
        );
        expect(
          idxCommands.last,
          encodeKvsIndex(kvsFolderUser, mock.kvsStore[kvsFolderUser]!.length),
        );
      });
    });

    test(
      'an unanswered command aborts the client and reports a broken link',
      () {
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
      },
    );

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
        client.handleNotification(
          Uint8List.fromList(utf8.encode('EGETFch0.r')),
        );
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
        client.handleNotification(
          Uint8List.fromList(utf8.encode('0GETFch0.rX')),
        );
        client.handleNotification(
          Uint8List.fromList(utf8.encode('1GETFch1.r=9')),
        );
        client.handleNotification(
          Uint8List.fromList(utf8.encode('1GETFch0=9')),
        );
        client.handleNotification(
          Uint8List.fromList(utf8.encode('BGETFch1.r')),
        );
        client.handleNotification(
          Uint8List.fromList(utf8.encode('EGETFch1.r')),
        );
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

    test(
      'abort cancels the command timeout when the write never completes',
      () {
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
      },
    );

    test(
      'abort consumes a late write error without reporting a broken link',
      () {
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
      },
    );
  });

  /// Tests for [KvsFlashTransport]: the document-level view over the per-key
  /// KVS, against [MockBlePlatform]'s KVS emulation (fakeAsync, like
  /// kvs_client_test.dart).
  group('KvsFlashTransport', () {
    const deviceId = '2';

    (KvsFlashTransport, KvsClient) wire({bool reset = true}) {
      UniversalBle.setInstance(MockBlePlatform.instance);
      if (reset) MockBlePlatform.instance.resetKnobs();
      final client = KvsClient(
        write: (bytes) =>
            UniversalBle.write(deviceId, btServiceId, btChrKvs, bytes),
        onBrokenLink: () {},
      );
      UniversalBle.onValueChange = (update) {
        if (update.characteristicId == btChrKvs) {
          client.handleNotification(update.value);
        }
      };
      return (KvsFlashTransport(client), client);
    }

    final mock = MockBlePlatform.instance;

    KvsSnapshot? read(KvsFlashTransport transport, FakeAsync async) {
      KvsSnapshot? snapshot;
      unawaited(transport.readKvsSnapshot().then((s) => snapshot = s));
      async.flushMicrotasks();
      return snapshot;
    }

    Object? writeSlots(
      KvsFlashTransport transport,
      KvsSnapshot base,
      Map<String, String> lcKeys,
      FakeAsync async, {
      bool reconcileAll = false,
    }) {
      Object? error;
      unawaited(
        transport
            .writeSlots(base, lcKeys, reconcileAll: reconcileAll)
            .then((_) {}, onError: (Object e) => error = e),
      );
      async.flushMicrotasks();
      return error;
    }

    /// The fixture document's slot keys, exactly as a save would emit them.
    Map<String, String> fixtureSlots() => flashFromDoc(
      demoBoardCalibrationDoc,
      pgaGains: const [1, 1, 1, 1],
    ).slots.toKv();

    Object? revert(
      KvsFlashTransport transport,
      KvsSnapshot base,
      FakeAsync async,
    ) {
      Object? error;
      unawaited(
        transport
            .revertUserCalibration(base)
            .then((_) {}, onError: (Object e) => error = e),
      );
      async.flushMicrotasks();
      return error;
    }

    test('revertUserCalibration deletes the User group and nothing else', () {
      fakeAsync((async) {
        final (transport, _) = wire();
        // A recalibration lives next to the slots in User.
        mock.kvsStore[kvsFolderUser]!.addAll({
          'cal.date': '2026-09-01',
          'cal.origin': 'user',
          'cal.r.prov': 'nominal',
          for (int i = 0; i < kAdcChannelCount; ++i) ...{
            'ch$i.r': '10000,10,10,10,10,10000',
            'ch$i.raw': '6000000,3000000,0,-3000000,-6000000',
          },
        });
        final before = read(transport, async)!;
        final userKeysBefore = before.user.keys.toSet();

        expect(revert(transport, before, async), isNull);

        final userAfter = mock.kvsStore[kvsFolderUser]!;
        // Every cal-group key went; the slot keys and unknown User keys stayed.
        expect(userAfter.keys.where(calGroupKeys.contains), isEmpty);
        expect(userAfter.keys.toSet(), userKeysBefore.difference(calGroupKeys));
        // Factory is untouched: the as-built calibration is the fallback.
        expect(mock.kvsStore[kvsFolderFactory]!['cal.date'], isNotNull);

        final flash = DeviceFlash.fromKvs(
          read(transport, async)!,
          pgaGains: const [1, 1, 1, 1],
        );
        final board = flash.board as ProvisionedBoardCalibration;
        expect(board.calGroup!.namespace, CalNamespace.factory);
      });
    });

    test('revertUserCalibration fails loudly with no User group', () {
      fakeAsync((async) {
        final (transport, _) = wire();
        final base = read(transport, async)!;
        expect(revert(transport, base, async), isA<StateError>());
      });
    });

    test('readKvsSnapshot reads the seeded store folder-separated', () {
      fakeAsync((async) {
        final (transport, _) = wire();
        final snapshot = read(transport, async);

        expect(snapshot, isNotNull);
        expect(snapshot!.factory['adc_fsr'], '1.2,nominal');
        expect(snapshot.user['lc0.cap'], '200');
        const gains = [1.0, 1.0, 1.0, 1.0];
        final flash = DeviceFlash.fromKvs(snapshot, pgaGains: gains);
        final fixture = flashFromDoc(demoBoardCalibrationDoc, pgaGains: gains);
        final board = flash.board as ProvisionedBoardCalibration;
        final fixtureBoard = fixture.board as ProvisionedBoardCalibration;
        expect(board.calGroup!.date, fixtureBoard.calGroup!.date);
        expect(board.channels.every((c) => c.isCalibrated), isTrue);
        expect(
          (board.channels[0] as CalibratedChannelBoard).offsetCounts,
          closeTo(845.2, 1e-9),
        );
        expect(flash.slots, fixture.slots);
      });
    });

    test('a write with unchanged content issues no commands', () {
      fakeAsync((async) {
        final (transport, _) = wire();
        final base = read(transport, async)!;
        mock.kvsCommandLog.clear();

        expect(writeSlots(transport, base, fixtureSlots(), async), isNull);
        expect(mock.kvsCommandLog, isEmpty);
      });
    });

    test('writes are a minimal, User-folder diff of slot keys only', () {
      fakeAsync((async) {
        final (transport, _) = wire();
        final base = read(transport, async)!;
        mock.kvsCommandLog.clear();

        // Change one slot value, empty slot 5, add slot 7.
        final modified = fixtureSlots()
          ..['lc0.sens'] = '1.9985'
          ..remove('lc4.name')
          ..remove('lc4.cap')
          ..remove('lc4.sens')
          ..['lc6.cap'] = '50'
          ..['lc6.sens'] = '2';

        expect(writeSlots(transport, base, modified, async), isNull);

        // Only the changed keys were touched: two SETs for the new slot, one
        // for the edited value, three DELs for the emptied slot — all in U,
        // nothing in F.
        expect(mock.kvsCommandLog, [
          'SETUlc0.sens=1.9985',
          'SETUlc6.cap=50',
          'SETUlc6.sens=2',
          'DELUlc4.cap',
          'DELUlc4.name',
          'DELUlc4.sens',
        ]);

        final user = mock.kvsStore[kvsFolderUser]!;
        expect(user['lc0.sens'], '1.9985');
        expect(user['lc6.cap'], '50');
        expect(user.containsKey('lc4.cap'), isFalse);
        // The Factory folder (board calibration) was not part of the diff.
        expect(
          mock.kvsStore[kvsFolderFactory]!['ch0.raw'],
          parseFlashKv(demoBoardCalibrationDoc)['ch0.raw'],
        );
      });
    });

    test('unknown keys are never touched; non-slot keys are refused', () {
      fakeAsync((async) {
        final (transport, _) = wire();
        // Keys the model doesn't know, planted in both folders.
        mock.kvsStore[kvsFolderFactory]!['vendor.x'] = '42';
        mock.kvsStore[kvsFolderUser]!['lc3.tare'] = '123';
        final snapshot = read(transport, async)!;
        expect(snapshot.factory['vendor.x'], '42');
        expect(snapshot.user['lc3.tare'], '123');
        mock.kvsCommandLog.clear();

        // A slot write leaves the unknown keys alone (slot writes only ever
        // name exact schema slot keys, and DELs are scoped to the same set).
        expect(writeSlots(transport, snapshot, fixtureSlots(), async), isNull);
        expect(mock.kvsCommandLog, isEmpty);
        expect(mock.kvsStore[kvsFolderFactory]!['vendor.x'], '42');
        expect(mock.kvsStore[kvsFolderUser]!['lc3.tare'], '123');

        // A non-slot key can never be submitted to the device through here.
        expect(
          writeSlots(transport, snapshot, {'vendor.x': '43'}, async),
          isA<ArgumentError>(),
        );
        expect(
          writeSlots(transport, snapshot, {'lcx.cap': '1'}, async),
          isA<ArgumentError>(),
        );
        expect(mock.kvsStore[kvsFolderFactory]!['vendor.x'], '42');
        expect(mock.kvsStore[kvsFolderUser]!['lc3.tare'], '123');
      });
    });

    test('clearing the rig deletes schema slot keys only', () {
      fakeAsync((async) {
        final (transport, _) = wire();
        mock.kvsStore[kvsFolderUser]!['lc3.tare'] = '123';
        final base = read(transport, async)!;
        mock.kvsCommandLog.clear();

        expect(writeSlots(transport, base, const {}, async), isNull);
        expect(mock.kvsStore[kvsFolderUser]!['lc3.tare'], '123');
        expect(mock.kvsCommandLog.where((c) => c == 'DELUlc3.tare'), isEmpty);
        expect(mock.kvsStore[kvsFolderUser]!.containsKey('lc0.cap'), isFalse);
      });
    });

    test('a write against an empty base writes every desired slot key', () {
      fakeAsync((async) {
        final (transport, client) = wire();
        mock.kvsStore.forEach((_, folder) => folder.clear());
        final base = KvsSnapshot(factory: const {}, user: const {});
        const lcKeys = {
          'lc0.name': 'Thrust cell',
          'lc0.cap': '200',
          'lc0.sens': '1.9993',
        };
        expect(writeSlots(transport, base, lcKeys, async), isNull);

        // Everything landed in the User folder.
        expect(mock.kvsStore[kvsFolderUser]!['lc0.name'], 'Thrust cell');
        expect(mock.kvsStore[kvsFolderFactory], isEmpty);
        expect(mock.kvsStore[kvsFolderSettings], isEmpty);

        // And a fresh read reassembles the same slots.
        final reread = read(KvsFlashTransport(client), async)!;
        expect(
          DeviceFlash.fromKvs(reread, pgaGains: const [1, 1, 1, 1]).slots,
          flashFromDoc(
            'lc0.name=Thrust cell\nlc0.cap=200\nlc0.sens=1.9993',
            pgaGains: const [1, 1, 1, 1],
          ).slots,
        );
      });
    });

    test('an empty KVS reads as an empty store (unprovisioned unit)', () {
      fakeAsync((async) {
        final (transport, _) = wire();
        mock.kvsStore.forEach((_, folder) => folder.clear());

        final snapshot = read(transport, async)!;
        expect(snapshot.factory, isEmpty);
        expect(snapshot.user, isEmpty);
      });
    });

    test('a mid-write failure converges on a fresh link: reconnect reads partial '
        'state, and the remaining diff completes it', () {
      fakeAsync((async) {
        final (transport, _) = wire();
        final base = read(transport, async)!;
        mock.kvsCommandLog.clear();

        // The same six-op diff as the minimal-diff test above: one changed
        // value (SET), one new two-key slot (SET, SET), one emptied slot
        // (DEL x3) - plenty of room for a mid-sequence failure.
        final modified = fixtureSlots()
          ..['lc0.sens'] = '1.9985'
          ..remove('lc4.name')
          ..remove('lc4.cap')
          ..remove('lc4.sens')
          ..['lc6.cap'] = '50'
          ..['lc6.sens'] = '2';

        // The first SET lands synchronously (the mock answers in the write
        // handler); arming the one-command failure afterwards makes the
        // SECOND op the one that throws.
        Object? error;
        unawaited(
          transport
              .writeSlots(base, modified)
              .then((_) {}, onError: (Object e) => error = e),
        );
        mock.kvsCommandsToFail = 1;
        async.flushMicrotasks();

        // The write failed on the second op; only the confirmed first op is
        // in the log, and the armed failure is spent.
        expect(error, isA<StateError>());
        expect(mock.kvsCommandLog, ['SETUlc0.sens=1.9985']);
        expect(mock.kvsCommandsToFail, 0);
        mock.kvsCommandLog.clear();

        // A transport error spends the KVS client and tears down its link, so
        // the retry arrives on a fresh client/transport. Reconnect's read finds
        // the confirmed first op, so only the unapplied remainder is re-issued;
        // every SET overwrites and a DEL of an absent key is absorbed.
        final (retry, client) = wire(reset: false);
        final retryBase = read(retry, async)!;
        mock.kvsCommandLog.clear();
        expect(writeSlots(retry, retryBase, modified, async), isNull);
        expect(mock.kvsCommandLog, [
          'SETUlc6.cap=50',
          'SETUlc6.sens=2',
          'DELUlc4.cap',
          'DELUlc4.name',
          'DELUlc4.sens',
        ]);

        // A fresh read-back reassembles exactly the intended slots.
        final reread = read(KvsFlashTransport(client), async)!;
        expect(
          DeviceFlash.fromKvs(
            reread,
            pgaGains: const [1, 1, 1, 1],
          ).slots.toKv(),
          modified,
        );
      });
    });

    test('a partial protocol failure triggers a converging full-slot retry', () {
      fakeAsync((async) {
        final (transport, _) = wire();
        final base = read(transport, async)!;
        mock.kvsCommandLog.clear();

        final unchanged = fixtureSlots()
          ..remove('lc0.cap')
          ..remove('lc0.sens');
        final firstAttempt = {'lc0.cap': '250', 'lc0.sens': '2', ...unchanged};
        mock.kvsBusyCommand = 'SETUlc0.sens=2';

        // The first SET is confirmed; the second is an ordinary busy response,
        // which must leave the same client usable for a retry.
        expect(
          writeSlots(transport, base, firstAttempt, async),
          isA<KvsBusyException>(),
        );
        expect(mock.kvsStore[kvsFolderUser]!['lc0.cap'], '250');
        expect(mock.kvsCommandLog, ['SETUlc0.cap=250', 'SETUlc0.sens=2']);

        // Revert the confirmed key to its original base value. A minimal diff
        // would skip that repair, so the document requests full reconciliation.
        mock.kvsBusyCommand = null;
        mock.kvsCommandLog.clear();
        final retry = {'lc0.cap': '200', 'lc0.sens': '2', ...unchanged};
        expect(
          writeSlots(transport, base, retry, async, reconcileAll: true),
          isNull,
        );
        expect(mock.kvsCommandLog, hasLength(rigSlotKeys.length));
        expect(
          mock.kvsCommandLog,
          containsAll(['SETUlc0.cap=200', 'SETUlc0.sens=2']),
        );
        expect(mock.kvsStore[kvsFolderUser]!['lc0.cap'], '200');
        expect(mock.kvsStore[kvsFolderUser]!['lc0.sens'], '2');
      });
    });

    test('read failure throws; write failure throws', () {
      fakeAsync((async) {
        final (transport, _) = wire();
        mock.failKvsCommands = true;

        Object? readError;
        unawaited(
          transport.readKvsSnapshot().then(
            (_) {},
            onError: (Object e) => readError = e,
          ),
        );
        async.flushMicrotasks();
        expect(readError, isA<StateError>());

        expect(
          writeSlots(
            transport,
            KvsSnapshot(factory: const {}, user: const {}),
            {'lc0.cap': '100', 'lc0.sens': '2'},
            async,
          ),
          isA<StateError>(),
        );
      });
    });
  });

  group('KvsSnapshot', () {
    test('KvsSnapshot sorts keys in each folder', () {
      final snapshot = KvsSnapshot(
        factory: const {'z': 'factory', 'a': '1'},
        user: const {'z': 'user', 'lc0.cap': '200'},
      );

      expect(snapshot.factory.keys, ['a', 'z']);
      expect(snapshot.user.keys, ['lc0.cap', 'z']);
    });

    test('withUserSlots replaces schema slots and preserves unknown keys', () {
      final snapshot = KvsSnapshot(
        factory: const {'adc_fsr': '1.2'},
        user: const {'lc0.cap': '200', 'lc0.sens': '2', 'lc3.tare': '123'},
      );

      final saved = snapshot.withUserSlots({'lc1.cap': '100', 'lc1.sens': '2'});
      expect(saved.user, {
        'lc1.cap': '100',
        'lc1.sens': '2',
        'lc3.tare': '123',
      });
      expect(saved.factory, {'adc_fsr': '1.2'});
    });

    test('JSON round-trips the folder-separated raw values', () {
      final snapshot = KvsSnapshot(
        factory: const {'b': '2', 'a': '1'},
        user: const {'lc0.cap': '200'},
      );
      final back = KvsSnapshot.fromJson(snapshot.toJson());

      expect(back.factory, snapshot.factory);
      expect(back.user, snapshot.user);
      expect(
        () => KvsSnapshot.fromJson(const {
          'factory': {'a': 1},
          'user': <String, String>{},
        }),
        throwsFormatException,
      );
    });

    test('fromFlashDoc routes exact slot keys to User', () {
      final snapshot = kvsFromDoc(
        'charging=enabled\nlc0.cap=200\nlc0.sens=2\nlc.future=keep',
      );

      expect(snapshot.factory, {'charging': 'enabled', 'lc.future': 'keep'});
      expect(snapshot.user, {'lc0.cap': '200', 'lc0.sens': '2'});
    });

    test(
      'invalid Factory data becomes an invalid board, slots still parse',
      () {
        final flash = DeviceFlash.fromKvs(
          kvsFromDoc(
            'adc_fsr=1.2\nexc=soon\nafe_gain=101\nlc0.cap=200\nlc0.sens=2',
          ),
          pgaGains: const [1, 1, 1, 1],
        );

        expect(flash.board, isA<InvalidBoardCalibration>());
        expect(
          (flash.board as InvalidBoardCalibration).detail,
          contains('bad exc'),
        );
        expect(flash.slots[0]?.capacityKg, 200);
      },
    );
  });
}
