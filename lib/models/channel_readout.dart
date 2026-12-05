import 'dart:math' as math;

import 'package:meta/meta.dart';

import 'board_calibration.dart';
import 'channel_converter.dart';
import 'display_unit.dart';
import 'graph_data_source.dart';
import 'load_cell.dart';

/// How the channel noise readout is derived from its window.
enum NoiseMetric {
  /// [SampleStorageQueries.windowedStdDev].
  rms('RMS'),

  /// Maximum minus minimum; not a fixed multiple of sigma when the signal has
  /// a trend or non-Gaussian distribution.
  peakToPeak('Pk-Pk');

  new(this.shortLabel);
  final String shortLabel;
}

@immutable
class ChannelReadout {
  const new({
    required this.primary,
    required this.primarySigma,
    required this.peak,
    required this.noise,
    required this.derivative,
    required this.tared,
    required this.tareUse,
    required this.signalUse,
    required this.capacityUse,
  });

  /// Following live: mean over the [kLiveMeanWindow]. Parked/replay: mean over
  /// the visible graph window. Null outside retention or in unavailable units.
  final double? primary;

  /// Tick-to-tick uncertainty of [primary], in the display unit. Live measures
  /// changes between consecutive aperture-sized means, so colored noise is
  /// measured rather than averaged away on a white-noise assumption. Used only
  /// to fade digits.
  final double? primarySigma;

  /// Maximum over the visible graph window, not a lifetime peak.
  final double? peak;

  /// Either RMS or peak-to-peak, in the display unit; null for no sample or an
  /// unavailable unit. Its shared axis rung is selected by [ReadoutSnapshot].
  final double? noise;

  /// Least-squares slope of the primary window, per second; null when the
  /// derivative toggle is off, a window has fewer than two samples, or it has
  /// missing data (a slope across a gap would invent a trend).
  final double? derivative;

  final bool tared;

  /// Gross ADC-range fractions: tare magnitude, its change to the current gross
  /// magnitude, and rated load-cell capacity. [tareUse] + [signalUse] is current
  /// gross use, not a sum of the tare and net-load magnitudes. [signalUse] can
  /// be negative when net load unloads the fixture. Capacity is null without a
  /// cell. Values above 1 mean over the rail; the view clamps them and the
  /// tooltip retains the gross level. These fractions are graph-zoom-independent.
  final double? tareUse;
  final double? signalUse;
  final double? capacityUse;
}

/// One coherent set of channel statistics for a single graph window.
@immutable
class ReadoutSnapshot {
  const new({
    required this.followingLiveEdge,
    required this.unit,
    required this.noiseMetric,
    required this.hasDerivative,
    required this.channels,
  });

  final bool followingLiveEdge;
  final DisplayUnit unit;
  final NoiseMetric noiseMetric;
  final bool hasDerivative;
  final List<ChannelReadout?> channels;

  String get primaryLabel => followingLiveEdge ? 'Live' : 'Mean';

  /// All channel noise values share a scale so the channels stay comparable.
  /// Never below one significant value (finest rung for quiet/empty data).
  AxisRung get noiseRung => unit.noiseRungFor([
    for (int i = 0; i < channels.length; i++) channels[i]?.noise,
  ]);

  String get noiseLabel => '${noiseMetric.shortLabel} (${noiseRung.symbol})';

  AxisRung get derivativeRung => unit.noiseRungFor([
    for (int i = 0; i < channels.length; i++) channels[i]?.derivative,
  ]);

  String get derivativeLabel => 'dF/dt (${derivativeRung.symbol}/s)';

  double? primaryFor(int ch) => channels[ch]?.primary;
}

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

/// [start, end) are the graph's integer window, even while its live paint edge
/// is fractionally projected. [followingLiveEdge] must be false for static
/// sessions and monitoring pause, whose right edge is just another fixed
/// window. [activeChannels] has one entry per physical channel, not a packed
/// list of active indices.
ReadoutSnapshot computeReadout(
  GraphDataSource data, {
  required int start,
  required int end,
  required bool followingLiveEdge,
  required DisplayUnit unit,
  required List<bool> activeChannels,
  required NoiseMetric noiseMetric,
  bool includeDerivative = false,
}) {
  final liveAperture = (data.sampleRate * kLiveMeanWindow.inMilliseconds / 1000)
      .round();
  final noiseAperture = followingLiveEdge
      ? (_kLiveNoiseWindow.inSeconds * data.sampleRate)
      : end - start;

  (int, int) clampWindow((int, int) range) {
    final s = math.max(range.$1, data.oldestSample);
    final e = math.min(range.$2, data.totalSamples);
    return s >= e ? (0, 0) : (s, e);
  }

  final view = clampWindow((start, end));
  final primaryWindow = followingLiveEdge
      ? clampWindow((end - liveAperture, end))
      : view;
  final noiseWindow = followingLiveEdge
      ? clampWindow((end - noiseAperture, end))
      : view;

  double? meanInWindow(int ch, (int, int) window) =>
      convertedMeanInWindow(data, ch, unit, window);

  int realSamples((int, int) window) {
    if (window == (0, 0)) return 0;
    var gaps = 0;
    for (final (s, e) in data.gaps.rangesIn(window.$1, window.$2)) {
      gaps += math.min(e, window.$2) - math.max(s, window.$1);
    }
    return window.$2 - window.$1 - gaps;
  }

  return ReadoutSnapshot(
    followingLiveEdge: followingLiveEdge,
    unit: unit,
    noiseMetric: noiseMetric,
    hasDerivative: includeDerivative,
    channels: [
      for (int ch = 0; ch < activeChannels.length; ch++)
        if (!activeChannels[ch])
          null
        else
          () {
            final conv = data.converterFor(ch);
            final ext = view == (0, 0)
                ? null
                : data.windowedRawExtremes(ch, view.$1, view.$2);
            final netMap = conv.netMap(unit);
            (double, double)? mapExt((double, double)? raw) {
              if (raw == null || netMap == null) return null;
              return (netMap(raw.$1), netMap(raw.$2));
            }

            final mappedExt = mapExt(ext);
            final sigma = noiseWindow == (0, 0)
                ? null
                : data.windowedStdDev(ch, noiseWindow.$1, noiseWindow.$2);
            final sigmaDisplay = switch ((sigma, conv.diffMap(unit))) {
              (final v?, final scale?) => scale(v).abs(),
              _ => null,
            };
            final peak = mappedExt == null
                ? null
                : math.max(mappedExt.$1, mappedExt.$2);
            final primary = meanInWindow(ch, primaryWindow);
            final range = _rangeUse(conv, unit, primary);
            final primarySigma = followingLiveEdge
                ? _livePrimarySigma(data, ch, unit, noiseWindow, liveAperture)
                : sigmaDisplay == null
                ? null
                : sigmaDisplay /
                      math.sqrt(math.max(1, realSamples(primaryWindow)));
            return ChannelReadout(
              primary: primary,
              primarySigma: primarySigma,
              derivative: includeDerivative
                  ? _derivative(data, ch, unit, primaryWindow)
                  : null,
              peak: peak,
              noise: switch (noiseMetric) {
                .rms => sigmaDisplay,
                .peakToPeak => switch (noiseWindow == (0, 0)
                    ? null
                    : mapExt(
                        data.windowedRawExtremes(
                          ch,
                          noiseWindow.$1,
                          noiseWindow.$2,
                        ),
                      )) {
                  final ext? => (ext.$2 - ext.$1).abs(),
                  null => null,
                },
              },
              tared: conv.tare != null,
              tareUse: range?.tare,
              signalUse: range?.signal,
              capacityUse: range?.capacity,
            );
          }(),
    ],
  );
}

double? _derivative(
  GraphDataSource data,
  int ch,
  DisplayUnit unit,
  (int, int) requested,
) {
  final (s, e) = requested == (0, 0)
      ? (0, 0)
      : data.clampToRetained(requested.$1, requested.$2);
  if (e - s < 2 || data.gaps.rangesIn(s, e).isNotEmpty) return null;
  final scale = data.converterFor(ch).diffMap(unit);
  if (scale == null) return null;

  // Centering in both sample time and counts keeps cancellation bounded near
  // the 24-bit rails. Tare cancels in a slope; diffMap uses the same terminal
  // sensitivity as the derivative graph's bucket path.
  final midpoint = (s + e - 1) / 2;
  final origin = data.rawAt(ch, s).toDouble();
  var sumT = 0.0;
  var sumValue = 0.0;
  var sumTV = 0.0;
  var sumT2 = 0.0;
  for (var j = s; j < e; j++) {
    final t = (j - midpoint) / data.sampleRate;
    final v = data.rawAt(ch, j) - origin;
    sumT += t;
    sumValue += v;
    sumTV += t * v;
    sumT2 += t * t;
  }
  final count = e - s;
  final denominator = count * sumT2 - sumT * sumT;
  final rawPerSecond = (count * sumTV - sumT * sumValue) / denominator;
  return scale(rawPerSecond);
}

/// Allan-type spread of consecutive aperture means in [noiseWindow]. Dividing
/// adjacent differences by sqrt(2) estimates the jitter of the displayed mean,
/// not the standard error of all [noiseWindow] samples combined. A settled
/// step stops dimming once both adjacent means contain the new level.
double? _livePrimarySigma(
  GraphDataSource data,
  int ch,
  DisplayUnit unit,
  (int, int) noiseWindow,
  int aperture,
) {
  if (noiseWindow == (0, 0) || aperture < 1) return null;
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

typedef _RangeUse = ({double tare, double signal, double? capacity});

/// Gross utilization against the smaller ADC rail. The tare and current gross
/// magnitudes are measured separately before subtracting, so net load of either
/// sign cannot inflate utilization when it actually unloads the fixture.
_RangeUse? _rangeUse(ChannelConverter conv, DisplayUnit unit, double? primary) {
  final LoadCellProfile? cell = conv.calibration.loadCell;
  final board = conv.calibration.board;
  final gross = conv.grossMap(unit);
  if (gross == null) return null;
  final usableRail = math.min(
    gross(adcMaxValue.toDouble()).abs(),
    gross(adcMinValue.toDouble()).abs(),
  );
  if (usableRail == 0) return null;

  double grossUse(double grossValue) => grossValue.abs() / usableRail;
  final tareGross = conv.tare == null ? 0.0 : gross(conv.tare!);
  final tareUse = grossUse(tareGross);
  // net(current) == gross(current) - gross(tare), with gross(null tare) = 0.
  final currentUse = primary == null ? 0.0 : grossUse(tareGross + primary);
  final capacityRaw = cell == null || board == null
      ? null
      : board.rawFromMvV(cell.sensitivityMvV);
  return (
    tare: tareUse,
    signal: currentUse - tareUse,
    capacity: capacityRaw == null ? null : grossUse(gross(capacityRaw)),
  );
}
