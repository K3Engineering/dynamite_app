import '../models/board_calibration.dart';
import '../models/load_cell.dart';

// ---------------------------------------------------------------------------
// The calibration feature's text.
// ---------------------------------------------------------------------------

/// The product's trust statement for the calibrated units.
const String kTrustLineCalibrated =
    'mV/V and force: ±0.5% of reading · mV: nominal chain (~1%)';
const String kTrustLineUncalibrated =
    'Uncalibrated — nominal chain in use; expect ~±1% on electrical units.';

/// The one-sentence answer to "why does the gain correction not match my
/// DMM".
const String kCorrectionNote =
    'Calibration measures and corrects the product of excitation, gain, '
    'reference, and ladder tolerances — their split is unknowable by design.';

/// Board-wide, in the summary card.
const String kCorrectionApplied =
    'The full 5-point correction is applied to the live view and saved data.';

/// The µV/V ↔ ppm bridge for users comparing against load-cell datasheets
/// (the cal span brackets a standard 2 mV/V cell's rated output).
const String kUvVToPpmNote =
    'For a 2 mV/V load cell, 1 µV/V = 500 ppm of rated output.';

String fmtUvV(double? uvV) =>
    uvV == null ? '—' : '${uvV > 0 ? '+' : ''}${uvV.toStringAsFixed(3)} µV/V';

/// Signed, three-decimal µV/V text without the unit.
String fmtSignedUvV(double uvV) =>
    '${uvV > 0 ? '+' : ''}${uvV.toStringAsFixed(3)}';

String fmtGain(double? fraction) => fraction == null
    ? '—'
    : '${fraction >= 1 ? '+' : ''}${((fraction - 1) * 100).toStringAsFixed(2)}%';

String fmtCounts(double counts) =>
    '${counts >= 0 ? '+' : ''}${counts.toStringAsFixed(1)}';

/// The calibration document's provenance as display fragments; the report
/// and the board card both join them with ' · '.
List<String> calProvenanceParts(CalGroup? group) => [
  ?group?.boardId,
  ?group?.tool,
  ?group?.origin,
  if (group?.tempsC case final t?) '${t.dut}/${t.calBoard} °C (DUT/cal board)',
];

/// The source namespace of the effective calibration group.
String calProvenanceLabel(CalGroup group) => switch (group.namespace) {
  .factory => 'Factory',
  .user => 'User',
};

/// Which calibration is in effect, when it is not the plain factory one: the
/// namespace a group was read from. Null for the factory group, which is the
/// unremarkable case.
String? calSourceLabel(CalGroup? group) => switch (group?.namespace) {
  .user => 'Recalibrated',
  .factory || null => null,
};

/// The conversion chain, including where the nominal values were read from.
String calChainLine(BoardNominals n) =>
    'Chain: FSR ${n.adcFsrV} V · AFE ${n.afeGain}× '
    '· PGA ${n.pgaGains.map((g) => '$g×').join('/')} · EXC ${n.excitationV} V'
    '${n.provenance.isEmpty ? '' : ' (${n.provenance.values.toSet().join(', ')})'}';

/// A channel's headline corrections — the report's CH header body and the
/// channel card's summary line.
String channelSummaryLine(CalibratedChannelBoard c) =>
    'zero offset ${fmtUvV(c.zeroOffsetUvV)} · '
    'gain ${fmtGain(c.sensitivityVsNominal)} vs nominal · '
    'end-point linearity ±${c.maxDeviationUvV.toStringAsFixed(3)} µV/V';

/// One 5-point table row: config label, setpoint, reading, measured error,
/// nonlinearity. Units are omitted — the report appends them per cell, the
/// view has a units header row.
typedef CalPointRow = ({
  String label,
  String setpoint,
  String reading,
  String error,
  String nonlinearity,
});

CalPointRow calPointRow(CalibratedChannelBoard c, int k) => (
  label: calConfigLabels[k],
  setpoint: c.setpoints[k].toStringAsFixed(4),
  reading: c.readings[k].toStringAsFixed(1),
  error: fmtSignedUvV(c.measuredErrorsUvV[k]),
  nonlinearity: fmtSignedUvV(c.deviationsUvV[k]),
);

/// "3 weeks ago" from a `cal.date` string; null when the date is missing or
/// unparseable.
String? calibrationAge(String? isoDate) {
  final d = isoDate == null ? null : DateTime.tryParse(isoDate);
  if (d == null) return null;
  final days = DateTime.now().difference(d).inDays;
  if (days < 1) return 'today';
  if (days == 1) return 'yesterday';
  if (days < 7) return '$days days ago';
  if (days < 60) {
    final weeks = days ~/ 7;
    return weeks == 1 ? '1 week ago' : '$weeks weeks ago';
  }
  if (days < 730) {
    final months = days ~/ 30;
    return months <= 1 ? '1 month ago' : '$months months ago';
  }
  final years = days ~/ 365;
  return years == 1 ? '1 year ago' : '$years years ago';
}

/// The device-details row's one-line board-calibration state.
String boardCalibrationStatusLine(BoardCalibration? board) {
  switch (board) {
    case null:
      return 'Could not read calibration data';
    case UnprovisionedBoardCalibration():
      return 'Not provisioned — raw counts only';
    case InvalidBoardCalibration():
      return 'Calibration data unreadable — contact support';
    case final ProvisionedBoardCalibration b:
      final group = b.calGroup;
      if (group == null) return 'Not calibrated — nominal values in use';
      final age = calibrationAge(group.date);
      return [
        calSourceLabel(group) ?? 'Calibrated',
        group.date,
        if (age != null) '($age)',
      ].join(' ');
  }
}

/// The plain-text calibration report. [deviceLabel] names the owner (device
/// name when known, else the device id).
String calibrationReport(
  ProvisionedBoardCalibration board,
  String deviceLabel,
) {
  final b = StringBuffer('Dynamite Sampler — board calibration report\n');
  b.writeln('Device: $deviceLabel');
  final group = board.calGroup;
  if (group != null) {
    final source = calSourceLabel(group);
    b.writeln('Calibrated: ${group.date}${source == null ? '' : ' ($source)'}');
    final provenance = calProvenanceParts(group);
    if (provenance.isNotEmpty) {
      b.writeln('Provenance: ${provenance.join(' · ')}');
    }
  }
  b.writeln(calChainLine(board.nominals));
  b.writeln(
    'Trust: ${board.isCalibrated ? kTrustLineCalibrated : kTrustLineUncalibrated}',
  );
  if (board.isCalibrated) {
    b.writeln('Correction: $kCorrectionApplied');
  }
  b.writeln('Note: $kUvVToPpmNote');
  // The report travels without its author, so it carries its definitions.
  b.writeln(
    'Definitions: Error = measured reading via the nominal chain minus '
    'the ladder setpoint (as-found, before correction). Nonlinearity = '
    'deviation from the end-point line through ±FS.',
  );
  b.writeln(
    'Uncertainty: ±0.5% of reading, from component-specification analysis '
    '— not a traceable calibration. The as-found error figures carry the '
    'same ladder uncertainty; nonlinearity figures are relative within '
    'the ladder and exclude the nominal-chain tolerance.',
  );
  if (board.adcConfigDrifted == true) {
    b.writeln('WARNING: ADC gain configuration changed since calibration.');
  }
  for (int i = 0; i < board.channels.length; ++i) {
    final ch = board.channels[i];
    b.writeln();
    if (ch is! CalibratedChannelBoard) {
      b.writeln('${rigSlotTitle(i)}: nominal values (no calibration)');
      continue;
    }
    b.writeln('${rigSlotTitle(i)}: ${channelSummaryLine(ch)}');
    b.writeln(
      '  sensitivity ${ch.sensitivityCountsPerMvV.toStringAsFixed(0)} '
      'counts/(mV/V) · zero offset ${fmtCounts(ch.offsetCounts)} counts',
    );
    for (int k = 0; k < kCalPointCount; ++k) {
      final p = calPointRow(ch, k);
      b.writeln(
        '  ${p.label}  ${p.setpoint} mV/V  ${p.reading} counts  '
        'error ${p.error} µV/V  nonlinearity ${p.nonlinearity} µV/V',
      );
    }
  }
  return b.toString();
}
