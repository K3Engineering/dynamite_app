import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:meta/meta.dart';
import 'package:universal_ble/universal_ble.dart';

import 'app_events.dart';
import 'adc_protocol.dart';
import 'bt_device_config.dart';
import '../models/bt_scan.dart';
import 'ota_client.dart';
import 'device_freshness_ticker.dart';
import 'link_backend.dart';
import 'link_transport.dart';
import '../models/device_flash.dart';
import '../models/device_info.dart';
import '../models/device_name.dart';
import 'firmware_link.dart';
import '../utils/future_chain.dart';
import '../utils/log.dart';

/// Why a connect attempt failed; the Devices row renders the hint.
enum ConnectFailureKind {
  /// Platform refused the connect. On web usually a stale device handle (a
  /// row left from an earlier session; universal_ble wraps the NetworkError
  /// as unknownError) — rescan + repick mints a fresh handle.
  failed,

  /// Exceeded [BleLinkManager.connectTimeout]; the platform attempt may still
  /// land late (see the unwanted-link guard in [_onConnectionChange]).
  timeout,
}

/// The latest connect result for a device, shown as the row hint. At most one
/// per device: a connect attempt clears it, and before the next attempt only
/// one of the three can be recorded.
@immutable
sealed class DeviceOutcome {
  const new();
}

final class ConnectRefused extends DeviceOutcome {
  const new(this.kind);

  final ConnectFailureKind kind;
}

final class SetupFailed extends DeviceOutcome {
  const new(this.detail);

  final String detail;
}

final class Disconnected extends DeviceOutcome {
  const new(this.error);

  final String error;
}

/// Packet sizes count malformed packets too.
class LinkTelemetry {
  int? rssi;
  int? minAdcPacketBytes;
  int? maxAdcPacketBytes;
}

class LinkInfo {
  new(this.transport);

  final LinkTransport transport;
  final LinkTelemetry telemetry = LinkTelemetry();

  String? storedName;
  DeviceInfo? deviceInfo;
  int? mtu;
}

sealed class Link {
  const new();

  BtLinkState get state;
}

final class NoLink extends Link {
  const new();

  @override
  BtLinkState get state => BtLinkState.idle;
}

/// A phase that owns a platform handle, including while closing or releasing.
sealed class BoundLink extends Link {
  const new(this.transport);

  final LinkTransport transport;

  String get platformDeviceId => transport.deviceId;

  String get displayName => transport.displayName.isEmpty
      ? transport.deviceId
      : transport.displayName;
}

final class Connecting extends BoundLink {
  new(super.transport);

  @override
  BtLinkState get state => BtLinkState.connecting;
}

/// A link with the metadata collected after connecting.
sealed class ConfiguredLink extends BoundLink {
  new(this.info) : super(info.transport);

  final LinkInfo info;

  @override
  String get displayName => info.storedName ?? super.displayName;
}

enum SetupPhase {
  connected(BtLinkState.connected),
  readingConstants(BtLinkState.readingConstants),
  subscribing(BtLinkState.subscribing);

  new(this.state);

  final BtLinkState state;
}

final class SettingUp extends ConfiguredLink {
  new(super.info, this.phase);

  SetupPhase phase;

  @override
  BtLinkState get state => phase.state;
}

final class Ready extends ConfiguredLink {
  new(super.info);

  @override
  BtLinkState get state => BtLinkState.streaming;
}

final class Closing extends BoundLink {
  new(super.transport);

  @override
  BtLinkState get state => BtLinkState.disconnecting;
}

/// Background platform release after a failed or broken link. Its outcome is
/// already known and no user-initiated disconnect is in flight, so screens see
/// the idle state while [linkBusy], [canConnectTo], and [canStartScan] still
/// wait for the platform close to settle before admitting a replacement link.
final class Releasing extends BoundLink {
  new(super.transport);

  @override
  BtLinkState get state => BtLinkState.releasing;
}

/// Chrome signals picker dismissal with UserCancelledDialogError /
/// DeviceNotFoundError; Bluefy with a BrowserError carrying its own cancel
/// code. flutter_web_bluetooth rethrows these verbatim but does NOT re-export
/// the classes, so they can't be caught by type without a direct dependency
/// on the web-only package; match the toString prefix ("$errorName: …")
/// instead. A BrowserError wrapping a SecurityError (permissions-policy
/// denial) is a genuine failure. Trade-off: any other genuine BrowserError
/// is swallowed as a dismissal.
bool isWebPickerDismissal(Object e) {
  final s = e.toString();
  return s.startsWith('UserCancelledDialogError') ||
      s.startsWith('DeviceNotFoundError') ||
      (s.startsWith('BrowserError') && !s.contains('SecurityError'));
}

typedef _WebEmbargo = ({DateTime until, bool pickerClears});

final class _StaleSetup implements Exception {
  const new();
}

/// The read state and its separately held maintenance companion from
/// [BleLinkManager.create].
class BleLinkAccess {
  const new({required this.link, required this.maintenance});

  final BleLinkManager link;
  final BleLinkMaintenance maintenance;
}

/// Unguarded operations that interrupt the live feed or device connection.
/// Kept separate from [BleLinkManager] so callers reach them only through
/// `DeviceSessionGate`.
class BleLinkMaintenance {
  // Private constructors cannot use the lint's `new` shorthand.
  // ignore: unnecessary_type_name_in_constructor
  BleLinkMaintenance._(this._link);

  final BleLinkManager _link;

  Future<void> startScan() => _link._startScan();

  Future<bool> setDeviceName(String name) => _link._setDeviceName(name);

  Future<T> runOta<T>(Future<T> Function(OtaClient client) body) =>
      _link._runOta(body);
}

/// The BLE link state machine: adapter availability, scanning, connect /
/// post-connect setup / disconnect, the web reconnect-settle embargo
/// ([reconnectSettleDelay]), and live RSSI polling.
///
/// Owns only the link: feed bytes and the parsed flash leave through
/// [_onAdcData]/[onDeviceFlash], and recording observes this notifier (see
/// [RecordingController]).
class BleLinkManager extends ChangeNotifier implements FirmwareLink {
  /// Builds the read model and its separately-held maintenance capability.
  static BleLinkAccess create({
    required AppEvents events,
    required void Function(
      String deviceId,
      String deviceName,
      LinkBackend backend,
      DeviceFlash flash,
    )
    onDeviceFlash,
    required void Function(Uint8List data) onAdcData,
    required void Function(int sampleRateHz) onSampleRate,
    LinkTransport? demo,
    bool isWeb = kIsWeb,
    DateTime Function()? now,
  }) {
    final link = BleLinkManager._(
      events: events,
      onDeviceFlash: onDeviceFlash,
      onAdcData: onAdcData,
      onSampleRate: onSampleRate,
      demo: demo,
      isWeb: isWeb,
      now: now,
    );
    return BleLinkAccess(link: link, maintenance: BleLinkMaintenance._(link));
  }

  /// universal_ble's disconnect() applies this timeout to its own completer
  /// over the connection-event stream, then drives [_onConnectionChange]
  /// (even in the already-disconnected case).
  static const Duration disconnectTimeout = Duration(milliseconds: 2500);

  /// connect() bypasses the package's command queue — [UniversalBle.timeout]
  /// does NOT cover it — and defaults to 60 s. A timed-out attempt may still
  /// complete late; see the unwanted-link guard in [_onConnectionChange].
  static const Duration connectTimeout = Duration(seconds: 5);

  static const Duration rssiPollInterval = Duration(seconds: 2);

  static const Duration deviceStaleAfter = Duration(seconds: 10);

  /// Web Bluetooth needs time after both live-link teardown and cancellation
  /// of a pending connect. universal_ble_web reserves a cancelled device for
  /// 5 s, so a retry in that window is rejected even if the picker supplies a
  /// fresh-looking result. The app uses the same conservative wall-clock
  /// embargo after live-link teardown and connect cancellation; native needs
  /// neither wait.
  static const Duration reconnectSettleDelay = Duration(seconds: 5);

  /// Per-device "do not reconnect before" embargo. universal_ble_web reserves
  /// a cancelled pending connect for 5 s; that reservation survives a picker
  /// result, while the settling period after a live-link teardown does not.
  final Map<String, _WebEmbargo> _webEmbargo = {};

  bool reconnectPendingFor(String deviceId) {
    final embargo = _webEmbargo[deviceId];
    return embargo != null && embargo.until.isAfter(_now());
  }

  /// Whether [deviceId] can be connected right now: no link in flight and no
  /// reconnect-settle embargo pending for it. Embargoes are per device, so a
  /// pending one blocks only that device; simulated transports are never
  /// stamped, so the demo device is never embargoed. Both the Devices tab's
  /// Connect buttons and [_beginConnect] gate on this.
  bool canConnectTo(String deviceId) =>
      !linkBusy && !reconnectPendingFor(deviceId);

  Timer? _reconnectPoke;

  AvailabilityState _adapterState = AvailabilityState.unknown;

  /// universal_ble's Android availability reflects radio power, not runtime
  /// permission. Apple already includes permission in [_adapterState].
  bool _permissionDenied = false;

  AvailabilityState get bluetoothState {
    if (_adapterState == AvailabilityState.unsupported) {
      return AvailabilityState.unsupported;
    }
    if (_permissionDenied || _adapterState == AvailabilityState.unauthorized) {
      return AvailabilityState.unauthorized;
    }
    return _adapterState;
  }

  final Map<String, DiscoveredDevice> _devices = {};
  List<DiscoveredDevice> get devices => List.unmodifiableOf(_devices.values);

  bool _isScanning = false;
  bool get isScanning => _isScanning;

  /// Driven from the [_onConnectionChange] callback, not from
  /// [UniversalBle.getConnectionState]: that is a one-shot query, so
  /// tracking state through it would mean polling.
  Link _link = const NoLink();

  /// Last connect result by device, shown as the row hint. Cleared when a new
  /// attempt begins. A [ConnectRefused] also clears when a scan re-finds the
  /// device (a fresh handle moots it); [SetupFailed]/[Disconnected] describe
  /// the link and survive a re-find.
  final Map<String, DeviceOutcome> _outcomes = {};

  DeviceOutcome? outcomeFor(String deviceId) => _outcomes[deviceId];

  /// Last proof-of-life per device (ms since epoch): a provably-up GATT link,
  /// or on native the latest advert (see [lastAliveMs]). Simulated links never
  /// stamp.
  final Map<String, int> _lastAliveMs = {};

  int? lastAliveMs(String deviceId) {
    final stamp = _lastAliveMs[deviceId];
    // Web scan results are picker picks, not adverts.
    if (isWeb) return stamp;
    final scanTs = _devices[deviceId]?.timestamp;
    if (stamp == null) return scanTs;
    if (scanTs == null) return stamp;
    return stamp > scanTs ? stamp : scanTs;
  }

  void _stampAlive(LinkTransport transport) {
    if (transport.deviceId.isEmpty || transport.isSimulated) return;
    _lastAliveMs[transport.deviceId] = nowMs;
  }

  /// Presentation timestamp from the same clock used for device freshness.
  int get nowMs => _now().millisecondsSinceEpoch;

  /// Feed subscribed. Not proof of data flow — see deriveFeedHealth.
  bool get isStreaming => _link is Ready;

  /// True during post-connect setup and while streaming.
  bool get isLinkUp => _link is ConfiguredLink;

  /// Screen-facing lifecycle. [Releasing] still owns a platform handle and
  /// keeps [linkBusy] true, but has no active device for screens to display.
  BtLinkState get linkState =>
      _link.state == BtLinkState.releasing ? BtLinkState.idle : _link.state;

  /// A link transition is in flight. The per-device reconnect embargo is NOT
  /// folded in — callers deciding whether a given device can be connected
  /// must use [canConnectTo].
  bool get linkBusy => _link.state != BtLinkState.idle;

  @override
  String get connectedDeviceId => switch (_link) {
    final ConfiguredLink link => link.platformDeviceId,
    _ => '',
  };

  String get activeDeviceId => switch (_link) {
    NoLink() || Releasing() => '',
    final BoundLink link => link.platformDeviceId,
  };

  /// A denied permission remains actionable: [_startScan] rechecks it. No BLE
  /// support does not.
  bool get canStartScan =>
      (!linkBusy || isStreaming) &&
      bluetoothState != AvailabilityState.unsupported;

  String get connectedDeviceName => switch (_link) {
    NoLink() || Releasing() => '',
    final BoundLink link => link.displayName,
  };

  LinkInfo? get _activeInfo => switch (_link) {
    final ConfiguredLink link => link.info,
    _ => null,
  };

  String? get connectedStoredDeviceName => _activeInfo?.storedName;

  @override
  DeviceInfo? get connectedDeviceInfo => _activeInfo?.deviceInfo;

  int? get negotiatedMtu => _activeInfo?.mtu;

  int? get minAdcPacketBytes => _activeInfo?.telemetry.minAdcPacketBytes;

  int? get maxAdcPacketBytes => _activeInfo?.telemetry.maxAdcPacketBytes;

  int? get connectedRssi => switch (_link) {
    final Ready link => link.info.telemetry.rssi,
    _ => null,
  };

  /// Web throws notImplemented for UniversalBle.readRssi.
  bool get _supportsRssi => !isWeb;

  /// On web scan results never carry RSSI: the "scan" is Chrome's
  /// requestDevice() picker, which has no RSSI, and the only other path
  /// (watchAdvertisements) is flag-gated and abandoned by Chrome.
  bool get supportsScanRssi => !isWeb;

  Timer? _rssiPollTimer;

  /// Rebuilds relative device ages without notifying link-state listeners.
  late final DeviceFreshnessTicker freshness;

  void Function(Uint8List data) _onAdcData;

  /// A flash document, its identity, and its originating backend arrived
  /// during connect-time setup. Runs while the link is still [SettingUp] so
  /// [RigState.boardCalibration] exists by the first streaming notification.
  final void Function(
    String deviceId,
    String deviceName,
    LinkBackend backend,
    DeviceFlash flash,
  )
  onDeviceFlash;

  void Function(int sampleRateHz) _onSampleRate;

  @override
  bool get linkIsSimulated => switch (_link) {
    final ConfiguredLink link => link.transport.isSimulated,
    _ => false,
  };

  final AppEvents _events;

  /// Null only in tests.
  final LinkTransport? _demo;

  /// Platform/clock seams for lifecycle tests on a VM.
  final bool isWeb;
  final DateTime Function() _now;

  /// Run [body] as an OTA flash session against the live link. A body that
  /// RETURNS had its image accepted — the device reboots into it ~0.5 s later
  /// (see [OtaClient.flash]) — so the link is then closed without a manual-
  /// disconnect timeout notice. A body that THROWS keeps the link (nothing
  /// rebooted): the feed resumes and the error reaches the caller.
  Future<T> _runOta<T>(Future<T> Function(OtaClient client) body) {
    final link = _link;
    if (link is! Ready) {
      throw StateError('OTA requires a ready device');
    }
    final transport = link.transport;
    return transport.runOta((client) async {
      final result = await body(client);
      // The reboot may already have dropped or begun closing the link; only
      // the still-live link this session started needs a local close.
      if (identical(_link, link)) {
        await _closePlatformLink(link);
      }
      return result;
    });
  }

  /// Firmware rejects KVS commands while the feed's subscription holds the
  /// device lock, so doc writes (and the verifying re-read) unsubscribe, run,
  /// resubscribe. Firmware taskBlePublishAdcBuffer does not advance its local
  /// sample counter while ADC acquisition is stopped, so the pause itself need
  /// not create a decoder gap.
  Future<T> _withFeedPaused<T>(
    LinkTransport transport,
    FutureChain feedMaintenance,
    Future<T> Function() body,
  ) => feedMaintenance.run(() => _feedPausedEnvelope(transport, body));

  /// The firmware releases its device lock inside the CCC-write callback,
  /// ahead of the unsubscribe's completion — but only when the platform
  /// actually ordered and awaited the descriptor write. A KVS write that
  /// lands before release gets a busy response; if NimBLE cannot allocate the
  /// response mbuf, no notification arrives and the command times out instead.
  /// 300 ms is a guess, not measured.
  static const Duration _feedPauseSettle = Duration(milliseconds: 300);

  Future<T> _feedPausedEnvelope<T>(
    LinkTransport transport,
    Future<T> Function() body,
  ) async {
    // Connect-time reads run before the feed exists, so they pass through;
    // only a live Ready link pauses its own feed. Anything else is stale work
    // for a torn-down link and fails before reaching the platform.
    final ready = switch (_link) {
      final SettingUp link when identical(link.transport, transport) => null,
      final Ready link when identical(link.transport, transport) => link,
      _ => throw StateError('KVS/OTA operation on a torn-down link'),
    };
    if (ready == null) return body();

    // A failed pause/resume leaves the live feed (and this link's GATT channel)
    // in an unknown state: end the link instead of reporting streaming on a
    // dead feed.
    Future<void> feedStep(Future<void> Function() step) async {
      try {
        await step();
      } catch (_) {
        await _releaseBrokenLink(ready);
        rethrow;
      }
    }

    await feedStep(ready.transport.unsubscribeFromAdcFeed);
    await Future.pause(_feedPauseSettle);
    if (!identical(_link, ready)) {
      throw StateError('KVS/OTA operation on a torn-down link');
    }
    try {
      return await body();
    } finally {
      if (identical(_link, ready)) {
        await feedStep(ready.transport.subscribeToAdcFeed);
      }
    }
  }

  Future<void> _releaseBrokenLink(Ready expected) async {
    if (!identical(_link, expected)) return;
    _events.emit(BleConnectionLost(expected.displayName));
    await _closePlatformLink(expected, releasing: true);
  }

  void _onKvsBroken(BleLinkTransport transport) {
    final link = _link;
    // During setup the ordinary setup-failure path owns teardown and its
    // outcome. A stale client must never tear down a replacement link.
    if (link is Ready && identical(link.transport, transport)) {
      unawaited(_releaseBrokenLink(link));
    }
  }

  /// Read the device's current TX power. Throws when no device is streaming or
  /// the link is torn down while the read is in flight.
  Future<int> readTxPowerDbm() async {
    final link = _link;
    if (link is! Ready) {
      throw StateError('readTxPowerDbm with no device streaming');
    }
    final dbm = await link.transport.readTxPowerDbm();
    if (!identical(_link, link)) {
      throw StateError('TX power read finished on a torn-down link');
    }
    return dbm;
  }

  /// Set the device's TX power without pausing the feed. Throws when no
  /// device is streaming or the device rejects the write.
  Future<void> setTxPowerDbm(int dbm) async {
    final link = _link;
    if (link is! Ready) {
      throw StateError('setTxPowerDbm with no device streaming');
    }
    await link.transport.setTxPowerDbm(dbm);
  }

  /// Input is trimmed; empty (post-trim) CLEARS the name. Returns false when
  /// the device rejects the write, the transport fails, or the link drops.
  /// Throws on invalid input or no ready link.
  @useResult
  Future<bool> _setDeviceName(String name) async {
    final link = _link;
    if (link is! Ready) {
      throw StateError('setDeviceName with no device connected');
    }
    final trimmed = name.trim();
    if (trimmed.isNotEmpty && !isValidDeviceName(trimmed)) {
      throw ArgumentError.value(name, 'name', 'invalid device name');
    }
    final stored = trimmed.isEmpty ? null : trimmed;
    final bool ok;
    try {
      ok = await link.transport.backend!.storeDeviceName(stored);
    } catch (_) {
      return false;
    }
    if (!identical(_link, link)) return false;
    if (ok) {
      link.info.storedName = stored;
      notifyListeners();
    }
    return ok;
  }

  // Private constructor needs the type name for the lint's `new` shorthand.
  // ignore: unnecessary_type_name_in_constructor
  BleLinkManager._({
    required this._events,
    required this.onDeviceFlash,
    required this._onAdcData,
    required this._onSampleRate,
    this._demo,
    this.isWeb = kIsWeb,
    DateTime Function()? now,
  }) : _now = now ?? DateTime.now {
    // The package's default queue is `auto` (per-device on Android/Web/Linux,
    // parallel elsewhere). Explicit `perDevice` regardless: a command stuck
    // against a half-torn-down device (common on web when the user rapidly
    // connects/disconnects) must serialize onto that device's queue, not block
    // and serially time out every later command — under the old `global`
    // default that produced a storm of 10s "Future not completed" failures.
    UniversalBle.queueType = QueueType.perDevice;
    // Default is 10 s; a hung web GATT promise should surface sooner.
    UniversalBle.timeout = const Duration(seconds: 5);
    UniversalBle.onScanResult = _onScanResult;
    UniversalBle.onAvailabilityChange = _onBluetoothAvailabilityChanged;
    UniversalBle.onConnectionChange = _onConnectionChange;
    UniversalBle.onConnectionParametersChange = _onConnectionParametersChange;
    UniversalBle.onValueChange = _onValueChange;

    freshness = DeviceFreshnessTicker(
      source: this,
      hasDevices: () => _devices.isNotEmpty,
    );

    // Assigning onAvailabilityChange above also initiates the initial query.
  }

  Future<void> _updateBluetoothState() async {
    _adapterState = await UniversalBle.getBluetoothAvailabilityState();
    _applyBluetoothState();
  }

  void _applyBluetoothState() {
    if (bluetoothState == AvailabilityState.poweredOff ||
        bluetoothState == AvailabilityState.unauthorized) {
      _isScanning = false;
      _devices.clear();
    }
    notifyListeners();
  }

  /// [UniversalBle.timeout] (5 s) is shorter than a human reading a dialog.
  static const Duration _enableDialogTimeout = Duration(minutes: 2);

  /// A dismissed enable dialog completes normally with the radio still off.
  /// Call [_ensureBlePermissions] first: Android rejects the enable intent
  /// without BLUETOOTH_CONNECT.
  Future<void> _requestEnableBluetooth() async {
    if (BleCapabilities.supportsBluetoothEnableApi) {
      await UniversalBle.enableBluetooth(timeout: _enableDialogTimeout);
    }
    await _updateBluetoothState();
  }

  /// Requests the OS runtime permission. A denial is an expected state change,
  /// not a scan error: the UI then directs the user to system settings.
  Future<bool> _ensureBlePermissions() async {
    try {
      await UniversalBle.requestPermissions();
      _permissionDenied = false;
      return true;
    } on UniversalBleException catch (e) {
      if (e.code == UniversalBleErrorCode.notSupported ||
          e.code == UniversalBleErrorCode.operationInProgress) {
        rethrow;
      }
    }
    final denied = !await UniversalBle.hasPermissions();
    if (denied) {
      _permissionDenied = true;
      _applyBluetoothState();
    }
    return !denied;
  }

  void _onScanResult(BleDevice result) => _recordScanResult(result);

  DiscoveredDevice _recordScanResult(BleDevice result) {
    // Plain ADV packets often omit the name (it may only ride in the
    // SCAN_RSP) and some stacks deliver each PDU as a separate callback, so a
    // nameless re-advertisement must not blank the row title.
    final existing = _devices[result.deviceId];
    final mapped = DiscoveredDevice(
      deviceId: result.deviceId,
      name: result.name ?? existing?.name,
      rssi: result.rssi,
      timestamp: result.timestamp,
    );
    _devices[mapped.deviceId] = mapped;
    // A re-discovered device is a fresh platform handle.
    if (_outcomes[mapped.deviceId] is ConnectRefused) {
      _outcomes.remove(mapped.deviceId);
    }
    notifyListeners();
    return mapped;
  }

  void _onBluetoothAvailabilityChanged(AvailabilityState state) {
    _adapterState = state;
    _applyBluetoothState();
  }

  Future<void> _stopScan() async {
    await UniversalBle.stopScan();
    _isScanning = false;
    notifyListeners();
  }

  Future<void> _startScan() async {
    if (bluetoothState == AvailabilityState.unsupported) return;
    // Do this even when Android's adapter is powered on: its availability
    // query says nothing about whether the first runtime request is needed.
    if (!isWeb && !await _ensureBlePermissions()) return;
    if (bluetoothState != AvailabilityState.poweredOn) {
      if (!isWeb) await _requestEnableBluetooth();
      if (bluetoothState != AvailabilityState.poweredOn) {
        return;
      }
    }
    if (!canStartScan) return;
    await disconnectSelectedDevice();
    // Web picker results stay connectable for the page session, so unlike a
    // native advertisement scan a new picker does not clear earlier rows.
    final previousDevices = Map<String, DiscoveredDevice>.of(_devices);
    if (!isWeb) {
      _devices.clear();
    }
    _isScanning = true;
    notifyListeners();
    try {
      if (isWeb) {
        final result = await UniversalBle.requestDevice(
          scanFilter: ScanFilter(withServices: [btServiceId]),
          platformConfig: PickerPlatformConfig(
            // Web Bluetooth gates GATT access per service: anything touched
            // over GATT beyond the picker-filter service must be declared here.
            web: WebOptions(
              optionalServices: [
                btServiceId,
                btSvcDeviceInfo,
                otaServiceId,
                btSvcTxPower,
                btSvcTxPowerSet,
              ],
            ),
          ),
        );
        // A picker is not a scan session. End it before connecting so the
        // native-only "stop scanning before connect" path below stays native.
        _isScanning = false;
        final device = _recordScanResult(result);
        unawaited(_connectPickedWebDevice(device));
      } else {
        await UniversalBle.startScan(
          scanFilter: ScanFilter(withServices: [btServiceId]),
        );
      }
    } catch (e) {
      // Plain catch: the web picker errors are Errors, not Exceptions.
      _isScanning = false;
      _devices
        ..clear()
        ..addAll(previousDevices);
      notifyListeners();
      if (isWeb && isWebPickerDismissal(e)) {
        debugPrint('Device picker closed without a selection: $e');
        return;
      }
      rethrow;
    } finally {
      if (isWeb) _isScanning = false;
    }
    notifyListeners();
  }

  /// Stop an active scan. Safe in every mode: it never interrupts the link.
  Future<void> stopScan() => _stopScan();

  /// Re-check a denied permission after returning from system settings.
  /// Platforms without a runtime Bluetooth permission never take this path.
  Future<void> refreshPermissionState() async {
    if (bluetoothState != AvailabilityState.unauthorized) return;
    if (!await UniversalBle.hasPermissions()) return;
    _permissionDenied = false;
    await _updateBluetoothState();
  }

  /// Only fires on Android (API 26+); universal_ble only calls
  /// updateConnectionParameters from its native (pigeon) channel, so web
  /// never emits these.
  void _onConnectionParametersChange(BleConnectionParametersChange update) {
    final link = _link;
    if (link is BoundLink && link.platformDeviceId != update.deviceId) return;
    debugPrint(
      'connParams ${update.deviceId}: '
      'interval=${update.intervalMs}ms, '
      'latency=${update.latency}, '
      'supervisionTimeout=${update.supervisionTimeoutMs}ms, '
      'estimatedPriority=${update.estimatedPriority}, '
      'success=${update.isSuccess}',
    );
  }

  void _startRssiPolling(LinkTransport transport) {
    _stopRssiPolling();
    if (transport.isSimulated || !_supportsRssi) {
      return;
    }

    bool isCurrent() {
      final link = _link;
      return link is Ready && identical(link.transport, transport);
    }

    Future<void> poll() async {
      if (!isCurrent()) return;
      try {
        final int rssi = await transport.readRssi();
        if (isCurrent()) {
          _activeInfo?.telemetry.rssi = rssi;
          notifyListeners();
        }
      } catch (_) {
        // The next one-shot poll retries.
      }
      // Schedule only after the read settles so slow reads cannot overlap.
      // Only start/teardown cancel the shared timer: this read may be stale
      // and settle after its replacement has installed a new timer.
      if (isCurrent()) {
        _rssiPollTimer = Timer(rssiPollInterval, poll);
      }
    }

    _rssiPollTimer = Timer(rssiPollInterval, poll);
  }

  void _stopRssiPolling() {
    _rssiPollTimer?.cancel();
    _rssiPollTimer = null;
  }

  void _stampWebEmbargo(LinkTransport transport, {required bool pickerClears}) {
    if (!isWeb || transport.isSimulated) return;
    _webEmbargo[transport.deviceId] = (
      until: _now().add(reconnectSettleDelay),
      pickerClears: pickerClears,
    );
    _reconnectPoke?.cancel();
    _reconnectPoke = Timer(reconnectSettleDelay, () {
      _reconnectPoke = null;
      notifyListeners();
    });
  }

  /// Proof-of-life and web reconnect bookkeeping for every exit of a linking
  /// phase. Cancellation of a pending connect uses web's non-picker embargo;
  /// other platform refusals do not need one.
  void _stampLinkExit(BoundLink link, {bool stampConnectingEmbargo = false}) {
    if (link case final ConfiguredLink live) {
      _stampAlive(live.transport);
      _stampWebEmbargo(live.transport, pickerClears: true);
    } else if (link is Connecting && stampConnectingEmbargo) {
      _stampWebEmbargo(link.transport, pickerClears: false);
    }
  }

  /// Local state reset once the platform has dropped (or been abandoned). Does
  /// not call [notifyListeners]. Reconnect embargoes are stamped where their
  /// causes are known; Closing/Releasing no longer retains enough information
  /// to distinguish a live link from an independently failed connect.
  void _teardownLink(LinkTransport transport) {
    transport.dispose();
    _stopRssiPolling();
    _link = const NoLink();
  }

  /// Close [link] and release its platform GATT connection. Protocol callbacks
  /// are silenced (and the RSSI poll stopped) synchronously, but the manager
  /// stays [Closing]/[Releasing] until the platform disconnect settles or times
  /// out: its own completion event is the same callback stream a replacement
  /// connection would use, so going idle early would make that late event look
  /// like an unexpected drop of the newer link. Returns whether it settled.
  Future<bool> _closePlatformLink(
    BoundLink link, {
    bool releasing = false,
    bool stampConnectingEmbargo = false,
  }) async {
    if (!identical(_link, link)) return true;
    final transport = link.transport;
    _stampLinkExit(link, stampConnectingEmbargo: stampConnectingEmbargo);
    final closing = releasing ? Releasing(transport) : Closing(transport);
    _link = closing;
    transport.dispose();
    _stopRssiPolling();
    notifyListeners();

    await transport.disconnect();
    if (!identical(_link, closing)) return true;
    if (!transport.isSimulated) {
      debugPrint(
        'Disconnect did not settle for ${transport.deviceId}; forcing idle',
      );
    }
    _teardownLink(transport);
    notifyListeners();
    return false;
  }

  // `error` is null for app-requested changes, as in the pre-3.0 signature.
  // errorCode (typed classification) and nativeErrorCode are available on
  // `change` if the outcome hints ever need more than the message string.
  void _onConnectionChange(BleConnectionChange change) {
    final BleConnectionChange(:deviceId, :isConnected, error: err) = change;
    debugPrint(
      'isConnected $deviceId, $isConnected ${(err == null) ? '' : err}',
    );

    // Unwanted-link guard: events for another device, or connected events for
    // OUR device when no link is expected (idle — including inside a pending
    // reconnect-settle window — or closing). A platform-level connect can
    // complete AFTER we gave up on it (connect timeout, user cancel); release
    // such links so they can't leak.
    final link = _link;
    if (link is! BoundLink ||
        link.platformDeviceId != deviceId ||
        (isConnected && link is! Connecting && link is! ConfiguredLink)) {
      if (isConnected) {
        debugPrint('Releasing unexpected GATT link for $deviceId');
        unawaited(
          BleLinkTransport.releaseOrphanGatt(deviceId, disconnectTimeout),
        );
      } else {
        debugPrint(
          'Ignoring connection change for non-active device $deviceId',
        );
      }
      return;
    }

    if (isConnected) {
      // The connect() continuation owns post-connect setup.
      return;
    }

    _acceptDisconnect(link, err);
  }

  void _acceptDisconnect(BoundLink link, String? err) {
    final deviceId = link.platformDeviceId;
    // A disconnect while Connecting is how native stacks report a refused
    // connect: universal_ble also errors the connect() future from that event.
    // Recording the outcome and reaching idle first makes that future error
    // quiet (see _beginLink).
    if (link is Connecting) {
      _outcomes[deviceId] = const ConnectRefused(ConnectFailureKind.failed);
      _teardownLink(link.transport);
      notifyListeners();
      return;
    }

    final name = link.displayName;
    // User-requested disconnects arrive Closing (wasActive false); setup
    // failures already emitted BleConnectionFailed.
    final wasActive = link is ConfiguredLink;
    // During OTA the update UI owns the failure copy, and an accepted image's
    // reboot is success. A generic lost-link snackbar/outcome would race both.
    final reportConnectionLost = wasActive && !link.transport.isOtaActive;
    if (wasActive) {
      _stampLinkExit(link);
      if (reportConnectionLost) {
        if (err != null && err.isNotEmpty) {
          _outcomes[deviceId] = Disconnected(err);
        } else {
          _outcomes.remove(deviceId);
        }
      }
    }
    _teardownLink(link.transport);
    if (reportConnectionLost) _events.emit(BleConnectionLost(name));
    notifyListeners();
  }

  Future<void> _runPostConnectSetup(LinkTransport transport) async {
    final String deviceId = transport.deviceId;
    final info = LinkInfo(transport);
    final setup = SettingUp(info, SetupPhase.connected);
    _link = setup;
    notifyListeners();

    Future<T> step<T>(Future<T> operation) async {
      final result = await operation;
      if (!identical(_link, setup)) throw const _StaleSetup();
      return result;
    }

    try {
      info.mtu = await step(transport.negotiateMtu());
      await step(transport.discoverServices());
      info.deviceInfo = await step(transport.readDeviceInfo());

      // The KVS channel comes up BEFORE the ADC feed subscription: firmware
      // locks the KVS while the feed holds the device lock.
      setup.phase = SetupPhase.readingConstants;
      notifyListeners();

      final AdcConfig adcConfig = await step(transport.readAdcConfig());

      await step(transport.openBackend());
      final backend = transport.backend;
      if (backend == null) {
        throw StateError('KVS channel unavailable on $deviceId');
      }
      // The stored name lands before the flash read: the rig's provenance
      // label is read off the link at doc delivery time.
      info.storedName = await step(backend.readDeviceName());
      notifyListeners();

      final snapshot = await step(backend.readKvsSnapshot());
      // A parse failure is a value (InvalidBoardCalibration), not a link
      // failure.
      final flash = DeviceFlash.fromKvs(snapshot, pgaGains: adcConfig.pgaGains);
      onDeviceFlash(deviceId, setup.displayName, backend, flash);

      setup.phase = SetupPhase.subscribing;
      notifyListeners();

      await step(transport.subscribeToAdcFeed());

      _onSampleRate(adcConfig.sampleRateHz);
      _link = Ready(info);
      _stampAlive(transport);
      notifyListeners();
      _startRssiPolling(transport);
    } on _StaleSetup {
      return;
    } catch (e) {
      if (!identical(_link, setup)) {
        debugPrint('Ignoring stale post-connect failure for $deviceId: $e');
        return;
      }
      debugPrint('Post-connect setup failed for $deviceId: $e');
      _outcomes[deviceId] = SetupFailed('$e');
      _events.emit(BleConnectionFailed(transport.displayName));
      await _closePlatformLink(setup, releasing: true);
    }
  }

  /// Kept synchronous so callers write their busy state in the same task —
  /// a Scan tap dispatched right after a Connect tap then sees `connecting`
  /// and bails (see [_startScan]).
  bool _beginConnect(String deviceId) {
    if (!canConnectTo(deviceId)) {
      return false;
    }
    _outcomes.remove(deviceId);
    return true;
  }

  Future<void> _beginLink(LinkTransport transport) async {
    if (!_beginConnect(transport.deviceId)) return;
    final connecting = Connecting(transport);
    _link = connecting;
    notifyListeners();

    try {
      // Stop scanning before connecting (the package advises it).
      if (_isScanning) {
        await _stopScan();
      }
      await transport.connect();
    } catch (e) {
      // Already torn down by a cancel, a newer attempt, or a refusal that
      // arrived via [_onConnectionChange] first.
      if (!identical(_link, connecting)) return;
      _outcomes[transport.deviceId] = ConnectRefused(
        e is TimeoutException
            ? ConnectFailureKind.timeout
            : ConnectFailureKind.failed,
      );
      await _closePlatformLink(
        connecting,
        releasing: true,
        stampConnectingEmbargo: e is TimeoutException,
      );
      rethrow;
    }

    // A refusal callback may have torn the attempt down during connect.
    if (!identical(_link, connecting)) return;
    unawaited(_runPostConnectSetup(transport));
  }

  Future<void> connectToDemoDevice() async {
    final demo = _demo;
    if (demo == null) {
      throw StateError('connectToDemoDevice with no simulated link wired');
    }
    demo.attachFeedSink(_deliverAdcData);
    await _beginLink(demo);
  }

  Future<void> connectToDevice(String deviceId) async {
    final device = _devices[deviceId];
    // Feed pauses serialize only against their own link; stale work must not
    // delay or pause the next connection's feed.
    final feedMaintenance = FutureChain();
    late final BleLinkTransport transport;
    Future<T> withFeedPaused<T>(Future<T> Function() body) =>
        _withFeedPaused(transport, feedMaintenance, body);
    transport = BleLinkTransport(
      deviceId: deviceId,
      displayName: device?.name ?? deviceId,
      withFeedPaused: withFeedPaused,
      onBrokenLink: _onKvsBroken,
      connectTimeout: connectTimeout,
      disconnectTimeout: disconnectTimeout,
      isWeb: isWeb,
    );
    await _beginLink(transport);
  }

  Future<void> _connectPickedWebDevice(DiscoveredDevice device) async {
    // Re-selecting a device proves its old live-link GATT teardown settled.
    // A cancelled connect instead retains universal_ble_web's own reservation.
    if (_webEmbargo[device.deviceId]?.pickerClears ?? false) {
      _webEmbargo.remove(device.deviceId);
    }
    try {
      await connectToDevice(device.deviceId);
    } catch (e) {
      debugPrint('Auto-connect to ${device.deviceId} failed: $e');
    }
  }

  Future<void> disconnectSelectedDevice() async {
    final link = _link;
    if (link is! BoundLink || link is Closing || link is Releasing) return;

    final settled = await _closePlatformLink(
      link,
      stampConnectingEmbargo: true,
    );
    if (!settled && !link.transport.isSimulated) {
      _events.emit(BleDisconnectTimeout(link.displayName));
      notifyListeners();
    }
  }

  void _deliverAdcData(Uint8List data) {
    final telemetry = switch (_link) {
      final Ready link => link.info.telemetry,
      _ => null,
    };
    if (telemetry == null) return;
    final n = data.length;
    final prevMin = telemetry.minAdcPacketBytes;
    final prevMax = telemetry.maxAdcPacketBytes;
    if (prevMin == null || n < prevMin) telemetry.minAdcPacketBytes = n;
    if (prevMax == null || n > prevMax) telemetry.maxAdcPacketBytes = n;
    if (telemetry.minAdcPacketBytes != prevMin ||
        telemetry.maxAdcPacketBytes != prevMax) {
      notifyListeners();
    }
    _onAdcData(data);
  }

  void _onValueChange(BleCharacteristicValue update) {
    final BleCharacteristicValue(:deviceId, :characteristicId, value: data) =
        update;
    final link = _link;
    if (link is! ConfiguredLink) return;
    if (deviceId != link.platformDeviceId) {
      logTrace(
        () =>
            'Dropping notification outside an active link: $deviceId, '
            'characteristic $characteristicId (${data.length} B); '
            'platform link is ${link.platformDeviceId}',
      );
      return;
    }
    // universal_ble canonicalizes deviceId (lower-case on native, verbatim on
    // web) and normalizes characteristicId before invoking this callback, and
    // all our ids are lowercase, so exact matches are safe.
    if (characteristicId == btChrAdcFeedId) {
      _deliverAdcData(data);
    } else if (characteristicId == btChrKvs) {
      link.transport.backend?.handleKvsFrame(data);
    } else if (characteristicId == btChrOtaControl) {
      link.transport.handleOtaFrame(data);
    } else {
      logTrace(
        () =>
            'Dropping notification from unexpected characteristic '
            '$characteristicId (${data.length} B)',
      );
    }
  }

  /// Synchronous teardown shared by disposal and hot restart. Returns the old
  /// phase so the caller can decide whether its platform connection was live.
  Link _silenceAndReleaseLocally() {
    _onAdcData = _ignoreFeedData;
    _onSampleRate = _ignoreSampleRate;
    final link = _link;
    if (link is BoundLink) link.transport.dispose();
    // Invalidate an in-flight setup before hot restart's first await: its
    // continuations use object identity, and teardown callbacks may never arrive.
    _link = const NoLink();
    _stopRssiPolling();
    freshness.stop();
    _reconnectPoke?.cancel();
    _reconnectPoke = null;
    return link;
  }

  @override
  void dispose() {
    _silenceAndReleaseLocally();
    freshness.dispose();
    super.dispose();
  }

  static void _ignoreFeedData(Uint8List data) {}

  static void _ignoreSampleRate(int sampleRateHz) {}

  /// Invoked by the NEXT generation's `main()` via the hot-restart cleanup
  /// hook (see `hot_restart_cleanup_web.dart`): browser-side BLE notification
  /// listeners and timers survive a web hot restart, so without this the old
  /// decoder/DataHub keep running and try to render into the disposed engine
  /// view.
  ///
  /// Order matters: the per-packet data callbacks are silenced FIRST
  /// (synchronously) so the notifyListeners → scheduleFrame chain stops
  /// immediately; the async platform teardown then releases the browser-level
  /// connection so the new generation can reconnect the device.
  Future<void> shutdownForHotRestart() async {
    final link = _silenceAndReleaseLocally();
    final transport = link is BoundLink ? link.transport : null;

    try {
      if (_isScanning) {
        await UniversalBle.stopScan();
      }
      if (transport != null &&
          !transport.isSimulated &&
          (link is Connecting || link is ConfiguredLink)) {
        await transport.disconnect();
      }
    } catch (_) {
      // Stale-generation teardown must never surface errors.
    }
  }
}
