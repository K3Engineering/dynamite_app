import 'dart:typed_data';

/// TX levels the firmware accepts, in dBm.
///
/// The firmware also rounds arbitrary in-range dBm values to these ESP levels;
/// the selector only offers exact values so what the user picks is what gets
/// applied.
const txPowerLevelsDbm = [
  -24,
  -21,
  -18,
  -15,
  -12,
  -9,
  -6,
  -3,
  0,
  3,
  6,
  9,
  12,
  15,
  18,
  20,
];

/// Decode the one-byte signed dBm value from the TX Power Level read.
int decodeTxPowerDbm(Uint8List bytes) {
  if (bytes.length != 1) {
    throw FormatException('TX power must be one byte, got ${bytes.length}');
  }
  final dbm = ByteData.sublistView(bytes).getInt8(0);
  if (!txPowerLevelsDbm.contains(dbm)) {
    throw FormatException('Unsupported TX power: $dbm dBm');
  }
  return dbm;
}

/// Encode [dbm] for the TX-power setter characteristic.
Uint8List encodeTxPowerDbm(int dbm) {
  if (!txPowerLevelsDbm.contains(dbm)) {
    throw ArgumentError.value(dbm, 'dbm', 'unsupported TX power');
  }
  return Uint8List.fromList([dbm & 0xFF]);
}
