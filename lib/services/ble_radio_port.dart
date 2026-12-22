import 'dart:async';
import 'dart:typed_data';

import 'package:meta/meta.dart';
import 'package:universal_ble/universal_ble.dart';

/// Platform events delivered by [BleRadioPort].
@immutable
sealed class RadioEvent {
  const new();
}

final class RadioAvailabilityChanged extends RadioEvent {
  const new(this.state);

  final AvailabilityState state;
}

final class RadioScanResult extends RadioEvent {
  const new(this.device);

  final BleDevice device;
}

final class RadioConnectionChanged extends RadioEvent {
  const new(this.change);

  final BleConnectionChange change;
}

final class RadioConnectionParametersChanged extends RadioEvent {
  const new(this.change);

  final BleConnectionParametersChange change;
}

final class RadioCharacteristicValueChanged extends RadioEvent {
  const new(this.value);

  final BleCharacteristicValue value;
}

/// Injectable platform seam over `universal_ble`'s static global API.
/// Wrapping the static callbacks into a single [Stream] lets [BleLinkManager]
/// detach cleanly on disposal/hot-restart and lets tests inject a fake radio.
abstract interface class BleRadioPort {
  /// Synchronous broadcast stream of platform callbacks.
  Stream<RadioEvent> get events;

  /// Attach platform callbacks and trigger the initial availability query.
  void start();

  Future<AvailabilityState> getAvailabilityState();

  Future<void> requestPermissions();

  bool get supportsBluetoothEnableApi;

  Future<void> enableBluetooth({required Duration timeout});

  Future<void> startScan({required ScanFilter scanFilter});

  Future<void> stopScan();

  Future<BleDevice> requestDevice({
    required ScanFilter scanFilter,
    required PickerPlatformConfig platformConfig,
  });

  Future<void> connect(String deviceId, {required Duration timeout});

  Future<void> disconnect(String deviceId, {required Duration timeout});

  void clearQueue(String deviceId);

  Future<int> requestMtu(String deviceId, int expectedMtu);

  Future<List<BleService>> discoverServices(String deviceId);

  Future<Uint8List> read(
    String deviceId,
    String service,
    String characteristic,
  );

  Future<void> write(
    String deviceId,
    String service,
    String characteristic,
    Uint8List value,
  );

  Future<void> subscribeNotifications(
    String deviceId,
    String service,
    String characteristic,
  );

  Future<void> unsubscribe(
    String deviceId,
    String service,
    String characteristic, {
    Duration? timeout,
  });

  Future<int> readRssi(String deviceId);

  /// Detach platform callbacks owned by this port and close [events].
  void dispose();
}

/// Production [BleRadioPort] backed by [UniversalBle].
class UniversalBleRadioPort implements BleRadioPort {
  /// Tracks the latest started instance so an older generation's [dispose]
  /// never detaches a newer instance's callbacks.
  static UniversalBleRadioPort? _active;

  final StreamController<RadioEvent> _events =
      StreamController<RadioEvent>.broadcast(sync: true);
  bool _disposed = false;

  @override
  Stream<RadioEvent> get events => _events.stream;

  void _emit(RadioEvent event) {
    if (_disposed) return;
    _events.add(event);
  }

  @override
  void start() {
    if (_disposed) return;
    _active = this;
    // The package's default queue is `auto` (per-device on Android/Web/Linux,
    // parallel elsewhere). Explicit `perDevice` regardless: a command stuck
    // against a half-torn-down device (common on web when the user rapidly
    // connects/disconnects) must serialize onto that device's queue, not block
    // and serially time out every later command — under the old `global`
    // default that produced a storm of 10s "Future not completed" failures.
    UniversalBle.queueType = QueueType.perDevice;
    // Default is 10 s; a hung web GATT promise should surface sooner.
    UniversalBle.timeout = const Duration(seconds: 5);
    UniversalBle.onScanResult = (device) => _emit(RadioScanResult(device));
    UniversalBle.onConnectionChange = (change) =>
        _emit(RadioConnectionChanged(change));
    UniversalBle.onConnectionParametersChange = (change) =>
        _emit(RadioConnectionParametersChanged(change));
    UniversalBle.onValueChange = (value) =>
        _emit(RadioCharacteristicValueChanged(value));
    // Assigning onAvailabilityChange also initiates the initial query.
    UniversalBle.onAvailabilityChange = (state) =>
        _emit(RadioAvailabilityChanged(state));
  }

  @override
  Future<AvailabilityState> getAvailabilityState() =>
      UniversalBle.getBluetoothAvailabilityState();

  @override
  Future<void> requestPermissions() => UniversalBle.requestPermissions();

  @override
  bool get supportsBluetoothEnableApi =>
      BleCapabilities.supportsBluetoothEnableApi;

  @override
  Future<void> enableBluetooth({required Duration timeout}) =>
      UniversalBle.enableBluetooth(timeout: timeout);

  @override
  Future<void> startScan({required ScanFilter scanFilter}) =>
      UniversalBle.startScan(scanFilter: scanFilter);

  @override
  Future<void> stopScan() => UniversalBle.stopScan();

  @override
  Future<BleDevice> requestDevice({
    required ScanFilter scanFilter,
    required PickerPlatformConfig platformConfig,
  }) => UniversalBle.requestDevice(
    scanFilter: scanFilter,
    platformConfig: platformConfig,
  );

  @override
  Future<void> connect(String deviceId, {required Duration timeout}) =>
      UniversalBle.connect(deviceId, timeout: timeout);

  @override
  Future<void> disconnect(String deviceId, {required Duration timeout}) =>
      UniversalBle.disconnect(deviceId, timeout: timeout);

  @override
  void clearQueue(String deviceId) => UniversalBle.clearQueue(deviceId);

  @override
  Future<int> requestMtu(String deviceId, int expectedMtu) =>
      UniversalBle.requestMtu(deviceId, expectedMtu);

  @override
  Future<List<BleService>> discoverServices(String deviceId) =>
      UniversalBle.discoverServices(deviceId);

  @override
  Future<Uint8List> read(
    String deviceId,
    String service,
    String characteristic,
  ) => UniversalBle.read(deviceId, service, characteristic);

  @override
  Future<void> write(
    String deviceId,
    String service,
    String characteristic,
    Uint8List value,
  ) => UniversalBle.write(deviceId, service, characteristic, value);

  @override
  Future<void> subscribeNotifications(
    String deviceId,
    String service,
    String characteristic,
  ) => UniversalBle.subscribeNotifications(deviceId, service, characteristic);

  @override
  Future<void> unsubscribe(
    String deviceId,
    String service,
    String characteristic, {
    Duration? timeout,
  }) => UniversalBle.unsubscribe(
    deviceId,
    service,
    characteristic,
    timeout: timeout,
  );

  @override
  Future<int> readRssi(String deviceId) => UniversalBle.readRssi(deviceId);

  @override
  void dispose() {
    if (_disposed) return;
    _disposed = true;
    if (identical(_active, this)) {
      _active = null;
      UniversalBle.onScanResult = null;
      UniversalBle.onAvailabilityChange = null;
      UniversalBle.onConnectionChange = null;
      UniversalBle.onConnectionParametersChange = null;
      UniversalBle.onValueChange = null;
    }
    unawaited(_events.close());
  }
}
