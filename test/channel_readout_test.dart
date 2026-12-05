import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';

import 'package:dynamite_app/models/channel_readout.dart';
import 'package:dynamite_app/models/device_profile.dart';
import 'package:dynamite_app/models/display_unit.dart';
import 'package:dynamite_app/models/graph_data_source.dart';
import 'package:dynamite_app/services/data_hub.dart';

DataHub _hubWith(Iterable<int> values) {
  final hub = DataHub()..setSampleRate(250);
  final frame = Int32List(kAdcChannelCount);
  for (final value in values) {
    frame.fillRange(0, kAdcChannelCount, value);
    hub.addSampleFrame(frame);
  }
  return hub;
}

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

  test('the live primary value averages its trailing 200 ms aperture', () {
    final hub = _hubWith([...List.filled(800, 75), ...List.filled(200, 300)]);

    expect(convertedMeanInWindow(hub, 0, DisplayUnit.raw, (950, 1000)), 300);
    expect(convertedMeanInWindow(hub, 0, DisplayUnit.raw, (0, 1000)), 120);
  });

  test('sigma measures changes between consecutive aperture means', () {
    final stationaryMeans = _hubWith([
      for (int i = 0; i < 1000; i++) i.isEven ? 100 : -100,
    ]);
    expect(livePrimarySigma(stationaryMeans, 0, DisplayUnit.raw, 50), 0);

    final alternatingMeans = _hubWith([
      for (int i = 0; i < 1000; i++) (i ~/ 50).isEven ? 100 : 200,
    ]);
    expect(
      livePrimarySigma(alternatingMeans, 0, DisplayUnit.raw, 50),
      closeTo(100 / math.sqrt(2), 1e-12),
    );
  });
}
