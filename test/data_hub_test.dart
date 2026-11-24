import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:dynamite_app/models/board_calibration.dart';
import 'package:dynamite_app/models/channel_limits.dart';
import 'package:dynamite_app/models/device_profile.dart';
import 'package:dynamite_app/models/display_unit.dart';
import 'package:dynamite_app/models/feed_health.dart';
import 'package:dynamite_app/models/gap_list.dart';
import 'package:dynamite_app/models/graph_data_source.dart';
import 'package:dynamite_app/models/hub_event.dart';
import 'package:dynamite_app/models/load_cell.dart';
import 'package:dynamite_app/services/data_hub.dart';
import 'package:dynamite_app/services/feed_health_tracker.dart';

import 'helpers/flash_docs.dart';

Int32List frameOf(int v) =>
    Int32List.fromList([for (int i = 0; i < kAdcChannelCount; i++) v]);

double? maxValue(
  DataHub hub,
  int channel,
  DisplayUnit unit, {
  required int start,
  required int end,
}) => hub.maxReading(channel, unit, start: start, end: end)?.value;

void main() {
  /// Unit tests for the hub's per-stream lifecycle (peaks, tare, reset). Uses
  /// [DisplayUnit.raw] throughout so forces equal tare-adjusted raw counts.
  group('DataHub', () {
    const int channels = kAdcChannelCount;

    /// Pro-like test chain, reproducing the app's former compiled constants.
    const testNominals = ChannelNominals(
      adcFsrV: 1.2,
      afeGain: 101,
      pgaGain: 1,
      excitationV: 4.53,
    );

    /// A provisioned board whose channels all convert through the nominal
    /// chain.
    BoardCalibration nominalBoard() => ProvisionedBoardCalibration(
      nominals: BoardNominals(
        adcFsrV: testNominals.adcFsrV,
        afeGain: testNominals.afeGain,
        excitationV: testNominals.excitationV,
        pgaGains: const [1, 1, 1, 1],
      ),
    );

    /// Nominal ladder values (test input; the model no longer substitutes
    /// them for missing hardware characterization).
    const nominalLadder = <double>[10000, 10, 10, 10, 10, 10000];

    /// The demo device's PGA readback (1x on all channels, matching cal.adc).
    const demoGains = <double>[1, 1, 1, 1];

    Int32List frameOf(int value) =>
        Int32List(channels)..fillRange(0, channels, value);

    void feed(DataHub hub, Int32List frame, int count) {
      for (int i = 0; i < count; i++) {
        hub.addSampleFrame(frame);
      }
    }

    double? convertedCurrent(DataHub hub, int channel, DisplayUnit unit) => hub
        .converterFor(channel)
        .net(unit, hub.rawAt(channel, hub.totalSamples - 1).toDouble());

    group('profiling test data', () {
      test(
        'injection appends samples without committing a recording batch',
        () {
          final hub = DataHub();
          final events = <HubEvent>[];
          var notified = 0;
          hub.addEventListener(events.add);
          hub.addListener(() => notified++);

          hub.injectTestData(4);

          expect(hub.totalSamples, 4);
          expect(hub.rawAt(0, 0), 50000);
          expect(hub.rawAt(1, 0), 60000);
          expect(hub.rawAt(2, 0), 25000);
          expect(hub.valueBucketsFor(0).samples, 4);
          expect(hub.diffBucketsFor(0).samples, 4);
          expect(events.whereType<HubBatchAppended>(), isEmpty);
          expect(hub.lastDataAt, isNull);
          expect(notified, 1);
        },
      );
    });

    group('maxima', () {
      test('an untouched hub has no peak', () {
        final hub = DataHub();
        for (int ch = 0; ch < channels; ch++) {
          expect(maxValue(hub, ch, DisplayUnit.raw, start: 0, end: 0), isNull);
        }
      });

      test('cleared events fire on clear() only, not on sample appends', () {
        final hub = DataHub();
        var cleared = 0;
        void listener(HubEvent event) {
          if (event is HubCleared) cleared++;
        }

        hub.addEventListener(listener);

        feed(hub, frameOf(7), 10);
        expect(cleared, 0);

        hub.clear();
        expect(cleared, 1);

        hub.removeEventListener(listener);
        hub.clear();
        expect(cleared, 1);
      });

      test('a never-positive channel reports its true (negative) peak', () {
        final hub = DataHub();
        final frame = Int32List(channels);
        // Least negative = -50 (the true max), most negative = -300.
        for (final v in [-100, -300, -50, -200]) {
          frame[0] = v;
          hub.addSampleFrame(frame);
        }
        expect(
          maxValue(hub, 0, DisplayUnit.raw, start: 0, end: hub.totalSamples),
          -50,
        );
      });

      test('peaks are tare-adjusted at read time', () {
        final hub = DataHub();
        feed(hub, frameOf(1000), 10);
        hub.requestTare();
        feed(hub, frameOf(1000), 1024); // completes the tare at 1000
        expect(
          maxValue(hub, 0, DisplayUnit.raw, start: 0, end: hub.totalSamples),
          0,
        );
      });

      test('an unavailable unit is null without folding the window', () {
        // The LiveStats row asks for a force unit on every channel, including
        // ones with no load cell. With no board at all nothing converts, so the
        // answer must be null and the window fold must never run: a spike in
        // the ring would otherwise be read for a value that gets discarded.
        final hub = DataHub();
        final frame = Int32List(channels);
        for (int i = 0; i < 10; i++) {
          frame[0] = i * 100;
          hub.addSampleFrame(frame);
        }
        for (final u in [
          DisplayUnit.kN,
          DisplayUnit.kgf,
          DisplayUnit.mVv,
          DisplayUnit.mV,
        ]) {
          expect(
            maxValue(hub, 0, u, start: 0, end: hub.totalSamples),
            isNull,
            reason: u.symbol,
          );
        }
        // Raw is always available and still folds.
        expect(
          maxValue(hub, 0, DisplayUnit.raw, start: 0, end: hub.totalSamples),
          900,
        );
      });
    });

    group('windowed maximum', () {
      test('only samples inside the window count', () {
        final hub = DataHub();
        final frame = Int32List(channels);
        // 300 samples of 100 with a 9000-count spike at index 50.
        for (int i = 0; i < 300; i++) {
          frame[0] = i == 50 ? 9000 : 100;
          hub.addSampleFrame(frame);
        }
        final total = hub.totalSamples;
        expect(maxValue(hub, 0, DisplayUnit.raw, start: 0, end: total), 9000);
        expect(maxValue(hub, 0, DisplayUnit.raw, start: 100, end: total), 100);
        // end is exclusive: the spike at 50 falls outside [0, 50).
        expect(maxValue(hub, 0, DisplayUnit.raw, start: 0, end: 50), 100);
        expect(maxValue(hub, 0, DisplayUnit.raw, start: 50, end: 51), 9000);
      });

      test('bucket-misaligned windows are exact', () {
        final hub = DataHub();
        final frame = Int32List(channels);
        // Bucket size is 100: maxima at 37 (bucket 0) and 237 (bucket 2).
        for (int i = 0; i < 500; i++) {
          frame[0] = switch (i) {
            37 => 7000,
            237 => 8000,
            _ => 10,
          };
          hub.addSampleFrame(frame);
        }
        // Head scan (38..100) + folded buckets: misses the 7000 at 37.
        expect(maxValue(hub, 0, DisplayUnit.raw, start: 38, end: 500), 8000);
        // Folded buckets + tail scan (200..237): misses the 8000 at 237.
        expect(maxValue(hub, 0, DisplayUnit.raw, start: 0, end: 237), 7000);
      });

      test('held values inside a gap count toward the window peak', () {
        final hub = DataHub();
        feed(hub, frameOf(100), 100);
        hub.addDroppedFrames(50); // samples 100..149 held at 100
        feed(hub, frameOf(50), 100);
        // Same rule as the envelope rendering: gaps hold real stored values.
        expect(maxValue(hub, 0, DisplayUnit.raw, start: 100, end: 150), 100);
        expect(maxValue(hub, 0, DisplayUnit.raw, start: 150, end: 250), 50);
      });

      test('windows past the live edge clamp to the retained data', () {
        final hub = DataHub();
        feed(hub, frameOf(42), 200);
        expect(
          maxValue(hub, 0, DisplayUnit.raw, start: 0, end: 200 + 5000),
          42,
        );
        // Entirely beyond the newest sample: no retained samples in view.
        expect(
          maxValue(hub, 0, DisplayUnit.raw, start: 5000, end: 9999),
          isNull,
        );
      });

      test('windows reaching into evicted samples clamp after a ring wrap', () {
        final hub = DataHub();
        feed(hub, frameOf(1000), 1000); // evicted by the wrap below
        feed(hub, frameOf(1000), DataHub.maxDataSz - 100);
        feed(hub, frameOf(2000), 100); // live edge: samples 600900..600999
        expect(hub.totalSamples, DataHub.maxDataSz + 1000);
        expect(hub.oldestSample, 1000);

        // [0, 2000) clamps to [1000, 2000) — all 1000s. Without the clamp the
        // fold would read aliased bucket slot 9 (bucket 6009: the 2000s).
        expect(maxValue(hub, 0, DisplayUnit.raw, start: 0, end: 2000), 1000);
        // The live edge and the whole retained range both see the 2000s.
        expect(
          maxValue(
            hub,
            0,
            DisplayUnit.raw,
            start: hub.totalSamples - 200,
            end: hub.totalSamples,
          ),
          2000,
        );
        expect(
          maxValue(hub, 0, DisplayUnit.raw, start: 0, end: hub.totalSamples),
          2000,
        );
      });

      test('a dropout longer than the ring injects the ring capacity and caps the '
          'timeline there', () {
        final hub = DataHub();
        feed(hub, frameOf(1000000), 1);
        final int dropStart = hub.totalSamples;

        // A reboot: a dropout twice the ring's length. Injection is capped at
        // the ring capacity, so the live timeline advances by that much only —
        // materializing the excess would be per-sample work for data nothing
        // can retain.
        const int drop = 2 * DataHub.maxDataSz;
        hub.addDroppedFrames(drop);

        expect(hub.totalSamples, dropStart + DataHub.maxDataSz);
        // The injected range is one gap; nothing past the cap moved.
        expect(hub.gaps.contains(dropStart), isTrue);
        expect(hub.gaps.contains(dropStart + DataHub.maxDataSz - 1), isTrue);
        expect(hub.gaps.contains(dropStart + DataHub.maxDataSz), isFalse);
        // The retained window is entirely held (gap) time at the held value.
        expect(hub.oldestSample, dropStart);
        expect(
          maxValue(
            hub,
            0,
            DisplayUnit.raw,
            start: hub.oldestSample,
            end: hub.totalSamples,
          ),
          1000000,
        );
        // Bucket bookkeeping kept pace with the timeline.
        expect(hub.valueBucketsFor(0).samples, hub.totalSamples);
        expect(hub.diffBucketsFor(0).samples, hub.totalSamples);
        expect(convertedCurrent(hub, 0, DisplayUnit.raw), 1000000);
      });

      test('an inverted cell selects its maximum at the minimum raw', () {
        final hub = DataHub()..updateBoardCalibration(nominalBoard());
        hub.updateLoadCells([
          const LoadCellProfile(
            capacityKg: 200,
            sensitivityMvV: 2,
            inverted: true,
          ),
          null,
          null,
          null,
        ]);
        feed(hub, frameOf(1000000), 5);
        feed(hub, frameOf(2000000), 5);
        final reading = hub.maxReading(
          0,
          DisplayUnit.kgf,
          start: 0,
          end: hub.totalSamples,
        );

        expect(
          reading!.value,
          hub.converterFor(0).net(DisplayUnit.kgf, 1000000),
        );
        expect(reading.status, LimitStatus.ok);
      });

      test('only the sample producing the maximum determines its status', () {
        final hub = DataHub();
        final frame = Int32List(channels)..[0] = 100;
        hub.addSampleFrame(frame);
        frame[0] = adcMinValue;
        hub.addSampleFrame(frame);

        // The negative rail cannot lower the maximum; +100 is exact and stays
        // uncolored. Peek at liveStatus separately for the rail warning.
        final reading = hub.maxReading(
          0,
          DisplayUnit.raw,
          start: 0,
          end: hub.totalSamples,
        );
        expect(reading!.value, 100);
        expect(reading.status, LimitStatus.ok);

        frame[0] = adcMaxValue;
        hub.addSampleFrame(frame);
        expect(
          hub
              .maxReading(0, DisplayUnit.raw, start: 0, end: hub.totalSamples)!
              .status,
          LimitStatus.clipped,
        );
      });
    });

    group('clear', () {
      test('resets every per-stream accumulation and notifies', () {
        final hub = DataHub();
        var notified = 0;
        hub.addListener(() => notified++);

        feed(hub, frameOf(1000), 50);
        hub.addDroppedFrames(20);
        hub.requestTare();
        feed(hub, frameOf(2000), 1024); // tare completes at 2000
        expect(hub.totalSamples, 50 + 20 + 1024);
        expect(hub.gaps.isEmpty, isFalse);

        hub.clear();
        expect(notified, greaterThan(0));
        expect(hub.totalSamples, 0);
        expect(hub.gaps.isEmpty, isTrue);
        expect(hub.taring, isFalse);
        expect(hub.tare[0], isNull);
        expect(maxValue(hub, 0, DisplayUnit.raw, start: 0, end: 0), isNull);
        expect(hub.valueBucketsFor(0).samples, 0);
        expect(hub.diffBucketsFor(0).samples, 0);

        // New data starts a fresh timeline; the old extremes are gone.
        feed(hub, frameOf(-500), 10);
        expect(hub.totalSamples, 10);
        expect(hub.rawAt(0, 0), -500);
        expect(
          maxValue(hub, 0, DisplayUnit.raw, start: 0, end: hub.totalSamples),
          -500,
        );
      });

      test('aborts an in-progress tare', () {
        final hub = DataHub();
        feed(hub, frameOf(100), 10);
        hub.requestTare();
        feed(hub, frameOf(100), 10);
        expect(hub.taring, isTrue);

        hub.clear();
        expect(hub.taring, isFalse);
        expect(hub.tare[0], isNull);
      });
    });

    group('Live mean blocks', () {
      test('200 ms blocks do not depend on graph bucket alignment', () {
        expect(() => DataHub().setSampleRate(0), throwsArgumentError);
        expect(() => DataHub().setSampleRate(4), throwsArgumentError);
        for (final hz in [250, 500, 1000, 2000, 64000]) {
          final hub = DataHub()..setSampleRate(hz);
          expect(hub.liveMeanBlockSamples, hz ~/ 5);
        }

        final hub = DataHub()..setSampleRate(250);
        final frame = Int32List(channels);
        for (int i = 0; i < 50; i++) {
          frame.fillRange(0, channels, i);
          hub.addSampleFrame(frame);
        }
        hub.commitBatch(0);
        expect(hub.liveBlocks![0].meanRaw, 24.5);
      });

      test('stats publish at block boundaries, not packets', () {
        final hub = DataHub();
        var publications = 0;
        hub.statsChanges.addListener(() => publications++);

        for (int packet = 0; packet < 10; packet++) {
          final start = hub.totalSamples;
          feed(hub, frameOf(20), 20);
          hub.commitBatch(start);
        }
        expect(publications, 1);
        expect(hub.liveBlocks![0].meanRaw, 20);

        final start = hub.totalSamples;
        feed(hub, frameOf(30), 20);
        hub.commitBatch(start);
        expect(publications, 1, reason: 'The next block is still partial');
      });

      test(
        'a multi-block burst publishes once and exposes only the newest',
        () {
          final hub = DataHub();
          var publications = 0;
          hub.statsChanges.addListener(() => publications++);
          final frame = Int32List(channels);
          for (int i = 0; i < 600; i++) {
            frame.fillRange(0, channels, i);
            hub.addSampleFrame(frame);
          }
          hub.commitBatch(0);

          expect(publications, 1);
          expect(hub.liveBlocks![0].meanRaw, 499.5);
        },
      );

      test('a later gapped block preserves the last valid burst block', () {
        var elapsed = Duration.zero;
        final hub = DataHub(now: () => elapsed);
        final frame = Int32List(channels);
        for (int i = 0; i < 400; i++) {
          frame.fillRange(0, channels, i);
          hub.addSampleFrame(frame);
        }
        elapsed = const Duration(milliseconds: 250);
        hub.addDroppedFrames(200);
        hub.commitBatch(0);

        expect(hub.liveBlocks![0].meanRaw, 299.5);
        expect(hub.liveStatsAge, elapsed);
      });

      test('64 ksps folds 12,800 samples into one publication', () {
        final hub = DataHub()..setSampleRate(64000);
        var publications = 0;
        hub.statsChanges.addListener(() => publications++);
        final frame = Int32List(channels);
        final count = hub.liveMeanBlockSamples;
        for (int i = 0; i < count; i++) {
          frame.fillRange(0, channels, i);
          hub.addSampleFrame(frame);
        }
        hub.commitBatch(0);

        expect(count, 12800);
        expect(publications, 1);
        expect(hub.liveBlocks![0].meanRaw, (count - 1) / 2);
      });

      test('partial and gapped blocks never become the published mean', () {
        var elapsed = Duration.zero;
        final hub = DataHub(now: () => elapsed);
        expect(hub.liveBlocks, isNull);
        feed(hub, frameOf(100), 190);
        hub.commitBatch(0);
        expect(hub.liveBlocks, isNull);

        feed(hub, frameOf(100), 10);
        hub.commitBatch(190);
        expect(hub.liveBlocks![0].meanRaw, 100);
        elapsed = const Duration(milliseconds: 200);
        hub.addDroppedFrames(100);
        feed(hub, frameOf(200), 100);
        hub.commitBatch(200);
        expect(hub.liveBlocks![0].meanRaw, 100);
        expect(hub.liveStatsAge, elapsed);

        hub.addDroppedFrames(DataHub.maxDataSz);
        expect(hub.liveBlocks![0].meanRaw, 100);
      });

      test('raw means are unchanged by board calibration replacement', () {
        final hub = DataHub()..updateBoardCalibration(nominalBoard());
        final frame = Int32List(channels);
        for (int i = 0; i < 200; i++) {
          frame.fillRange(0, channels, i);
          hub.addSampleFrame(frame);
        }

        expect(hub.liveBlocks![0].meanRaw, 99.5);
        hub.updateBoardCalibration(null);
        expect(hub.liveBlocks![0].meanRaw, 99.5);
      });

      test('an in-packet tare waits for the batch stats publication', () {
        final hub = DataHub();
        final publicationSizes = <int>[];
        hub.statsChanges.addListener(
          () => publicationSizes.add(hub.totalSamples),
        );
        hub.requestTare();
        final start = hub.totalSamples;
        feed(hub, frameOf(100), 1024);
        expect(publicationSizes, isEmpty);
        hub.commitBatch(start);
        expect(publicationSizes, [1024]);
      });

      test(
        'configuration and pause transitions invalidate stats explicitly',
        () {
          final hub = DataHub();
          var publications = 0;
          hub.statsChanges.addListener(() => publications++);
          hub.setTareOffset(0, 10);
          expect(publications, 1);
          hub.pause();
          expect(publications, 2);
          hub.resume();
          expect(publications, 3);
          hub.clear();
          expect(publications, 4);
        },
      );
    });

    group('lastDataAt', () {
      test('commitBatch stamps the wall clock; clear resets it', () {
        final hub = DataHub();
        expect(hub.lastDataAt, isNull);

        feed(hub, frameOf(100), 20);
        hub.commitBatch(0);
        final stamped = hub.lastDataAt;
        expect(stamped, isNotNull);
        expect(DateTime.now().difference(stamped!).isNegative, isFalse);
        expect(DateTime.now().difference(stamped).inSeconds, lessThan(2));

        hub.clear();
        expect(hub.lastDataAt, isNull);
      });
    });

    group('stats limits', () {
      test('any rail in the displayed block counts, even before publication', () {
        final hub = DataHub();
        final frame = Int32List(channels)
          ..[0] = adcMaxValue
          ..[1] = adcMinValue;
        feed(hub, frame, 1);
        hub.commitBatch(0);
        expect(hub.liveStatus(0), LimitStatus.ok); // No completed block yet.

        frame[0] = frame[1] = 7;
        feed(hub, frame, 199);
        hub.commitBatch(1);

        expect(hub.liveStatus(0), LimitStatus.clipped);
        expect(hub.liveStatus(1), LimitStatus.clipped);
        for (int ch = 2; ch < channels; ch++) {
          expect(hub.liveStatus(ch), LimitStatus.ok);
        }
        // The mean need not itself be at a rail: ONE clipped sample biases it.
        expect(
          hub.liveBlocks![0].meanRaw,
          closeTo(7 + (adcMaxValue - 7) / 200, 1e-6),
        );
        expect(hub.rawAt(0, hub.totalSamples - 1), 7);
      });

      test('a burst publishes the newest block and its statuses', () {
        final hub = DataHub();
        final frame = Int32List(channels)..[0] = adcMaxValue;
        feed(hub, frame, 200);
        frame[0] = 7;
        feed(hub, frame, 200);
        hub.commitBatch(0);
        // Coalescing collapses two blocks into one publication, so the clipped
        // block cannot be displayed: the last clean block is what gets shown.
        expect(hub.liveBlocks![0].meanRaw, 7);
        expect(hub.liveStatus(0), LimitStatus.ok);

        frame[0] = adcMaxValue;
        feed(hub, frame, 200);
        hub.commitBatch(400);
        expect(hub.liveStatus(0), LimitStatus.clipped);
      });

      test('a gapped block never replaces the held block or its limits', () {
        final hub = DataHub();
        feed(hub, frameOf(7), 200);
        hub.commitBatch(0);
        expect(hub.liveStatus(0), LimitStatus.ok);

        hub.addDroppedFrames(100);
        final frame = Int32List(channels)..[0] = adcMaxValue;
        hub.addSampleFrame(frame);
        frame[0] = 7;
        feed(hub, frame, 99);
        hub.commitBatch(200);

        // The real rail happened in a block the mean does NOT represent. The
        // held, gap-free first block remains the displayed reading, so its
        // clean status is the truthful one. Max still catches the spike.
        expect(hub.liveBlocks![0].meanRaw, 7);
        expect(hub.liveStatus(0), LimitStatus.ok);
      });

      test('held rail values in a gap do not set clipping', () {
        final hub = DataHub();
        feed(hub, frameOf(adcMaxValue), 200);
        hub.commitBatch(0);
        expect(hub.liveStatus(0), LimitStatus.clipped);

        hub.addDroppedFrames(200);
        feed(hub, frameOf(0), 200);
        hub.commitBatch(200);

        expect(hub.liveStatus(0), LimitStatus.ok);
      });

      test('pause, resume and tare setters preserve held warnings', () {
        final hub = DataHub();
        feed(hub, frameOf(adcMaxValue), 200);
        hub.commitBatch(0);
        expect(hub.liveStatus(0), LimitStatus.clipped);

        hub.pause();
        hub.resume();
        hub.resetTare();
        hub.setTareOffset(0, 100);

        expect(hub.liveStatus(0), LimitStatus.clipped);
      });

      test('gross rated capacity survives a large tare', () {
        final hub = DataHub()..updateBoardCalibration(nominalBoard());
        hub.updateLoadCells([
          const LoadCellProfile(capacityKg: 200, sensitivityMvV: 2),
          null,
          null,
          null,
        ]);
        final board = hub.calibrationFor(0).board!;
        final tareRaw = board.rawFromMvV(0.4 * 2);
        final overFsRaw = board.rawFromMvV(1.1 * 2).round();
        hub.setTareOffset(0, tareRaw);
        feed(hub, frameOf(overFsRaw), 200);
        hub.commitBatch(0);

        expect(hub.liveStatus(0), LimitStatus.overFullScale);
        final reading = hub.maxReading(
          0,
          DisplayUnit.kgf,
          start: 0,
          end: hub.totalSamples,
        )!;
        expect(reading.value, lessThan(200)); // Net is only 70% of capacity.
        expect(reading.status, LimitStatus.overFullScale);

        // The rail remains the stronger signal than merely being past FS.
        feed(hub, frameOf(adcMaxValue), 200);
        hub.commitBatch(200);
        expect(hub.liveStatus(0), LimitStatus.clipped);
      });
    });

    group('tare', () {
      test('does not freeze the stream timeline', () {
        final hub = DataHub();
        feed(hub, frameOf(100), 100);
        hub.requestTare();
        feed(hub, frameOf(500), 1024);

        // Every tare-window sample was buffered and counted.
        expect(hub.totalSamples, 100 + 1024);
        expect(hub.rawAt(0, 100), 500); // first tare sample is in the ring
        expect(hub.rawAt(0, 100 + 1023), 500);
        expect(hub.taring, isFalse);
        expect(hub.tare[0], 500);
        expect(convertedCurrent(hub, 0, DisplayUnit.raw), 0); // 500 - 500
      });

      test('recordings observe the samples appended during a tare', () {
        final hub = DataHub();
        final appended = <int>[];
        hub.addEventListener((event) {
          if (event is HubBatchAppended) appended.add(event.count);
        });

        // Mimic the decoder's per-packet pattern.
        void packet(int value, int frames) {
          final start = hub.totalSamples;
          feed(hub, frameOf(value), frames);
          hub.commitBatch(start);
        }

        packet(100, 20);
        hub.requestTare();
        packet(500, 1024);

        expect(appended, [20, 1024]);
        expect(hub.totalSamples, 20 + 1024);
      });

      test('drops during a tare advance time and record gaps but never pollute the average', () {
        final hub = DataHub();
        feed(hub, frameOf(1000), 100);
        hub.requestTare();
        hub.addDroppedFrames(20); // held at 1000, mid-tare
        feed(hub, frameOf(500), 1024); // the 1024 REAL tare samples

        expect(hub.taring, isFalse);
        // Only real frames fed the average: exactly 500, despite 20 held
        // 1000s inside the window.
        expect(hub.tare[0], 500);
        // The drop is ordinary timeline: gap range + held values + counted.
        expect(hub.totalSamples, 100 + 20 + 1024);
        expect(hub.gaps.contains(100), isTrue);
        expect(hub.gaps.contains(119), isTrue);
        expect(hub.gaps.contains(120), isFalse);
        expect(hub.rawAt(0, 110), 1000); // held value inside the gap
      });

      test('a re-tare holds the old offsets until the new average lands', () {
        final hub = DataHub();
        feed(hub, frameOf(1000), 1024);
        hub.requestTare();
        feed(hub, frameOf(1000), 1024);
        expect(hub.tare[0], 1000); // established

        // Re-tare at a new level: during the window the display must NOT
        // jump to absolute (offset-inclusive) readings — the old offsets
        // stay in effect until the new average lands.
        hub.requestTare();
        feed(hub, frameOf(1500), 100);
        expect(hub.taring, isTrue);
        expect(hub.tare[0], 1000);
        expect(convertedCurrent(hub, 0, DisplayUnit.raw), 500); // 1500 - 1000

        feed(hub, frameOf(1500), 1024 - 100);
        expect(hub.taring, isFalse);
        expect(hub.tare[0], 1500);
        expect(convertedCurrent(hub, 0, DisplayUnit.raw), 0);
      });

      test('the window is one second of the configured rate', () {
        final hub = DataHub()..setSampleRate(500);
        hub.requestTare();
        feed(hub, frameOf(500), 499);
        expect(hub.taring, isTrue);
        expect(hub.tare[0], isNull);
        feed(hub, frameOf(500), 1);
        expect(hub.taring, isFalse);
        expect(hub.tare[0], 500);
      });

      test('a channel-masked tare commits only that channel', () {
        final hub = DataHub();
        final frame = Int32List(channels)
          ..[0] = 1000
          ..[1] = 2000;
        hub.requestTare(channel: 1);
        feed(hub, frame, 1000);
        expect(hub.taring, isFalse);
        expect(hub.tare[0], isNull);
        expect(hub.tare[1], 2000);
        expect(convertedCurrent(hub, 0, DisplayUnit.raw), 1000);
        expect(convertedCurrent(hub, 1, DisplayUnit.raw), 0);
      });

      test('a new tare request replaces the one in flight', () {
        final hub = DataHub();
        hub.requestTare(channel: 0);
        feed(hub, frameOf(1000), 500);
        hub.requestTare(channel: 1);
        feed(hub, frameOf(2000), 1000);
        expect(hub.taring, isFalse);
        // The replaced request never committed; its partial average is gone.
        expect(hub.tare[0], isNull);
        expect(hub.tare[1], 2000);
      });

      test('resetTare clears per channel and cancels the tare in flight', () {
        final hub = DataHub();
        hub.requestTare(channel: 0);
        feed(hub, frameOf(1000), 1000);
        hub.requestTare(channel: 1);
        feed(hub, frameOf(2000), 1000);
        expect(hub.tare[0], 1000);
        expect(hub.tare[1], 2000);

        hub.requestTare();
        feed(hub, frameOf(42), 100);
        expect(hub.taring, isTrue);

        hub.resetTare(channel: 0);
        expect(hub.taring, isFalse); // in-flight tare canceled
        expect(hub.tare[0], isNull);
        expect(hub.tare[1], 2000); // untouched

        // The canceled window must not commit later.
        feed(hub, frameOf(42), 1000);
        expect(hub.tare[0], isNull);

        hub.resetTare();
        expect(hub.tare[1], isNull);
      });

      test('setTareOffset writes the offset absolutely and cancels the tare in flight', () {
        final hub = DataHub();
        hub.setTareOffset(1, 1234);
        expect(hub.tare[1], 1234);
        expect(hub.tare[0], isNull);

        // Absolute: replaces the offset regardless of the old value.
        hub.setTareOffset(1, -50);
        expect(hub.tare[1], -50);

        hub.requestTare(channel: 2);
        feed(hub, frameOf(1000), 500);
        expect(hub.taring, isTrue);
        hub.setTareOffset(1, 0);
        expect(hub.taring, isFalse); // canceled

        // The canceled window must not commit later.
        feed(hub, frameOf(1000), 1000);
        expect(hub.tare[2], isNull);
      });

      test(
        'every offset mutation bumps tareVersion; a bare request does not',
        () {
          final hub = DataHub(); // constructor's clear() is the baseline bump
          final v0 = hub.tareVersion;

          hub.requestTare();
          expect(hub.tareVersion, v0); // in-flight: no offset change yet
          feed(hub, frameOf(1000), 1000); // commit
          final v1 = hub.tareVersion;
          expect(v1, greaterThan(v0));

          hub.setTareOffset(0, 500);
          final v2 = hub.tareVersion;
          expect(v2, greaterThan(v1));

          hub.resetTare();
          final v3 = hub.tareVersion;
          expect(v3, greaterThan(v2));

          hub.clear();
          expect(hub.tareVersion, greaterThan(v3));
        },
      );

      test('tareOffset reports the amount zeroed out in the unit', () {
        final hub = DataHub()..updateBoardCalibration(nominalBoard());
        expect(hub.tareOffset(0, DisplayUnit.raw), 0);
        hub.requestTare();
        feed(hub, frameOf(1000), 1000);
        expect(hub.tareOffset(0, DisplayUnit.raw), 1000);
        expect(hub.tareOffset(0, DisplayUnit.mVv), isNotNull);
        expect(hub.tareOffset(0, DisplayUnit.kgf), isNull); // no cell assigned
      });
    });

    group('calibration', () {
      test('force units are unavailable until a load cell is assigned', () {
        final hub = DataHub()..updateBoardCalibration(nominalBoard());
        expect(hub.liveDerivative(0, DisplayUnit.kgf), isNull);
        feed(hub, frameOf(1000), 5);

        expect(convertedCurrent(hub, 0, DisplayUnit.kgf), isNull);
        feed(hub, frameOf(1000), 200);
        expect(
          maxValue(hub, 0, DisplayUnit.kgf, start: 0, end: hub.totalSamples),
          isNull,
        );
        expect(hub.liveDerivative(0, DisplayUnit.kgf), isNull);
        // Electrical units convert with board calibration alone.
        expect(convertedCurrent(hub, 0, DisplayUnit.mVv), isNotNull);
        expect(hub.liveDerivative(0, DisplayUnit.mVv), isNotNull);
      });

      test('no board constants at all: only raw converts', () {
        final hub = DataHub();
        feed(hub, frameOf(1000), 5);

        expect(hub.boardCalibration, isNull);
        expect(convertedCurrent(hub, 0, DisplayUnit.raw), isNotNull);
        expect(convertedCurrent(hub, 0, DisplayUnit.mVv), isNull);
        expect(convertedCurrent(hub, 0, DisplayUnit.mV), isNull);
        expect(convertedCurrent(hub, 0, DisplayUnit.kgf), isNull);
      });

      test(
        'assigning a load cell enables force units and bumps the version',
        () {
          final hub = DataHub()..updateBoardCalibration(nominalBoard());
          final v0 = hub.calibrationVersion;
          feed(hub, frameOf(1000), 5);

          hub.updateLoadCells([
            const LoadCellProfile(capacityKg: 200, sensitivityMvV: 2),
            null,
            null,
            null,
          ]);

          expect(hub.calibrationVersion, greaterThan(v0));
          // Nominal board: kgf = (raw - tare) / countsPerMvV * (200/2).
          expect(
            convertedCurrent(hub, 0, DisplayUnit.kgf),
            closeTo(1000 / testNominals.countsPerMvV * 100, 1e-12),
          );
          expect(
            convertedCurrent(hub, 1, DisplayUnit.kgf),
            isNull,
          ); // unassigned
        },
      );

      test(
        'board calibration replaces the nominal chain and bumps version',
        () {
          final hub = DataHub();
          final v0 = hub.calibrationVersion;
          // Every channel measures at half the nominal span (calibration is
          // board-uniform — a mixed calibrated/nominal board is invalid flash).
          final sp = ladderSetpointsMvV(nominalLadder);
          final board = ProvisionedBoardCalibration(
            nominals: BoardNominals(
              adcFsrV: testNominals.adcFsrV,
              afeGain: testNominals.afeGain,
              excitationV: testNominals.excitationV,
              pgaGains: const [1, 1, 1, 1],
            ),
            calGroup: CalGroup(
              date: '2026-01-01',
              namespace: .factory,
              channelData: [
                for (int i = 0; i < channels; ++i)
                  (
                    resistors: nominalLadder,
                    readings: [
                      for (final d in sp)
                        500 + 0.5 * testNominals.countsPerMvV * d,
                    ],
                  ),
              ],
            ),
          );

          hub.updateBoardCalibration(board);
          expect(hub.calibrationVersion, greaterThan(v0));

          feed(hub, frameOf(1000), 5);
          for (final ch in [0, 1]) {
            // With no tare set, the reading is gross: anchored at the map's own
            // zero setpoint (raw 500 here), NOT at zero counts.
            expect(
              convertedCurrent(hub, ch, DisplayUnit.mVv),
              closeTo(500 / (0.5 * testNominals.countsPerMvV), 1e-12),
            );
          }
        },
      );

      test('derivative compares half-block means at their center spacing', () {
        final frame = Int32List(channels);
        for (final hz in [1000, 30, 25, 5]) {
          final hub = DataHub()..setSampleRate(hz);
          expect(
            hub.liveDerivative(0, DisplayUnit.raw),
            isNull,
            reason: '$hz Hz has no completed block yet',
          );

          // Integrate a constant 100 raw-counts/s ramp for one full block.
          for (int i = 0; i < hub.liveMeanBlockSamples; i++) {
            frame.fillRange(0, channels, (100 * i / hz).round());
            hub.addSampleFrame(frame);
          }

          if (hub.liveMeanBlockSamples == 1) {
            expect(
              hub.liveDerivative(0, DisplayUnit.raw),
              isNull,
              reason: 'At 5 Hz the one-sample block has no halves',
            );
          } else {
            // At integer rates this is exactly 100; low rates have round-off
            // from the integer ADC staircase used by the fixture.
            expect(
              hub.liveDerivative(0, DisplayUnit.raw),
              closeTo(100, hz >= 100 ? 1e-9 : 10),
              reason: '$hz Hz: half means spaced 100 ms apart',
            );
          }
        }
      });

      test('the pause marker holds the preceding derivative', () {
        final hub = DataHub();
        final frame = Int32List(channels);
        for (int i = 0; i < 200; i++) {
          frame.fillRange(0, channels, i);
          hub.addSampleFrame(frame);
        }
        final beforePause = hub.liveDerivative(0, DisplayUnit.raw);
        expect(beforePause, closeTo(1000, 1e-9));

        hub.pause();

        expect(hub.liveDerivative(0, DisplayUnit.raw), beforePause);
      });

      test('a gapped block never replaces the preceding rate', () {
        final hub = DataHub();
        final frame = Int32List(channels);
        for (int i = 0; i < 200; i++) {
          frame.fillRange(0, channels, i);
          hub.addSampleFrame(frame);
        }
        final beforeGap = hub.liveDerivative(0, DisplayUnit.raw);

        hub.addDroppedFrames(DataHub.maxDataSz);
        hub.commitBatch(200);

        expect(hub.liveDerivative(0, DisplayUnit.raw), beforeGap);

        hub.clear();
        expect(hub.liveDerivative(0, DisplayUnit.raw), isNull);
      });

      test('empty flash replaces a nominals-only board', () {
        final hub = DataHub()..updateBoardCalibration(nominalBoard());
        feed(hub, frameOf(1000), 5);
        expect(convertedCurrent(hub, 0, DisplayUnit.mVv), isNotNull);
        final v1 = hub.calibrationVersion;

        hub.updateBoardCalibration(const UnprovisionedBoardCalibration());
        expect(hub.calibrationVersion, greaterThan(v1));
        expect(hub.boardCalibration, isA<UnprovisionedBoardCalibration>());
        expect(hub.calibrationFor(0).board, isNull);
        expect(convertedCurrent(hub, 0, DisplayUnit.mVv), isNull);
      });

      test('clearing the board calibration degrades to raw counts', () {
        final hub = DataHub()..updateBoardCalibration(nominalBoard());
        feed(hub, frameOf(1000), 5);
        expect(convertedCurrent(hub, 0, DisplayUnit.mVv), isNotNull);
        final v1 = hub.calibrationVersion;

        hub.updateBoardCalibration(null);
        expect(hub.calibrationVersion, greaterThan(v1));
        expect(hub.boardCalibration, isNull);
        expect(hub.calibrationFor(0).board, isNull);
        expect(convertedCurrent(hub, 0, DisplayUnit.mVv), isNull);

        // A repeat clear is a no-op: no spurious cache invalidation.
        final v2 = hub.calibrationVersion;
        hub.updateBoardCalibration(null);
        expect(hub.calibrationVersion, v2);
      });

      test('link-drop calibration clear disarms old mV/V bucket sums', () {
        final hub = DataHub()..updateBoardCalibration(nominalBoard());
        feed(hub, frameOf(1000), DataHub.bucketSize);
        expect(hub.valueBucketsFor(0).sumMvV, isNotNull);

        hub.updateBoardCalibration(null);
        hub.updateBoardCalibration(
          boardFromDoc(demoBoardCalibrationDoc, pgaGains: demoGains),
        );

        expect(hub.valueBucketsFor(0).sumMvV, isNull);
      });

      test('unit conversion reflects nominal conversion and the rig', () {
        final hub = DataHub();
        const cell = LoadCellProfile(capacityKg: 200, sensitivityMvV: 2);
        expect(hub.hasBoardNominals, isFalse);
        expect(hub.hasAnyLoadCell, isFalse);
        expect(hub.converterFor(0).netMap(DisplayUnit.mVv), isNull);
        expect(hub.converterFor(0).netMap(DisplayUnit.raw), isNotNull);
        // Untared does not make an unconvertible unit display +0.000.
        expect(hub.converterFor(0).tareOffset(DisplayUnit.mVv), isNull);

        hub.updateBoardCalibration(nominalBoard());
        expect(hub.hasBoardNominals, isTrue);
        expect(hub.converterFor(0).netMap(DisplayUnit.mVv), isNotNull);
        expect(hub.converterFor(0).tareOffset(DisplayUnit.mVv), 0);
        expect(hub.converterFor(0).netMap(DisplayUnit.kgf), isNull);
        expect(hub.converterFor(0).tareOffset(DisplayUnit.kgf), isNull);

        hub.updateLoadCells([cell, null, null, null]);
        expect(hub.hasAnyLoadCell, isTrue);
        expect(hub.converterFor(0).netMap(DisplayUnit.kgf), isNotNull);
        expect(hub.converterFor(0).tareOffset(DisplayUnit.kgf), 0);
        expect(hub.converterFor(1).netMap(DisplayUnit.kgf), isNull);
      });

      test('content-equal board calibration does not bump the version', () {
        final hub = DataHub();
        hub.updateBoardCalibration(
          boardFromDoc(demoBoardCalibrationDoc, pgaGains: demoGains),
        );
        final v1 = hub.calibrationVersion;

        // A reconnect re-reading the identical document (new instances, same
        // content) must not invalidate the graph caches.
        hub.updateBoardCalibration(
          boardFromDoc(demoBoardCalibrationDoc, pgaGains: demoGains),
        );
        expect(hub.calibrationVersion, v1);

        // A genuinely changed document bumps the version again.
        hub.updateBoardCalibration(
          boardFromDoc(
            demoBoardCalibrationDoc.replaceFirst(
              'ch0.raw=6386310.2',
              'ch0.raw=6386310.3',
            ),
            pgaGains: demoGains,
          ),
        );
        expect(hub.calibrationVersion, greaterThan(v1));
      });

      test('content-equal invalid boards do not bump the version', () {
        final hub = DataHub()
          ..updateBoardCalibration(const InvalidBoardCalibration('bad exc'));
        final v1 = hub.calibrationVersion;

        // Same reason, new instance: no cache invalidation.
        hub.updateBoardCalibration(const InvalidBoardCalibration('bad exc'));
        expect(hub.calibrationVersion, v1);

        // A different reason bumps it.
        hub.updateBoardCalibration(
          const InvalidBoardCalibration('bad adc_fsr'),
        );
        expect(hub.calibrationVersion, greaterThan(v1));

        // So does a different variant with the same raw-only behavior.
        final v2 = hub.calibrationVersion;
        hub.updateBoardCalibration(const UnprovisionedBoardCalibration());
        expect(hub.calibrationVersion, greaterThan(v2));
      });

      test('content-equal load cell updates do not bump the version', () {
        final hub = DataHub();
        const cell = LoadCellProfile(capacityKg: 200, sensitivityMvV: 2);
        hub.updateLoadCells([cell, null, null, null]);
        final v1 = hub.calibrationVersion;

        // Same content, new instances: an unrelated notify must not invalidate
        // the graph caches.
        hub.updateLoadCells([
          // NOT const: const canonicalization would alias [cell], skipping the
          // == path this guards.
          // ignore: prefer_const_constructors
          LoadCellProfile(capacityKg: 200, sensitivityMvV: 2),
          null,
          null,
          null,
        ]);
        expect(hub.calibrationVersion, v1);

        // A changed profile (new instance) bumps the version.
        hub.updateLoadCells([
          const LoadCellProfile(capacityKg: 200, sensitivityMvV: 2.02),
          null,
          null,
          null,
        ]);
        expect(hub.calibrationVersion, greaterThan(v1));
      });
    });

    group('snapshotRange', () {
      test('rejects spans outside the retained ring', () {
        final hub = DataHub()..notePacketCounter(0);
        feed(hub, frameOf(1), DataHub.maxDataSz + 10);
        expect(hub.oldestSample, 10);

        // Evicted head, beyond tail, and negative count all throw RangeError.
        expect(() => hub.snapshotRange(9, 5), throwsRangeError);
        expect(
          () => hub.snapshotRange(10, DataHub.maxDataSz + 1),
          throwsRangeError,
        );
        expect(() => hub.snapshotRange(10, -1), throwsRangeError);

        // The exact retained span succeeds.
        expect(
          hub.snapshotRange(10, DataHub.maxDataSz).sampleCount,
          DataHub.maxDataSz,
        );
      });
    });
  });

  group('GapList', () {
    group('GapList', () {
      test('empty list contains nothing', () {
        final g = GapList();
        expect(g.isEmpty, isTrue);
        expect(g.contains(0), isFalse);
        expect(g.contains(-1), isFalse);
        expect(g.rangesIn(0, 100), isEmpty);
      });

      test('contains honors half-open bounds', () {
        final g = GapList()..append(10, 20);
        expect(g.contains(9), isFalse);
        expect(g.contains(10), isTrue);
        expect(g.contains(19), isTrue);
        expect(g.contains(20), isFalse);
      });

      test('contains with multiple ranges (binary search)', () {
        final g = GapList()
          ..append(10, 20)
          ..append(30, 40)
          ..append(50, 60);
        for (final i in [10, 15, 19, 30, 39, 50, 59]) {
          expect(g.contains(i), isTrue, reason: '$i should be in a gap');
        }
        for (final i in [0, 9, 20, 25, 29, 40, 45, 49, 60, 100]) {
          expect(g.contains(i), isFalse, reason: '$i should not be in a gap');
        }
      });

      test('append merges with the trailing range', () {
        final g = GapList()
          ..append(10, 20)
          ..append(20, 30) // adjacent: merge
          ..append(40, 50); // disjoint: new range
        expect(g.rangesIn(0, 100).toList(), [(10, 30), (40, 50)]);
      });

      test('append ignores empty ranges', () {
        final g = GapList()..append(10, 10);
        expect(g.isEmpty, isTrue);
      });

      test('append throws a StateError below the live edge', () {
        // The precondition is release-real (a StateError, not an assert): a
        // violated sorted/disjoint invariant would let contains() binary
        // search silently hide gap samples. A normal expect works in every
        // build mode.
        final g = GapList()..append(10, 11);
        // Reversed and overlapping appends both throw...
        expect(() => g.append(5, 6), throwsStateError);
        expect(
          () => g.append(9, 12),
          throwsA(
            isA<StateError>().having(
              (e) => e.message,
              'message',
              startsWith('append must be at the live edge'),
            ),
          ),
        );
        // ...the list is left untouched...
        expect(g.rangesIn(0, 100).toList(), [(10, 11)]);
        // ...and appends at or after the trailing bound still work (the
        // equality case is the merge rule).
        g
          ..append(11, 12)
          ..append(20, 21);
        expect(g.rangesIn(0, 100).toList(), [(10, 12), (20, 21)]);
      });

      test('rangesIn clamps overlapping ranges', () {
        final g = GapList()
          ..append(10, 20)
          ..append(30, 40);
        expect(g.rangesIn(15, 35).toList(), [(15, 20), (30, 35)]);
        expect(g.rangesIn(20, 30).toList(), isEmpty);
        expect(g.rangesIn(0, 5).toList(), isEmpty);
        expect(g.rangesIn(40, 100).toList(), isEmpty);
      });

      test('pruneBefore drops and clamps ranges', () {
        final g = GapList()
          ..append(10, 20)
          ..append(30, 40)
          ..append(50, 60);
        g.pruneBefore(35); // drops [10,20), clamps [30,40) to [35,40)
        expect(g.rangesIn(0, 100).toList(), [(35, 40), (50, 60)]);
        g.pruneBefore(0); // no-op
        expect(g.rangesIn(0, 100).toList(), [(35, 40), (50, 60)]);
        g.pruneBefore(100); // drops everything
        expect(g.isEmpty, isTrue);
      });

      test('append still works after pruneBefore', () {
        final g = GapList()..append(10, 20);
        g.pruneBefore(100);
        g.append(150, 160);
        expect(g.rangesIn(0, 200).toList(), [(150, 160)]);
      });
    });
  });

  /// The decoder gate honoring [DataHub.paused] lives in adc_protocol_test.dart.
  group('monitoring pause', () {
    late DataHub hub;

    setUp(() => hub = DataHub());

    test('pause/resume flip the flag and notify after all state changes', () {
      hub.addSampleFrame(frameOf(1));
      var notifies = 0;
      hub.addListener(() {
        notifies++;
        expect(hub.paused, notifies == 1);
        if (hub.paused) expect(hub.totalSamples, 2);
      });

      hub.pause();
      expect(hub.paused, isTrue);
      expect(hub.totalSamples, 2);
      hub.resume();
      expect(hub.paused, isFalse);
      expect(notifies, 2);
    });

    test('pause marks the freeze point with a one-sample held gap', () {
      hub.addSampleFrame(frameOf(123));
      hub.commitBatch(0);
      final frozen = hub.totalSamples;

      hub.pause();

      expect(hub.totalSamples, frozen + 1);
      expect(hub.gaps.contains(frozen), isTrue);
      // The marker holds the last real value and breaks the graph polyline.
      expect(hub.rawAt(0, frozen), 123);
      expect(hub.gaps.contains(hub.totalSamples - 1), isTrue);
    });

    test('pause with no data injects no marker', () {
      hub.pause();
      expect(hub.totalSamples, 0);
      expect(hub.paused, isTrue);
    });

    test('repeat calls of the same transition are inert', () {
      hub.addSampleFrame(frameOf(1));
      var notifies = 0;
      hub.addListener(() => notifies++);

      hub.pause();
      hub.pause();
      expect(hub.totalSamples, 2); // one marker only
      hub.resume();
      hub.resume();
      expect(notifies, 2);
    });

    test('a hub clear (new stream) ends the pause: nothing left to freeze', () {
      hub.addSampleFrame(frameOf(1));
      hub.pause();

      hub.clear();

      expect(hub.paused, isFalse);
    });
  });

  /// [deriveFeedHealth] is the UI's source of truth for "is data actually
  /// flowing" — a pure function of stream measurements, so this pins every
  /// branch of the classification matrix.
  group('deriveFeedHealth', () {
    final t0 = DateTime(2026, 8, 13, 12, 0, 0);
    const window = Duration(seconds: 2);

    int totalSamples = 0;
    DateTime? lastDataAt;
    DateTime? lastMalformedPacketAt;
    DateTime? streamStartedAt;

    setUp(() {
      totalSamples = 0;
      lastDataAt = null;
      lastMalformedPacketAt = null;
      streamStartedAt = null;
    });

    FeedHealth? derive({required bool streaming, bool paused = false}) =>
        deriveFeedHealth(
          streaming: streaming,
          totalSamples: totalSamples,
          lastDataAt: lastDataAt,
          lastMalformedPacketAt: lastMalformedPacketAt,
          streamStartedAt: streamStartedAt,
          now: t0,
          staleAfter: window,
          paused: paused,
        );

    group('decision table (all 2^4 freshness combinations)', () {
      // Priority order in [deriveFeedHealth]: fresh lastData beats everything;
      // then "ever flowed" (totalSamples > 0); then fresh malformed; finally
      // the stream-start grace. Each row stores only the two-variable tail of
      // the expansion.
      //
      // (freshLastData, totalSamples > 0, freshMalformed, freshStreamStart)
      const table = [
        // fresh lastData: malformed recency is the whole decision.
        (true, true, true, true, FeedHealth.degraded),
        (true, true, true, false, FeedHealth.degraded),
        (true, true, false, true, FeedHealth.flowing),
        (true, true, false, false, FeedHealth.flowing),
        // Fresh lastData is possible with totalSamples == 0 too (the stamp
        // outlives a counter reset in no configuration today, but the order
        // stands regardless).
        (true, false, true, true, FeedHealth.degraded),
        (true, false, true, false, FeedHealth.degraded),
        (true, false, false, true, FeedHealth.flowing),
        (true, false, false, false, FeedHealth.flowing),
        // Stale lastData, but the stream flowed before: stopped, whatever the
        // other stamps say.
        (false, true, true, true, FeedHealth.stopped),
        (false, true, true, false, FeedHealth.stopped),
        (false, true, false, true, FeedHealth.stopped),
        (false, true, false, false, FeedHealth.stopped),
        // Never flowed: malformed now => blocked; else start grace => starting.
        (false, false, true, true, FeedHealth.blocked),
        (false, false, true, false, FeedHealth.blocked),
        (false, false, false, true, FeedHealth.starting),
        (false, false, false, false, FeedHealth.silent),
      ];

      test('streaming: the classified row matches the table', () {
        for (final (freshLast, hasSamples, freshMalformed, freshStart, expected)
            in table) {
          totalSamples = hasSamples ? 1 : 0;
          lastDataAt = freshLast
              ? t0 // age 0: unambiguously fresh (boundary pinned below)
              : t0.subtract(window * 2);
          lastMalformedPacketAt = freshMalformed ? t0 : t0.subtract(window * 2);
          streamStartedAt = freshStart ? t0 : t0.subtract(window * 2);
          expect(
            derive(streaming: true),
            expected,
            reason:
                'freshLast=$freshLast total>0=$hasSamples '
                'freshMalformed=$freshMalformed freshStart=$freshStart',
          );
        }
      });

      test('not streaming or paused: every row is null', () {
        for (final (freshLast, hasSamples, freshMalformed, freshStart, _)
            in table) {
          totalSamples = hasSamples ? 1 : 0;
          lastDataAt = freshLast ? t0 : t0.subtract(window * 2);
          lastMalformedPacketAt = freshMalformed ? t0 : t0.subtract(window * 2);
          streamStartedAt = freshStart ? t0 : t0.subtract(window * 2);
          expect(derive(streaming: false), isNull);
          expect(derive(streaming: true, paused: true), isNull);
        }
      });

      test('staleAfter boundary is strict (<, not <=) for every stamp', () {
        // Exactly staleAfter old counts as STALE; one microsecond less is FRESH.
        // lastData drives flowing -> stopped.
        totalSamples = 100;
        lastDataAt = t0.subtract(window);
        expect(derive(streaming: true), FeedHealth.stopped);
        lastDataAt = t0.subtract(window - const Duration(microseconds: 1));
        expect(derive(streaming: true), FeedHealth.flowing);

        // lastMalformedPacket drives degraded -> flowing (lastData fresh)...
        lastDataAt = t0;
        lastMalformedPacketAt = t0.subtract(window);
        expect(derive(streaming: true), FeedHealth.flowing);
        lastMalformedPacketAt = t0.subtract(
          window - const Duration(microseconds: 1),
        );
        expect(derive(streaming: true), FeedHealth.degraded);

        // ...and blocked -> silent (never flowed, no malformed)...
        totalSamples = 0;
        lastDataAt = null;
        streamStartedAt = null;
        lastMalformedPacketAt = t0.subtract(window);
        expect(derive(streaming: true), FeedHealth.silent);
        lastMalformedPacketAt = t0.subtract(
          window - const Duration(microseconds: 1),
        );
        expect(derive(streaming: true), FeedHealth.blocked);

        // ...and streamStartedAt drives starting -> silent.
        lastMalformedPacketAt = null;
        streamStartedAt = t0.subtract(window);
        expect(derive(streaming: true), FeedHealth.silent);
        streamStartedAt = t0.subtract(window - const Duration(microseconds: 1));
        expect(derive(streaming: true), FeedHealth.starting);
      });
    });
  });

  /// The tracker and `StreamResetCoordinator` both react to the same
  /// streaming edge, and listener order decides which runs first. When the
  /// tracker classifies first, it reads the PREVIOUS stream's stamps and can
  /// land on a "No data from device"/"Stream stopped" verdict — [HubCleared]
  /// must re-derive in the same synchronous dispatch, before any frame shows
  /// the stale label for a tick.
  group('FeedHealthTracker', () {
    late DataHub hub;
    late ValueNotifier<bool> streaming;
    late FeedHealthTracker tracker;

    setUp(() {
      hub = DataHub();
      streaming = ValueNotifier(false);
      tracker = FeedHealthTracker(
        source: hub,
        streamingChanges: streaming,
        streamingNow: () => streaming.value,
      );
    });

    tearDown(() => tracker.dispose());

    test('a hub reset while streaming re-derives the verdict at once', () {
      // The previous stream's residue, as the hub would hold on connect.
      hub.totalSamples = 0;
      hub.streamStartedAt = DateTime.now().subtract(
        const Duration(seconds: 30),
      );

      streaming.value = true; // tracker classified before the reset
      expect(tracker.health.value, FeedHealth.silent);

      hub.clear(); // the reset coordinator's counterpart
      expect(tracker.health.value, FeedHealth.starting);
    });

    test('a hub reset while not streaming does not un-null the health', () {
      hub.clear();
      expect(tracker.health.value, isNull);
    });

    test('a clear while paused re-derives with unpaused state', () {
      streaming.value = true;
      hub.pause();
      expect(tracker.health.value, isNull);

      hub.clear();

      expect(tracker.health.value, FeedHealth.starting);
    });

    test('a monitoring pause nulls the health at once; the first resumed '
        'batch reclassifies', () {
      streaming.value = true;
      expect(tracker.health.value, FeedHealth.starting);

      hub.pause(); // the pause edge classifies in the same dispatch
      expect(tracker.health.value, isNull);

      hub.resume();
      // Resume is deliberately not an eager tick: lastDataAt sat stale through
      // the pause, so classifying now would flash "Stream stopped". The first
      // resumed batch re-classifies well ahead of the 1 Hz ticker.
      expect(tracker.health.value, isNull);
      hub.addSampleFrame(Int32List(kAdcChannelCount));
      hub.commitBatch(0);
      expect(tracker.health.value, FeedHealth.flowing);
    });
  });

  /// Tests for `SampleStorageQueries.windowedStdDev`: window clamping, gap
  /// exclusion, and the empty-window null.
  group('windowedStdDev', () {
    DataHub hubWith(List<int> values) {
      final hub = DataHub();
      final frame = Int32List(kAdcChannelCount);
      for (final v in values) {
        frame.fillRange(0, kAdcChannelCount, v);
        hub.addSampleFrame(frame);
      }
      return hub;
    }

    test('no samples yields null', () {
      expect(DataHub().windowedStdDev(0, 0, 100), isNull);
    });

    test('constant series has zero sigma', () {
      final hub = hubWith(List.filled(100, 5000));
      expect(hub.windowedStdDev(0, 0, 100), closeTo(0, 1e-9));
    });

    test('alternating series yields its amplitude as sigma', () {
      final hub = hubWith([
        for (int i = 0; i < 1000; i++) i.isEven ? 100 : -100,
      ]);
      expect(hub.windowedStdDev(0, 0, 1000), closeTo(100, 1e-9));
    });

    test('a start before the oldest retained sample clamps', () {
      final hub = hubWith(List.filled(10, 7000));
      expect(hub.windowedStdDev(0, -10000, 10), closeTo(0, 1e-9));
    });

    test('gap samples contribute neither value nor count', () {
      final hub = hubWith([0, 0]);
      hub.addDroppedFrames(2); // two held samples of the pre-gap 0
      final frame = Int32List(kAdcChannelCount)
        ..fillRange(0, kAdcChannelCount, 1000);
      hub.addSampleFrame(frame);
      hub.addSampleFrame(frame);
      // Real samples are {0, 0, 1000, 1000}; including the held zeros would
      // yield ~471, not 500.
      expect(hub.windowedStdDev(0, 0, hub.totalSamples), closeTo(500, 1e-6));
    });

    test('an all-gap window yields null', () {
      final hub = hubWith([0]);
      hub.addDroppedFrames(4);
      expect(hub.windowedStdDev(0, 1, hub.totalSamples), isNull);
    });

    test('stays exact at a 24-bit offset, where the unshifted formula '
        'collapses', () {
      // ~8.3e6 counts (near the positive rail) with one-count noise: the
      // textbook E[x^2]-E[x]^2 cancels to ~0 here, so a sigma near 1 pins the
      // shifted accumulation. The sequence is a fixed pseudo-random walk, not
      // a 1-count alternation, so it also exercises an unknown true mean.
      const offset = 8300000;
      final rng = math.Random(7);
      final values = [
        for (int i = 0; i < 4000; i++) offset + rng.nextInt(3) - 1,
      ];
      final hub = hubWith(values);
      final sigma = hub.windowedStdDev(0, 0, values.length)!;
      // Population sigma of the sample, computed independently in double.
      final mean = values.reduce((a, b) => a + b) / values.length;
      final variance =
          values.map((v) => (v - mean) * (v - mean)).reduce((a, b) => a + b) /
          values.length;
      expect(sigma, closeTo(math.sqrt(variance), 1e-6));
      // The bug's signature: the old formula reads far below 1 count here.
      expect(sigma, greaterThan(0.5));
    });
  });
}
