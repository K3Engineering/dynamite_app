import 'dart:collection';

import 'package:meta/meta.dart';

import 'board_calibration.dart';
import 'load_cell.dart';

// ---------------------------------------------------------------------------
// The device flash document: the board calibration (the Factory group, or
// the User recalibration overriding it) plus the app-writable load cell
// slots, as the folder-separated KVS store the device holds. The per-channel
// join of the two halves ([ChannelCalibration]) that the unit layer consumes
// lives in channel_calibration.dart.
//
// The app OWNS the schema slot keys and only those: a save SETs/DELs the
// exact `lcN.*` keys in the User namespace and never touches the board half
// or any unknown key — see `KvsFlashTransport.writeSlots`. Reverting a User
// calibration is a separate explicit action that DELs the User cal-group keys
// and nothing else.
// ---------------------------------------------------------------------------

/// The device KVS as read: folder-separated raw key/value pairs, sorted by
/// key. The typed parse reads the calibration group from User first, then
/// Factory (a recalibration overrides the as-built one), and the slots from
/// User. Raw values are also session provenance (the CSV's `device.kvs`) —
/// conversions never consult them.
@immutable
class KvsSnapshot {
  new({required Map<String, String> factory, required Map<String, String> user})
    : factory = Map.unmodifiableOf(SplayTreeMap.of(factory)),
      user = Map.unmodifiableOf(SplayTreeMap.of(user));

  final Map<String, String> factory;
  final Map<String, String> user;

  /// Record one confirmed User-folder write.
  @useResult
  KvsSnapshot withUserEntry(String key, String value) =>
      KvsSnapshot(factory: factory, user: {...user, key: value});

  /// Record one confirmed User-folder deletion.
  @useResult
  KvsSnapshot withoutUserKey(String key) {
    final updated = Map<String, String>.of(user)..remove(key);
    return KvsSnapshot(factory: factory, user: updated);
  }

  /// Apply a complete slot-key save to the User folder.
  @useResult
  KvsSnapshot withUserSlots(Map<String, String> lcKeys) {
    final updated = Map<String, String>.of(user)
      ..removeWhere((key, _) => rigSlotKeys.contains(key))
      ..addAll(lcKeys);
    return KvsSnapshot(factory: factory, user: updated);
  }

  /// Drop the User-folder calibration group (a revert to factory). Throws
  /// when the User folder holds no cal-group keys — nothing to revert.
  @useResult
  KvsSnapshot withoutUserCalGroup() {
    if (!user.keys.any(calGroupKeys.contains)) {
      throw StateError('no User calibration to revert');
    }
    final updated = Map<String, String>.of(user)
      ..removeWhere((key, _) => calGroupKeys.contains(key));
    return KvsSnapshot(factory: factory, user: updated);
  }

  Map<String, Object?> toJson() => {'factory': factory, 'user': user};

  /// Strict inverse of [toJson]: every entry must be a string key/value.
  factory fromJson(Map<String, dynamic> json) {
    Map<String, String> folder(String name) {
      final value = json[name];
      if (value is! Map) {
        throw FormatException('KVS snapshot: bad $name folder');
      }
      final out = <String, String>{};
      for (final e in value.entries) {
        final key = e.key;
        final v = e.value;
        if (key is! String || v is! String) {
          throw FormatException('KVS snapshot: bad $name entry');
        }
        out[key] = v;
      }
      return out;
    }

    return KvsSnapshot(factory: folder('factory'), user: folder('user'));
  }
}

/// The device flash document: the factory board calibration (read-only to
/// the app) plus the app-writable load cell slots.
@immutable
class DeviceFlash {
  const new({
    required this.board,
    required this.slots,
    required this.kvs,
    required this.pgaGains,
  });

  final BoardCalibration board;
  final RigSlots slots;

  /// The raw store the typed halves were parsed from (session provenance).
  final KvsSnapshot kvs;

  /// The ADC's GAIN-register readback at read time. Retained so a re-read
  /// mid-link ([RigState.revertUserCalibration]) re-parses against the same
  /// gains without reaching back into the link manager.
  final List<double> pgaGains;

  /// Parse the typed board/slot halves out of a raw KVS snapshot. The board
  /// half ([BoardCalibration.fromKv]) is strict — its [FormatException] is
  /// caught here and becomes an [InvalidBoardCalibration], a board that
  /// streams raw counts with a warning instead of failing the connection. A
  /// torn User recalibration lands here: raw counts until the user reverts.
  /// The slot half ([RigSlots.fromKv]) is lenient (the app owns those keys: an
  /// unparseable slot reads as empty, the raw value stays visible in [kvs],
  /// and the next save reconciles the device). [pgaGains] is the ADC's
  /// GAIN-register readback for board-constant resolution — always present: an
  /// unreadable ADC config fails the connection upstream (see
  /// `BleLinkManager`).
  factory fromKvs(KvsSnapshot kvs, {required List<double> pgaGains}) {
    final BoardCalibration board;
    try {
      board = BoardCalibration.fromKv(
        kvs.factory,
        user: kvs.user,
        pgaGains: pgaGains,
      );
    } on FormatException catch (e) {
      return DeviceFlash(
        board: InvalidBoardCalibration(e.message),
        slots: RigSlots.fromKv(kvs.user),
        kvs: kvs,
        pgaGains: List.unmodifiableOf(pgaGains),
      );
    }
    return DeviceFlash(
      board: board,
      slots: RigSlots.fromKv(kvs.user),
      kvs: kvs,
      pgaGains: List.unmodifiableOf(pgaGains),
    );
  }
}
