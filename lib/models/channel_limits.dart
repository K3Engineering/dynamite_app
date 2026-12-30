import 'board_calibration.dart';
import 'channel_calibration.dart';

/// Health of a converted reading, ordered by severity: [index] is the rank.
///
/// A reading outside the cell's rated capacity is real signal past the design
/// range; a reading at the ADC rail is not signal at all (the true input may
/// lie anywhere beyond the rail).
enum LimitStatus {
  ok,
  overFullScale,
  clipped;

  static LimitStatus worse(LimitStatus a, LimitStatus b) =>
      a.index >= b.index ? a : b;
}

/// ADC-rail and cell-capacity checks in raw space.
///
/// Clipping is a property of the 24-bit converter: +/-2^23 counts, regardless
/// of tare, display unit, or front-end gain. Rated capacity (full scale) is a
/// GROSS property of the load cell: +/-sensitivityMvV at the cell output. A
/// tared reading approaching the cell's mechanical limit must still warn, so
/// the check uses the untared board map rather than net display values.
class ChannelLimits {
  static const int clipRawPos = adcMaxValue;
  static const int clipRawNeg = adcMinValue;

  static bool isClipped(num raw) => raw >= clipRawPos || raw <= clipRawNeg;

  /// Classify one raw sample. Clipping takes precedence over capacity: a railed
  /// sample is unknown signal, not merely an out-of-range measurement.
  static LimitStatus classifyRaw(num raw, ChannelCalibration calibration) {
    if (isClipped(raw)) return LimitStatus.clipped;
    final board = calibration.board;
    final cell = calibration.loadCell;
    if (board != null && cell != null) {
      if (board.mvVFromRaw(raw.toDouble()).abs() > cell.sensitivityMvV) {
        return LimitStatus.overFullScale;
      }
    }
    return LimitStatus.ok;
  }

  /// Classify a raw sample range by its endpoints. Exact without scanning
  /// interior samples: the ADC rails are hard bounds, and the board map is
  /// strictly monotone, so the largest |gross mV/V| in the range occurs at one
  /// of the endpoints.
  static LimitStatus classifyRange(
    num minRaw,
    num maxRaw,
    ChannelCalibration calibration,
  ) => LimitStatus.worse(
    classifyRaw(minRaw, calibration),
    classifyRaw(maxRaw, calibration),
  );
}
