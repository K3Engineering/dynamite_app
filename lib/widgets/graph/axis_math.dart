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

/// Absolute value represented by zero on an offset axis. [decimals] resolves
/// [YAxisRange.tickDelta], so a displayed tick's absolute value can be
/// reconstructed without losing the axis's displayed precision.
typedef YAxisReference = ({double value, AxisRung rung, int decimals});

typedef YAxisRange = ({
  double yMin,
  double yMax,
  double tickDelta,
  AxisRung rung,
  int decimals,
  YAxisReference? reference,
});

const double _offsetActivationRatio = 10;
const double _roundedReferenceMaxCenterDistance = 1 / 6;

/// Select an absolute display reference for a small variation on a large
/// same-signed level. Prefer a round value on a coarser grid than the ticks;
/// fall back to a tick-aligned midpoint if that round value would lie outside
/// the central two-thirds of the data span.
double? _axisReference(double lo, double max, double tickDelta) {
  if (lo == 0 || max == 0 || lo.isNegative != max.isNegative) return null;
  final span = max - lo;
  if (math.min(lo.abs(), max.abs()) < _offsetActivationRatio * span) {
    return null;
  }
  final midpoint = lo + span / 2;
  final referenceStep = niceStepCeil(span);
  final rounded = (midpoint / referenceStep).round() * referenceStep;
  if ((rounded - midpoint).abs() <= span * _roundedReferenceMaxCenterDistance) {
    return rounded;
  }
  return (midpoint / tickDelta).round() * tickDelta;
}

/// Snap a data range outward to a 1/2/5 tick grid in base display units.
/// Bounds and [tickDelta] stay unscaled so [rung] flips affect labels only,
/// never rescaling data or invalidating tiles.
///
/// A non-null [YAxisRange.reference] shifts the tick origin, not the samples.
/// Its [YAxisRange.rung] and decimals describe deviations from that reference;
/// the reference has separate formatting metadata because it may be 150 kgf
/// while those deviations are labelled in gf.
YAxisRange computeYAxisRange(
  double dataMin,
  double dataMax,
  DisplayUnit unit,
  double plotHeight,
) {
  final lo = dataMin;
  final max = dataMax <= lo ? lo + 1.0 : dataMax;
  final tickDelta = niceStepCeil((max - lo) * _kMinYTickPx / plotHeight);
  final referenceValue = _axisReference(lo, max, tickDelta);
  final origin = referenceValue ?? 0.0;
  final yMin = origin + ((lo - origin) / tickDelta).floor() * tickDelta;
  final yMax = origin + ((max - origin) / tickDelta).ceil() * tickDelta;
  final rung = unit.axisRung(
    math.max((yMin - origin).abs(), (yMax - origin).abs()),
  );
  final decimals = DisplayUnit.axisDecimalsFor(tickDelta / rung.factor);
  final referenceRung = referenceValue == null
      ? null
      : unit.axisRung(referenceValue.abs());
  return (
    yMin: yMin,
    yMax: yMax,
    tickDelta: tickDelta,
    rung: rung,
    decimals: decimals,
    reference: referenceValue == null
        ? null
        : (
            value: referenceValue,
            rung: referenceRung!,
            decimals: DisplayUnit.axisDecimalsFor(
              tickDelta / referenceRung.factor,
            ),
          ),
  );
}

String _fixedTickValue(double value, int decimals) =>
    value.toStringAsFixed(decimals);

/// The common unit heading for an axis. Offset labels describe deviations, so
/// their unit gets a delta prefix; the zero-deviation tick instead carries the
/// absolute reference and its unit via [formatYAxisTickLabel].
String formatYAxisUnitLabel(YAxisRange range, {bool perSecond = false}) {
  final delta = range.reference == null ? '' : 'Δ';
  final rate = perSecond ? '/s' : '';
  return '$delta${range.rung.symbol}$rate';
}

/// A tick in axis coordinates: absolute when [YAxisRange.reference] is null,
/// otherwise a deviation from that reference. The reference tick is zero by
/// construction in [_axisReference]'s shifted grid and shows the absolute
/// value in place of the deviation.
String formatYAxisTickLabel(
  double tick,
  YAxisRange range, {
  bool perSecond = false,
}) {
  final reference = range.reference;
  final value = tick / range.rung.factor;
  if (reference == null) return _fixedTickValue(value, range.decimals);
  if (tick.abs() >= range.tickDelta * 1e-9) {
    final number = _fixedTickValue(value.abs(), range.decimals);
    return tick.isNegative ? '-$number' : '+$number';
  }
  final decimals = reference.decimals;
  final fixed = _fixedTickValue(
    reference.value / reference.rung.factor,
    decimals,
  );
  final compact = fixed.contains('.')
      ? fixed.replaceFirst(RegExp(r'\.?0+$'), '')
      : fixed;
  final rate = perSecond ? '/s' : '';
  return '$compact ${reference.rung.symbol}$rate';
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
