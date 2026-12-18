import 'dart:typed_data';

import '../models/device_flash.dart';
import 'kvs_client.dart';
import 'kvs_protocol.dart';
import 'link_backend.dart';

/// The GATT link's device-side backend: the per-link KVS channel with the
/// firmware-lock workaround — firmware answers KVS commands busy ('B') while
/// the ADC feed subscription holds the device lock, so doc/name operations
/// pause the feed via [withFeedPaused] (the resume guard lives with the
/// feed-owner that supplies the closure). The pause applies only while
/// streaming; the connect-time flash read runs before the feed subscription and
/// passes through.
class GattLinkBackend implements LinkBackend {
  new({required KvsClient client, required this.withFeedPaused})
    : _client = client,
      _transport = KvsFlashTransport(client);

  final KvsClient _client;
  final KvsFlashTransport _transport;

  /// Run a KVS operation with the ADC feed subscription briefly paused,
  /// supplied by the link manager (which owns the subscription).
  final WithFeedPaused withFeedPaused;

  @override
  Future<KvsSnapshot> writeSlots(
    KvsSnapshot base,
    Map<String, String> lcKeys, {
    bool reconcileAll = false,
  }) => withFeedPaused(() async {
    await _transport.writeSlots(base, lcKeys, reconcileAll: reconcileAll);
    return _transport.readKvsSnapshot();
  });

  @override
  Future<KvsSnapshot> revertUserCalibration(KvsSnapshot base) =>
      withFeedPaused(() async {
        await _transport.revertUserCalibration(base);
        return _transport.readKvsSnapshot();
      });

  @override
  Future<KvsSnapshot> readKvsSnapshot() =>
      withFeedPaused(_transport.readKvsSnapshot);

  @override
  Future<bool> storeDeviceName(String? name) => withFeedPaused(
    () => name == null
        ? _client.delete(kvsFolderSettings, kvsKeyDeviceName)
        : _client.set(kvsFolderSettings, kvsKeyDeviceName, name),
  );

  @override
  Future<String?> readDeviceName() =>
      withFeedPaused(() => _client.get(kvsFolderSettings, kvsKeyDeviceName));

  @override
  void handleKvsFrame(Uint8List data) => _client.handleNotification(data);
}

/// Document-level view of the device KVS: reads the folder-separated store
/// ([KvsSnapshot]) out of per-key reads, and executes pure write plans diffed
/// against a caller-supplied snapshot.
///
/// This is the per-key engine behind the slot contract: `RigState` keeps
/// working on slot maps and never sees the KVS command layer.
class KvsFlashTransport {
  new(this._client);

  final KvsClient _client;

  /// Read every key from the Factory and User folders. Throws on
  /// transport/protocol failure: a store that can't be read completely is
  /// not the device state, so the connect-time caller fails the connection
  /// and the save-time caller fails the save — no partial snapshot ever
  /// diverges silently from the device.
  Future<KvsSnapshot> readKvsSnapshot() async {
    final factory = <String, String>{};
    final user = <String, String>{};
    for (final folder in const [kvsFolderFactory, kvsFolderUser]) {
      final target = folder == kvsFolderFactory ? factory : user;
      final keys = await _client.listKeys(folder);
      for (final key in keys.keys) {
        final value = await _client.get(folder, key);
        // A key that vanished between IDX and GET means another writer
        // mutated the store mid-read — the reassembled snapshot would not
        // be coherent, so abort loudly.
        if (value == null) {
          throw StateError('KVS key "$key" vanished mid-read in $folder');
        }
        target[key] = value;
      }
    }
    return KvsSnapshot(factory: factory, user: user);
  }

  Future<void> _execute(List<KvsUserMutation> plan) async {
    for (final mutation in plan) {
      switch (mutation) {
        case KvsUserSet(:final key, :final value):
          if (!await _client.set(kvsFolderUser, key, value)) {
            throw StateError('KVS write rejected for $key');
          }
        case KvsUserDelete(:final key):
          // A rejected DEL means the key is already absent. SETs overwrite,
          // so both operations are safe to repeat after a partial failure.
          await _client.delete(kvsFolderUser, key);
      }
    }
  }

  /// Execute the slot-key diff against [base]. There is no cached snapshot to
  /// advance after each command: a failed attempt retains [base] in RigState,
  /// and its retry may repeat already-confirmed idempotent commands.
  Future<void> writeSlots(
    KvsSnapshot base,
    Map<String, String> lcKeys, {
    bool reconcileAll = false,
  }) async {
    await _execute(base.slotWritePlan(lcKeys, reconcileAll: reconcileAll));
  }

  /// Delete exactly the User calibration keys held by [base]. The caller reads
  /// back after the plan, so a device-side change cannot be adopted silently.
  Future<void> revertUserCalibration(KvsSnapshot base) async {
    await _execute(base.userCalRevertPlan());
  }
}
