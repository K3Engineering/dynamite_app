import 'dart:math' as math;

import 'display_unit.dart';
import 'graph_data_source.dart';

const Duration kLiveMeanWindow = Duration(milliseconds: 200);
const Duration _kLiveNoiseWindow = Duration(seconds: 4);

/// Net mean for a nonempty graph window. Full-bucket mV/V sums preserve the
/// calibrated nonlinear mean; Raw uses its exact raw count sum.
double? convertedMeanInWindow(
  GraphDataSource data,
  int ch,
  DisplayUnit unit,
  (int, int) window,
) {
  if (window.$1 >= window.$2) return null;
  final mean = data.windowedRawMean(ch, window.$1, window.$2);
  if (mean == null) return null;
  final converter = data.converterFor(ch);
  if (unit == DisplayUnit.raw) return mean.raw - (converter.tare ?? 0);
  final exact = converter.netMeanMvVMap(unit);
  final meanMvV = mean.mvV;
  if (meanMvV != null && exact != null) return exact(meanMvV);
  return converter.net(unit, mean.raw);
}

/// Allan-type spread of consecutive aperture means over the trailing four
/// seconds. Dividing adjacent differences by sqrt(2) estimates the jitter of
/// the displayed mean, rather than averaging colored noise away.
double? livePrimarySigma(
  GraphDataSource data,
  int ch,
  DisplayUnit unit,
  int aperture,
) {
  if (aperture < 1) return null;
  (int, int) clampWindow((int, int) range) {
    final start = math.max(range.$1, data.oldestSample);
    final end = math.min(range.$2, data.totalSamples);
    return start >= end ? (0, 0) : (start, end);
  }

  final noiseWindow = clampWindow((
    data.totalSamples - _kLiveNoiseWindow.inSeconds * data.sampleRate,
    data.totalSamples,
  ));
  if (noiseWindow == (0, 0)) return null;

  final means = <double>[];
  for (var end = noiseWindow.$2; end > noiseWindow.$1;) {
    final start = math.max(noiseWindow.$1, end - aperture);
    final mean = convertedMeanInWindow(data, ch, unit, (start, end));
    if (mean != null) means.add(mean);
    end = start;
  }
  if (means.length < 2) return 0;

  var sumSquares = 0.0;
  for (var i = 1; i < means.length; i++) {
    final step = means[i] - means[i - 1];
    sumSquares += step * step;
  }
  return math.sqrt(sumSquares / (2 * (means.length - 1)));
}
