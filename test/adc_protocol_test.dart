import 'dart:async';

import 'package:fake_async/fake_async.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:universal_ble/universal_ble.dart';

import 'package:dynamite_app/models/board_calibration.dart';
import 'package:dynamite_app/models/bt_scan.dart';
import 'package:dynamite_app/models/device_profile.dart';
import 'package:dynamite_app/models/display_unit.dart';
import 'package:dynamite_app/models/hub_event.dart';
import 'package:dynamite_app/services/adc_packet_decoder.dart';
import 'package:dynamite_app/services/adc_protocol.dart';
import 'package:dynamite_app/services/app_events.dart';
import 'package:dynamite_app/services/ble_link_manager.dart';
import 'package:dynamite_app/services/data_hub.dart';
import 'package:dynamite_app/services/device_clock.dart';

import 'helpers/flash_docs.dart';
import 'helpers/mockble.dart';

/// Build an `AdcConfigNetworkData` v1 struct: version u8, id u16, status
/// u16, mode u16, clock u16, pga u16 (little-endian).
Uint8List makeConfig({required int clock, required int pga}) {
  return Uint8List(11)
    ..[0] = 1
    ..[7] = clock & 0xFF
    ..[8] = clock >> 8
    ..[9] = pga & 0xFF
    ..[10] = pga >> 8;
}

/// Default packet size for tests that don't care about it (the decoder
/// accepts any count).
const int defaultPacketSamples = 20;

/// Builds an ADC-feed notification with the production wire encoder
/// ([encodeAdcPacket]/[encodeAdcFrame]), so these decoder tests exercise the
/// same bytes the device (and mockble) would emit: 16-bit LE sample counter
/// plus [samples] frames of 24-bit LE channel values.
Uint8List makePacket(
  int startCounter,
  int Function(int s, int c) value, {
  int samples = defaultPacketSamples,
}) {
  return encodeAdcPacket(
    counter: startCounter,
    frames: [
      for (int s = 0; s < samples; ++s)
        encodeAdcFrame([
          for (int c = 0; c < kAdcChannelCount; ++c) value(s, c),
        ]),
    ],
  );
}

void main() {
  group('ADC protocol', () {
    group('parseAdcConfig', () {
      test(
        'the shipping configuration: all channels on, OSR 4096 → 1000 SPS',
        () {
          // CLOCK = 0x0F14: CH0-3 enabled, TBM clear, OSR field 101b (4096).
          final config = parseAdcConfig(
            makeConfig(clock: 0x0F14, pga: 0x0000),
          )!;
          expect(config.sampleRateHz, 1000);
          expect(config.pgaGains, [1.0, 1.0, 1.0, 1.0]);
        },
      );

      test('PGA gains decode per 4-bit field as 2^field', () {
        // Fields ch0..ch3 = 0,1,2,4 → gains 1,2,4,16. Field value 5+ stays
        // masked to 3 bits like the shipping parser did.
        final config = parseAdcConfig(makeConfig(clock: 0x0F14, pga: 0x4210))!;
        expect(config.pgaGains, [1.0, 2.0, 4.0, 16.0]);
        expect(config.pgaGains.length, kAdcChannelCount);
      });

      test('every selectable OSR divides the modulator clock exactly', () {
        const expected = {
          0: 32000, // OSR 128
          1: 16000, // OSR 256
          2: 8000, // OSR 512
          3: 4000, // OSR 1024
          4: 2000, // OSR 2048
          5: 1000, // OSR 4096
          6: 500, // OSR 8192
          7: 250, // OSR 16384 (datasheet prints 16256 — a typo)
        };
        for (final MapEntry(key: field, value: rate) in expected.entries) {
          final config = parseAdcConfig(makeConfig(clock: field << 2, pga: 0))!;
          expect(config.sampleRateHz, rate, reason: 'OSR field $field');
        }
      });

      test('the TBM bit overrides the OSR field with 64 → 64000 SPS', () {
        final config = parseAdcConfig(makeConfig(clock: 0x20, pga: 0))!;
        expect(config.sampleRateHz, 64000);
        // TBM wins regardless of the OSR field's value.
        expect(
          parseAdcConfig(makeConfig(clock: 0x20 | (7 << 2), pga: 0))!
              .sampleRateHz,
          64000,
        );
      });

      test('a short buffer or unknown struct version fails the parse', () {
        expect(parseAdcConfig(Uint8List(10)), isNull);
        expect(
          parseAdcConfig(makeConfig(clock: 0x0F14, pga: 0)..[0] = 2),
          isNull,
        );
      });
    });

    group('production encoder ↔ AdcPacketDecoder round-trip', () {
      test('rails and a wrap-straddling counter anchor come back unchanged', () {
        final hub = DataHub();
        final decoder = AdcPacketDecoder(hub);

        // Signed 24-bit rails: ±(2^23 - 1) and -2^23, plus ordinary values.
        const frames = [
          [0x7FFFFF, -0x800000, -0x7FFFFF, 0],
          [123456, -123456, 1, -1],
          [0, 0x7FFFFF, -0x800000, 4000000],
          [-4000000, 42, -42, 0x7FFFFF],
          [-1, 1, 0, -0x7FFFFF],
          [7, 700, 7000, 70000],
        ];
        // A counter near the top of the 16-bit range: six samples carry it
        // exactly onto the wrap, so the continuation packet starts at 0.
        const counter = 0xFFFA;
        Uint8List packet(int counter, Iterable<List<int>> frames) =>
            encodeAdcPacket(
              counter: counter,
              frames: [for (final f in frames) encodeAdcFrame(f)],
            );
        decoder.onDataPacket(packet(counter, frames));
        // The starting counter anchored to hub index 0 — the pairing the live
        // session writer derives ssn_origin from.
        expect(hub.packetAnchor, (counter: counter, hubIndex: 0));
        decoder.onDataPacket(
          packet((counter + frames.length) & 0xFFFF, [
            const [-2, 20, -200, 2000],
            const [3, -30, 300, -3000],
          ]),
        );

        // The continuation's wrapped counter anchored in lockstep, right where
        // the first packet ended.
        expect(hub.packetAnchor, (counter: 0, hubIndex: frames.length));
        // Eight samples, and the 0xFFFF → 0 wrap injected no spurious gap.
        const expected = [
          ...frames,
          [-2, 20, -200, 2000],
          [3, -30, 300, -3000],
        ];
        expect(hub.totalSamples, expected.length);
        expect(hub.gaps.isEmpty, isTrue);
        for (var s = 0; s < expected.length; s++) {
          for (var c = 0; c < kAdcChannelCount; c++) {
            expect(hub.rawAt(c, s), expected[s][c], reason: 'sample $s ch $c');
          }
        }
      });

      test('the wire layout itself: 16-bit LE counter, then 24-bit LE channels in '
          'channel order', () {
        // Hand-rolled bytes, independent of [encodeAdcPacket]/[encodeAdcFrame]:
        // a shared offset, endianness or channel-order mistake in the encoder
        // and the decoder would otherwise agree with itself.
        final bytes = Uint8List(wireAdcHeaderSize + 2 * wireAdcSampleLength);
        // Counter 0x1234, little-endian.
        bytes[0] = 0x34;
        bytes[1] = 0x12;
        // Frame 0: ch0 = 0x000001, ch1 = 0x000100, ch2 = 0x010000, ch3 = 2.
        // Each value least-significant byte first, channels back to back.
        const frame0 = [
          0x01, 0x00, 0x00, // ch0
          0x00, 0x01, 0x00, // ch1
          0x00, 0x00, 0x01, // ch2
          0x02, 0x00, 0x00, // ch3
        ];
        // Frame 1: ch0 = -1 (0xFFFFFF), ch1 = -2^23, ch2/ch3 = 0.
        const frame1 = [
          0xFF, 0xFF, 0xFF, // ch0
          0x00, 0x00, 0x80, // ch1
          0x00, 0x00, 0x00, // ch2
          0x00, 0x00, 0x00, // ch3
        ];
        bytes.setAll(wireAdcHeaderSize, frame0);
        bytes.setAll(wireAdcHeaderSize + wireAdcSampleLength, frame1);

        final hub = DataHub();
        AdcPacketDecoder(hub).onDataPacket(bytes);

        expect(hub.packetAnchor, (counter: 0x1234, hubIndex: 0));
        expect(hub.totalSamples, 2);
        expect(
          [for (var c = 0; c < kAdcChannelCount; c++) hub.rawAt(c, 0)],
          [0x000001, 0x000100, 0x010000, 2],
        );
        expect(
          [for (var c = 0; c < kAdcChannelCount; c++) hub.rawAt(c, 1)],
          [-1, -0x800000, 0, 0],
        );
      });
    });
  });

  group('ADC packet decoder', () {
    late DataHub hub;
    late AdcPacketDecoder decoder;

    setUp(() {
      hub = DataHub();
      decoder = AdcPacketDecoder(hub);
    });

    group('AdcPacketDecoder', () {
      test('a well-formed packet appends all its samples', () {
        decoder.onDataPacket(makePacket(0, (s, c) => c * 10));
        expect(hub.totalSamples, defaultPacketSamples);
      });

      test('decodes signed 24-bit values including negatives and extrema', () {
        // Per-sample channel values: 10, -10, max positive (0x7FFFFF),
        // min negative (-0x800000).
        int sampleValue(int s, int c) {
          switch (c) {
            case 0:
              return 10;
            case 1:
              return -10;
            case 2:
              return 0x7FFFFF;
            default:
              return -0x800000;
          }
        }

        decoder.onDataPacket(makePacket(0, sampleValue));

        expect(hub.rawAt(0, 0), 10);
        expect(hub.rawAt(1, 0), -10);
        expect(hub.rawAt(2, 0), 0x7FFFFF);
        expect(hub.rawAt(3, 0), -0x800000);
        // Every decoded sample in this packet is identical.
        expect(hub.rawAt(0, defaultPacketSamples - 1), 10);
      });

      test('consecutive packets with counter += one packet report no gap', () {
        decoder.onDataPacket(makePacket(0, (s, c) => 1));
        decoder.onDataPacket(makePacket(defaultPacketSamples, (s, c) => 2));
        decoder.onDataPacket(makePacket(2 * defaultPacketSamples, (s, c) => 3));

        expect(hub.totalSamples, 3 * defaultPacketSamples);
        expect(hub.gaps.contains(0), isFalse);
        expect(hub.gaps.contains(defaultPacketSamples), isFalse);
        expect(hub.gaps.contains(2 * defaultPacketSamples), isFalse);
      });

      test('a counter jump injects the dropped range into DataHub.gaps and '
          'includes it in the emitted HubBatchAppended span', () {
        final batches = <(int, int)>[];
        hub.addEventListener((event) {
          if (event is HubBatchAppended) {
            batches.add((event.startIdx, event.count));
          }
        });
        // Packet 0 covers samples [0, 20) (counter = 0). The next packet's
        // counter is 2 * defaultPacketSamples (40), one stride beyond the expected 20,
        // so the decoder reports 20 dropped samples before decoding the new one.
        decoder.onDataPacket(makePacket(0, (s, c) => 1));
        final before = hub.totalSamples; // 20
        decoder.onDataPacket(makePacket(2 * defaultPacketSamples, (s, c) => 5));

        // 20 held (gap) samples + 20 real samples from the second packet.
        expect(hub.totalSamples, before + 2 * defaultPacketSamples);
        // The second batch starts at 20 and spans both the 20-sample gap and
        // the 20 real samples (40 total).
        expect(batches, [
          (0, defaultPacketSamples),
          (before, 2 * defaultPacketSamples),
        ]);
        // The dropped range is half-open [20, 40).
        expect(hub.gaps.contains(20), isTrue);
        expect(hub.gaps.contains(39), isTrue);
        expect(hub.gaps.contains(40), isFalse);
        // Held gap samples keep the previous real value (channel 0 was 1).
        expect(hub.rawAt(0, 20), 1);
      });

      test('16-bit counter wraparound does not produce a spurious drop', () {
        // Start near the top of the 16-bit counter; the next packet's counter
        // is exactly one stride ahead, wrapping past 0xFFFF.
        const start = 0xFFF0;
        const next = (start + defaultPacketSamples) & 0xFFFF; // wraps to 0x0004
        decoder.onDataPacket(makePacket(start, (s, c) => 7));
        decoder.onDataPacket(makePacket(next, (s, c) => 8));

        expect(hub.totalSamples, 2 * defaultPacketSamples);
        expect(hub.gaps.contains(start), isFalse);
      });

      test('resetContinuity suppresses the diff against a stale counter', () {
        decoder.onDataPacket(makePacket(0, (s, c) => 1));
        // Without a reset, this huge jump would report ~65000 dropped samples.
        decoder.resetContinuity();
        decoder.onDataPacket(makePacket(0x7FFF, (s, c) => 2));

        expect(hub.totalSamples, 2 * defaultPacketSamples);
        expect(hub.gaps.contains(defaultPacketSamples), isFalse);
      });

      test(
        'the packet counter anchors to the hub index after gap injection',
        () {
          // First packet: counter 0 lands at hub index 0.
          decoder.onDataPacket(makePacket(0, (s, c) => 1));
          expect(hub.packetAnchor, (counter: 0, hubIndex: 0));

          // A one-stride jump: 20 held samples are injected first, so the next
          // packet's first sample (counter 40) lands at hub index 40 — keeping
          // counter and hub timeline in lockstep (ssn = origin + row_index).
          decoder.onDataPacket(
            makePacket(2 * defaultPacketSamples, (s, c) => 5),
          );
          expect(hub.packetAnchor, (
            counter: 2 * defaultPacketSamples,
            hubIndex: 2 * defaultPacketSamples,
          ));
        },
      );

      test('a hub clear forgets the packet-counter anchor', () {
        decoder.onDataPacket(makePacket(100, (s, c) => 1));
        expect(hub.packetAnchor, isNotNull);

        hub.clear();
        expect(hub.packetAnchor, isNull);
      });

      test('a 14-sample packet decodes and advances continuity by 14', () {
        decoder.onDataPacket(makePacket(0, (s, c) => c + 1, samples: 14));
        decoder.onDataPacket(makePacket(14, (s, c) => c + 1, samples: 14));
        expect(hub.totalSamples, 28);
        expect(hub.gaps.contains(14), isFalse);
        expect(hub.rawAt(0, 0), 1);
        expect(hub.rawAt(3, 13), 4);
      });

      test('packets over 20 samples decode — the protocol caps nothing', () {
        decoder.onDataPacket(makePacket(0, (s, c) => c + 1, samples: 30));
        decoder.onDataPacket(makePacket(30, (s, c) => c + 1, samples: 30));
        expect(hub.totalSamples, 60);
        expect(hub.gaps.contains(30), isFalse);
        expect(hub.rawAt(3, 59), 4);
      });

      test('a header-only packet (counter, no samples) is malformed', () {
        decoder.onDataPacket(Uint8List(wireAdcHeaderSize));
        expect(hub.totalSamples, 0);
        expect(hub.lastMalformedPacketLen, wireAdcHeaderSize);
      });

      test('an empty packet is ignored and noted as malformed', () {
        decoder.onDataPacket(Uint8List(0));
        expect(hub.totalSamples, 0);
        expect(hub.lastMalformedPacketAt, isNotNull);
        expect(hub.lastMalformedPacketLen, 0);
      });

      test('a truncated packet is ignored, noted with its length, and never '
          'throws; leftover bytes are malformed', () {
        final full = makePacket(0, (s, c) => 1);
        decoder.onDataPacket(Uint8List.sublistView(full, 0, full.length - 1));
        expect(hub.totalSamples, 0);
        expect(hub.lastMalformedPacketLen, full.length - 1);
        decoder.onDataPacket(Uint8List(1));
        expect(hub.lastMalformedPacketLen, 1);
        final long = Uint8List(full.length + 3)..setAll(0, full);
        decoder.onDataPacket(long);
        expect(hub.totalSamples, 0);
        expect(hub.lastMalformedPacketLen, full.length + 3);
      });

      test('malformed packets never notify (the health display ticks on its '
          'own)', () {
        // noteMalformedPacket deliberately skips notifyListeners: a stream of
        // only-bad packets at 50 Hz would otherwise be a lot of rebuilds, and
        // the feed-health display re-derives on the live tab's 1 Hz tick.
        var notifyCount = 0;
        hub.addListener(() => notifyCount++);

        decoder.onDataPacket(Uint8List(0));
        decoder.onDataPacket(Uint8List(1));
        expect(notifyCount, 0);
        expect(hub.lastMalformedPacketLen, 1);
      });
    });

    group('monitoring pause gate (isPaused)', () {
      test('paused packets are discarded but keep continuity bookkeeping', () {
        var paused = false;
        final d = AdcPacketDecoder(hub, isPaused: () => paused);
        d.onDataPacket(makePacket(0, (s, c) => 1));
        final frozen = hub.totalSamples;

        paused = true;
        // The in-pause counter jump would inject a gap if it reached the
        // continuity diff: it must not.
        d.onDataPacket(makePacket(defaultPacketSamples, (s, c) => 2));
        d.onDataPacket(makePacket(4 * defaultPacketSamples, (s, c) => 3));
        expect(hub.totalSamples, frozen);

        paused = false;
        // Resume diffs against the last DISCARDED packet — counter 80 + 20
        // samples = 100 — so this packet reports no catch-up gap.
        d.onDataPacket(makePacket(5 * defaultPacketSamples, (s, c) => 4));
        expect(hub.totalSamples, frozen + defaultPacketSamples);
        expect(hub.gaps.contains(frozen), isFalse);
        expect(hub.rawAt(0, frozen), 4);
        // The discarded pause span is not link loss.
        expect(hub.totalLostSamples, 0);
      });

      test('paused packets leave the counter anchor and last-data stamp '
          'untouched', () {
        var paused = false;
        final d = AdcPacketDecoder(hub, isPaused: () => paused);
        d.onDataPacket(makePacket(0, (s, c) => 1));
        final stamp = hub.lastDataAt;

        paused = true;
        d.onDataPacket(makePacket(defaultPacketSamples, (s, c) => 2));
        // The anchor still pairs counter 0 with hub index 0: a session
        // snapshot (impossible while paused, but the invariant holds) sees no
        // discarded packet.
        expect(hub.packetAnchor, (counter: 0, hubIndex: 0));
        // No commitBatch while paused, so the health input keeps its age.
        expect(hub.lastDataAt, stamp);

        paused = false;
        d.onDataPacket(makePacket(2 * defaultPacketSamples, (s, c) => 3));
        expect(hub.packetAnchor, (
          counter: 2 * defaultPacketSamples,
          hubIndex: defaultPacketSamples,
        ));
      });
    });

    group('AdcPacketDecoder clock cross-check', () {
      // Deterministic arrival clock: real packets arrive ~1 kHz / samples, and
      // the cross-check only cares about coarse (100 ms-scale) agreement.
      late int fakeUs;
      Duration clock() => Duration(microseconds: fakeUs);
      void advanceMs(int ms) => fakeUs += ms * 1000;

      setUp(() => fakeUs = 0);

      test(
        'counter loss consistent with the clock injects the reported gap',
        () {
          final d = AdcPacketDecoder(hub, now: clock);
          d.onDataPacket(makePacket(0, (s, c) => 1));
          // ~1 s of silence: the device counted 1020 samples the link never
          // delivered, and the clock agrees within a packet interval.
          advanceMs(1040);
          d.onDataPacket(makePacket(1040, (s, c) => 2));

          expect(hub.totalSamples, 20 + 1020 + 20);
          expect(hub.gaps.contains(20), isTrue);
          expect(hub.gaps.contains(1039), isTrue);
          expect(hub.gaps.contains(1040), isFalse);
        },
      );

      test(
        'a loss spanning a full counter wrap is recovered from the clock',
        () {
          final d = AdcPacketDecoder(hub, now: clock);
          d.onDataPacket(makePacket(0, (s, c) => 1));
          // 65.5+ s of silence consumes a full counter wrap: the wire counter
          // moved by only the 20-sample remainder, which on the counter alone
          // would read as continuity.
          advanceMs(65556);
          d.onDataPacket(makePacket(65556 & 0xFFFF, (s, c) => 2));

          expect(hub.totalSamples, 20 + 65536 + 20);
          expect(hub.gaps.contains(20), isTrue);
          expect(hub.gaps.contains(20 + 65536 - 1), isTrue);
          expect(hub.gaps.contains(20 + 65536), isFalse);
        },
      );

      test('a counter jump the clock rules out injects the clock-sized gap, '
          'and the next packet diffs the new numbering', () {
        final d = AdcPacketDecoder(hub, now: clock);
        d.onDataPacket(makePacket(0, (s, c) => 1));
        // 4 s since the previous packet but the counter restarted near 0 (a
        // firmware counter bug): no wrap count gets the 65521 modulo-delta
        // into 4000, so the clock is the authority. NOT a malformed packet —
        // the framing is fine, only the counter disagrees.
        advanceMs(4000);
        d.onDataPacket(makePacket(5, (s, c) => 2));

        expect(hub.lastMalformedPacketAt, isNull);
        expect(hub.totalSamples, 20 + 4000 + 20);
        expect(hub.gaps.contains(20), isTrue);
        expect(hub.gaps.contains(20 + 4000 - 1), isTrue);
        expect(hub.gaps.contains(20 + 4000), isFalse);

        advanceMs(20);
        d.onDataPacket(makePacket(5 + defaultPacketSamples, (s, c) => 3));
        expect(hub.totalSamples, 4040 + 20);
        expect(hub.gaps.contains(4040), isFalse);
      });

      test('sub-tolerance counter jumps stay plain gaps; beyond-tolerance ones '
          'fall back to the clock', () {
        final d = AdcPacketDecoder(hub, now: clock);
        d.onDataPacket(makePacket(0, (s, c) => 1));

        // No time passed and the counter jumped 2900 samples: inside the
        // 3 s slack, so it remains a plain counter-reported gap.
        d.onDataPacket(makePacket(20 + 2900, (s, c) => 2));
        expect(hub.totalSamples, 20 + 2900 + 20);

        // One beyond the slack with zero elapsed: counter/clock disagreement.
        // Zero clock samples elapsed, so the injected (clock-sized) gap is
        // empty — the packet just appends its own samples.
        d.onDataPacket(makePacket(2920 + 20 + 3101, (s, c) => 3));
        expect(hub.totalSamples, 2940 + 20);
        expect(hub.lastMalformedPacketAt, isNull);
      });

      test('a delivery stall inside the slack injects nothing', () {
        final d = AdcPacketDecoder(hub, now: clock);
        d.onDataPacket(makePacket(0, (s, c) => 1));
        // 2 s of silence, then the very next counter value: the clock says
        // 2000 samples of wall time passed but the counter says the stream is
        // continuous. That disagreement (2 s) is what the slack absorbs —
        // delivery jank on a healthy stream, so no gap.
        advanceMs(2000);
        d.onDataPacket(makePacket(defaultPacketSamples, (s, c) => 2));

        expect(hub.totalSamples, 2 * defaultPacketSamples);
        expect(hub.gaps.contains(defaultPacketSamples), isFalse);
      });

      test('link loss accumulates into the stream total; clear resets it, and '
          'synthetic gap injections do not count', () {
        final d = AdcPacketDecoder(hub, now: clock);
        d.onDataPacket(makePacket(0, (s, c) => 1));
        advanceMs(1040);
        d.onDataPacket(makePacket(1040, (s, c) => 2));
        expect(hub.totalLostSamples, 1020);

        // The monitoring-pause seam marker (MonitorPause) injects through
        // addDroppedFrames directly — a synthetic gap, not RF loss.
        hub.addDroppedFrames(1);
        expect(hub.totalLostSamples, 1020);

        hub.clear();
        expect(hub.totalLostSamples, 0);
      });

      test('a loss exceeding the ring capacity caps the injected gap at '
          'maxDataSz - n so the batch fits the retained ring', () {
        final batches = <(int, int)>[];
        hub.addEventListener((event) {
          if (event is HubBatchAppended) {
            batches.add((event.startIdx, event.count));
          }
        });
        final d = AdcPacketDecoder(hub, now: clock);
        d.onDataPacket(makePacket(0, (s, c) => 1));
        final before = hub.totalSamples; // 20

        // 20 minutes of silence (2x the 600k-sample ring at 1 kHz).
        advanceMs(2 * DataHub.maxDataSz);
        d.onDataPacket(makePacket(0, (s, c) => 2));

        // Gap injection left room for the packet's 20 real samples, so the
        // whole batch is exactly maxDataSz samples and can be snapshotted.
        expect(batches.last, (before, DataHub.maxDataSz));
        final slice = hub.snapshotRange(batches.last.$1, batches.last.$2);
        expect(slice.sampleCount, DataHub.maxDataSz);
        expect(slice.gapRanges, [
          (before, before + DataHub.maxDataSz - defaultPacketSamples),
        ]);
      });
    });

    /// The hub's device clock feeds only on COMMITTED batches (see
    /// [GraphDataSource.projectedEndAt]), so the monitoring pause -- whose
    /// packets never commit -- simply isn't in the fit, and the clock's own
    /// gap handling re-anchors after it. Hub and decoder share one fake clock
    /// per test so their observation timestamps match.
    group('DataHub device clock (delivery-fed)', () {
      // Deterministic clock shared by hub and decoder (same idiom as the
      // 'clock cross-check' group above): the timestamps must advance WHILE
      // packets are fed, so the variable lives here in group scope.
      var fakeUs = 0;
      Duration clock() => Duration(microseconds: fakeUs);

      /// Feed [packets] 20 ms apart, stamping each with the advancing clock.
      void feed(AdcPacketDecoder d, int packets, int firstCounter) {
        for (var i = 0; i < packets; i++) {
          fakeUs += 20000;
          d.onDataPacket(makePacket(firstCounter + 20 * i, (s, c) => 1));
        }
      }

      setUp(() => fakeUs = 0);

      test('null before the first batch', () {
        expect(hub.projectedEndAt(), isNull);
      });

      test('tracks just ahead of the confirmed end once the fit is valid', () {
        final h = DataHub(now: clock);
        final d = AdcPacketDecoder(h, now: clock);
        feed(d, 60, 0); // 1.2 s at the exact nominal rate
        // Deliveries land on the device position itself here (no skew, no
        // latency in the simulation), so the projection sits within one
        // packet of the confirmed end.
        final proj = h.projectedEndAt()!;
        expect(proj, greaterThanOrEqualTo(h.totalSamples - 25));
        expect(proj, lessThan(h.totalSamples + 40));
      });

      test('a monitoring pause is absent from the fit, not poison to it', () {
        var paused = false;
        final h = DataHub(now: clock);
        final d = AdcPacketDecoder(h, now: clock, isPaused: () => paused);
        feed(d, 60, 0); // establish the fit
        // A long pause: packets keep arriving on the link but never commit,
        // so the frozen hub timeline pays nothing for the discarded span.
        paused = true;
        feed(d, 100, 1200);
        paused = false;
        feed(d, 60, 3200); // resume; refit from fresh data
        final proj = h.projectedEndAt()!;
        expect(proj, greaterThanOrEqualTo(h.totalSamples - 25));
        expect(proj, lessThan(h.totalSamples + 40));
      });

      test('a hub clear forgets the fit (the new stream re-measures)', () {
        final h = DataHub(now: clock);
        final d = AdcPacketDecoder(h, now: clock);
        feed(d, 60, 0);
        expect(h.projectedEndAt(), isNotNull);
        h.clear();
        expect(h.projectedEndAt(), isNull);
      });
    });
  });

  /// Unit tests for the PC↔device clock sync behind
  /// [GraphDataSource.projectedEndAt]. All scenarios run on an injected fake
  /// clock (`nowMs`), so no real time passes.
  group('DeviceClock', () {
    var nowMs = 0.0;
    late DeviceClock clock;

    setUp(() {
      nowMs = 0;
      clock = DeviceClock(
        now: () => Duration(microseconds: (nowMs * 1000).round()),
      );
    });

    // Phase offset so the 18.75 grid doesn't align with the 20 ms device
    // period (alignment would make the "jitter" periodic and unrealistic). The
    // simulation's absolute time is `nowMs + feedBase`; in it the device's
    // true sample index is absoluteTime * (1 + skew) samples/ms at 1 kHz.
    const feedBase = 7.31;

    /// Feed [durationMs] of a device running at `1 + deviceRateSkew` times the
    /// PC clock (crystal skew), batching 20 samples per packet and shipping on
    /// a fixed 18.75 ms connection grid -- the bursty delivery pattern the fit
    /// must cancel.
    void feedBlePattern(double durationMs, {double deviceRateSkew = 0}) {
      var delivered = 0; // packets handed to observe()
      var departed = 0; // packets the device has produced
      final devicePeriodMs = 20 / (1 + deviceRateSkew);
      final end = nowMs + durationMs;
      while (nowMs < end) {
        nowMs += 1;
        final t = nowMs + feedBase;
        while ((departed + 1) * devicePeriodMs <= t) {
          departed++;
        }
        // Connection event every 18.75 ms: ship everything queued, at once.
        if (t % 18.75 < 1) {
          while (delivered < departed) {
            delivered++;
            clock.observe(delivered * 20);
          }
        }
      }
    }

    test('null before the first delivery', () {
      expect(clock.projectedEndAt(1000), isNull);
    });

    test('glides at the nominal rate before the fit is valid', () {
      clock.observe(20);
      nowMs = 20;
      clock.observe(40); // 20 ms of span: far under the fit minimum
      nowMs = 60;
      // Envelope at the nominal glide: the fresher observation wins with
      // 40 + 40 ms at the slewed rate (1 - 0.004).
      expect(clock.projectedEndAt(1000), closeTo(79.84, 1e-6));
    });

    test('fits a skewed oscillator and tracks within one slot of its lead', () {
      // Device crystal +100 ppm fast; 10 s of bursty delivery.
      feedBlePattern(10000, deviceRateSkew: 100e-6);
      final total = clock.projectedEndAt(1000)!;
      // Ground truth from the simulation's oscillator: absoluteTime * (1+skew).
      // The projection must sit BEHIND it by the delivery latency (the fit can
      // only know confirmed samples) and within one 18.75 ms connection slot
      // past a trivial margin of fit wobble.
      final truth = (nowMs + feedBase) * 1.0001;
      expect(total, inInclusiveRange(truth - 21, truth));
      // The advance rate locks to the (slewed) skewed oscillator, not the
      // nominal one: every envelope line shares one slope, so the growth over
      // any observation-free interval is exactly slew * interval, no matter
      // how the argmax moves around the ring.
      final before = clock.projectedEndAt(1000)!;
      nowMs += 1000;
      expect(clock.projectedEndAt(1000)! - before, closeTo(1000.1 * 0.996, 1));
    });

    test('a long delivery gap re-anchors on the fresh side', () {
      // 2 s of clean delivery at the nominal rate, then silence while the
      // device keeps sampling off-screen (monitoring-pause shape), then one
      // delivery whose index JUMPED (the hub timeline did not pay for the
      // discarded span in this simulation -- observe() just sees a gap).
      feedBlePattern(2000);
      const lastIndex = 2000;
      nowMs += 3000; // dead-air gap
      clock.observe(lastIndex + 20); // device time moved on, index didn't
      // Ring was cleared by the gap, so the projection is a slewed nominal
      // glide from the fresh observation -- no borrowed slope from across it.
      expect(clock.projectedEndAt(1000), closeTo(lastIndex + 20, 1e-6));
      nowMs += 10;
      expect(
        clock.projectedEndAt(1000),
        closeTo(lastIndex + 20 + 10 * 0.996, 1e-6),
      );
    });

    test('clear() forgets the fit', () {
      clock.observe(20);
      clock.clear();
      expect(clock.projectedEndAt(1000), isNull);
    });
  });

  /// End-to-end (no hardware) test of the live data pipeline:
  ///   MockBlePlatform (wire format) -> BleLinkManager -> AdcPacketDecoder ->
  ///   DataHub.
  ///
  /// The mock emits packets on a periodic [Timer]; we drive that timer (and the
  /// mock's connect/discover/subscribe delays) deterministically with [fakeAsync]
  /// so no real time passes. This locks the mock to the real wire format: if it
  /// ever drifts from adc_protocol.dart again, the decoder will assert / misparse
  /// and these tests catch it.
  group('MockBlePlatform pipeline', () {
    // The mock device that advertises the ADC service (see _generateServices).
    const deviceId = '2';

    setUp(() {
      UniversalBle.setInstance(MockBlePlatform.instance);
      MockBlePlatform.instance.resetKnobs();
    });

    /// Builds the same object graph as main.dart, but with the mock platform
    /// installed. Returns the hub to inspect and a teardown that disconnects
    /// (cancelling the feed timer) and clears state so the singleton mock is
    /// reusable across tests.
    (DataHub, BleLinkManager, VoidCallback) wire({required FakeAsync async}) {
      UniversalBle.setInstance(MockBlePlatform.instance);
      final events = AppEvents();
      final hub = DataHub();
      final decoder = AdcPacketDecoder(hub);
      final link = BleLinkManager(
        events: events,
        onDeviceFlash: (flash) => hub.updateBoardCalibration(flash.board),
        onAdcData: decoder.onDataPacket,
        onSampleRate: (_) {},
      );

      return (
        hub,
        link,
        () {
          // Best-effort disconnect so the mock's notification/RSSI timers are
          // cancelled and the singleton is left idle for the next test.
          unawaited(link.disconnectSelectedDevice());
          async.elapse(const Duration(seconds: 4));
        },
      );
    }

    group('MockBlePlatform feed round-trip', () {
      test('connect -> decode -> DataHub with no gaps (dropEveryNPackets = 0)', () {
        fakeAsync((async) {
          MockBlePlatform.instance.dropEveryNPackets = 0;
          final (hub, link, teardown) = wire(async: async);

          unawaited(link.connectToDevice(deviceId));
          // connect(1s) + discoverServices(1s) + KVS flash read (instant in
          // the mock) before notifications begin; then ~2s of 20ms packets.
          async.elapse(const Duration(seconds: 4));

          expect(link.isStreaming, isTrue);
          expect(hub.totalSamples, greaterThan(0));
          // ~50 packets * 20 samples in the final second.
          expect(hub.totalSamples, greaterThanOrEqualTo(20 * 40));
          // No dropped packets at all.
          expect(hub.gaps.isEmpty, isTrue);

          // Spot-check decoded values against the synthetic waveform's frame 0:
          //   ch0 = sin(0)*4e6 = 0, ch2 = cos(0)*2.5e6 = 2500000,
          //   ch3 = (0 % 200 - 100) * 20000 = -2000000.
          expect(hub.rawAt(0, 0), 0);
          expect(hub.rawAt(2, 0), 2500000);
          expect(hub.rawAt(3, 0), -2000000);

          teardown();
          expect(link.isStreaming, isFalse);
        });
      });

      test('connect reads the factory calibration into the hub', () {
        fakeAsync((async) {
          final (hub, link, teardown) = wire(async: async);

          unawaited(link.connectToDevice(deviceId));
          async.elapse(const Duration(seconds: 4));

          expect(link.isStreaming, isTrue);
          final board = hub.boardCalibration! as ProvisionedBoardCalibration;
          expect(board.channels.every((c) => c.isCalibrated), isTrue);
          expect(
            (board.channels[0] as CalibratedChannelBoard).offsetCounts,
            closeTo(845.2, 1e-9),
          );

          teardown();
        });
      });

      test('an unprovisioned board (empty KVS) streams raw-only', () {
        fakeAsync((async) {
          MockBlePlatform.instance.seedKvs(kvsFromDoc(''));
          addTearDown(() => MockBlePlatform.instance.resetKnobs());
          final (hub, link, teardown) = wire(async: async);

          unawaited(link.connectToDevice(deviceId));
          async.elapse(const Duration(seconds: 4));

          // An EMPTY KVS is a working channel with no data, not a failure:
          // dev boards with no provisioning stay usable. The empty document
          // turns into the unprovisioned verdict (raw counts only).
          expect(link.isStreaming, isTrue);
          expect(hub.totalSamples, greaterThan(0));
          expect(hub.boardCalibration, isA<UnprovisionedBoardCalibration>());

          teardown();
        });
      });

      test('a partially provisioned board (constants, no calibration) streams '
          'mV/V on the nominal chain', () {
        fakeAsync((async) {
          MockBlePlatform.instance.seedKvs(
            kvsFromDoc(
              'adc_fsr=1.2,nominal\nexc=4.53,nominal\nafe_gain=101,nominal',
            ),
          );
          addTearDown(() => MockBlePlatform.instance.resetKnobs());
          final (hub, link, teardown) = wire(async: async);

          unawaited(link.connectToDevice(deviceId));
          async.elapse(const Duration(seconds: 4));

          // The board knows what it is — constants resolved, a provisioned
          // board — but was never factory-calibrated: every channel converts
          // through the nominal chain, so raw and mV/V work while force
          // units stay cell-gated.
          expect(link.isStreaming, isTrue);
          final board = hub.boardCalibration! as ProvisionedBoardCalibration;
          expect(board.isCalibrated, isFalse);
          expect(hub.currentValue(0, DisplayUnit.mVv), isNotNull);
          expect(hub.currentValue(0, DisplayUnit.kN), isNull);

          teardown();
        });
      });

      test('present-but-invalid Factory flash streams raw on an invalid board', () {
        fakeAsync((async) {
          // A corrupt board half: the app refuses to adopt it, but the device
          // still connects and streams raw counts with an invalid-board marker
          // (the banner names the reason) — never a soft-brick.
          for (final doc in [
            'adc_fsr=1.2,nominal\nexc=4.53,nominal', // afe_gain missing
            'adc_fsr=1.2,nominal\nexc=soon\nafe_gain=101', // bad value
            'adc_fsr=1.2\nexc=4.53\nafe_gain=101\nch0.r=1,2,3,4,5,6', // no cal.date
          ]) {
            MockBlePlatform.instance.seedKvs(kvsFromDoc(doc));
            final (hub, link, teardown) = wire(async: async);

            unawaited(link.connectToDevice(deviceId));
            async.elapse(const Duration(seconds: 4));

            expect(link.isStreaming, isTrue, reason: doc);
            expect(link.linkState, BtLinkState.streaming, reason: doc);
            expect(
              hub.boardCalibration,
              isA<InvalidBoardCalibration>(),
              reason: doc,
            );
            expect(hub.totalSamples, greaterThan(0), reason: doc);

            teardown();
          }
          addTearDown(() => MockBlePlatform.instance.resetKnobs());
        });
      });

      test('a degenerate slot reads as empty; the connection succeeds', () {
        fakeAsync((async) {
          // The app owns the slot keys, so an unparseable value is not
          // corruption to abort for: the slot reads as empty (force units
          // report unavailable), and a save reconciles the device.
          MockBlePlatform.instance.seedKvs(
            kvsFromDoc(
              'adc_fsr=1.2\nexc=4.53\nafe_gain=101\nlc0.cap=100\nlc0.sens=abc',
            ),
          );
          addTearDown(() => MockBlePlatform.instance.resetKnobs());
          final (hub, link, teardown) = wire(async: async);

          unawaited(link.connectToDevice(deviceId));
          async.elapse(const Duration(seconds: 4));

          expect(link.isStreaming, isTrue);
          expect(hub.boardCalibration, isA<ProvisionedBoardCalibration>());
          // ch0 has no cell: force units report unavailable, electrical ones
          // convert through the nominal chain.
          expect(hub.currentValue(0, DisplayUnit.mVv), isNotNull);
          expect(hub.currentValue(0, DisplayUnit.kN), isNull);

          teardown();
        });
      });

      test('unknown future metadata keys are ignored', () {
        fakeAsync((async) {
          MockBlePlatform.instance.seedKvs(
            kvsFromDoc('$demoBoardCalibrationDoc\ncharging=enabled\n'),
          );
          final (hub, link, teardown) = wire(async: async);

          unawaited(link.connectToDevice(deviceId));
          async.elapse(const Duration(seconds: 4));

          expect(link.isStreaming, isTrue);
          expect(hub.boardCalibration, isA<ProvisionedBoardCalibration>());

          teardown();
        });
      });

      test('a failing KVS channel fails the connection (no streaming, no '
          'board data)', () {
        fakeAsync((async) {
          MockBlePlatform.instance.failKvsCommands = true;
          addTearDown(() => MockBlePlatform.instance.resetKnobs());
          final (hub, link, teardown) = wire(async: async);

          unawaited(link.connectToDevice(deviceId));
          async.elapse(const Duration(seconds: 4));

          // A link without its KVS channel can't save rig slots or the device
          // name — it never advances to streaming (same verdict as an
          // unreadable ADC config), so the hub sees no samples at all.
          expect(link.isStreaming, isFalse);
          expect(hub.totalSamples, 0);
          expect(hub.boardCalibration, isNull);

          teardown();
        });
      });
    });
  });
}
