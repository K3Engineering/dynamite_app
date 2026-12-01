import 'dart:async';

import 'package:fake_async/fake_async.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:universal_ble/universal_ble.dart';

import 'package:dynamite_app/models/bt_scan.dart';
import 'package:dynamite_app/services/adc_packet_decoder.dart';
import 'package:dynamite_app/services/app_events.dart';
import 'package:dynamite_app/services/ble_link_manager.dart';
import 'package:dynamite_app/services/data_hub.dart';
import 'package:dynamite_app/services/rig_link_guard.dart';
import 'package:dynamite_app/services/rig_state.dart';
import 'package:dynamite_app/services/stream_reset_coordinator.dart';

import 'helpers/mockble.dart';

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
    SharedPreferences.setMockInitialValues({});
  });

  (DataHub, BleLinkManager, VoidCallback) wire({
    required FakeAsync async,
    required SharedPreferences prefs,
  }) {
    final events = AppEvents();
    final hub = DataHub();
    final decoder = AdcPacketDecoder(hub);
    late final BleLinkManager link;
    final rig = RigState(
      backend: () => link.backend,
      connectedDeviceName: () => link.connectedDeviceName,
      prefs: prefs,
      events: events,
    );
    link = BleLinkManager(
      events: events,
      onDeviceFlash: (flash) {
        rig.onFlashRead(
          link.connectedDeviceId,
          link.connectedDeviceName,
          flash,
        );
      },
      onAdcData: decoder.onDataPacket,
      onSampleRate: hub.setSampleRate,
    );
    RigLinkGuard(rig: rig, linkChanges: link, linkUpNow: () => link.isLinkUp);
    void syncRigToHub() {
      hub.updateLoadCells(rig.channelCells);
      hub.updateBoardCalibration(rig.boardCalibration);
    }

    rig.addListener(syncRigToHub);
    final reset = StreamResetCoordinator(
      hub: hub,
      streamingChanges: link,
      streamingNow: () => link.isStreaming,
    );

    return (
      hub,
      link,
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

  test('reconnecting resets the hub (no splice, no spurious gap)', () async {
    final prefs = await SharedPreferences.getInstance();
    fakeAsync((async) {
      final (hub, link, teardown) = wire(async: async, prefs: prefs);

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
      final (hub, link, teardown) = wire(async: async, prefs: prefs);

      unawaited(link.connectToDevice(deviceId));
      async.elapse(const Duration(seconds: 4));
      expect(link.isStreaming, isTrue);

      expect(hub.boardCalibration, isNotNull);

      unawaited(link.disconnectSelectedDevice());
      async.elapse(const Duration(seconds: 4));
      expect(hub.boardCalibration, isNull);

      teardown();
    });
  });

  test(
    'a failed setup keeps the old rate; success changes it at stream entry',
    () async {
      final prefs = await SharedPreferences.getInstance();
      fakeAsync((async) {
        final (hub, link, teardown) = wire(async: async, prefs: prefs);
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
    () async {
      final prefs = await SharedPreferences.getInstance();
      fakeAsync((async) {
        MockBlePlatform.instance.failFeedSubscribe = true;
        final (hub, link, teardown) = wire(async: async, prefs: prefs);

        unawaited(link.connectToDevice(deviceId));
        async.elapse(const Duration(seconds: 4));

        expect(link.linkState, BtLinkState.idle);
        expect(hub.boardCalibration, isNull);
        teardown();
      });
    },
  );
}
