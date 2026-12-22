import 'package:universal_ble/universal_ble.dart' show BleCharacteristicValue;

import '../models/device_flash.dart';
import '../models/device_info.dart';
import '../models/device_profile.dart';
import 'ble_link_state.dart';
import 'demo_calibration.dart';
import 'demo_signal_source.dart';
import 'link_backend.dart';
import 'link_session.dart';

/// The demo's synthetic device id (a real link's is the platform's).
const String demoDeviceId = 'demo_device';

/// The simulated demo device: a synthetic feed, factory calibration, and an
/// in-memory settings round trip, for running the app without hardware.
/// Implements [LinkConnector] (spawning one [LinkAttempt] per connect while
/// retaining flash/name edits across reconnects) and [LinkBackend].
class DemoDevice implements LinkConnector, LinkBackend {
  String get deviceId => demoDeviceId;

  String get displayName => 'Demo Device';

  /// The demo's identity (real links read theirs from the Device Information
  /// service in post-connect setup).
  final DeviceInfo identity = const DeviceInfo(
    manufacturer: 'K3 Engineering',
    model: 'Dynamite Sampler Demo',
    serial: 'DEMO00000000',
    hardwareRev: 'demo',
    firmwareRev: 'demo',
    frameworkRev: 'ESP-IDF demo',
  );

  /// The demo chain is Pro-like: AFE 101x, PGA 1x on every channel.
  final List<double> pgaGains = List.filled(kAdcChannelCount, 1.0);

  /// The demo feed's rate — its analogue of the config readback's sample rate
  /// on real links.
  int get sampleRateHz => DemoSignalSource.sampleRateHz;

  /// The flash snapshot, mutable so "Save to device" round-trips (a reconnect
  /// serves whatever was last written). Writes hit the slot keys only —
  /// mirroring the real transport, the demo's board half is read-only.
  KvsSnapshot _kvs = demoKvs;

  /// The demo's stored name — the same round-trip rationale as [_kvs].
  String? _storedName;

  DemoSignalSource? _source;

  @override
  LinkAttempt startAttempt() => _DemoLinkAttempt(this);

  void dispose() => _source?.stop();

  // -- LinkBackend ------------------------------------------------------------

  @override
  Future<KvsSnapshot> writeSlots(
    KvsSnapshot base,
    Map<String, String> lcKeys, {
    bool reconcileAll = false,
  }) async {
    // Planning validates the keys and supplies the same base-diff contract as
    // a real link; the in-memory device can apply the resulting state at once.
    base.slotWritePlan(lcKeys, reconcileAll: reconcileAll);
    return _kvs = _kvs.withUserSlots(lcKeys);
  }

  @override
  Future<KvsSnapshot> revertUserCalibration(KvsSnapshot base) async {
    base.userCalRevertPlan();
    return _kvs = _kvs.withoutUserCalGroup();
  }

  @override
  Future<KvsSnapshot> readKvsSnapshot() async => _kvs;

  @override
  Future<bool> storeDeviceName(String? name) async {
    _storedName = name;
    return true;
  }

  @override
  Future<String?> readDeviceName() async => _storedName;
}

class _DemoLinkAttempt implements LinkAttempt {
  new(this._demo);

  final DemoDevice _demo;
  bool _disposed = false;
  bool _feedOpen = false;

  @override
  String get deviceId => _demo.deviceId;

  @override
  String get advertisedName => _demo.displayName;

  @override
  bool get isSimulated => true;

  @override
  Future<void> connect() async {}

  @override
  Future<ConnectedSession> setup(SetupCallbacks callbacks) async {
    if (_disposed) throw const AttemptAbortedException();
    callbacks.onMtu(null);
    callbacks.onDeviceInfo(_demo.identity);
    callbacks.onPhase(SetupPhase.readingConstants);
    callbacks.onStoredName(_demo._storedName);
    final flash = DeviceFlash.fromKvs(_demo._kvs, pgaGains: _demo.pgaGains);
    callbacks.onFlash(_demo, flash);
    callbacks.onPhase(SetupPhase.subscribing);

    final source = _demo._source ??= DemoSignalSource();
    source.start((packet) {
      if (!_disposed && _feedOpen) callbacks.onAdcData(packet);
    });

    return ConnectedSession(
      deviceInfo: _demo.identity,
      mtu: null,
      storedName: _demo._storedName,
      sampleRateHz: _demo.sampleRateHz,
      backend: _demo,
      readRssi: null,
      runOta: null,
      enableFeedDelivery: () {
        if (!_disposed) _feedOpen = true;
      },
    );
  }

  @override
  void handleNotification(BleCharacteristicValue update) {}

  @override
  void abortLocal() {
    _disposed = true;
    _feedOpen = false;
    _demo._source?.stop();
  }

  @override
  Future<void> closePlatform() async {
    _demo._source?.stop();
  }
}
