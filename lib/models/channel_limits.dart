import 'dart:math' as math;

import 'board_calibration.dart';
import 'channel_converter.dart';
import 'display_unit.dart';

class ChannelLimits {
  static const int clipRawPos = adcMaxValue;
  static const int clipRawNeg = adcMinValue;

  static bool isClipped(int raw) => raw >= clipRawPos || raw <= clipRawNeg;
}

/// Limits in the same net-of-tare space as the force Y axis, not gross space.
/// Capacity is asymmetric under tare: tensioning a 500 kg cell by 100 kg before
/// tare leaves +400 kg in tension and -600 kg in compression.
typedef NetLimitLevels = ({
  double high,
  double low,
  double? capacityHigh,
  double? capacityLow,
});

NetLimitLevels netLimitLevels(ChannelConverter converter, DisplayUnit unit) {
  final net = converter.netMap(unit)!;
  final cell = converter.calibration.loadCell;
  final board = converter.calibration.board;
  final ratedOutput = cell?.sensitivityMvV;
  final ratedTension = ratedOutput == null || board == null
      ? null
      : net(board.rawFromMvV(ratedOutput));
  final ratedCompression = ratedOutput == null || board == null
      ? null
      : net(board.rawFromMvV(-ratedOutput));
  return (
    high: math.max(net(adcMaxValue.toDouble()), net(adcMinValue.toDouble())),
    low: math.min(net(adcMaxValue.toDouble()), net(adcMinValue.toDouble())),
    capacityHigh: ratedTension == null
        ? null
        : math.max(ratedTension, ratedCompression!),
    capacityLow: ratedTension == null
        ? null
        : math.min(ratedTension, ratedCompression!),
  );
}
