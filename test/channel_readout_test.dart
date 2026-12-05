import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';

import 'package:dynamite_app/models/board_calibration.dart';
import 'package:dynamite_app/models/channel_readout.dart';
import 'package:dynamite_app/models/device_profile.dart';
import 'package:dynamite_app/models/display_unit.dart';
import 'package:dynamite_app/models/graph_data_source.dart';
import 'package:dynamite_app/models/load_cell.dart';
import 'package:dynamite_app/services/data_hub.dart';

const _testNominals = ChannelNominals(
  adcFsrV: 1.2,
  afeGain: 101,
  pgaGain: 1,
  excitationV: 4.53,
);

DataHub _hubWith(Iterable<int> values) {
  final hub = DataHub();
  final frame = Int32List(kAdcChannelCount);
  for (final value in values) {
    frame.fillRange(0, kAdcChannelCount, value);
    hub.addSampleFrame(frame);
  }
  return hub;
}

DataHub _nominalHub({LoadCellProfile? cell}) {
  final hub = DataHub()
    ..updateBoardCalibration(
      ProvisionedBoardCalibration(
        nominals: BoardNominals(
          adcFsrV: _testNominals.adcFsrV,
          afeGain: _testNominals.afeGain,
          excitationV: _testNominals.excitationV,
          pgaGains: const [1, 1, 1, 1],
        ),
      ),
    );
  hub.updateLoadCells([cell, null, null, null]);
  return hub;
}

ReadoutSnapshot _readout(
  DataHub hub, {
  int start = 0,
  int end = 1000,
  bool live = false,
  DisplayUnit unit = DisplayUnit.raw,
  NoiseMetric noiseMetric = NoiseMetric.rms,
  bool includeDerivative = false,
  List<bool> activeChannels = const [true, false, false, false],
}) => computeReadout(
  hub,
  start: start,
  end: end,
  followingLiveEdge: live,
  unit: unit,
  activeChannels: activeChannels,
  noiseMetric: noiseMetric,
  includeDerivative: includeDerivative,
);

void main() {
  group('GraphSeriesQueries.windowedRawMean', () {
    test('unaligned raw means match brute force, with gaps and clamping', () {
      final values = <int>[
        ...List.filled(37, 17),
        ...List.filled(123, -113),
        ...List.filled(257, 701),
        ...List.filled(250, 321),
        ...List.filled(333, -49),
      ];
      expect(values, hasLength(1000));

      final hub = DataHub();
      final frame = Int32List(kAdcChannelCount);
      while (hub.totalSamples < values.length) {
        final i = hub.totalSamples;
        if (i == 500) {
          hub.addDroppedFrames(10);
          continue;
        }
        frame.fillRange(0, kAdcChannelCount, values[i]);
        hub.addSampleFrame(frame);
      }

      int bruteSum(int start, int end) => [
        for (var i = start; i < end; i++)
          if (!hub.gaps.contains(i)) values[i],
      ].reduce((a, b) => a + b);
      int bruteCount(int start, int end) => [
        for (var i = start; i < end; i++)
          if (!hub.gaps.contains(i)) i,
      ].length;

      // [123, 456) cuts into partial buckets on both sides and spans whole
      // buckets between them. It precedes the gap, exercising the bucket path.
      final unaligned = hub.windowedRawMean(0, 123, 456)!;
      expect(unaligned.raw, bruteSum(123, 456) / bruteCount(123, 456));
      expect(unaligned.mvV, isNull);

      final gapped = hub.windowedRawMean(0, 456, 600)!;
      expect(gapped.raw, bruteSum(456, 600) / bruteCount(456, 600));
      expect(hub.windowedRawMean(0, 500, 510), isNull);

      expect(hub.windowedRawMean(0, 321, 322)!.raw, values[321]);
      expect(
        hub.windowedRawMean(0, -1000, 123)!.raw,
        bruteSum(0, 123) / bruteCount(0, 123),
      );
    });
  });

  group('computeReadout', () {
    test(
      'live averages trailing 200 ms; parked averages its visible window',
      () {
        final hub = _hubWith([
          ...List.filled(800, 75),
          ...List.filled(200, 300),
        ]);

        final live = _readout(hub, live: true);
        expect(live.followingLiveEdge, isTrue);
        expect(live.primaryLabel, 'Live');
        expect(live.primaryFor(0), 300);
        expect(live.channels[0]!.peak, 300);

        final parked = _readout(hub);
        expect(parked.followingLiveEdge, isFalse);
        expect(parked.primaryLabel, 'Mean');
        expect(parked.primaryFor(0), 120);
        expect(parked.channels[0]!.peak, 300);
        expect(convertedMeanInWindow(hub, 0, .raw, (0, 1000)), 120);

        // The newest sample is outside this parked/replay range and cannot pull
        // its mean toward 300.
        expect(_readout(hub, end: 800).primaryFor(0), 75);
      },
    );

    test('a final-sample spike contributes once to the mean and peak', () {
      final hub = _hubWith([
        ...List.filled(800, 100),
        ...List.filled(199, 300),
        9000,
      ]);

      final live = _readout(hub, live: true);
      expect(live.primaryFor(0), 343.5);
      expect(live.channels[0]!.peak, 9000);

      expect(_readout(hub).primaryFor(0), 148.7);
    });

    test('sigma measures changes between consecutive aperture means', () {
      final stationaryMeans = _hubWith([
        for (var i = 0; i < 1000; i++) i.isEven ? 100 : -100,
      ])..setSampleRate(250);
      final quietReadout = _readout(stationaryMeans, live: true).channels[0]!;
      // Every 50-sample aperture averages to zero, so the displayed mean never
      // moves despite the nonzero 4-second RMS noise statistic.
      expect(quietReadout.primary, 0);
      expect(quietReadout.noise, 100);
      expect(quietReadout.primarySigma, 0);

      final alternatingMeans = _hubWith([
        for (var i = 0; i < 1000; i++) (i ~/ 50).isEven ? 100 : 200,
      ])..setSampleRate(250);
      final movingReadout = _readout(alternatingMeans, live: true).channels[0]!;
      // Adjacent 200 ms means step by 100 counts. Allan deviation divides
      // their differences by sqrt(2), rather than dividing the uncertainty of
      // another 20-block mean by the number of blocks.
      expect(movingReadout.primary, 200);
      expect(movingReadout.noise, 50);
      expect(movingReadout.primarySigma, closeTo(100 / math.sqrt(2), 1e-12));
    });

    test('live RMS and peak-to-peak use the same trailing noise window', () {
      final hub = _hubWith([
        ...List.filled(2000, 9000),
        for (var i = 0; i < 4000; i++) i.isEven ? 50 : -50,
      ]);

      final rms = _readout(hub, end: 6000, live: true).channels[0]!;
      final pkPk = _readout(
        hub,
        end: 6000,
        live: true,
        noiseMetric: .peakToPeak,
      ).channels[0]!;
      expect(rms.noise, 50);
      expect(pkPk.noise, 100);
      // The older excursion remains the visible graph peak but not live noise.
      expect(pkPk.peak, 9000);
    });

    test('all active channels share the noise axis rung', () {
      final hub = _nominalHub();
      final frame = Int32List(kAdcChannelCount);
      for (var i = 0; i < 1000; i++) {
        frame[0] = i.isEven ? 1000000 : -1000000;
        frame[1] = i.isEven ? 1000 : -1000;
        frame[2] = frame[1];
        frame[3] = frame[1];
        hub.addSampleFrame(frame);
      }

      final snapshot = _readout(
        hub,
        unit: .mV,
        activeChannels: const [true, true, true, true],
      );
      expect(
        snapshot.channels[0]!.noise,
        closeTo(1000000 / _testNominals.countsPerMvAtCellOutput, 1e-12),
      );
      expect(snapshot.noiseRung, (factor: 1.0, symbol: 'mV'));
      expect(snapshot.noiseLabel, 'RMS (mV)');
    });

    test('inverted load cell peaks at the greatest net display value', () {
      final hub = _nominalHub(
        cell: const LoadCellProfile(
          capacityKg: 200,
          sensitivityMvV: 2,
          inverted: true,
        ),
      );
      final frame = Int32List(kAdcChannelCount);
      for (var i = 0; i < 1000; i++) {
        frame.fillRange(0, kAdcChannelCount, i < 500 ? -1000 : -2000);
        hub.addSampleFrame(frame);
      }

      final readout = _readout(hub, unit: .kgf).channels[0]!;
      const kgfPerMvV = 200 / 2;
      expect(
        readout.primary,
        closeTo(1500 / _testNominals.countsPerMvV * kgfPerMvV, 1e-12),
      );
      expect(
        readout.peak,
        closeTo(2000 / _testNominals.countsPerMvV * kgfPerMvV, 1e-12),
      );
    });

    test('capacity uses rated cell output against the smaller ADC rail', () {
      const cell = LoadCellProfile(capacityKg: 200, sensitivityMvV: 20);
      final hub = _nominalHub(cell: cell);
      final converted = _readout(hub, end: 0, unit: .kgf).channels[0]!;
      final fraction = converted.capacityUse!;
      expect(fraction.isFinite, isTrue);
      expect(fraction, greaterThan(0));

      final conv = hub.converterFor(0);
      final gross = conv.grossMap(.kgf)!;
      final board = conv.calibration.board!;
      final rated = gross(board.rawFromMvV(cell.sensitivityMvV)).abs();
      final usableRail = math.min(
        gross(adcMaxValue.toDouble()).abs(),
        gross(adcMinValue.toDouble()).abs(),
      );
      expect(rated / usableRail, greaterThan(1));
      expect(fraction, rated / usableRail);
      final raw = _readout(hub, end: 0).channels[0]!;
      expect(raw.tareUse, 0);
      expect(raw.signalUse, 0);
      expect(raw.capacityUse, isNotNull);
    });

    test('reverse net load reduces gross ADC use after a fixture tare', () {
      const cell = LoadCellProfile(capacityKg: 200, sensitivityMvV: 2);
      final hub = _nominalHub(cell: cell);
      final board = hub.converterFor(0).calibration.board!;
      final tare = board.rawFromMvV(1.2); // Gross 120 kgf at the tare point.
      hub.setTareOffset(0, tare);
      final current = board.rawFromMvV(0.3).round(); // Net -90 kgf.
      final frame = Int32List(kAdcChannelCount);
      for (var i = 0; i < 1000; i++) {
        frame[0] = current;
        hub.addSampleFrame(frame);
      }

      final readout = _readout(hub, live: true, unit: .kgf).channels[0]!;
      final conv = hub.converterFor(0);
      final gross = conv.grossMap(.kgf)!;
      final rail = math.min(
        gross(adcMaxValue.toDouble()).abs(),
        gross(adcMinValue.toDouble()).abs(),
      );
      final tareUse = readout.tareUse!;
      final currentUse = tareUse + readout.signalUse!;
      expect(readout.primary, lessThan(0));
      expect(tareUse, closeTo(gross(tare) / rail, 1e-12));
      expect(readout.signalUse, lessThan(0));
      expect(currentUse, closeTo(gross(current.toDouble()) / rail, 1e-12));
      expect(currentUse, lessThan(tareUse));
    });

    test('gap-held spikes cannot enter peak or peak-to-peak', () {
      final hub = DataHub();
      final frame = Int32List(kAdcChannelCount);
      for (var i = 0; i < 120; i++) {
        if (i >= 50 && i < 90) {
          hub.addDroppedFrames(1);
        } else {
          frame.fillRange(0, kAdcChannelCount, i < 50 ? 999 : -50);
          hub.addSampleFrame(frame);
        }
      }
      final ext = hub.windowedRawExtremes(0, 50, 100)!;
      expect(ext, (-50.0, -50.0));
      final readout = _readout(
        hub,
        start: 50,
        end: 100,
        noiseMetric: .peakToPeak,
      ).channels[0]!;
      expect(readout.peak, -50);
      expect(readout.noise, 0);
      final empty = _readout(hub, start: 50, end: 90).channels[0]!;
      expect(empty.primary, isNull);
      expect(empty.peak, isNull);
      expect(empty.noise, isNull);
    });

    test('derivative is a tare-independent OLS slope and refuses gaps', () {
      final hub = DataHub();
      final frame = Int32List(kAdcChannelCount);
      for (var i = 0; i < 300; i++) {
        frame.fillRange(0, kAdcChannelCount, 50 + 3 * i);
        hub.addSampleFrame(frame);
      }
      final readout = _readout(
        hub,
        end: 300,
        includeDerivative: true,
      ).channels[0]!;
      expect(readout.derivative, closeTo(3000, 1e-9));
      hub.addDroppedFrames(10);
      expect(
        _readout(
          hub,
          end: 310,
          includeDerivative: true,
        ).channels[0]!.derivative,
        isNull,
      );
      expect(
        _readout(hub, end: 2, includeDerivative: true).hasDerivative,
        isTrue,
      );
    });
  });
}
