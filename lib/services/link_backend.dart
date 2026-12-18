import 'dart:typed_data';

import '../models/device_flash.dart';

/// A feed-maintenance operation, serialized with other operations on its link.
typedef WithFeedPaused = Future<T> Function<T>(Future<T> Function() body);

/// The device-side operations of the active link: the flash document round
/// trip, the Settings-namespace device name, and KVS frame routing.
/// Implemented by `GattLinkBackend` (a real link's KVS channel) and by the
/// simulated demo device directly — the link manager delegates to whichever
/// backs the active link rather than branching on which kind of link it is.
/// A real link whose KVS channel can't come up never finishes connecting
/// (see `BleLinkManager`), so a backend on an established link is always
/// usable.
abstract interface class LinkBackend {
  /// Diff the load-cell slot keys (`lc0.cap`, ...) against [base], then SET/DEL
  /// only those app-owned keys. [reconcileAll] rewrites every desired slot key
  /// and deletes every other owned key after a possibly-partial earlier save.
  /// Returns the post-write snapshot used to verify normalization. Throws on
  /// failure — the caller keeps its pending edits.
  Future<KvsSnapshot> writeSlots(
    KvsSnapshot base,
    Map<String, String> lcKeys, {
    bool reconcileAll = false,
  });

  /// Delete the User-namespace calibration group (a user-initiated revert to
  /// the factory calibration). Deletes exactly the cal-group keys in [base] —
  /// never Factory keys, never slot keys. Returns the post-delete snapshot.
  /// Throws on refusal or when no User calibration remains.
  Future<KvsSnapshot> revertUserCalibration(KvsSnapshot base);

  /// Read the device KVS snapshot during connect-time setup.
  /// Empty folders when the device holds no keys (an unprovisioned unit).
  /// Throws on failure.
  Future<KvsSnapshot> readKvsSnapshot();

  /// Persist the Settings-namespace device name (null clears it — the
  /// device reverts to its factory name). True when the device accepted
  /// the change.
  Future<bool> storeDeviceName(String? name);

  /// The Settings-namespace device name, or null when unset.
  /// Throws on transport failure.
  Future<String?> readDeviceName();

  /// Route a KVS notification frame to the outstanding command. Unreachable
  /// on backends without a GATT notification path — throws there.
  void handleKvsFrame(Uint8List data);
}
