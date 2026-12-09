import 'dart:math' as math;

import '../../models/display_unit.dart';
import '../../utils/nice_step.dart';

const double _kMinYTickPx = 32;
const _kClockRungs = [1, 2, 5, 10, 20, 30, 60];

/// Smallest clock-nice step >= [target] seconds.
double timeStepCeil(double target) {
  if (target < 1) return niceStepCeil(target);
  for (double scale = 1; ; scale *= 60) {
    for (final r in _kClockRungs) {
      final step = scale * r;
      if (step >= target) return step;
    }
  }
}

/// Format absolute seconds since session start as s, m:ss or h:mm:ss.
String formatAxisTick(double sec, int decimals) {
  if (sec < 0) return '-${formatAxisTick(-sec, decimals)}';
  final f = math.pow(10, decimals);
  final snapped = (sec * f).round() / f;
  final int m = snapped ~/ 60;
  final s = (snapped - m * 60).toStringAsFixed(decimals);
  if (m == 0) return s;
  final ss = s.padLeft(decimals == 0 ? 2 : decimals + 3, '0');
  if (m < 60) return '$m:$ss';
  return '${m ~/ 60}:${(m % 60).toString().padLeft(2, '0')}:$ss';
}

/// A tick in absolute display units, with its label and grid-line tier.
/// [label] is the text the painter renders at that tick's screen position.
typedef YAxisTick = ({double value, String label, bool major, bool bold});

/// The Y-axis mapping and the labels to draw on it. [YAxisTick.value] is always in
/// absolute display units; the painter never has to translate between an
/// offset tick coordinate and a data coordinate.
typedef YAxisRange = ({
  double yMin,
  double yMax,
  List<YAxisTick> ticks,
  List<double> minorValues,
});

const double _offsetActivationRatio = 10;
final RegExp _trailingZeros = RegExp(r'\.?0+$');

/// Choose the roundest tick in the central one-third of the snapped grid,
/// breaking ties by distance to the grid midpoint. A tick is [k * tickDelta]
/// where tickDelta = mantissa*10^exp, so its printed significant digits are
/// determined by the integer k*mantissa: trailing zeros are a coarser round
/// multiple, then a factor of 5 or 2.
///
/// Offset mode requires both snapped bounds to be at least ten grid spans from
/// zero. Using only snapped integers keeps labels fixed while raw data moves
/// inside one snapped range.
int? _referenceTick(int kMin, int kMax, double tickDelta) {
  final intervalCount = kMax - kMin;
  if (math.min(kMin.abs(), kMax.abs()) <
      _offsetActivationRatio * intervalCount) {
    return null;
  }

  final margin = (intervalCount + 2) ~/ 3;
  final first = kMin + margin;
  final last = kMax - margin;
  // One interval leaves no interior tick to use as a reference.
  if (first > last) return null;

  final exponent = (math.log(tickDelta) / math.ln10 + 1e-9).floor();
  final mantissa = (tickDelta / math.pow(10, exponent)).round();
  int? reference;
  var bestRank = -1;
  var bestTwiceDist = 0;
  for (var k = first; k <= last; k++) {
    var digits = k.abs() * mantissa;
    var zeros = 0;
    while (digits != 0 && digits % 10 == 0) {
      digits ~/= 10;
      zeros++;
    }
    final rank =
        zeros * 3 +
        (digits % 5 == 0
            ? 2
            : digits.isEven
            ? 1
            : 0);
    // Twice the distance avoids a floating-point grid-midpoint calculation.
    final twiceDist = (2 * k - kMin - kMax).abs();
    if (rank > bestRank || (rank == bestRank && twiceDist < bestTwiceDist)) {
      reference = k;
      bestRank = rank;
      bestTwiceDist = twiceDist;
    }
  }
  return reference;
}

/// Snap a data range outward to a 1/2/5 tick grid in base display units.
/// Bounds and [tickDelta] stay unscaled so [DisplayUnit.axisRung] flips affect
/// labels only, never rescaling data or invalidating tiles.
///
/// Offset mode only relabels this same grid: [YAxisTick.value] remains the
/// absolute sample value while its label is a deviation from the chosen
/// interior reference tick. On a normal axis the top slot carries the unit;
/// when only one interval fits, it keeps the upper bound in that label.
YAxisRange computeYAxisRange(
  double dataMin,
  double dataMax,
  DisplayUnit unit,
  double plotHeight, {
  bool perSecond = false,
  bool unitless = false,
}) {
  final lo = dataMin;
  final max = dataMax <= lo ? lo + 1.0 : dataMax;
  final tickDelta = niceStepCeil((max - lo) * _kMinYTickPx / plotHeight);
  final kMin = (lo / tickDelta).floor();
  final kMax = (max / tickDelta).ceil();
  final referenceTick = _referenceTick(kMin, kMax, tickDelta);
  final originTick = referenceTick ?? 0;
  final reference = referenceTick == null ? null : referenceTick * tickDelta;
  // Subtract tick indices rather than two absolute values: cancellation near a
  // unit boundary can otherwise round an exact 1 kgf deviation below 1.
  const identityRung = (factor: 1.0, symbol: '');
  final rung = unitless
      ? identityRung
      : unit.axisRung(
          math.max((kMin - originTick).abs(), (kMax - originTick).abs()) *
              tickDelta,
        );
  final decimals = DisplayUnit.axisDecimalsFor(tickDelta / rung.factor);
  final referenceRung = reference == null
      ? null
      : unitless
      ? identityRung
      : unit.axisRung(reference.abs());
  final referenceDecimals = reference == null
      ? 0
      : DisplayUnit.axisDecimalsFor(tickDelta / referenceRung!.factor);
  final period = majorPeriod(tickDelta, niceStepCeil);
  final rate = perSecond ? '/s' : '';

  String fixed(double value, int digits) => value.toStringAsFixed(digits);
  String withUnit(String value, String symbol) =>
      symbol.isEmpty ? value : '$value $symbol';
  String deviationLabel(int k) {
    final deviation = (k - referenceTick!) * tickDelta / rung.factor;
    final number = fixed(deviation.abs(), decimals);
    return deviation.isNegative ? '-$number' : '+$number';
  }

  String referenceLabel() {
    final value = fixed(reference! / referenceRung!.factor, referenceDecimals);
    final compact = value.contains('.')
        ? value.replaceFirst(_trailingZeros, '')
        : value;
    return withUnit(compact, '${referenceRung.symbol}$rate');
  }

  final topValue = (kMax * tickDelta / rung.factor).toStringAsFixed(decimals);
  final topUnit = '${reference == null ? '' : 'Δ'}${rung.symbol}$rate';
  final topLabel = reference == null && kMax - kMin == 1
      ? withUnit(topValue, topUnit)
      : topUnit;

  return (
    yMin: kMin * tickDelta,
    yMax: kMax * tickDelta,
    ticks: [
      for (var k = kMin; k <= kMax; k++)
        (
          value: k * tickDelta,
          label: k == kMax
              ? topLabel
              : k == referenceTick
              ? referenceLabel()
              : referenceTick == null
              ? fixed(k * tickDelta / rung.factor, decimals)
              : deviationLabel(k),
          major: (k - originTick) % period == 0,
          bold: k == kMax || k == referenceTick,
        ),
    ],
    minorValues: [for (var k = kMin; k < kMax; k++) (k + 0.5) * tickDelta],
  );
}

/// Major cadence for [step]: the next ladder rung at least five times larger.
int majorPeriod(double step, double Function(double target) stepCeil) {
  final superStep = stepCeil(5 * step);
  final period = (superStep / step).round();
  assert(
    (superStep - period * step).abs() < step * 1e-6,
    'superStep $superStep is not a multiple of step $step',
  );
  return period;
}

typedef AxisTick = ({double value, double pos, bool major});

/// Lazily enumerate the absolute k*step grid over the slacked window.
Iterable<AxisTick> axisTicks(
  double windowStart,
  double windowEnd, {
  required double step,
  required double Function(double target) stepCeil,
  required double enumSlack,
  required double Function(double value) posOf,
}) sync* {
  final period = majorPeriod(step, stepCeil);
  final lo = windowStart - enumSlack;
  final hi = windowEnd + enumSlack + step * 0.01;
  for (int k = (lo / step - 1e-9).ceil(); k * step <= hi; k++) {
    yield (value: k * step, pos: posOf(k * step), major: k % period == 0);
  }
}

/// Lazily enumerate half-step minor positions on the odd half-step grid.
Iterable<double> axisMinorTicks(
  double windowStart,
  double windowEnd, {
  required double step,
  required double enumSlack,
  required double Function(double value) posOf,
}) sync* {
  final minorStep = step / 2;
  final hi = windowEnd + enumSlack + step * 0.01;
  final firstMinor = ((windowStart - enumSlack) / minorStep - 1e-9).ceil();
  for (
    int j = firstMinor.isEven ? firstMinor + 1 : firstMinor;
    j * minorStep <= hi;
    j += 2
  ) {
    yield posOf(j * minorStep);
  }
}
