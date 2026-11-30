import 'dart:async';

import 'package:fake_async/fake_async.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:universal_ble/universal_ble.dart';

import 'package:dynamite_app/models/board_calibration.dart';
import 'package:dynamite_app/models/bt_scan.dart';
import 'package:dynamite_app/services/adc_packet_decoder.dart';
import 'package:dynamite_app/services/app_events.dart';
import 'package:dynamite_app/services/ble_link_manager.dart';
import 'package:dynamite_app/services/data_hub.dart';

import 'helpers/mockble.dart';
import 'helpers/flash_docs.dart';

import 'package:dynamite_app/services/stream_reset_coordinator.dart';

/// The hub must start fresh on every new device stream: connecting (even to
/// the same device) clears the previous stream's ring buffer, peaks and gaps,
/// and restarts packet-continuity tracking so the new stream's first packet
/// isn't diffed against the old stream's counter. A dropped link additionally
/// forgets the dead device's board calibration.
///
/// Same mock-BLE + fakeAsync harness as mockble_test.dart, with a
/// [StreamResetCoordinator] added — its link observation performs the resets.
void main() {
  // The mock device that advertises the ADC service (see _generateServices).
  const deviceId = '2';

  setUp(() {
    UniversalBle.setInstance(MockBlePlatform.instance);
    MockBlePlatform.instance.resetKnobs();
  });

  (DataHub, BleLinkManager, VoidCallback) wire({required FakeAsync async}) {
    final events = AppEvents();
    final hub = DataHub();
    final decoder = AdcPacketDecoder(hub);
    final link = BleLinkManager(
      events: events,
      onDeviceFlash: (flash) => hub.updateBoardCalibration(flash.board),
      onAdcData: decoder.onDataPacket,
      onSampleRate: hub.setSampleRate,
      onBoardCalibrationUpdated: (_) {},
    );
    final reset = StreamResetCoordinator(
      hub: hub,
      changes: link,
      streamingNow: () => link.isStreaming,
      linkUpNow: () => link.isLinkUp,
    );

    return (
      hub,
      link,
      () {
        reset.dispose();
        // Best-effort disconnect so the mock's timers are cancelled and the
        // singleton is left idle for the next test.
        unawaited(link.disconnectSelectedDevice());
        async.elapse(const Duration(seconds: 4));
      },
    );
  }

  test('reconnecting resets the hub (no splice, no spurious gap)', () {
    fakeAsync((async) {
      final (hub, link, teardown) = wire(async: async);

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

  test('a link drop forgets the dead device\'s board calibration', () {
    fakeAsync((async) {
      final (hub, link, teardown) = wire(async: async);

      unawaited(link.connectToDevice(deviceId));
      async.elapse(const Duration(seconds: 4));
      expect(link.isStreaming, isTrue);

      // Stand in for the connect-time calibration read landing on the hub.
      hub.updateBoardCalibration(
        boardFromDoc(demoBoardCalibrationDoc, pgaGains: const [32, 32, 32, 32]),
      );
      expect(hub.boardCalibration, isA<ProvisionedBoardCalibration>());

      unawaited(link.disconnectSelectedDevice());
      async.elapse(const Duration(seconds: 4));
      expect(hub.boardCalibration, isNull);

      teardown();
    });
  });

  test(
    'a failed setup keeps the old rate; success changes it at stream entry',
    () {
      fakeAsync((async) {
        final (hub, link, teardown) = wire(async: async);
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
    },
  );

  test(
    'a setup failure clears the calibration just read on that failed link',
    () {
      fakeAsync((async) {
        MockBlePlatform.instance.failFeedSubscribe = true;
        final (hub, link, teardown) = wire(async: async);

        unawaited(link.connectToDevice(deviceId));
        async.elapse(const Duration(seconds: 4));

        expect(link.linkState, BtLinkState.idle);
        expect(hub.boardCalibration, isNull);
        teardown();
      });
    },
  );
}
