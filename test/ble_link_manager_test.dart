import 'dart:async';

import 'package:fake_async/fake_async.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:universal_ble/universal_ble.dart';

import 'package:dynamite_app/models/board_calibration.dart';
import 'package:dynamite_app/models/bt_scan.dart';
import 'package:dynamite_app/models/device_flash.dart';
import 'package:dynamite_app/models/device_name.dart';
import 'package:dynamite_app/services/adc_packet_decoder.dart';
import 'package:dynamite_app/services/app_events.dart';
import 'package:dynamite_app/services/ble_link_manager.dart';
import 'package:dynamite_app/services/bt_device_config.dart';
import 'package:dynamite_app/services/data_hub.dart';
import 'package:dynamite_app/services/demo_device.dart';
import 'package:dynamite_app/services/kvs_protocol.dart';
import 'package:dynamite_app/services/link_backend.dart';
import 'package:dynamite_app/services/ota_client.dart';
import 'package:dynamite_app/services/rig_state.dart';
import 'package:dynamite_app/services/stream_reset_coordinator.dart';
import 'package:dynamite_app/services/tx_power_protocol.dart';

import 'helpers/flash_docs.dart';
import 'helpers/mockble.dart';

void main() {
  group('TX power protocol', () {
    test('supported levels round-trip through one signed byte', () {
      for (final dbm in txPowerLevelsDbm) {
        final bytes = encodeTxPowerDbm(dbm);
        expect(bytes, hasLength(1));
        expect(decodeTxPowerDbm(bytes), dbm);
      }
      expect(encodeTxPowerDbm(-24), [0xE8]);
    });

    test('rejects unsupported values and malformed bytes', () {
      for (final dbm in [-25, -23, 19, 21]) {
        expect(() => encodeTxPowerDbm(dbm), throwsArgumentError);
      }
      expect(() => decodeTxPowerDbm(Uint8List(0)), throwsFormatException);
      expect(
        () => decodeTxPowerDbm(Uint8List.fromList([0, 0])),
        throwsFormatException,
      );
      expect(
        () => decodeTxPowerDbm(Uint8List.fromList([0xFF])),
        throwsFormatException,
      );
    });
  });

  /// Tests for the [BleLinkManager] state machine against [MockBlePlatform],
  /// driven deterministically with [fakeAsync]; no real time passes.
  ///
  /// Mock timing: hwDelay 200 ms (availability), netDelay 1 s (connect /
  /// discoverServices). KVS commands (subscription, flash read), the ADC
  /// config read and the DIS identity reads answer synchronously, so a full
  /// connect takes ~2 s: connect(1s) -> MTU (immediate) -> discoverServices(1s)
  /// -> DIS reads (instant) -> ADC config + KVS (instant) -> feed subscribe.
  /// The link shows [BtLinkState.connected] ("Setting up…")
  /// through discovery, [BtLinkState.readingConstants] ("Reading board
  /// constants…") from discovery's end until the flash read completes, and
  /// [BtLinkState.subscribing] ("Starting data stream…") for the feed
  /// subscription. [BleLinkManager.disconnectTimeout]
  /// is 2500 ms, [BleLinkManager.connectTimeout] is 5 s (the mock's
  /// slowConnect is 20 s).
  ///
  /// IMPORTANT: every test tears its link down INSIDE the [fakeAsync] scope
  /// (see [teardownLink]). A disconnect left running when the scope exits keeps
  /// executing against the shared static universal_ble command queue in real
  /// time, where a queued command's closure (created in a dead fake zone) never
  /// completes — wedging the queue for every later test.
  group('BleLinkManager', () {
    late BleLinkMaintenance maintenance;

    /// The fixture rig's slot keys with cap replaced — the complete set a
    /// save submits (writeSlots owns every lc key; a partial map would
    /// delete the others).
    Map<String, String> slotsWith({required String cap}) => flashFromDoc(
      demoBoardCalibrationDoc,
      pgaGains: const [1, 1, 1, 1],
    ).slots.toKv()..['lc0.cap'] = cap;

    // The mock device that advertises the ADC service (see _generateServices).
    const deviceId = '2';

    setUp(() {
      UniversalBle.setInstance(MockBlePlatform.instance);
      MockBlePlatform.instance.resetKnobs();
    });

    /// Builds a link manager with an [AppEvents] collector and the flash
    /// callback wired (the app always wires it; tests that observe the feed set
    /// [BleLinkManager.onAdcData] directly). [onDeviceFlash] defaults to a
    /// no-op; tests that inspect the delivered flash pass their own.
    (BleLinkManager, List<AppEvent>) wire({
      void Function(
        String deviceId,
        String deviceName,
        LinkBackend backend,
        DeviceFlash flash,
      )?
      onDeviceFlash,
      void Function(Uint8List data)? onAdcData,
      void Function(int sampleRateHz)? onSampleRate,
      bool? isWeb,
      DateTime Function()? now,
    }) {
      final events = AppEvents();
      final seen = <AppEvent>[];
      final sub = events.stream.listen(seen.add);
      addTearDown(() => unawaited(sub.cancel()));
      final access = BleLinkManager.create(
        events: events,
        demo: DemoDevice(),
        onDeviceFlash: onDeviceFlash ?? (_, _, _, _) {},
        onAdcData: onAdcData ?? (_) {},
        onSampleRate: onSampleRate ?? (_) {},
        isWeb: isWeb ?? kIsWeb,
        now: now,
      );
      maintenance = access.maintenance;
      return (access.link, seen);
    }

    Future<void> toggleScan(BleLinkManager link) async {
      if (link.isScanning) {
        await link.stopScan();
      } else {
        await maintenance.startScan();
      }
    }

    /// In-scope link teardown: disconnect (cancelling the mock's timers) and
    /// let everything settle on the fake clock.
    void teardownLink(FakeAsync async, BleLinkManager link) {
      MockBlePlatform.instance.hangDisconnect = false;
      unawaited(link.disconnectSelectedDevice());
      async.elapse(const Duration(seconds: 4));
    }

    /// Let the startup availability query drain through the shared static
    /// command queue. Assigning [UniversalBle.onAvailabilityChange] starts the
    /// query; the manager relies on that same callback for its initial state. A
    /// test that exits its [fakeAsync] scope with the query pending wedges the
    /// queue for later tests (its timer belongs to the dead fake zone).
    void settleStartup(FakeAsync async) =>
        async.elapse(const Duration(milliseconds: 300));

    test('connect reaches streaming and notifications flow to onAdcData', () {
      fakeAsync((async) {
        var received = 0;
        final (link, seen) = wire(onAdcData: (_) => received++);

        unawaited(link.connectToDevice(deviceId));
        async.elapse(const Duration(seconds: 4));

        expect(link.isStreaming, isTrue);
        expect(received, greaterThan(0));
        expect(seen, isEmpty);

        teardownLink(async, link);
      });
    });

    test('connect reads the device identity; teardown clears it', () {
      fakeAsync((async) {
        final (link, seen) = wire();

        unawaited(link.connectToDevice(deviceId));
        async.elapse(const Duration(seconds: 4));

        expect(link.isStreaming, isTrue);
        // The values come from MockBlePlatform's DIS table. The serial is
        // non-null here because VM tests are non-web (web blocklists 0x2A25).
        final info = link.connectedDeviceInfo;
        expect(info, isNotNull);
        expect(info!.manufacturer, 'K3 Engineering');
        expect(info.model, 'Dynamite Sampler Pro Mk1');
        expect(info.serial, 'A4CF1208F51E');
        expect(info.hardwareRev, 'v700P');
        expect(info.firmwareRev, 'mock-1.0.0');
        expect(info.frameworkRev, 'ESP-IDF mock-6.1');
        expect(link.negotiatedMtu, 517);
        expect(link.minAdcPacketBytes, 242);
        expect(link.maxAdcPacketBytes, 242);
        expect(seen, isEmpty);

        MockBlePlatform.instance.updateCharacteristicValue(
          deviceId,
          btChrAdcFeedId,
          Uint8List(20),
          null,
        );
        async.flushMicrotasks();
        expect(link.minAdcPacketBytes, 20);
        expect(link.maxAdcPacketBytes, 242);

        teardownLink(async, link);
        expect(link.connectedDeviceInfo, isNull);
        expect(link.negotiatedMtu, isNull);
        expect(link.minAdcPacketBytes, isNull);
        expect(link.maxAdcPacketBytes, isNull);
      });
    });

    test('setup metadata survives the transition to streaming', () {
      fakeAsync((async) {
        final mock = MockBlePlatform.instance;
        mock.kvsStore[kvsFolderSettings]![kvsKeyDeviceName] = 'Rack 4';
        final subscribeGate = Completer<void>();
        mock.feedSubscribeGate = subscribeGate;
        final (link, _) = wire();

        unawaited(link.connectToDevice(deviceId));
        async.elapse(const Duration(seconds: 4));
        expect(link.linkState, BtLinkState.subscribing);
        final pendingInfo = link.connectedDeviceInfo;
        expect(pendingInfo, isNotNull);
        expect(link.connectedStoredDeviceName, 'Rack 4');
        expect(link.negotiatedMtu, 517);

        subscribeGate.complete();
        async.flushMicrotasks();

        expect(link.isStreaming, isTrue);
        expect(
          link.connectedDeviceInfo?.manufacturer,
          pendingInfo?.manufacturer,
        );
        expect(link.connectedStoredDeviceName, 'Rack 4');
        expect(link.negotiatedMtu, 517);

        teardownLink(async, link);
      });
    });

    test('TX power read/write round-trips without pausing the feed', () {
      fakeAsync((async) {
        final mock = MockBlePlatform.instance..txPowerDbm = -24;
        final (link, _) = wire();

        unawaited(link.connectToDevice(deviceId));
        async.elapse(const Duration(seconds: 4));
        expect(link.isStreaming, isTrue);

        int? read;
        Object? error;
        unawaited(() async {
          try {
            read = await link.readTxPowerDbm();
            await link.setTxPowerDbm(20);
            read = await link.readTxPowerDbm();
          } catch (e) {
            error = e;
          }
        }());
        async.flushMicrotasks();

        expect(error, isNull);
        expect(read, 20);
        expect(mock.txPowerWriteLog, [20]);
        expect(mock.txPowerWritePropertyLog, [BleOutputProperty.withResponse]);
        expect(mock.feedUnsubscribeCalls, 0);
        expect(
          mock.activeSubscriptions,
          contains((btServiceId, btChrAdcFeedId)),
        );

        teardownLink(async, link);
      });
    });

    test('TX power validates before touching the platform', () {
      fakeAsync((async) {
        final mock = MockBlePlatform.instance;
        final (link, _) = wire();

        unawaited(link.connectToDevice(deviceId));
        async.elapse(const Duration(seconds: 4));

        final errors = <Object>[];
        unawaited(link.setTxPowerDbm(-23).catchError(errors.add));
        async.flushMicrotasks();

        expect(errors, [isA<ArgumentError>()]);
        expect(mock.txPowerWriteLog, isEmpty);

        teardownLink(async, link);
      });
    });

    test(
      'TX power rejects malformed device responses and propagates failures',
      () {
        fakeAsync((async) {
          final mock = MockBlePlatform.instance;
          final (link, _) = wire();

          unawaited(link.connectToDevice(deviceId));
          async.elapse(const Duration(seconds: 4));

          final errors = <Object>[];
          mock.txPowerReadBytes = Uint8List.fromList([255]);
          unawaited(
            link.readTxPowerDbm().then<void>((_) {}, onError: errors.add),
          );
          async.flushMicrotasks();
          expect(errors, [isA<FormatException>()]);

          mock.txPowerReadBytes = null;
          final readError = StateError('read failed');
          mock.txPowerReadError = readError;
          unawaited(
            link.readTxPowerDbm().then<void>((_) {}, onError: errors.add),
          );
          async.flushMicrotasks();
          expect(errors.last, same(readError));

          mock.txPowerReadError = null;
          final writeError = StateError('write failed');
          mock.txPowerWriteError = writeError;
          unawaited(
            link.setTxPowerDbm(0).then<void>((_) {}, onError: errors.add),
          );
          async.flushMicrotasks();
          expect(errors.last, same(writeError));

          teardownLink(async, link);
        });
      },
    );

    test('TX power requires a streaming link', () {
      fakeAsync((async) {
        final (link, _) = wire();
        settleStartup(async);

        final errors = <Object>[];
        unawaited(
          link.readTxPowerDbm().then<void>((_) {}, onError: errors.add),
        );
        unawaited(
          link.setTxPowerDbm(0).then<void>((_) {}, onError: errors.add),
        );
        async.flushMicrotasks();
        expect(errors, hasLength(2));
        expect(errors, everyElement(isA<StateError>()));
        expect(MockBlePlatform.instance.txPowerWriteLog, isEmpty);
      });
    });

    test('firmware without Software Revision still connects', () {
      fakeAsync((async) {
        MockBlePlatform.instance.includeSoftwareRevision = false;
        final (link, seen) = wire();

        unawaited(link.connectToDevice(deviceId));
        async.elapse(const Duration(seconds: 4));

        expect(link.isStreaming, isTrue);
        expect(link.connectedDeviceInfo!.frameworkRev, isNull);
        expect(seen, isEmpty);

        teardownLink(async, link);
      });
    });

    test(
      'a device without the ADC feed fails setup instead of "connecting"',
      () {
        fakeAsync((async) {
          MockBlePlatform.instance.includeAdcService = false;
          final (link, seen) = wire();

          unawaited(link.connectToDevice(deviceId));
          async.elapse(const Duration(seconds: 4));

          expect(link.isStreaming, isFalse);
          expect(link.linkState, BtLinkState.idle);
          expect(seen.whereType<BleConnectionFailed>(), hasLength(1));
          expect(seen.whereType<BleConnectionLost>(), isEmpty);
          // The GATT link came up (connect succeeded) before setup failed — it
          // must be released, not leaked.
          expect(MockBlePlatform.instance.disconnectCalls, contains(deviceId));
          expect(MockBlePlatform.instance.connectedDeviceId, isNull);

          teardownLink(async, link);
        });
      },
    );

    test('an unreadable ADC config fails setup instead of "connecting"', () {
      fakeAsync((async) {
        MockBlePlatform.instance.badAdcConfig = true;
        final (link, seen) = wire();

        unawaited(link.connectToDevice(deviceId));
        async.elapse(const Duration(seconds: 4));

        expect(link.isStreaming, isFalse);
        expect(link.linkState, BtLinkState.idle);
        expect(seen.whereType<BleConnectionFailed>(), hasLength(1));
        expect(seen.whereType<BleConnectionLost>(), isEmpty);
        expect(MockBlePlatform.instance.disconnectCalls, contains(deviceId));

        teardownLink(async, link);
      });
    });

    test('connect pushes the parsed sample rate before streaming (GATT and '
        'demo)', () {
      fakeAsync((async) {
        final rates = <int>[];
        final (link, _) = wire(onSampleRate: rates.add);

        unawaited(link.connectToDevice(deviceId));
        async.elapse(const Duration(seconds: 4));
        expect(link.isStreaming, isTrue);
        expect(rates, [1000]);
        teardownLink(async, link);

        unawaited(link.connectToDemoDevice());
        async.elapse(const Duration(seconds: 1));
        expect(rates, [1000, 1000]);
        unawaited(link.disconnectSelectedDevice());
        async.elapse(const Duration(milliseconds: 100));
      });
    });

    test('ADC notifications wait for sample-rate setup and streaming', () {
      fakeAsync((async) {
        final subscribeGate = Completer<void>();
        final mock = MockBlePlatform.instance
          ..feedSubscribeGate = subscribeGate;
        var received = 0;
        final rates = <int>[];
        final (link, _) = wire(
          onAdcData: (_) => received++,
          onSampleRate: rates.add,
        );

        unawaited(link.connectToDevice(deviceId));
        async.elapse(const Duration(seconds: 4));
        expect(link.linkState, BtLinkState.subscribing);

        mock.updateCharacteristicValue(
          deviceId,
          btChrAdcFeedId,
          Uint8List(20),
          null,
        );
        async.flushMicrotasks();
        expect(received, 0);
        expect(rates, isEmpty);

        subscribeGate.complete();
        async.elapse(const Duration(milliseconds: 100));
        expect(link.isStreaming, isTrue);
        expect(rates, [1000]);
        expect(received, greaterThan(0));

        teardownLink(async, link);
      });
    });

    test('an unexpected disconnect while streaming emits BleConnectionLost', () {
      fakeAsync((async) {
        final (link, seen) = wire();
        unawaited(link.connectToDevice(deviceId));
        async.elapse(const Duration(seconds: 4));
        expect(link.isStreaming, isTrue);

        // Simulate a remote drop: the platform reports the link down without a
        // user-requested disconnect.
        unawaited(MockBlePlatform.instance.disconnect(deviceId));
        async.elapse(const Duration(milliseconds: 100));

        expect(link.linkState, BtLinkState.idle);
        expect(seen.whereType<BleConnectionLost>(), hasLength(1));
        expect(seen.whereType<BleConnectionFailed>(), isEmpty);

        teardownLink(async, link);
      });
    });

    test('a disconnect that never confirms forces idle and emits a timeout notice', () {
      fakeAsync((async) {
        final (link, seen) = wire();
        unawaited(link.connectToDevice(deviceId));
        async.elapse(const Duration(seconds: 4));
        expect(link.isStreaming, isTrue);

        MockBlePlatform.instance.hangDisconnect = true;
        unawaited(link.disconnectSelectedDevice());
        // disconnectTimeout (2500 ms) + the availability-state query (200 ms).
        async.elapse(const Duration(seconds: 4));

        expect(link.linkState, BtLinkState.idle);
        expect(seen.whereType<BleDisconnectTimeout>(), hasLength(1));
        // A user-requested disconnect is not an unexpected drop.
        expect(seen.whereType<BleConnectionLost>(), isEmpty);

        teardownLink(async, link);
      });
    });

    test('a wedged ADC unsubscribe cannot block platform disconnect', () {
      fakeAsync((async) {
        final mock = MockBlePlatform.instance;
        final (link, seen) = wire();
        unawaited(link.connectToDevice(deviceId));
        async.elapse(const Duration(seconds: 4));
        expect(link.isStreaming, isTrue);

        final unsubscribeGate = Completer<void>();
        mock.feedUnsubscribeGate = unsubscribeGate;
        unawaited(link.disconnectSelectedDevice());
        async.elapse(const Duration(seconds: 4));

        expect(link.linkState, BtLinkState.idle);
        expect(mock.disconnectCalls, [deviceId]);
        expect(mock.feedUnsubscribeCalls, 1);
        expect(seen, isEmpty);

        unsubscribeGate.complete();
        async.flushMicrotasks();
      });
    });

    test('disconnecting mid post-connect setup tears down silently', () {
      fakeAsync((async) {
        final (link, seen) = wire();

        unawaited(link.connectToDevice(deviceId));
        // After 1 s the GATT link is up and post-connect setup (discovery) is
        // still running: the "Setting up…" window.
        async.elapse(const Duration(seconds: 1));
        expect(link.linkState, BtLinkState.connected);

        unawaited(link.disconnectSelectedDevice());
        async.elapse(const Duration(seconds: 4));

        expect(link.linkState, BtLinkState.idle);
        expect(link.isStreaming, isFalse);
        // The superseded setup pass bails silently: no failure or drop notices.
        expect(seen, isEmpty);

        teardownLink(async, link);
      });
    });

    test(
      'disconnecting during ADC subscribe still requests its unsubscribe',
      () {
        fakeAsync((async) {
          final mock = MockBlePlatform.instance;
          final subscribeGate = Completer<void>();
          mock.feedSubscribeGate = subscribeGate;
          final (link, seen) = wire();
          unawaited(link.connectToDevice(deviceId));
          async.elapse(const Duration(seconds: 4));
          expect(link.linkState, BtLinkState.subscribing);

          mock.gattOpLog.clear();
          unawaited(link.disconnectSelectedDevice());
          async.elapse(const Duration(seconds: 4));

          expect(link.linkState, BtLinkState.idle);
          expect(mock.feedUnsubscribeCalls, 1);
          expect(mock.gattOpLog, ['adc:unsub', 'link:disconnect']);
          expect(seen, isEmpty);

          // Drain the abandoned platform operation and its notification timer.
          subscribeGate.complete();
          async.flushMicrotasks();
          unawaited(mock.disconnect(deviceId));
          async.flushMicrotasks();
        });
      },
    );

    test('disconnecting mid stream-start tears down silently', () {
      fakeAsync((async) {
        // Hold the "Reading board constants…" window open: the connect-time
        // KVS flash read takes ~1s per command.
        MockBlePlatform.instance.kvsCommandDelay = const Duration(seconds: 1);
        final (link, seen) = wire();

        unawaited(link.connectToDevice(deviceId));
        // After 2.5 s the GATT link is up, discovery is done, and the KVS
        // flash read is still running: the "Reading board constants…" window.
        async.elapse(const Duration(milliseconds: 2500));
        expect(link.linkState, BtLinkState.readingConstants);

        unawaited(link.disconnectSelectedDevice());
        async.elapse(const Duration(seconds: 4));

        expect(link.linkState, BtLinkState.idle);
        expect(link.isStreaming, isFalse);
        // The superseded setup pass bails silently: no failure or drop
        // notices — in particular no spurious "calibration unreadable" from
        // the aborted KVS read.
        expect(seen, isEmpty);

        teardownLink(async, link);
      });
    });

    test('OTA rejects a link that is still setting up', () {
      fakeAsync((async) {
        final (link, _) = wire();
        unawaited(link.connectToDevice(deviceId));
        async.elapse(const Duration(seconds: 1));
        expect(link.linkState, BtLinkState.connected);

        var bodyCalls = 0;
        expect(
          () => maintenance.runOta((_) async => bodyCalls++),
          throwsStateError,
        );
        expect(bodyCalls, 0);
        expect(MockBlePlatform.instance.otaControlSubscriptionLog, isEmpty);

        async.elapse(const Duration(seconds: 3));
        teardownLink(async, link);
      });
    });

    test('a cancelled attempt cannot fail its same-device replacement', () {
      fakeAsync((async) {
        final (link, _) = wire();
        MockBlePlatform.instance.slowConnect = true;
        unawaited(link.connectToDevice(deviceId));
        unawaited(link.disconnectSelectedDevice());
        async.flushMicrotasks();

        // Start the replacement shortly before attempt one's 5 s timeout. Its
        // stale continuation must not tear down the new Connecting instance.
        async.elapse(const Duration(milliseconds: 4500));
        MockBlePlatform.instance.slowConnect = false;
        unawaited(link.connectToDevice(deviceId));
        async.elapse(const Duration(seconds: 4));
        expect(link.isStreaming, isTrue);

        // Drain the first platform connect's late success as well.
        async.elapse(const Duration(seconds: 16));
        expect(link.isStreaming, isTrue);
        teardownLink(async, link);
      });
    });

    test('stale feed work neither blocks nor pauses a replacement link', () {
      fakeAsync((async) {
        LinkBackend? backend;
        final (link, _) = wire(
          onDeviceFlash: (_, _, delivered, _) => backend = delivered,
        );
        unawaited(link.connectToDevice(deviceId));
        async.elapse(const Duration(seconds: 4));
        expect(link.isStreaming, isTrue);

        final firstGate = Completer<void>();
        final staleBackend = backend!;
        final errors = <Object>[];
        unawaited(
          maintenance
              .runOta((_) => firstGate.future)
              .then((_) {}, onError: errors.add),
        );
        // A second operation on the old transport queues behind the first.
        unawaited(
          staleBackend.readDeviceName().then((_) {}, onError: errors.add),
        );
        async.elapse(const Duration(seconds: 1));

        unawaited(MockBlePlatform.instance.disconnect(deviceId));
        async.flushMicrotasks();
        unawaited(link.connectToDevice(deviceId));
        // The old chain is still occupied; the replacement has its own chain.
        async.elapse(const Duration(seconds: 4));
        expect(link.isStreaming, isTrue);

        MockBlePlatform.instance.gattOpLog.clear();
        firstGate.completeError(StateError('release stale operations'));
        async.elapse(const Duration(milliseconds: 100));
        expect(errors, hasLength(2));
        // The stale queued read fails against its aborted client without
        // touching the replacement transport's ADC feed.
        expect(MockBlePlatform.instance.gattOpLog, isEmpty);
        expect(link.isStreaming, isTrue);

        teardownLink(async, link);
      });
    });

    test('disconnect aborts protocol work before the platform settles', () {
      fakeAsync((async) {
        MockBlePlatform.instance.kvsCommandDelay = const Duration(seconds: 1);
        final (link, seen) = wire();
        unawaited(link.connectToDevice(deviceId));
        async.elapse(const Duration(milliseconds: 2500));
        expect(link.linkState, BtLinkState.readingConstants);

        MockBlePlatform.instance.hangDisconnect = true;
        unawaited(link.disconnectSelectedDevice());
        async.flushMicrotasks();
        expect(link.linkState, BtLinkState.disconnecting);
        expect(link.connectedDeviceInfo, isNull);

        async.elapse(const Duration(seconds: 4));
        expect(link.linkState, BtLinkState.idle);
        expect(seen.whereType<BleDisconnectTimeout>(), hasLength(1));
      });
    });

    test('a second connect while connecting is a no-op', () {
      fakeAsync((async) {
        final (link, seen) = wire();

        unawaited(link.connectToDevice(deviceId));
        unawaited(link.connectToDevice(deviceId));
        async.elapse(const Duration(seconds: 4));

        expect(link.isStreaming, isTrue);
        expect(seen, isEmpty);

        teardownLink(async, link);
      });
    });

    test('a failed connect attempt tears the link down and allows a retry', () {
      fakeAsync((async) {
        final (link, seen) = wire();
        MockBlePlatform.instance.failConnect = true;

        Object? error;
        unawaited(
          link.connectToDevice(deviceId).catchError((Object e) => error = e),
        );
        async.elapse(const Duration(seconds: 2));

        expect(error, isA<ConnectionException>());
        // The catch path runs the common teardown: back to idle (VM tests are
        // non-web, so no reconnect embargo), no connection-lost notice for a link that
        // never came up.
        expect(link.linkState, BtLinkState.idle);
        expect(seen, isEmpty);

        // An immediate retry must not be blocked by leftover busy/embargo state.
        MockBlePlatform.instance.failConnect = false;
        unawaited(link.connectToDevice(deviceId));
        async.elapse(const Duration(seconds: 4));
        expect(link.isStreaming, isTrue);
        expect(seen, isEmpty);

        teardownLink(async, link);
      });
    });

    test('a failed connect records a per-row failure marker that a retry '
        'clears', () {
      fakeAsync((async) {
        final (link, seen) = wire();
        MockBlePlatform.instance.failConnect = true;

        Object? error;
        unawaited(
          link.connectToDevice(deviceId).catchError((Object e) => error = e),
        );
        async.elapse(const Duration(seconds: 2));

        expect(error, isA<ConnectionException>());
        // The row marker is the user-facing channel for the failure (no toast).
        expect(
          (link.outcomeFor(deviceId)! as ConnectRefused).kind,
          ConnectFailureKind.failed,
        );
        expect(link.linkState, BtLinkState.idle);
        expect(seen, isEmpty);

        // A new attempt supersedes the marker immediately (before it succeeds).
        MockBlePlatform.instance.failConnect = false;
        unawaited(link.connectToDevice(deviceId));
        async.elapse(const Duration(milliseconds: 100));
        expect(link.outcomeFor(deviceId), isNull);

        async.elapse(const Duration(seconds: 4));
        expect(link.isStreaming, isTrue);
        expect(seen, isEmpty);

        teardownLink(async, link);
      });
    });

    test(
      'a setup failure drops the active row but stays busy until settled',
      () {
        fakeAsync((async) {
          MockBlePlatform.instance.badAdcConfig = true;
          MockBlePlatform.instance.hangDisconnect = true;
          final (link, _) = wire();
          unawaited(link.connectToDevice(deviceId));

          async.elapse(const Duration(milliseconds: 2100));
          expect(link.outcomeFor(deviceId), isA<SetupFailed>());
          expect(link.linkState, BtLinkState.idle);
          expect(link.activeDeviceId, isEmpty);
          expect(link.connectedDeviceName, isEmpty);
          expect(link.linkBusy, isTrue);
          expect(link.canConnectTo(deviceId), isFalse);

          async.elapse(const Duration(seconds: 4));
          expect(link.linkState, BtLinkState.idle);
          expect(link.canConnectTo(deviceId), isTrue);
        });
      },
    );

    test('a timed-out connect records a timeout failure marker', () {
      fakeAsync((async) {
        MockBlePlatform.instance.slowConnect = true;
        final (link, seen) = wire();

        Object? error;
        unawaited(
          link.connectToDevice(deviceId).catchError((Object e) => error = e),
        );
        // BleLinkManager.connectTimeout (5 s) fires before the mock's 20 s
        // connect completes.
        async.elapse(const Duration(seconds: 16));

        expect(error, isA<TimeoutException>());
        expect(
          (link.outcomeFor(deviceId)! as ConnectRefused).kind,
          ConnectFailureKind.timeout,
        );
        expect(link.linkState, BtLinkState.idle);
        expect(seen, isEmpty);

        // The platform connect completes late; the unwanted-link guard must
        // release it without adopting it.
        async.elapse(const Duration(seconds: 5));
        expect(link.isStreaming, isFalse);
        expect(MockBlePlatform.instance.connectedDeviceId, isNull);

        teardownLink(async, link);
      });
    });

    test('a connect refused via the callback (native flavor) records a failure '
        'marker and skips the reconnect embargo', () {
      fakeAsync((async) {
        final (link, seen) = wire();
        MockBlePlatform.instance.failConnectViaCallback = true;

        // Native stacks report a refused connect through the connection-change
        // callback, which universal_ble delivers to the manager BEFORE it
        // errors the connect() future (from the same event). The marker is
        // recorded on the callback path, so the caller's future completes
        // silently — the per-row marker is the single user-facing channel.
        Object? error;
        unawaited(
          link.connectToDevice(deviceId).catchError((Object e) => error = e),
        );
        async.elapse(const Duration(seconds: 2));

        expect(error, isNull);
        expect(
          (link.outcomeFor(deviceId)! as ConnectRefused).kind,
          ConnectFailureKind.failed,
        );
        // Back to idle (VM tests are non-web, so no reconnect embargo either way) with
        // no notices and no GATT release: the platform reported the link down.
        expect(link.linkState, BtLinkState.idle);
        expect(seen, isEmpty);
        expect(MockBlePlatform.instance.disconnectCalls, isEmpty);

        // An immediate retry must not be blocked by leftover state.
        MockBlePlatform.instance.failConnectViaCallback = false;
        unawaited(link.connectToDevice(deviceId));
        async.elapse(const Duration(seconds: 4));
        expect(link.isStreaming, isTrue);
        expect(seen, isEmpty);

        teardownLink(async, link);
      });
    });

    test('a connect attempt clears only its own device outcome', () {
      fakeAsync((async) {
        final (link, _) = wire();
        MockBlePlatform.instance.failConnect = true;
        unawaited(link.connectToDevice(deviceId).catchError((_) {}));
        async.elapse(const Duration(seconds: 2));
        expect(link.outcomeFor(deviceId), isA<ConnectRefused>());

        MockBlePlatform.instance.failConnect = false;
        unawaited(link.connectToDemoDevice());
        async.elapse(const Duration(milliseconds: 100));

        expect(link.outcomeFor(deviceId), isA<ConnectRefused>());
        expect(link.outcomeFor(demoDeviceId), isNull);
        unawaited(link.disconnectSelectedDevice());
        async.elapse(const Duration(milliseconds: 100));
      });
    });

    test('a duplicate connect event while streaming is ignored', () {
      fakeAsync((async) {
        final (link, seen) = wire();
        unawaited(link.connectToDevice(deviceId));
        async.elapse(const Duration(seconds: 4));
        expect(link.isStreaming, isTrue);

        // A spurious duplicate "connected" event for the active device must
        // not regress the state or re-run post-connect setup.
        MockBlePlatform.instance.updateConnection(deviceId, true);
        async.flushMicrotasks();

        expect(link.linkState, BtLinkState.streaming);
        expect(seen, isEmpty);

        teardownLink(async, link);
      });
    });

    test('no RSSI polling runs against the demo device', () {
      fakeAsync((async) {
        final (link, _) = wire();
        settleStartup(async);

        unawaited(link.connectToDemoDevice());
        // Polling follows the streaming lifetime directly (no tab-visibility
        // gate); the demo device has no real radio, so it must stay exempt.
        async.elapse(const Duration(seconds: 5));

        expect(MockBlePlatform.instance.readRssiCalls, 0);
        expect(link.negotiatedMtu, isNull);
        expect(link.minAdcPacketBytes, 242);
        expect(link.maxAdcPacketBytes, 242);

        unawaited(link.disconnectSelectedDevice());
        async.elapse(const Duration(milliseconds: 100));
      });
    });

    test('RSSI polling runs for the streaming lifetime, not gated on tab '
        'visibility', () {
      fakeAsync((async) {
        final (link, _) = wire();

        unawaited(link.connectToDevice(deviceId));
        async.elapse(const Duration(seconds: 4));
        expect(link.isStreaming, isTrue);

        // No setDevicesTabVisible call: polling is tied to the streaming
        // lifetime, not to whether an RSSI-showing tab is on screen.
        async.elapse(BleLinkManager.rssiPollInterval * 3);

        expect(MockBlePlatform.instance.readRssiCalls, greaterThanOrEqualTo(3));
        expect(link.connectedRssi, 1); // the mock's fixed reading

        // The poller dies with the link.
        teardownLink(async, link);
        final callsAtTeardown = MockBlePlatform.instance.readRssiCalls;
        async.elapse(BleLinkManager.rssiPollInterval * 3);
        expect(MockBlePlatform.instance.readRssiCalls, callsAtTeardown);
      });
    });

    test('dispose cancels RSSI polling', () {
      fakeAsync((async) {
        final (link, _) = wire();
        unawaited(link.connectToDevice(deviceId));
        async.elapse(const Duration(seconds: 4));
        expect(link.isStreaming, isTrue);

        link.dispose();
        final callsAtDisposal = MockBlePlatform.instance.readRssiCalls;
        async.elapse(BleLinkManager.rssiPollInterval * 3);

        expect(MockBlePlatform.instance.readRssiCalls, callsAtDisposal);
      });
    });

    test('a slow RSSI read does not overlap later polls', () {
      fakeAsync((async) {
        final (link, _) = wire();
        MockBlePlatform.instance.rssiDelay = const Duration(seconds: 3);
        unawaited(link.connectToDevice(deviceId));
        async.elapse(const Duration(seconds: 4));
        expect(link.isStreaming, isTrue);
        expect(MockBlePlatform.instance.readRssiCalls, 1);

        async.elapse(BleLinkManager.rssiPollInterval);
        expect(MockBlePlatform.instance.readRssiCalls, 1);

        // The first read settles at seven seconds and waits another interval;
        // it cannot accumulate work on the old two-second ticks.
        async.elapse(BleLinkManager.rssiPollInterval);
        expect(MockBlePlatform.instance.readRssiCalls, 1);

        // The completed first read schedules exactly one successor.
        async.elapse(BleLinkManager.rssiPollInterval);
        expect(MockBlePlatform.instance.readRssiCalls, 2);
        teardownLink(async, link);
      });
    });

    test('a stale RSSI read does not stop the replacement link polling', () {
      fakeAsync((async) {
        final (link, _) = wire();
        final rssiReadGate = Completer<void>();
        MockBlePlatform.instance.rssiReadGate = rssiReadGate;

        unawaited(link.connectToDevice(deviceId));
        async.elapse(const Duration(seconds: 4));
        expect(link.isStreaming, isTrue);
        expect(MockBlePlatform.instance.readRssiCalls, 1);

        // Reconnect while the original read is still pending.
        unawaited(link.disconnectSelectedDevice());
        async.elapse(const Duration(seconds: 4));
        unawaited(link.connectToDevice(deviceId));
        async.elapse(const Duration(seconds: 2));
        expect(link.isStreaming, isTrue);
        expect(MockBlePlatform.instance.readRssiCalls, 1);

        // The replacement's first timer is armed when the stale read settles.
        rssiReadGate.complete();
        async.flushMicrotasks();
        async.elapse(BleLinkManager.rssiPollInterval);
        expect(MockBlePlatform.instance.readRssiCalls, 2);
        expect(link.connectedRssi, 1);

        async.elapse(BleLinkManager.rssiPollInterval);
        expect(MockBlePlatform.instance.readRssiCalls, 3);
        teardownLink(async, link);
      });
    });

    test('cancelling a hung connect releases the link and ignores the late '
        'success', () {
      fakeAsync((async) {
        final (link, seen) = wire();

        unawaited(link.connectToDevice(deviceId));
        // Mid-connect (the mock's connect takes 1 s): the attempt is in flight.
        async.elapse(const Duration(milliseconds: 500));
        expect(link.linkState, BtLinkState.connecting);

        unawaited(link.disconnectSelectedDevice());
        // The disconnect settles immediately; the mock's outstanding connect
        // completes (late) at 1 s and must be released by the guard.
        async.elapse(const Duration(seconds: 4));

        expect(link.linkState, BtLinkState.idle);
        expect(link.isStreaming, isFalse);
        expect(MockBlePlatform.instance.connectedDeviceId, isNull);
        // A user-initiated cancel surfaces no failure/lost/timeout notices…
        expect(seen, isEmpty);
        // …and exactly two platform disconnects went out: the cancel itself and
        // the guard releasing the late success. The abandoned connect future
        // resolving silently did NOT trigger a further teardown.
        expect(MockBlePlatform.instance.disconnectCalls, [deviceId, deviceId]);

        teardownLink(async, link);
      });
    });

    test('a connect failing after user cancel does not re-tear-down', () {
      fakeAsync((async) {
        MockBlePlatform.instance.failConnect = true;
        final (link, seen) = wire();

        // A cancelled attempt fails quietly: no error reaches the caller.
        Object? error;
        unawaited(
          link.connectToDevice(deviceId).catchError((Object e) => error = e),
        );
        async.elapse(const Duration(milliseconds: 500));
        expect(link.linkState, BtLinkState.connecting);

        unawaited(link.disconnectSelectedDevice());
        // The mock's connect future throws at 1 s — after the cancel teardown.
        async.elapse(const Duration(seconds: 4));

        expect(error, isNull);
        expect(link.linkState, BtLinkState.idle);
        expect(seen, isEmpty);
        // A cancelled attempt records no per-row failure marker either.
        expect(link.outcomeFor(deviceId), isNull);
        // The cancel's disconnect is the only platform teardown; the late
        // failure hit the abandoned-attempt guard and returned silently.
        expect(MockBlePlatform.instance.disconnectCalls, [deviceId]);

        teardownLink(async, link);
      });
    });

    test('a connect that outlives its timeout is torn down and the late '
        'success released', () {
      fakeAsync((async) {
        MockBlePlatform.instance.slowConnect = true;
        final (link, seen) = wire();

        Object? error;
        unawaited(
          link.connectToDevice(deviceId).catchError((Object e) => error = e),
        );
        // BleLinkManager.connectTimeout (5 s) fires before the mock's 20 s
        // connect completes.
        async.elapse(const Duration(seconds: 16));

        expect(error, isNotNull);
        expect(link.linkState, BtLinkState.idle);
        expect(seen, isEmpty);
        expect(MockBlePlatform.instance.disconnectCalls, [deviceId]);

        // The platform connect completes late; the unwanted-link guard must
        // release it without adopting it.
        async.elapse(const Duration(seconds: 5));
        expect(link.linkState, BtLinkState.idle);
        expect(link.isStreaming, isFalse);
        expect(MockBlePlatform.instance.connectedDeviceId, isNull);
        expect(seen, isEmpty);

        teardownLink(async, link);
      });
    });

    test(
      'a connect callback for an unknown device is released, not adopted',
      () {
        fakeAsync((async) {
          final (link, seen) = wire();
          unawaited(link.connectToDevice(deviceId));
          async.elapse(const Duration(seconds: 4));
          expect(link.isStreaming, isTrue);

          // A platform-level connect completes for a device the app never asked
          // for. (The mock is single-link: its disconnect of 'zzz' also severs
          // its own '2' state — only the manager's behavior is asserted here.)
          MockBlePlatform.instance.updateConnection('zzz', true);
          async.elapse(const Duration(seconds: 3));

          // The active link is untouched and the stranger's GATT link released.
          expect(link.isStreaming, isTrue);
          expect(MockBlePlatform.instance.disconnectCalls, contains('zzz'));
          expect(seen, isEmpty);

          teardownLink(async, link);
        });
      },
    );

    test('a connect callback arriving on an idle link is released, not '
        'adopted', () {
      fakeAsync((async) {
        final (link, seen) = wire();
        // Let the startup availability query resolve (hwDelay 200 ms).
        async.elapse(const Duration(milliseconds: 300));

        MockBlePlatform.instance.updateConnection(deviceId, true);
        async.elapse(const Duration(seconds: 3));

        expect(link.linkState, BtLinkState.idle);
        expect(link.isStreaming, isFalse);
        expect(MockBlePlatform.instance.disconnectCalls, contains(deviceId));
        expect(seen, isEmpty);
      });
    });

    test('notifications from foreign sources are dropped', () {
      fakeAsync((async) {
        var received = 0;
        final (link, _) = wire(onAdcData: (_) => received++);

        unawaited(link.connectToDevice(deviceId));
        async.elapse(const Duration(seconds: 4));
        expect(link.isStreaming, isTrue);
        final fromFeed = received;
        expect(fromFeed, greaterThan(0));
        expect(link.minAdcPacketBytes, 242);
        expect(link.maxAdcPacketBytes, 242);

        // Wrong characteristic on the active device, and the ADC characteristic
        // on a foreign device: both must be dropped by _onValueChange.
        MockBlePlatform.instance.updateCharacteristicValue(
          deviceId,
          'c1234567',
          Uint8List(10),
          null,
        );
        MockBlePlatform.instance.updateCharacteristicValue(
          'zzz',
          btChrAdcFeedId,
          Uint8List(10),
          null,
        );
        async.flushMicrotasks();
        expect(received, fromFeed);
        expect(link.minAdcPacketBytes, 242);

        teardownLink(async, link);
      });
    });

    test('starting a scan mid-connect does not clear the device list', () {
      fakeAsync((async) {
        final (link, _) = wire();
        // Let the startup availability query resolve (hwDelay 200 ms).
        async.elapse(const Duration(milliseconds: 300));

        unawaited(toggleScan(link));
        async.elapse(const Duration(seconds: 3));
        expect(link.devices, isNotEmpty);
        unawaited(toggleScan(link)); // stop scanning
        async.elapse(const Duration(milliseconds: 100));

        unawaited(link.connectToDevice(deviceId));
        // Mid-transition: _startScan must bail BEFORE clearing the list.
        unawaited(toggleScan(link));
        async.elapse(const Duration(milliseconds: 100));
        expect(link.devices, isNotEmpty);
        expect(link.isScanning, isFalse);

        async.elapse(const Duration(seconds: 4)); // let the connect settle
        teardownLink(async, link);
      });
    });

    test('listeners are notified while a scan is starting', () {
      fakeAsync((async) {
        final (link, _) = wire();
        settleStartup(async);
        var observedScanning = false;
        link.addListener(() {
          if (link.isScanning) observedScanning = true;
        });

        unawaited(toggleScan(link));
        async.flushMicrotasks();
        expect(observedScanning, isTrue);
        expect(link.isScanning, isTrue);

        unawaited(toggleScan(link));
        async.flushMicrotasks();
      });
    });

    test(
      'a failing scan start rolls back state and restores the device list',
      () {
        fakeAsync((async) {
          final (link, _) = wire();
          // Let the startup availability query resolve (hwDelay 200 ms).
          async.elapse(const Duration(milliseconds: 300));

          // Discover a device with a first scan, then stop.
          unawaited(toggleScan(link));
          async.elapse(const Duration(seconds: 3));
          expect(link.devices, isNotEmpty);
          unawaited(toggleScan(link));
          async.elapse(const Duration(milliseconds: 100));
          final discovered = link.devices.map((d) => d.deviceId).toList();

          // A refused scan start surfaces the error to the caller, leaves
          // scanning off, and restores the previously-discovered list (a
          // failed/cancelled scan changes nothing).
          MockBlePlatform.instance.failScan = true;
          Object? caught;
          unawaited(
            toggleScan(link).catchError((Object e) {
              caught = e;
            }),
          );
          async.elapse(const Duration(milliseconds: 100));
          expect(caught, isA<StateError>());
          expect(link.isScanning, isFalse);
          expect(link.devices.map((d) => d.deviceId).toList(), discovered);
        });
      },
    );

    test('scan tap with the radio off requests permissions and enables it', () {
      fakeAsync((async) {
        MockBlePlatform.instance.isEnabled = false;
        final (link, _) = wire();
        settleStartup(async);
        expect(link.bluetoothState, AvailabilityState.poweredOff);

        unawaited(toggleScan(link));
        async.elapse(const Duration(seconds: 1));

        expect(MockBlePlatform.instance.requestPermissionsCalls, 1);
        expect(link.bluetoothState, AvailabilityState.poweredOn);
        expect(link.isScanning, isTrue);

        unawaited(toggleScan(link)); // stop scanning
        async.elapse(const Duration(milliseconds: 100));
      });
    });

    test('scan tap with a dismissed enable dialog does not scan', () {
      fakeAsync((async) {
        MockBlePlatform.instance.isEnabled = false;
        MockBlePlatform.instance.refuseEnable = true;
        final (link, _) = wire();
        settleStartup(async);

        unawaited(toggleScan(link));
        async.elapse(const Duration(seconds: 1));

        expect(MockBlePlatform.instance.requestPermissionsCalls, 1);
        expect(link.bluetoothState, AvailabilityState.poweredOff);
        expect(link.isScanning, isFalse);
      });
    });

    test('denied permission leaves Scan available for a resume refresh', () {
      fakeAsync((async) {
        MockBlePlatform.instance.permissionsDenied = true;
        final (link, _) = wire();
        settleStartup(async);
        expect(link.bluetoothState, AvailabilityState.poweredOn);

        final errors = <Object>[];
        unawaited(toggleScan(link).catchError(errors.add));
        async.elapse(const Duration(milliseconds: 100));

        expect(errors, isEmpty);
        expect(link.bluetoothState, AvailabilityState.unauthorized);
        expect(link.canStartScan, isTrue);
        expect(link.isScanning, isFalse);

        MockBlePlatform.instance.permissionsDenied = false;
        unawaited(link.refreshPermissionState());
        async.elapse(const Duration(milliseconds: 300));

        expect(link.bluetoothState, AvailabilityState.poweredOn);
        expect(link.canStartScan, isTrue);
      });
    });

    test('a denied permission is rechecked by the next Scan attempt', () {
      fakeAsync((async) {
        MockBlePlatform.instance.permissionsDenied = true;
        final (link, _) = wire();
        settleStartup(async);

        unawaited(toggleScan(link));
        async.elapse(const Duration(milliseconds: 100));
        expect(link.bluetoothState, AvailabilityState.unauthorized);
        expect(link.isScanning, isFalse);

        MockBlePlatform.instance.permissionsDenied = false;
        unawaited(toggleScan(link));
        async.elapse(const Duration(milliseconds: 100));

        expect(link.bluetoothState, AvailabilityState.poweredOn);
        expect(link.isScanning, isTrue);
        expect(MockBlePlatform.instance.requestPermissionsCalls, 2);

        unawaited(toggleScan(link)); // stop scanning
        async.elapse(const Duration(milliseconds: 100));
      });
    });

    test('web picker requests the TX-power services', () {
      fakeAsync((async) {
        final (link, _) = wire(isWeb: true);
        settleStartup(async);
        unawaited(toggleScan(link));
        async.elapse(const Duration(seconds: 4));

        expect(link.isStreaming, isTrue);
        expect(
          MockBlePlatform.instance.lastPickerOptionalServices,
          containsAll([
            btServiceId,
            btSvcDeviceInfo,
            otaServiceId,
            btSvcTxPower,
            btSvcTxPowerSet,
          ]),
        );
        teardownLink(async, link);
      });
    });

    test('unsupported web Bluetooth keeps Scan disabled', () {
      fakeAsync((async) {
        MockBlePlatform.instance.isSupported = false;
        final (link, _) = wire(isWeb: true);
        settleStartup(async);

        expect(link.bluetoothState, AvailabilityState.unsupported);
        expect(link.canStartScan, isFalse);

        final errors = <Object>[];
        unawaited(toggleScan(link).catchError(errors.add));
        async.elapse(const Duration(milliseconds: 100));
        expect(errors, isEmpty);
        expect(link.isScanning, isFalse);

        teardownLink(async, link);
      });
    });

    test(
      'an unrelated permission request failure still reaches the caller',
      () {
        fakeAsync((async) {
          final error = Exception('Mock permission channel failure');
          MockBlePlatform.instance.requestPermissionsError = error;
          final (link, _) = wire();
          settleStartup(async);

          final errors = <Object>[];
          unawaited(toggleScan(link).catchError(errors.add));
          async.elapse(const Duration(milliseconds: 100));

          expect(errors, [same(error)]);
          expect(link.bluetoothState, AvailabilityState.poweredOn);
          expect(link.canStartScan, isTrue);
          expect(link.isScanning, isFalse);
        });
      },
    );

    test('isWebPickerDismissal distinguishes cancels (including Bluefy) from '
        'genuine failures', () {
      for (final cancel in [
        'UserCancelledDialogError: User cancelled the requestDevice() chooser.',
        'DeviceNotFoundError: No devices found.',
        // Bluefy (iOS Web Bluetooth) wraps chooser cancel as BrowserError.
        'BrowserError: 2',
      ]) {
        expect(isWebPickerDismissal(cancel), isTrue, reason: cancel);
      }
      for (final failure in <Object>[
        StateError('Mock scan failure'),
        'WebBluetoothGloballyDisabled: api globally disabled',
        // Permissions-policy denial wrapped as BrowserError is not a cancel.
        'BrowserError: SecurityError: x',
      ]) {
        expect(isWebPickerDismissal(failure), isFalse, reason: '$failure');
      }
    });

    test('a failing KVS channel fails the connection', () {
      fakeAsync((async) {
        MockBlePlatform.instance.failKvsCommands = true;
        final (link, seen) = wire();

        unawaited(link.connectToDevice(deviceId));
        async.elapse(const Duration(seconds: 4));

        // A link whose KVS channel can't come up can't save rig slots or the
        // device name — streaming on without it would be a half-usable link,
        // so the connect fails (same verdict as an unreadable ADC config or
        // a missing ADC feed).
        expect(link.isStreaming, isFalse);
        expect(seen, [isA<BleConnectionFailed>()]);
        // The exact reason is recorded for the Devices-tab row (the toast stays
        // generic); a torn-down setup is a disconnect.
        expect(link.outcomeFor(deviceId), isA<SetupFailed>());

        teardownLink(async, link);
      });
    });

    test('a setup-time KVS timeout remains a setup failure', () {
      fakeAsync((async) {
        MockBlePlatform.instance.kvsDropCommands = true;
        final (link, seen) = wire();
        unawaited(link.connectToDevice(deviceId));
        async.elapse(const Duration(seconds: 6));

        expect(link.linkState, BtLinkState.idle);
        expect(link.outcomeFor(deviceId), isA<SetupFailed>());
        expect(seen, [isA<BleConnectionFailed>()]);
      });
    });

    test('an unprovisioned board (empty KVS) connects and streams', () {
      fakeAsync((async) {
        final mock = MockBlePlatform.instance;
        mock.seedKvs(kvsFromDoc(''));
        KvsSnapshot? servedSnapshot;
        final (link, seen) = wire(
          onDeviceFlash: (_, _, _, flash) => servedSnapshot = flash.kvs,
        );

        unawaited(link.connectToDevice(deviceId));
        async.elapse(const Duration(seconds: 4));

        // An EMPTY KVS is a working channel with no data, not a failure: the
        // connect succeeds and the flash read serves an empty store —
        // the unprovisioned mode, raw counts only (dev boards stay usable).
        expect(link.isStreaming, isTrue);
        expect(servedSnapshot!.factory, isEmpty);
        expect(servedSnapshot!.user, isEmpty);
        expect(seen, isEmpty);

        teardownLink(async, link);
      });
    });

    test('invalid known flash streams raw with an invalid board', () {
      fakeAsync((async) {
        MockBlePlatform.instance.seedKvs(
          kvsFromDoc('adc_fsr=1.2\nexc=soon\nafe_gain=101\ncharging=enabled'),
        );
        DeviceFlash? delivered;
        final (link, seen) = wire(
          onDeviceFlash: (_, _, _, flash) => delivered = flash,
        );

        unawaited(link.connectToDevice(deviceId));
        async.elapse(const Duration(seconds: 4));

        // A board the app can't fully make sense of streams raw counts with an
        // invalid-board marker instead of failing the connection or parking the
        // link: the ADC feed is subscribed, the flash callback fires, and the
        // board carries the parser's reason for the UI warning.
        expect(link.isStreaming, isTrue);
        expect(delivered, isNotNull);
        final board = delivered!.board;
        expect(board, isA<InvalidBoardCalibration>());
        expect((board as InvalidBoardCalibration).detail, contains('bad exc'));
        expect(MockBlePlatform.instance.gattOpLog, contains('adc:sub'));
        // Not a setup failure: the connection succeeded, so no row hint.
        expect(link.outcomeFor(deviceId), isNull);
        expect(seen.whereType<BleConnectionFailed>(), isEmpty);

        // A repaired device re-reads as a provisioned board.
        unawaited(link.disconnectSelectedDevice());
        async.elapse(const Duration(seconds: 4));
        expect(link.linkState, BtLinkState.idle);

        MockBlePlatform.instance.resetKnobs();
        unawaited(link.connectToDevice(deviceId));
        async.elapse(const Duration(seconds: 4));
        expect(link.linkState, BtLinkState.streaming);
        expect(delivered!.board, isA<ProvisionedBoardCalibration>());
        expect(seen.whereType<BleConnectionFailed>(), isEmpty);
        teardownLink(async, link);
      });
    });

    test('a mid-session flash write pauses and resumes the ADC feed', () {
      fakeAsync((async) {
        // With the firmware lock emulated, KVS commands only succeed while
        // the feed is NOT subscribed (busy answers otherwise) — so a
        // successful write proves the link manager unsubscribed around it.
        MockBlePlatform.instance.kvsLockWhenStreaming = true;
        LinkBackend? backend;
        final (link, seen) = wire(
          onDeviceFlash: (_, _, delivered, _) => backend = delivered,
        );

        unawaited(link.connectToDevice(deviceId));
        async.elapse(const Duration(seconds: 4));
        expect(link.isStreaming, isTrue);

        Object? error;
        unawaited(
          backend!
              .writeSlots(
                kvsFromDoc(demoBoardCalibrationDoc),
                slotsWith(cap: '250'),
              )
              .then((_) {}, onError: (Object e) => error = e),
        );
        async.elapse(const Duration(seconds: 1));

        expect(error, isNull);
        expect(
          MockBlePlatform.instance.kvsStore[kvsFolderUser]!['lc0.cap'],
          '250',
        );
        // The feed resumed after the write.
        expect(link.isStreaming, isTrue);
        expect(seen, isEmpty);

        teardownLink(async, link);
      });
    });

    test('concurrent flash write and name store run as serialized feed '
        'pauses', () {
      fakeAsync((async) {
        // The firmware lock emulated + slow KVS answers: without envelope
        // serialization, the write's resubscribe lands while the rename's
        // command is still in flight and the lock answers busy. The
        // command delay is set only once streaming so the connect-time flash
        // read (~70 KVS round-trips) stays fast.
        MockBlePlatform.instance.kvsLockWhenStreaming = true;
        LinkBackend? backend;
        final (link, seen) = wire(
          onDeviceFlash: (_, _, delivered, _) => backend = delivered,
        );

        unawaited(link.connectToDevice(deviceId));
        async.elapse(const Duration(seconds: 4));
        expect(link.isStreaming, isTrue);
        MockBlePlatform.instance.kvsCommandDelay = const Duration(
          milliseconds: 200,
        );
        MockBlePlatform.instance.gattOpLog.clear();

        Object? writeError;
        Object? nameError;
        unawaited(
          backend!
              .writeSlots(
                kvsFromDoc(demoBoardCalibrationDoc),
                slotsWith(cap: '250'),
              )
              .then((_) {}, onError: (Object e) => writeError = e),
        );
        unawaited(
          maintenance
              .setDeviceName('Rig 7')
              .then((_) {}, onError: (Object e) => nameError = e),
        );
        // Verification reads the whole snapshot at the same 200 ms per command.
        async.elapse(const Duration(seconds: 20));

        expect(writeError, isNull);
        expect(nameError, isNull);
        expect(
          MockBlePlatform.instance.kvsStore[kvsFolderUser]!['lc0.cap'],
          '250',
        );
        expect(
          MockBlePlatform
              .instance
              .kvsStore[kvsFolderSettings]![kvsKeyDeviceName],
          'Rig 7',
        );
        expect(link.isStreaming, isTrue);
        expect(seen, isEmpty);
        // The envelopes ran back to back: write + verifying read completed before
        // the rename's pause, so only the cap SET is logged before the first
        // resume (IDX/GET reads are part of the same envelope).
        final ops = MockBlePlatform.instance.gattOpLog;
        expect(
          ops.where((op) => op.startsWith('adc:') || op.startsWith('kvs:SET')),
          [
            'adc:unsub',
            'kvs:SET${kvsFolderUser}lc0.cap=250',
            'adc:sub',
            'adc:unsub',
            'kvs:SET$kvsFolderSettings$kvsKeyDeviceName=Rig 7',
            'adc:sub',
          ],
        );
        final firstRead = ops.indexWhere(
          (op) => op.startsWith('kvs:') && !op.startsWith('kvs:SET'),
        );
        expect(firstRead, greaterThan(1));
        expect(firstRead, lessThan(ops.indexOf('adc:sub')));

        teardownLink(async, link);
      });
    });

    test(
      'disconnect during feed-pause settling rejects the stale operation',
      () {
        fakeAsync((async) {
          LinkBackend? backend;
          final (link, _) = wire(
            onDeviceFlash: (_, _, delivered, _) => backend = delivered,
          );
          unawaited(link.connectToDevice(deviceId));
          async.elapse(const Duration(seconds: 4));
          expect(link.isStreaming, isTrue);

          Object? error;
          unawaited(
            backend!.readDeviceName().then(
              (_) {},
              onError: (Object e) => error = e,
            ),
          );
          async.elapse(const Duration(milliseconds: 100));
          unawaited(link.disconnectSelectedDevice());
          async.elapse(const Duration(milliseconds: 400));

          expect(error, isA<StateError>());
          expect('$error', contains('KVS/OTA operation on a torn-down link'));
          expect(link.linkState, BtLinkState.idle);
        });
      },
    );

    test('a failed feed resume after a flash write tears the link down', () {
      fakeAsync((async) {
        LinkBackend? backend;
        final (link, seen) = wire(
          onDeviceFlash: (_, _, delivered, _) => backend = delivered,
        );

        unawaited(link.connectToDevice(deviceId));
        async.elapse(const Duration(seconds: 4));
        expect(link.isStreaming, isTrue);

        MockBlePlatform.instance.failFeedSubscribe = true;
        Object? error;
        unawaited(
          backend!
              .writeSlots(
                kvsFromDoc(demoBoardCalibrationDoc),
                slotsWith(cap: '250'),
              )
              .then((_) {}, onError: (Object e) => error = e),
        );
        async.elapse(const Duration(seconds: 1));

        // The write propagated the resume failure, and the link is gone:
        // marked streaming with a dead feed forever is not an option.
        expect(error, isA<StateError>());
        expect(link.isStreaming, isFalse);
        expect(link.linkState, BtLinkState.idle);
        expect(link.lastAliveMs(deviceId), isNotNull);
        expect(seen, [isA<BleConnectionLost>()]);
        // The platform link was still up, so teardown released the GATT side.
        expect(MockBlePlatform.instance.disconnectCalls, [deviceId]);
        // The link is connectable again immediately (native: no reconnect embargo).
        expect(link.linkBusy, isFalse);
      });
    });

    test('a stale feed-resume failure leaves a healthy replacement alone', () {
      fakeAsync((async) {
        final (link, seen) = wire();
        unawaited(link.connectToDevice(deviceId));
        async.elapse(const Duration(seconds: 4));
        expect(link.isStreaming, isTrue);

        MockBlePlatform.instance.failFeedSubscribe = true;
        final subscribeGate = Completer<void>();
        MockBlePlatform.instance.feedSubscribeGate = subscribeGate;
        final bodyStarted = Completer<void>();
        final releaseBody = Completer<void>();
        final errors = <Object>[];
        unawaited(
          maintenance
              .runOta((_) async {
                bodyStarted.complete();
                await releaseBody.future;
                throw StateError('finish paused operation');
              })
              .then((_) {}, onError: errors.add),
        );
        async.elapse(const Duration(milliseconds: 400));
        expect(bodyStarted.isCompleted, isTrue);

        releaseBody.complete();
        async.flushMicrotasks();
        expect(MockBlePlatform.instance.feedSubscribeGate, isNull);
        unawaited(link.disconnectSelectedDevice());
        async.elapse(const Duration(milliseconds: 300));
        expect(link.linkState, BtLinkState.idle);

        MockBlePlatform.instance.failFeedSubscribe = false;
        unawaited(link.connectToDevice('4'));
        async.elapse(const Duration(seconds: 2));
        expect(link.isStreaming, isTrue);
        expect(link.activeDeviceId, '4');
        // Deliver the original resume's failure only after its replacement is
        // streaming and has already subscribed its own feed.
        MockBlePlatform.instance.failFeedSubscribe = true;
        subscribeGate.complete();
        async.flushMicrotasks();
        MockBlePlatform.instance.failFeedSubscribe = false;
        expect(errors.single, isA<StateError>());
        expect('${errors.single}', contains('feed subscribe failure'));
        expect(seen.whereType<BleConnectionLost>(), isEmpty);
        expect(MockBlePlatform.instance.disconnectCalls, [deviceId]);

        teardownLink(async, link);
      });
    });

    test('a stale feed-resume failure on NoLink keeps the original error', () {
      fakeAsync((async) {
        final (link, seen) = wire();
        unawaited(link.connectToDevice(deviceId));
        async.elapse(const Duration(seconds: 4));

        MockBlePlatform.instance.failFeedSubscribe = true;
        final subscribeGate = Completer<void>();
        MockBlePlatform.instance.feedSubscribeGate = subscribeGate;
        final releaseBody = Completer<void>();
        final errors = <Object>[];
        unawaited(
          maintenance
              .runOta((_) async {
                await releaseBody.future;
                throw StateError('finish paused operation');
              })
              .then((_) {}, onError: errors.add),
        );
        async.elapse(const Duration(milliseconds: 400));

        releaseBody.complete();
        async.flushMicrotasks();
        expect(MockBlePlatform.instance.feedSubscribeGate, isNull);
        unawaited(link.disconnectSelectedDevice());
        async.elapse(const Duration(seconds: 4));
        subscribeGate.complete();
        async.flushMicrotasks();

        expect(link.linkState, BtLinkState.idle);
        expect(errors.single, isA<StateError>());
        expect('${errors.single}', contains('feed subscribe failure'));
        expect(seen.whereType<BleConnectionLost>(), isEmpty);
        expect(MockBlePlatform.instance.disconnectCalls, [deviceId]);

        teardownLink(async, link);
      });
    });

    test('a streaming-time KVS timeout tears down the link', () {
      fakeAsync((async) {
        final (link, seen) = wire();
        unawaited(link.connectToDevice(deviceId));
        async.elapse(const Duration(seconds: 4));
        expect(link.isStreaming, isTrue);

        MockBlePlatform.instance.kvsDropCommands = true;
        bool? saved;
        unawaited(maintenance.setDeviceName('Rig 7').then((ok) => saved = ok));
        async.elapse(const Duration(seconds: 4));

        expect(saved, isFalse);
        expect(link.linkState, BtLinkState.idle);
        expect(link.connectedDeviceInfo, isNull);
        expect(seen, [isA<BleConnectionLost>()]);
        expect(MockBlePlatform.instance.disconnectCalls, [deviceId]);
      });
    });

    test('background release stays invisible while blocking a replacement', () {
      fakeAsync((async) {
        final (link, seen) = wire();
        unawaited(link.connectToDevice(deviceId));
        async.elapse(const Duration(seconds: 4));
        expect(link.isStreaming, isTrue);

        MockBlePlatform.instance.kvsDropCommands = true;
        MockBlePlatform.instance.hangDisconnect = true;
        bool? saved;
        unawaited(maintenance.setDeviceName('Rig 7').then((ok) => saved = ok));
        async.elapse(const Duration(seconds: 4));

        expect(saved, isFalse);
        expect(link.linkState, BtLinkState.idle);
        expect(link.activeDeviceId, isEmpty);
        expect(link.connectedDeviceName, isEmpty);
        expect(link.linkBusy, isTrue);
        expect(link.canConnectTo(deviceId), isFalse);
        expect(link.canStartScan, isFalse);
        expect(seen, [isA<BleConnectionLost>()]);

        teardownLink(async, link);
      });
    });

    test('a completed flash ends the link: no feed resume, no lost notice', () {
      fakeAsync((async) {
        final (link, seen) = wire();

        unawaited(link.connectToDevice(deviceId));
        async.elapse(const Duration(seconds: 4));
        expect(link.isStreaming, isTrue);

        MockBlePlatform.instance.gattOpLog.clear();
        Object? error;
        // 600 B: two full 244-byte chunks plus a 112-byte tail.
        unawaited(
          maintenance
              .runOta((client) => client.flash(image: Uint8List(600)))
              .then((_) {}, onError: (Object e) => error = e),
        );
        async.elapse(const Duration(seconds: 4));

        expect(error, isNull);
        expect(MockBlePlatform.instance.otaDataBytes, 600);
        expect(
          MockBlePlatform.instance.otaWritePropertyLog,
          everyElement(BleOutputProperty.withResponse),
        );
        // An accepted image reboots the device, so the session ends the link
        // on its own initiative rather than resuming the feed into the dying
        // radio: the pause unwound without a resubscribe, the platform side
        // was released, and no connection-lost notice fired.
        expect(link.linkState, BtLinkState.idle);
        expect(MockBlePlatform.instance.gattOpLog, [
          'adc:unsub',
          'link:disconnect',
        ]);
        expect(MockBlePlatform.instance.disconnectCalls, [deviceId]);
        expect(seen, isEmpty);
        expect(link.linkBusy, isFalse);
      });
    });

    test(
      'a remote drop during pending OTA reports only the local flash failure',
      () {
        fakeAsync((async) {
          MockBlePlatform.instance.suppressOtaReplies = true;
          final (link, seen) = wire();
          unawaited(link.connectToDevice(deviceId));
          async.elapse(const Duration(seconds: 4));
          MockBlePlatform.instance.gattOpLog.clear();

          Object? error;
          unawaited(
            maintenance
                .runOta((client) => client.flash(image: Uint8List(600)))
                .then((_) {}, onError: (Object e) => error = e),
          );
          async.elapse(const Duration(milliseconds: 400));
          // REQUEST remains outstanding when the radio drops.
          unawaited(
            MockBlePlatform.instance.disconnect(
              deviceId,
              error: 'Mock OTA radio loss',
            ),
          );
          async.elapse(const Duration(milliseconds: 100));

          expect(error, isA<OtaFlashException>());
          expect('$error', contains('device disconnected'));
          expect(link.linkState, BtLinkState.idle);
          expect(seen.whereType<BleConnectionLost>(), isEmpty);
          expect(link.outcomeFor(deviceId), isNull);
          expect(MockBlePlatform.instance.gattOpLog, contains('adc:unsub'));
          expect(
            MockBlePlatform.instance.gattOpLog,
            isNot(contains('adc:sub')),
          );
          teardownLink(async, link);
        });
      },
    );

    test('a hanging close after accepted OTA is successful and silent', () {
      fakeAsync((async) {
        final (link, seen) = wire();
        unawaited(link.connectToDevice(deviceId));
        async.elapse(const Duration(seconds: 4));

        MockBlePlatform.instance.hangDisconnect = true;
        var succeeded = false;
        Object? error;
        unawaited(
          maintenance
              .runOta((client) => client.flash(image: Uint8List(600)))
              .then((_) => succeeded = true, onError: (Object e) => error = e),
        );
        async.elapse(const Duration(seconds: 4));

        expect(error, isNull);
        expect(succeeded, isTrue);
        expect(link.linkState, BtLinkState.idle);
        expect(seen.whereType<BleDisconnectTimeout>(), isEmpty);
        expect(seen.whereType<BleConnectionLost>(), isEmpty);
        teardownLink(async, link);
      });
    });

    test('concurrent OTA requests serialize subscription through cleanup', () {
      fakeAsync((async) {
        final (link, seen) = wire();
        unawaited(link.connectToDevice(deviceId));
        async.elapse(const Duration(seconds: 4));
        expect(link.isStreaming, isTrue);

        final firstGate = Completer<void>();
        final secondGate = Completer<void>();
        final errors = <Object>[];
        void track(Future<void> future) {
          unawaited(future.then((_) {}, onError: errors.add));
        }

        track(maintenance.runOta((_) => firstGate.future));
        track(maintenance.runOta((_) => secondGate.future));
        async.elapse(const Duration(seconds: 1));
        expect(MockBlePlatform.instance.otaControlSubscriptionLog, [
          BleInputProperty.notification,
        ]);

        firstGate.completeError(StateError('first OTA done'));
        async.elapse(const Duration(seconds: 1));
        expect(MockBlePlatform.instance.otaControlSubscriptionLog, [
          BleInputProperty.notification,
          BleInputProperty.disabled,
          BleInputProperty.notification,
        ]);

        secondGate.completeError(StateError('second OTA done'));
        async.elapse(const Duration(seconds: 1));
        expect(MockBlePlatform.instance.otaControlSubscriptionLog, [
          BleInputProperty.notification,
          BleInputProperty.disabled,
          BleInputProperty.notification,
          BleInputProperty.disabled,
        ]);
        expect(errors, hasLength(2));
        expect(link.isStreaming, isTrue);
        expect(seen, isEmpty);
        teardownLink(async, link);
      });
    });

    test('an OTA queued behind an accepted OTA rejects its disposed transport', () {
      fakeAsync((async) {
        final (link, seen) = wire();
        unawaited(link.connectToDevice(deviceId));
        async.elapse(const Duration(seconds: 4));
        expect(link.isStreaming, isTrue);

        MockBlePlatform.instance.gattOpLog.clear();
        Object? firstError;
        Object? secondError;
        var secondBodyCalls = 0;
        unawaited(
          maintenance
              .runOta((client) => client.flash(image: Uint8List(600)))
              .then((_) {}, onError: (Object e) => firstError = e),
        );
        unawaited(
          maintenance
              .runOta((client) {
                secondBodyCalls++;
                return client.flash(image: Uint8List(600));
              })
              .then((_) {}, onError: (Object e) => secondError = e),
        );
        async.elapse(const Duration(seconds: 4));

        // Success disconnects the first transport before the second queue entry
        // starts, so the second must fail before any GATT operation or body.
        expect(firstError, isNull);
        expect(secondError, isA<StateError>());
        expect(secondBodyCalls, 0);
        expect(MockBlePlatform.instance.otaDataBytes, 600);
        // Accepted-flash disconnect also disables the OTA Control subscription.
        expect(MockBlePlatform.instance.otaControlSubscriptionLog, [
          BleInputProperty.notification,
          BleInputProperty.disabled,
        ]);
        expect(MockBlePlatform.instance.activeSubscriptions, isEmpty);
        expect(MockBlePlatform.instance.gattOpLog, [
          'adc:unsub',
          'link:disconnect',
        ]);
        expect(MockBlePlatform.instance.disconnectCalls, [deviceId]);
        expect(link.linkState, BtLinkState.idle);
        expect(seen, isEmpty);
      });
    });

    test('a refused flash keeps the link and resumes the feed', () {
      fakeAsync((async) {
        MockBlePlatform.instance.refuseOtaStart = true;
        final (link, seen) = wire();

        unawaited(link.connectToDevice(deviceId));
        async.elapse(const Duration(seconds: 4));
        expect(link.isStreaming, isTrue);

        MockBlePlatform.instance.gattOpLog.clear();
        Object? error;
        unawaited(
          maintenance
              .runOta((client) => client.flash(image: Uint8List(600)))
              .then((_) {}, onError: (Object e) => error = e),
        );
        async.elapse(const Duration(seconds: 4));

        // Nothing rebooted, so the flash error surfaces and the session's
        // feed pause resumes as usual — the link stays up.
        expect(error, isA<OtaFlashException>());
        expect('$error', contains('declined to start'));
        expect(MockBlePlatform.instance.otaDataBytes, 0);
        expect(MockBlePlatform.instance.gattOpLog, ['adc:unsub', 'adc:sub']);
        expect(link.isStreaming, isTrue);
        expect(seen, isEmpty);

        teardownLink(async, link);
      });
    });

    test('demo device serves the fixture calibration document', () {
      fakeAsync((async) {
        DeviceFlash? served;
        final (link, seen) = wire(
          onDeviceFlash: (_, _, _, flash) => served = flash,
        );
        settleStartup(async);

        unawaited(link.connectToDemoDevice());
        async.elapse(const Duration(milliseconds: 100));
        final fixture = flashFromDoc(
          demoBoardCalibrationDoc,
          pgaGains: const [1, 1, 1, 1],
        );
        expect(served!.kvs.factory, fixture.kvs.factory);
        expect(served!.kvs.user, fixture.kvs.user);
        expect(served!.board, isA<ProvisionedBoardCalibration>());

        unawaited(link.disconnectSelectedDevice());
        async.elapse(const Duration(milliseconds: 100));
        expect(seen, isEmpty);
      });
    });

    test('demo device streams and disconnects cleanly', () {
      fakeAsync((async) {
        var received = 0;
        final (link, seen) = wire(onAdcData: (_) => received++);
        // This test's work is shorter than the startup availability query;
        // drain it so its timer does not outlive this fake zone.
        settleStartup(async);

        unawaited(link.connectToDemoDevice());
        async.elapse(const Duration(milliseconds: 100));
        expect(link.isStreaming, isTrue);
        expect(received, greaterThan(0));

        unawaited(link.disconnectSelectedDevice());
        async.elapse(const Duration(milliseconds: 100));
        expect(link.linkState, BtLinkState.idle);
        expect(seen, isEmpty);
      });
    });

    test('reconnecting after a clean disconnect releases the KVS lock', () {
      fakeAsync((async) {
        final mock = MockBlePlatform.instance;
        mock.kvsLockWhenStreaming = true;
        final (link, seen) = wire();

        unawaited(link.connectToDevice(deviceId));
        async.elapse(const Duration(seconds: 4));
        expect(link.isStreaming, isTrue);
        expect(mock.activeSubscriptions, {
          (btServiceId, btChrKvs),
          (btServiceId, btChrAdcFeedId),
        });

        mock.gattOpLog.clear();
        unawaited(link.disconnectSelectedDevice());
        async.elapse(const Duration(seconds: 4));
        expect(link.linkState, BtLinkState.idle);
        expect(mock.gattOpLog, ['adc:unsub', 'link:disconnect']);
        expect(mock.activeSubscriptions, isEmpty);

        // The CCCD write must release the firmware lock before the platform
        // disconnect completes; native has no reconnect-settle delay.
        unawaited(link.connectToDevice(deviceId));
        async.elapse(const Duration(seconds: 4));

        expect(link.isStreaming, isTrue);
        expect(seen, isEmpty);

        teardownLink(async, link);
      });
    });

    test(
      'web reconnect settling uses the injected clock and platform mode',
      () {
        fakeAsync((async) {
          final (link, _) = wire(
            isWeb: true,
            now: () => DateTime.fromMillisecondsSinceEpoch(
              async.elapsed.inMilliseconds,
            ),
          );
          settleStartup(async);
          unawaited(link.connectToDevice(deviceId));
          async.elapse(const Duration(seconds: 4));
          expect(link.isStreaming, isTrue);
          expect(link.supportsScanRssi, isFalse);
          expect(link.negotiatedMtu, isNull);
          expect(link.connectedDeviceInfo!.serial, isNull);
          expect(MockBlePlatform.instance.readRssiCalls, 0);

          unawaited(link.disconnectSelectedDevice());
          async.elapse(const Duration(milliseconds: 300));
          expect(link.linkState, BtLinkState.idle);
          expect(link.reconnectPendingFor(deviceId), isTrue);
          expect(link.canConnectTo(deviceId), isFalse);

          async.elapse(
            BleLinkManager.reconnectSettleDelay -
                const Duration(milliseconds: 301),
          );
          expect(link.reconnectPendingFor(deviceId), isTrue);
          async.elapse(const Duration(milliseconds: 1));
          expect(link.reconnectPendingFor(deviceId), isFalse);
          expect(link.canConnectTo(deviceId), isTrue);
        });
      },
    );

    test('an early web picker result reconnects after a clean disconnect', () {
      fakeAsync((async) {
        final (link, _) = wire(
          isWeb: true,
          now: () =>
              DateTime.fromMillisecondsSinceEpoch(async.elapsed.inMilliseconds),
        );
        unawaited(link.connectToDevice(deviceId));
        async.elapse(const Duration(seconds: 4));
        expect(link.isStreaming, isTrue);

        unawaited(toggleScan(link));
        async.elapse(const Duration(milliseconds: 300));
        expect(link.linkState, BtLinkState.connecting);
        expect(link.reconnectPendingFor(deviceId), isFalse);
        expect(MockBlePlatform.instance.isScanActive, isFalse);

        async.elapse(const Duration(seconds: 4));

        expect(link.isStreaming, isTrue);
        expect(link.reconnectPendingFor(deviceId), isFalse);
        expect(link.isScanning, isFalse);
        expect(MockBlePlatform.instance.isScanActive, isFalse);
        teardownLink(async, link);
      });
    });

    test(
      'hot-restart shutdown invalidates post-connect setup synchronously',
      () {
        fakeAsync((async) {
          var deliveries = 0;
          final (link, seen) = wire(
            onDeviceFlash: (_, _, _, _) => deliveries++,
          );
          unawaited(link.connectToDevice(deviceId));
          async.elapse(const Duration(milliseconds: 1500));
          expect(link.linkState, BtLinkState.connected);

          unawaited(link.shutdownForHotRestart());
          expect(link.linkState, BtLinkState.idle);
          async.elapse(const Duration(seconds: 4));

          expect(deliveries, 0);
          expect(link.isStreaming, isFalse);
          expect(seen, isEmpty);
        });
      },
    );

    test('a stale disconnect callback on an idle link is a no-op', () {
      fakeAsync((async) {
        final (link, seen) = wire();

        unawaited(link.connectToDevice(deviceId));
        async.elapse(const Duration(seconds: 4));
        expect(link.isStreaming, isTrue);

        unawaited(link.disconnectSelectedDevice());
        async.elapse(const Duration(seconds: 4));
        expect(link.linkState, BtLinkState.idle);
        expect(seen, isEmpty);

        // A late duplicate disconnect event arrives after the link is idle.
        // It must not touch state, notify, or re-stamp the settle window.
        var notifies = 0;
        link.addListener(() => notifies++);
        MockBlePlatform.instance.updateConnection(deviceId, false);
        async.flushMicrotasks();

        expect(link.linkState, BtLinkState.idle);
        expect(notifies, 0);
        expect(seen, isEmpty);
      });
    });

    test(
      'a failed feed pause tears down the link instead of claiming streaming',
      () {
        fakeAsync((async) {
          final (link, seen) = wire();
          unawaited(link.connectToDevice(deviceId));
          async.elapse(const Duration(seconds: 4));
          expect(link.isStreaming, isTrue);

          MockBlePlatform.instance.failFeedUnsubscribe = true;
          bool? saved;
          unawaited(
            maintenance.setDeviceName('Rig 7').then((ok) => saved = ok),
          );
          async.elapse(const Duration(seconds: 4));

          expect(saved, isFalse);
          expect(link.linkState, BtLinkState.idle);
          expect(link.isStreaming, isFalse);
          expect(MockBlePlatform.instance.feedUnsubscribeCalls, 1);
          expect(seen.whereType<BleConnectionLost>(), hasLength(1));
        });
      },
    );

    test(
      'a failing availability query cannot wedge an ordinary disconnect',
      () {
        fakeAsync((async) {
          final (link, seen) = wire();
          unawaited(link.connectToDevice(deviceId));
          async.elapse(const Duration(seconds: 4));
          expect(link.isStreaming, isTrue);

          MockBlePlatform.instance.failAvailability = true;
          unawaited(link.disconnectSelectedDevice());
          async.elapse(const Duration(seconds: 4));

          expect(link.linkState, BtLinkState.idle);
          expect(seen, isEmpty);
          expect(MockBlePlatform.instance.disconnectCalls, [deviceId]);
        });
      },
    );

    test('a wrapped platform connectionTimeout records a timeout on web', () {
      fakeAsync((async) {
        MockBlePlatform.instance.failConnectWithConnectionTimeout = true;
        final (link, _) = wire(
          isWeb: true,
          now: () =>
              DateTime.fromMillisecondsSinceEpoch(async.elapsed.inMilliseconds),
        );
        final errors = <Object>[];
        unawaited(link.connectToDevice(deviceId).catchError(errors.add));
        async.elapse(const Duration(seconds: 4));

        expect(errors, hasLength(1));
        expect(link.outcomeFor(deviceId), isA<ConnectRefused>());
        expect(
          (link.outcomeFor(deviceId)! as ConnectRefused).kind,
          ConnectFailureKind.timeout,
        );
        expect(link.linkState, BtLinkState.idle);
        expect(link.reconnectPendingFor(deviceId), isTrue);
        async.elapse(BleLinkManager.reconnectSettleDelay);
        expect(link.reconnectPendingFor(deviceId), isFalse);
      });
    });

    test('a fast web connect failure allows an immediate picker retry', () {
      fakeAsync((async) {
        final mock = MockBlePlatform.instance;
        mock.failConnect = true;
        final (link, seen) = wire(isWeb: true);
        final errors = <Object>[];
        unawaited(link.connectToDevice(deviceId).catchError(errors.add));
        async.elapse(const Duration(seconds: 2));

        expect(errors, hasLength(1));
        expect(link.linkState, BtLinkState.idle);
        expect(link.reconnectPendingFor(deviceId), isFalse);

        mock.failConnect = false;
        unawaited(toggleScan(link));
        async.elapse(const Duration(seconds: 4));

        expect(link.isStreaming, isTrue);
        expect(link.isScanning, isFalse);
        expect(mock.isScanActive, isFalse);
        expect(seen, isEmpty);
        teardownLink(async, link);
      });
    });

    test('a web cancelled connect embargoes direct and picker retries for 5 s', () {
      fakeAsync((async) {
        MockBlePlatform.instance.slowConnect = true;
        final (link, _) = wire(
          isWeb: true,
          now: () =>
              DateTime.fromMillisecondsSinceEpoch(async.elapsed.inMilliseconds),
        );
        unawaited(link.connectToDevice(deviceId));
        async.elapse(const Duration(milliseconds: 500));
        unawaited(link.disconnectSelectedDevice());
        async.flushMicrotasks();

        expect(link.linkState, BtLinkState.idle);
        expect(link.reconnectPendingFor(deviceId), isTrue);
        expect(link.canConnectTo(deviceId), isFalse);
        MockBlePlatform.instance.slowConnect = false;

        // A direct tap does not start another platform attempt.
        unawaited(link.connectToDevice(deviceId));
        async.flushMicrotasks();
        expect(link.linkState, BtLinkState.idle);

        // Unlike a live-link close, a fresh pick must not clear the cancelled
        // connect's reservation. The picker also starts no native scan session.
        unawaited(toggleScan(link));
        async.elapse(const Duration(milliseconds: 300));
        expect(link.reconnectPendingFor(deviceId), isTrue);
        expect(link.linkState, BtLinkState.idle);
        expect(link.isScanning, isFalse);
        expect(MockBlePlatform.instance.isScanActive, isFalse);

        async.elapse(const Duration(seconds: 4));
        expect(link.reconnectPendingFor(deviceId), isTrue);
        async.elapse(const Duration(seconds: 1));
        expect(link.reconnectPendingFor(deviceId), isFalse);
        unawaited(link.connectToDevice(deviceId));
        async.elapse(const Duration(seconds: 4));
        expect(link.isStreaming, isTrue);
        teardownLink(async, link);
        // Drain the original cancelled connect's late success as well.
        async.elapse(const Duration(seconds: 20));
      });
    });

    test('hot-restart shutdown releases a pending platform connection', () {
      fakeAsync((async) {
        MockBlePlatform.instance.slowConnect = true;
        final (link, _) = wire();
        unawaited(link.connectToDevice(deviceId));
        async.elapse(const Duration(milliseconds: 500));
        expect(link.linkState, BtLinkState.connecting);

        unawaited(link.shutdownForHotRestart());
        async.flushMicrotasks();

        expect(link.linkState, BtLinkState.idle);
        expect(MockBlePlatform.instance.disconnectCalls, [deviceId]);
        async.elapse(const Duration(seconds: 1));
      });
    });
  });

  /// Link-level tests for the Settings-namespace device name: the connect-time
  /// read, the display-name overlay, and the [BleLinkManager.setDeviceName]
  /// write path, over [MockBlePlatform] under [fakeAsync].
  group('Device name', () {
    group('grammar', () {
      test('accepts natural ASCII names up to the BLE payload cap', () {
        for (final name in [
          'Rack 4 (West)',
          "Vlad's Rack",
          'Bench-2_v3.1',
          'A',
          'A' * deviceNameMaxLength,
        ]) {
          expect(isValidDeviceName(name), isTrue, reason: name);
        }
      });

      test('rejects malformed, non-ASCII, and over-cap names', () {
        for (final name in [
          '',
          'A' * (deviceNameMaxLength + 1),
          ' Rack',
          '-Rack',
          '.Rack',
          'Rack,4',
          'Rack"4',
          'Rack\\4',
          'Rack/4',
          'Rack=4',
          'Rack 4!',
          'Räck',
          'Rack 4\u200B',
          'Rack\n4',
        ]) {
          expect(isValidDeviceName(name), isFalse, reason: name);
        }
      });
    });

    // The mock device that advertises the ADC service (see _generateServices).
    const deviceId = '2';

    final mock = MockBlePlatform.instance;
    late BleLinkMaintenance maintenance;

    (BleLinkManager, VoidCallback) wire({required FakeAsync async}) {
      UniversalBle.setInstance(MockBlePlatform.instance);
      MockBlePlatform.instance.resetKnobs();
      final access = BleLinkManager.create(
        events: AppEvents(),
        demo: DemoDevice(),
        onDeviceFlash: (_, _, _, _) {},
        onAdcData: (_) {},
        onSampleRate: (_) {},
      );
      maintenance = access.maintenance;
      final link = access.link;
      return (
        link,
        () {
          // Best-effort disconnect so the mock's timers are cancelled and the
          // singleton is left idle for the next test.
          unawaited(link.disconnectSelectedDevice());
          async.elapse(const Duration(seconds: 4));
        },
      );
    }

    /// Drives setDeviceName to completion under fakeAsync; returns its result
    /// (or the thrown error as an [Error]).
    Object? setName(BleLinkManager link, String name, FakeAsync async) {
      Object? result;
      unawaited(
        maintenance
            .setDeviceName(name)
            .then((ok) => result = ok, onError: (Object e) => result = e),
      );
      async.elapse(const Duration(seconds: 1));
      return result;
    }

    test('connect reads the stored name and overlays the display name', () {
      fakeAsync((async) {
        final (link, teardown) = wire(async: async);
        // Seeded after wire(): resetKnobs() re-seeds the store from the demo doc.
        mock.kvsStore[kvsFolderSettings]![kvsKeyDeviceName] = 'Rack 4';

        unawaited(link.connectToDevice(deviceId));
        async.elapse(const Duration(seconds: 4));

        expect(link.isStreaming, isTrue);
        expect(link.connectedStoredDeviceName, 'Rack 4');
        expect(link.connectedDeviceName, 'Rack 4');

        teardown();
        // The overlay dies with the link.
        expect(link.connectedStoredDeviceName, isNull);
        expect(link.connectedDeviceName, isEmpty);
      });
    });

    test('no stored name: display falls back to the advertised name', () {
      fakeAsync((async) {
        final (link, teardown) = wire(async: async);

        unawaited(link.connectToDevice(deviceId));
        async.elapse(const Duration(seconds: 4));

        expect(link.isStreaming, isTrue);
        expect(link.connectedStoredDeviceName, isNull);
        // Connect without a prior scan: the name falls back to the device id.
        expect(link.connectedDeviceName, '2');

        teardown();
      });
    });

    test('setDeviceName writes, overlays, and clearing reverts', () {
      fakeAsync((async) {
        final (link, teardown) = wire(async: async);

        unawaited(link.connectToDevice(deviceId));
        async.elapse(const Duration(seconds: 4));

        expect(setName(link, 'Bench 2', async), true);
        expect(mock.kvsStore[kvsFolderSettings]![kvsKeyDeviceName], 'Bench 2');
        expect(link.connectedStoredDeviceName, 'Bench 2');
        expect(link.connectedDeviceName, 'Bench 2');
        // Surrounding whitespace is input hygiene, never stored.
        expect(setName(link, '  Bench 3  ', async), true);
        expect(mock.kvsStore[kvsFolderSettings]![kvsKeyDeviceName], 'Bench 3');

        // Empty clears the key (a DEL); the display reverts to the fallback.
        expect(setName(link, '   ', async), true);
        expect(
          mock.kvsStore[kvsFolderSettings]!.containsKey(kvsKeyDeviceName),
          isFalse,
        );
        expect(link.connectedStoredDeviceName, isNull);
        expect(link.connectedDeviceName, '2');

        teardown();
      });
    });

    test('a stored name survives reconnect (served at the next connect)', () {
      fakeAsync((async) {
        final (link, teardown) = wire(async: async);

        unawaited(link.connectToDevice(deviceId));
        async.elapse(const Duration(seconds: 4));
        expect(setName(link, 'Rack 4', async), true);
        teardown();
        expect(link.connectedDeviceName, isEmpty);

        unawaited(link.connectToDevice(deviceId));
        async.elapse(const Duration(seconds: 4));
        expect(link.connectedStoredDeviceName, 'Rack 4');
        expect(link.connectedDeviceName, 'Rack 4');

        teardown();
      });
    });

    test('invalid names are rejected before any write', () {
      fakeAsync((async) {
        final (link, teardown) = wire(async: async);

        unawaited(link.connectToDevice(deviceId));
        async.elapse(const Duration(seconds: 4));
        mock.kvsCommandLog.clear();

        expect(setName(link, 'Bad,Name', async), isA<ArgumentError>());
        expect(
          setName(link, 'A' * (deviceNameMaxLength + 1), async),
          isA<ArgumentError>(),
        );
        expect(setName(link, 'Bad\nName', async), isA<ArgumentError>());
        expect(mock.kvsCommandLog, isEmpty);
        expect(mock.kvsStore[kvsFolderSettings], isEmpty);

        teardown();
      });
    });

    test('a demo name write finishing after disconnect returns false', () {
      fakeAsync((async) {
        final (link, teardown) = wire(async: async);
        unawaited(link.connectToDemoDevice());
        async.elapse(const Duration(milliseconds: 100));

        bool? result;
        unawaited(maintenance.setDeviceName('Stale').then((ok) => result = ok));
        unawaited(link.disconnectSelectedDevice());
        async.flushMicrotasks();

        expect(result, false);
        teardown();
      });
    });

    test('a real link dropping during a name write returns false', () {
      fakeAsync((async) {
        final (link, teardown) = wire(async: async);
        unawaited(link.connectToDevice(deviceId));
        async.elapse(const Duration(seconds: 4));
        expect(link.isStreaming, isTrue);

        mock.kvsDropCommands = true;
        Object? result;
        unawaited(
          maintenance
              .setDeviceName('Stale')
              .then((ok) => result = ok, onError: (Object e) => result = e),
        );
        async.elapse(const Duration(seconds: 4));

        expect(result, false);
        expect(link.isStreaming, isFalse);
        teardown();
      });
    });

    test('setDeviceName with no device connected throws', () {
      fakeAsync((async) {
        final (link, _) = wire(async: async);
        expect(setName(link, 'Rack 4', async), isA<StateError>());
      });
    });
  });

  /// The hub must start fresh on every new device stream: connecting (even to
  /// the same device) clears the previous stream's ring buffer, peaks and gaps,
  /// and restarts packet-continuity tracking so the new stream's first packet
  /// isn't diffed against the old stream's counter. A dropped link additionally
  /// forgets the dead device's board calibration.
  ///
  /// The same mock-BLE + [fakeAsync] harness with a [StreamResetCoordinator]
  /// added — its link observation performs the resets.
  group('StreamResetCoordinator', () {
    // The mock device that advertises the ADC service (see _generateServices).
    const deviceId = '2';

    setUp(() {
      UniversalBle.setInstance(MockBlePlatform.instance);
      MockBlePlatform.instance.resetKnobs();
      SharedPreferences.setMockInitialValues({});
    });

    (DataHub, BleLinkManager, RigState, VoidCallback) wire({
      required FakeAsync async,
      required SharedPreferences prefs,
    }) {
      final events = AppEvents();
      final hub = DataHub();
      final decoder = AdcPacketDecoder(hub);
      final rigAccess = RigState.create(prefs: prefs, events: events);
      final rig = rigAccess.state;
      final linkAccess = BleLinkManager.create(
        events: events,
        onDeviceFlash: rigAccess.linkEvents.onFlashRead,
        onAdcData: decoder.onDataPacket,
        onSampleRate: hub.setSampleRate,
      );
      final link = linkAccess.link;
      void syncRigToHub() {
        hub.updateLoadCells(rig.channelCells);
        hub.updateBoardCalibration(rig.boardCalibration);
      }

      rig.addListener(syncRigToHub);
      final reset = StreamResetCoordinator(
        clearHub: hub.clear,
        linkChanges: link,
        streamingNow: () => link.isStreaming,
        linkUpNow: () => link.isLinkUp,
        onLinkDropped: rigAccess.linkEvents.onLinkDropped,
      );

      return (
        hub,
        link,
        rig,
        () {
          rig.removeListener(syncRigToHub);
          reset.dispose();
          // Best-effort disconnect so the mock's timers are cancelled and the
          // singleton is left idle for the next test.
          unawaited(link.disconnectSelectedDevice());
          async.elapse(const Duration(seconds: 4));
        },
      );
    }

    test('a streaming snapshot without a link fails before either effect', () {
      final hub = DataHub();
      addTearDown(hub.dispose);
      final linkChanges = _CoordinatorListenable();
      final reset = StreamResetCoordinator(
        clearHub: hub.clear,
        linkChanges: linkChanges,
        streamingNow: () => true,
        linkUpNow: () => false,
        onLinkDropped: () => fail('invalid snapshot reached onLinkDropped'),
      );
      addTearDown(reset.dispose);

      final generation = hub.generation;
      expect(linkChanges.poke, throwsA(isA<AssertionError>()));
      expect(hub.generation, generation);
    });

    test('reconnecting resets the hub (no splice, no spurious gap)', () async {
      final prefs = await SharedPreferences.getInstance();
      fakeAsync((async) {
        final (hub, link, _, teardown) = wire(async: async, prefs: prefs);

        unawaited(link.connectToDevice(deviceId));
        // connect(1s) + discoverServices(1s) + KVS flash read (instant in
        // the mock) before notifications begin; then ~2s of 20ms packets.
        async.elapse(const Duration(seconds: 4));
        expect(link.isStreaming, isTrue);
        final firstCount = hub.totalSamples;
        expect(firstCount, greaterThan(0));

        unawaited(link.disconnectSelectedDevice());
        async.elapse(const Duration(seconds: 4));
        expect(link.isStreaming, isFalse);
        // Disconnect alone does not clear: a recording being finalized after a
        // drop may still be flushing data it snapshotted from the ring.
        expect(hub.totalSamples, firstCount);

        unawaited(link.connectToDevice(deviceId));
        // Setup again takes ~2s before notifications resume; just past it only
        // a few packets of the NEW stream can have arrived.
        async.elapse(const Duration(milliseconds: 3200));
        expect(link.isStreaming, isTrue);
        expect(hub.totalSamples, greaterThan(0));
        expect(hub.totalSamples, lessThan(firstCount));
        // Continuity was restarted: the mock's counter reset produced no
        // spurious drop.
        expect(hub.gaps.isEmpty, isTrue);

        teardown();
      });
    });

    test('a link drop forgets the dead device\'s board calibration', () async {
      final prefs = await SharedPreferences.getInstance();
      fakeAsync((async) {
        final (hub, link, rig, teardown) = wire(async: async, prefs: prefs);

        unawaited(link.connectToDevice(deviceId));
        async.elapse(const Duration(seconds: 4));
        expect(link.isStreaming, isTrue);

        expect(rig.hasDeviceDoc, isTrue);
        expect(hub.boardCalibration, isNotNull);

        unawaited(link.disconnectSelectedDevice());
        async.elapse(const Duration(seconds: 4));
        expect(rig.hasDeviceDoc, isFalse);
        expect(hub.boardCalibration, isNull);

        teardown();
      });
    });

    test('a failed setup keeps the old rate; success changes it at stream entry', () async {
      final prefs = await SharedPreferences.getInstance();
      fakeAsync((async) {
        final (hub, link, _, teardown) = wire(async: async, prefs: prefs);
        final streamEntries = <({int sampleRateHz, int totalSamples})>[];
        var generation = hub.generation;
        hub.addListener(() {
          if (hub.generation == generation) return;
          generation = hub.generation;
          streamEntries.add((
            sampleRateHz: hub.sampleRateHz,
            totalSamples: hub.totalSamples,
          ));
        });

        unawaited(link.connectToDevice(deviceId));
        async.elapse(const Duration(seconds: 4));
        expect(link.isStreaming, isTrue);
        expect(hub.sampleRateHz, 1000);
        expect(hub.totalSamples, greaterThan(0));
        final oldGeneration = hub.generation;

        unawaited(link.disconnectSelectedDevice());
        async.elapse(const Duration(seconds: 4));
        // OSR 2048 -> 2000 samples/s. A failed second setup must not publish it
        // over the retained first stream.
        MockBlePlatform.instance.adcClockRegister = 0x0F10;
        MockBlePlatform.instance.failFeedSubscribe = true;
        unawaited(link.connectToDevice(deviceId));
        async.elapse(const Duration(seconds: 4));
        expect(link.linkState, BtLinkState.idle);
        expect(hub.sampleRateHz, 1000);
        expect(hub.generation, oldGeneration);

        MockBlePlatform.instance.failFeedSubscribe = false;
        unawaited(link.connectToDevice(deviceId));
        async.elapse(const Duration(seconds: 4));
        expect(link.isStreaming, isTrue);
        expect(hub.sampleRateHz, 2000);
        expect(streamEntries.map((entry) => entry.sampleRateHz), [1000, 2000]);
        expect(streamEntries.every((entry) => entry.totalSamples == 0), isTrue);

        teardown();
      });
    });

    test(
      'a setup failure clears the calibration just read on that failed link',
      () async {
        final prefs = await SharedPreferences.getInstance();
        fakeAsync((async) {
          MockBlePlatform.instance.failFeedSubscribe = true;
          final (hub, link, rig, teardown) = wire(async: async, prefs: prefs);
          var hadDeviceDoc = false;
          rig.addListener(() => hadDeviceDoc |= rig.hasDeviceDoc);

          unawaited(link.connectToDevice(deviceId));
          async.elapse(const Duration(seconds: 4));

          expect(link.linkState, BtLinkState.idle);
          expect(hadDeviceDoc, isTrue);
          expect(rig.hasDeviceDoc, isFalse);
          expect(hub.boardCalibration, isNull);
          teardown();
        });
      },
    );
  });
}

class _CoordinatorListenable implements Listenable {
  VoidCallback? _listener;

  @override
  void addListener(VoidCallback listener) => _listener = listener;

  @override
  void removeListener(VoidCallback listener) {
    if (identical(_listener, listener)) _listener = null;
  }

  void poke() => _listener!();
}
