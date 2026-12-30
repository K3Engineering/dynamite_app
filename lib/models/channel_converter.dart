import 'package:meta/meta.dart';

import 'board_calibration.dart';
import 'channel_calibration.dart';
import 'channel_limits.dart';
import 'display_unit.dart';

/// One channel's conversion between raw ADC counts and display values: its
/// calibration bound to a tare offset (raw counts, null = no offset). Units
/// are presentation units — everything that knows the hardware (the board
/// map, the cell scale, the mV anchor) lives on the calibration side; a
/// [DisplayUnit] contributes only its factor and formatting.
///
/// Tare-zero invariant: [net] at the tare point is exactly 0 in every unit
/// — the "reads 0 after taring" guarantee. It holds because net is a
/// DIFFERENCE of the board map between the reading and the tare point
/// (piecewise nonlinearity applies on both sides); subtracting the tare in
/// counts and mapping after would instead map zero counts to the board's
/// dead-short offset, which is not zero.
///
/// Raw and mV take only the offset: raw bypasses the board map entirely,
/// and mV rests on [ChannelBoardCalibration.displayExcitationV] — the one
/// conversion input the calibration never characterized.
@immutable
class const ChannelConverter(
  final ChannelCalibration calibration,

  /// Tare offset in counts; null = no offset. Zero counts is not a
  /// meaningful anchor (the board's physical zero is its dead-short
  /// reading), so "untared" is null, never 0.
  final double? tare,
) {
  /// The board map and the unit's per-mV/V scale, or null when the unit is
  /// unavailable on the channel. The one place the two are resolved
  /// together; every converted path starts here and raw paths skip it.
  ({ChannelBoardCalibration board, double scale})? _boardAndScale(
    DisplayUnit unit,
  ) {
    final board = calibration.board;
    if (board == null) return null;
    final scale = _scalePerMvV(unit);
    return scale == null ? null : (board: board, scale: scale);
  }

  /// The multiplier applied to net mV/V for [unit]: force units fold in
  /// the cell's kgf-per-mV/V, mV folds in the excitation anchor, mV/V is
  /// unity. Null when the unit is unavailable on the channel: any converted
  /// unit with no board data, or a force unit with no load cell assigned.
  /// Raw never consults this.
  ///
  /// An inverted cell negates the scale of EVERY converted unit, not just
  /// force: flipping only the cell scale would show e.g. -3.1 mV/V and
  /// +310 kg for the same reading. One signed scale keeps the channel's
  /// units mutually consistent; raw stays the physical diagnostic view.
  double? _scalePerMvV(DisplayUnit unit) {
    final board = calibration.board;
    if (board == null) return null;
    final excitationV = board.displayExcitationV;
    final cell = calibration.loadCell;
    final sign = cell != null && cell.inverted ? -1.0 : 1.0;
    final f = unit.kgfFactor;
    if (f != null) {
      return cell == null ? null : sign * f * cell.kgfPerMvV;
    }
    return sign * (unit == DisplayUnit.mV ? excitationV : 1.0);
  }

  /// The absolute-raw -> display-unit map, net of tare (see the class doc).
  /// Strictly monotone: board calibration points are validated ascending in
  /// both raw and setpoint space, and the unit scale is positive unless the
  /// cell is inverted (which flips the map's direction too). A null
  /// tare means NO offset: zero is the map's own mV/V zero point, not zero
  /// counts. Null when unavailable: a force unit with no load cell, or any
  /// converted unit with no board data.
  double Function(double raw)? netMap(DisplayUnit unit) {
    if (unit == DisplayUnit.raw) return (raw) => raw - (tare ?? 0);
    final resolved = _boardAndScale(unit);
    if (resolved == null) return null;
    final board = resolved.board;
    // The tare-side map value is loop-invariant; the closure runs per
    // sample on the hot paths (graph reduction, stats).
    final tareMvV = tare == null ? 0.0 : board.mvVFromRaw(tare!);
    return (raw) => (board.mvVFromRaw(raw) - tareMvV) * resolved.scale;
  }

  /// The absolute-raw -> display-unit map with no tare netting: the GROSS
  /// value at a raw point. Used to show where a tare sits (the tare is
  /// stored in counts; its display value is the map evaluated there). Null
  /// exactly when [netMap] is.
  double Function(double raw)? grossMap(DisplayUnit unit) {
    if (unit == DisplayUnit.raw) return (raw) => raw;
    final resolved = _boardAndScale(unit);
    if (resolved == null) return null;
    return (raw) => resolved.board.mvVFromRaw(raw) * resolved.scale;
  }

  /// The affine part of [netMap] (tare offset + unit scale) applied to an
  /// mV/V input rather than raw counts: mean(net) == (mean(mvV) - tareMvV)
  /// * scale. Exact under any monotone board map -- each sample passes
  /// through the same map, so piecewise kinks cancel inside the mean --
  /// which lets bucket sums stored in mV/V (see BucketSeries.sumMvV) yield a
  /// bucket mean with no nonlinearity error. Null for raw (its map is
  /// affine in raw counts already -- raw sums are exact) and in every
  /// [netMap]-null case.
  double Function(double meanMvV)? netMeanMvVMap(DisplayUnit unit) {
    if (unit == DisplayUnit.raw) return null;
    final resolved = _boardAndScale(unit);
    if (resolved == null) return null;
    final tareMvV = tare == null ? 0.0 : resolved.board.mvVFromRaw(tare!);
    return (meanMvV) => (meanMvV - tareMvV) * resolved.scale;
  }

  /// The raw-diff -> display-unit map (no tare: offsets cancel in a
  /// difference). Uses the channel's terminal slope so the map is
  /// position-free (the derivative graph's bucket fast path needs that); the
  /// local slope differs from the terminal chord only by the board's
  /// nonlinearity (ppm-level); the gain is a constant that cancels. Null
  /// exactly when [netMap] is.
  double Function(double rawDiff)? diffMap(DisplayUnit unit) {
    final perCount = countQuantum(unit);
    if (perCount == null) return null;
    return (diff) => diff * perCount;
  }

  /// The value of 1 ADC count in [unit]: the CSV export's fixed-point
  /// quantum (see `exportDecimalsFor` in csv_export.dart) and the
  /// derivative path's per-count scale (see [diffMap]). Raw bypasses the
  /// board map, so its quantum is exactly 1 count. Null exactly when
  /// [netMap] is.
  double? countQuantum(DisplayUnit unit) {
    if (unit == DisplayUnit.raw) return 1.0;
    final resolved = _boardAndScale(unit);
    if (resolved == null) return null;
    return resolved.scale / resolved.board.sensitivityCountsPerMvV;
  }

  /// One-shot [netMap] call.
  double? net(DisplayUnit unit, double raw) => netMap(unit)?.call(raw);

  /// The display maximum of a raw (min, max) range, and the winning sample's
  /// own [LimitStatus].
  ///
  /// "Max" reads the sample that produces the LARGEST converted value, not
  /// blindly `maxRaw`: [netMap] flips direction on an inverted cell, where the
  /// display maximum comes from the minimum raw sample. Comparing converted
  /// endpoints picks the right side with no polarity branches and no way to
  /// drift out of sync with the unit conversion.
  ///
  /// Status belongs to the extremum itself, not to anything in the window: a
  /// negative-rail excursion can't fake a lower positive peak (max of a set
  /// that contains no railed sample is exact), so a clean max after such a
  /// spike correctly stays uncolored.
  ({double value, LimitStatus status})? maxReading(
    DisplayUnit unit, {
    required num minRaw,
    required num maxRaw,
  }) {
    final conv = netMap(unit);
    if (conv == null) return null;
    final lo = conv(minRaw.toDouble());
    final hi = conv(maxRaw.toDouble());
    if (hi >= lo) {
      return (
        value: hi,
        status: ChannelLimits.classifyRaw(maxRaw, calibration),
      );
    }
    return (value: lo, status: ChannelLimits.classifyRaw(minRaw, calibration));
  }

  /// One-shot [grossMap] call.
  double? gross(DisplayUnit unit, double raw) => grossMap(unit)?.call(raw);

  /// The display value of the tare point in [unit]: the amount the net
  /// converter subtracts, i.e. the gross value there. "No offset" is
  /// exactly 0 in every unit. Null when [grossMap] is, even without a tare:
  /// an untared channel whose unit cannot convert has no tare offset VALUE,
  /// so tare UIs must treat the offset cell as unconvertible (not +0.000).
  double? tareOffset(DisplayUnit unit) {
    final map = grossMap(unit);
    if (map == null) return null;
    return tare == null ? 0 : map(tare!);
  }

  /// Inverse of [grossMap]: the raw count at which the channel's gross map
  /// reads [value] in [unit]. Manual tare entry stores counts, so a typed
  /// display value converts back through here. Null exactly when [grossMap]
  /// is.
  double? rawAtGross(DisplayUnit unit, double value) {
    if (unit == DisplayUnit.raw) return value;
    final resolved = _boardAndScale(unit);
    if (resolved == null) return null;
    return resolved.board.rawFromMvV(value / resolved.scale);
  }
}
