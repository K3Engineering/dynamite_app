import 'package:dynamite_app/models/board_calibration.dart';
import 'package:dynamite_app/models/channel_calibration.dart';
import 'package:dynamite_app/models/channel_converter.dart';
import 'package:dynamite_app/models/channel_limits.dart';
import 'package:dynamite_app/models/load_cell.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('ChannelLimits.isClipped', () {
    test('rails and interior', () {
      expect(ChannelLimits.isClipped(ChannelLimits.clipRawPos), isTrue);
      expect(ChannelLimits.isClipped(ChannelLimits.clipRawNeg), isTrue);
      expect(ChannelLimits.isClipped(0), isFalse);
      expect(ChannelLimits.isClipped(ChannelLimits.clipRawPos - 1), isFalse);
      expect(ChannelLimits.isClipped(ChannelLimits.clipRawNeg + 1), isFalse);
    });
  });

  test('gutter limits are net of tare, with magnitudes for inverted cells', () {
    const board = NominalChannelBoard(
      ChannelNominals(
        adcFsrV: 1.2,
        afeGain: 101,
        pgaGain: 1,
        excitationV: 4.53,
      ),
    );
    ChannelConverter converter(bool inverted, double? tare) => ChannelConverter(
      ChannelCalibration(
        board: board,
        loadCell: LoadCellProfile(
          capacityKg: 500,
          sensitivityMvV: 2,
          inverted: inverted,
        ),
      ),
      tare,
    );
    final gross = converter(false, null);
    // 0.4 mV/V on this 2 mV/V, 500 kg cell: 100 kg of fixture.
    final tare = board.rawFromMvV(0.4);
    final grossTare = gross.gross(.kgf, tare)!;
    expect(grossTare, closeTo(100, 1e-9));

    for (final fixtureKg in [100.0, -100.0]) {
      for (final inverted in [false, true]) {
        // The cell's electrical sign is opposite its displayed-force sign when
        // inverted. Both tension and compression fixtures leave 500 kg gross at
        // one end but 500 kg plus the fixture at the other.
        final physicalTare = (inverted ? -1 : 1) * tare * fixtureKg.sign;
        final converterValue = converter(inverted, physicalTare);
        final limits = netLimitLevels(converterValue, .kgf);
        final untared = netLimitLevels(converter(inverted, null), .kgf);
        final shift = converterValue.gross(.kgf, physicalTare)!;
        expect(shift, closeTo(fixtureKg, 1e-9));
        expect(limits.high, closeTo(untared.high - shift, 1e-9));
        expect(limits.low, closeTo(untared.low - shift, 1e-9));
        expect(limits.capacityHigh, closeTo(500 - fixtureKg, 1e-9));
        expect(limits.capacityLow, closeTo(-500 - fixtureKg, 1e-9));
      }
    }
  });
}
