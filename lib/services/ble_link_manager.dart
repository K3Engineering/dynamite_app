import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:meta/meta.dart';
import 'package:universal_ble/universal_ble.dart';

import 'app_events.dart';
import 'adc_protocol.dart';
import 'bt_device_config.dart';
import '../models/bt_scan.dart';
import 'ota_client.dart';
import 'link_backend.dart';
import 'link_transport.dart';
import '../models/device_flash.dart';
import '../models/device_info.dart';
import '../models/device_name.dart';
import 'firmware_link.dart';
import '../utils/edge_watcher.dart';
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
  new({
    required this.transport,
    required this.storedName,
    required this.info,
    required this.mtu,
    required this.adcConfig,
    required this.telemetry,
  });

  final LinkTransport transport;
  String? storedName;
  final DeviceInfo info;
  final int? mtu;
  final AdcConfig adcConfig;
  final LinkTelemetry telemetry;
}

sealed class Link {
  const new();

  /// Platform handle owned by this phase, including while closing or releasing.
  /// Unlike [activeDeviceId], this remains non-empty during background cleanup.
  @nonVirtual
  String get platformDeviceId => transport?.deviceId ?? '';

  LinkTransport? get transport => null;
  LinkTelemetry? get telemetry => null;
  String? get storedName => null;
  DeviceInfo? get deviceInfo => null;
  int? get mtu => null;
  AdcConfig? get adcConfig => null;

  /// Device shown as active in the UI; empty for [NoLink] and [Releasing].
  String get activeDeviceId => platformDeviceId;

  /// Null until the backend is brought up.
  @nonVirtual
  LinkBackend? get backend => transport?.backend;

  /// True during post-connect setup and while streaming.
  @nonVirtual
  bool get isLinkUp => switch (state) {
    .connected || .readingConstants || .subscribing || .streaming => true,
    .idle || .connecting || .disconnecting => false,
  };

  /// Feed subscribed. Not proof of data flow — see deriveFeedHealth.
  @nonVirtual
  bool get isStreaming => state == BtLinkState.streaming;

  BtLinkState get state;

  String get displayName {
    final t = transport;
    if (t == null) return '';
    return storedName ?? (t.displayName.isEmpty ? t.deviceId : t.displayName);
  }
}

final class NoLink extends Link {
  const new();

  @override
  BtLinkState get state => BtLinkState.idle;
}

final class Connecting extends Link {
  new(this.transport);

  @override
  final LinkTransport transport;

  @override
  BtLinkState get state => BtLinkState.connecting;
}

final class SettingUp extends Link {
  new(this.transport, this.phase);

  @override
  final LinkTransport transport;

  @override
  final LinkTelemetry telemetry = LinkTelemetry();

  /// One of [BtLinkState.connected], [BtLinkState.readingConstants],
  /// [BtLinkState.subscribing].
  BtLinkState phase;

  DeviceInfo? info;
  @override
  int? mtu;
  @override
  AdcConfig? adcConfig;
  @override
  String? storedName;

  @override
  DeviceInfo? get deviceInfo => info;

  @override
  BtLinkState get state => phase;
}

final class Ready extends Link {
  new(this.info);

  final LinkInfo info;

  @override
  LinkTransport get transport => info.transport;

  @override
  LinkTelemetry get telemetry => info.telemetry;

  @override
  String? get storedName => info.storedName;

  @override
  DeviceInfo get deviceInfo => info.info;

  @override
  int? get mtu => info.mtu;

  @override
  AdcConfig get adcConfig => info.adcConfig;

  @override
  BtLinkState get state => BtLinkState.streaming;
}

final class Closing extends Link {
  new(this.transport);

  @override
  final LinkTransport transport;

  @override
  BtLinkState get state => BtLinkState.disconnecting;
}

/// Background platform release after a failed or broken link. Its outcome is
/// already known and no user-initiated disconnect is in flight, so screens see
/// the idle state while [linkBusy], [canConnectTo], and [canStartScan] still
/// wait for the platform close to settle before admitting a replacement link.
final class Releasing extends Link {
  new(this.transport);

  @override
  final LinkTransport transport;

  @override
  String get activeDeviceId => '';

  @override
  String get displayName => '';

  @override
  BtLinkState get state => BtLinkState.idle;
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
      _link is NoLink && !reconnectPendingFor(deviceId);

  Timer? _reconnectPoke;

  AvailabilityState _bluetoothState = AvailabilityState.unknown;
  AvailabilityState get bluetoothState => _bluetoothState;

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

  void _stampAlive(String deviceId) {
    if (deviceId.isEmpty) return;
    if (_link.transport?.isSimulated ?? false) return;
    _lastAliveMs[deviceId] = nowMs;
  }

  /// Presentation timestamp from the same clock used for device freshness.
  int get nowMs => _now().millisecondsSinceEpoch;

  bool get isStreaming => _link.isStreaming;

  bool get isLinkUp => _link.isLinkUp;

  BtLinkState get linkState => _link.state;

  /// A link transition is in flight. The per-device reconnect embargo is NOT
  /// folded in — callers deciding whether a given device can be connected
  /// must use [canConnectTo].
  bool get linkBusy => _link is! NoLink;

  @override
  String get connectedDeviceId => _link.isLinkUp ? _link.activeDeviceId : '';

  String get activeDeviceId => _link.activeDeviceId;

  bool get canStartScan => _link is NoLink || _link.isStreaming;

  String get connectedDeviceName => _link.displayName;

  String? get connectedStoredDeviceName =>
      _link.isLinkUp ? _link.storedName : null;

  @override
  DeviceInfo? get connectedDeviceInfo =>
      _link.isLinkUp ? _link.deviceInfo : null;

  int? get negotiatedMtu => _link.isLinkUp ? _link.mtu : null;

  int? get minAdcPacketBytes =>
      _link.isLinkUp ? _link.telemetry?.minAdcPacketBytes : null;

  int? get maxAdcPacketBytes =>
      _link.isLinkUp ? _link.telemetry?.maxAdcPacketBytes : null;

  int? get connectedRssi => _link.isStreaming ? _link.telemetry?.rssi : null;

  LinkBackend? get _backend => _link.backend;

  /// Web throws notImplemented for UniversalBle.readRssi.
  bool get _supportsRssi => !isWeb;

  /// On web scan results never carry RSSI: the "scan" is Chrome's
  /// requestDevice() picker, which has no RSSI, and the only other path
  /// (watchAdvertisements) is flag-gated and abandoned by Chrome.
  bool get supportsScanRssi => !isWeb;

  Timer? _rssiPollTimer;

  bool _devicesTabVisible = false;

  void setDevicesTabVisible(bool visible) {
    if (_devicesTabVisible == visible) return;
    _devicesTabVisible = visible;
    // No notifyListeners here (view-only flag); poll the watcher directly.
    _freshnessWatcher.check();
  }

  Timer? _freshnessPoke;
  late final EdgeWatcher<bool> _freshnessWatcher;

  void _onFreshnessEdge(bool running) {
    if (running) {
      _freshnessPoke = Timer.periodic(
        const Duration(seconds: 1),
        (_) => notifyListeners(),
      );
    } else {
      _freshnessPoke?.cancel();
      _freshnessPoke = null;
    }
  }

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
  bool get linkIsSimulated =>
      (_link.transport?.isSimulated ?? false) && isLinkUp;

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
        _stampAlive(link.platformDeviceId);
        await _closePlatformLink(Closing(link.transport));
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
    final active = switch (_link) {
      final SettingUp link when identical(link.transport, transport) => false,
      final Ready link when identical(link.transport, transport) => true,
      _ => throw StateError('KVS/OTA operation on a torn-down link'),
    };
    if (!active) return body();
    await _feedUnsubscribe(transport);
    await Future.pause(_feedPauseSettle);
    try {
      return await body();
    } finally {
      final link = _link;
      if (link is Ready && identical(link.transport, transport)) {
        try {
          await transport.subscribeToAdcFeed();
        } catch (_) {
          if (!identical(_link, link)) rethrow;
          // A dead feed with no retry path: tear down, like a failed
          // subscribe at connect time.
          _events.emit(BleConnectionLost(link.displayName));
          await _closePlatformLink(Releasing(link.transport));
          rethrow;
        }
      }
    }
  }

  /// A failed pause leaves the live feed (and this link's GATT channel) in an
  /// unknown state: end the link instead of reporting streaming on a dead feed.
  Future<void> _feedUnsubscribe(LinkTransport transport) async {
    final link = _link;
    try {
      await transport.unsubscribeFromAdcFeed();
    } catch (_) {
      if (link is! Ready || !identical(_link, link)) rethrow;
      _events.emit(BleConnectionLost(link.displayName));
      await _closePlatformLink(Releasing(link.transport));
      rethrow;
    }
  }

  void _onKvsBroken(BleLinkTransport transport) {
    final link = _link;
    // During setup the ordinary setup-failure path owns teardown and its
    // outcome. A stale client must never tear down a replacement link.
    if (link is! Ready || !identical(link.transport, transport)) return;
    _events.emit(BleConnectionLost(link.displayName));
    unawaited(_closePlatformLink(Releasing(link.transport)));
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

    // Poll on every notify (the manager notifies for many reasons): the
    // watcher starts the poke when the tab needs per-second freshness and
    // stops it otherwise.
    _freshnessWatcher = EdgeWatcher<bool>(
      sources: [this],
      now: () => _devicesTabVisible && _devices.isNotEmpty,
      seed: false,
      effect: _onFreshnessEdge,
    );

    // Assigning onAvailabilityChange above also initiates the initial query.
  }

  Future<void> _updateBluetoothState() async {
    _bluetoothState = await UniversalBle.getBluetoothAvailabilityState();
    notifyListeners();
  }

  /// [UniversalBle.timeout] (5 s) is shorter than a human reading a dialog.
  static const Duration _enableDialogTimeout = Duration(minutes: 2);

  /// Permissions first: a clean install doesn't hold them, and the enable
  /// intent is rejected with a SecurityException without BLUETOOTH_CONNECT.
  /// Throws when permissions are denied; a dismissed enable dialog completes
  /// normally with the radio still off.
  Future<void> _requestEnableBluetooth() async {
    if (isWeb) return;
    await UniversalBle.requestPermissions();
    if (BleCapabilities.supportsBluetoothEnableApi) {
      await UniversalBle.enableBluetooth(timeout: _enableDialogTimeout);
    }
    await _updateBluetoothState();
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
    _bluetoothState = state;
    if (_bluetoothState == AvailabilityState.poweredOff) {
      _isScanning = false;
      _devices.clear();
    }
    notifyListeners();
  }

  Future<void> _stopScan() async {
    await UniversalBle.stopScan();
    _isScanning = false;
    notifyListeners();
  }

  Future<void> _startScan() async {
    if (_bluetoothState != AvailabilityState.poweredOn) {
      await _requestEnableBluetooth();
      if (_bluetoothState != AvailabilityState.poweredOn) {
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
              optionalServices: [btServiceId, btSvcDeviceInfo, otaServiceId],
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

  /// Only fires on Android (API 26+); universal_ble only calls
  /// updateConnectionParameters from its native (pigeon) channel, so web
  /// never emits these.
  void _onConnectionParametersChange(BleConnectionParametersChange update) {
    if (_link.platformDeviceId.isNotEmpty &&
        _link.platformDeviceId != update.deviceId) {
      return;
    }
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

    Future<void> poll() async {
      if (!identical(_link.transport, transport) || !_link.isStreaming) return;
      try {
        final int rssi = await transport.readRssi();
        if (identical(_link.transport, transport) && _link.isStreaming) {
          _link.telemetry?.rssi = rssi;
          notifyListeners();
        }
      } catch (_) {
        // The next one-shot poll retries.
      }
      // Schedule only after the read settles so slow reads cannot overlap.
      // Only start/teardown cancel the shared timer: this read may be stale
      // and settle after its replacement has installed a new timer.
      if (identical(_link.transport, transport) && _link.isStreaming) {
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

  /// Local state reset once the platform has dropped (or been abandoned). Does
  /// not call [notifyListeners]. Reconnect embargoes are stamped where their
  /// causes are known; Closing/Releasing no longer retains enough information
  /// to distinguish a live link from an independently failed connect.
  void _teardownLink(LinkTransport transport) {
    transport.dispose();
    _stopRssiPolling();
    _link = const NoLink();
  }

  /// Close [closing] and release its platform GATT connection. Protocol
  /// callbacks are silenced (and the RSSI poll stopped) synchronously, but the
  /// manager stays [Closing]/[Releasing] until the platform disconnect settles
  /// or times out: its own completion event is the same callback stream a
  /// replacement connection would use, so going idle early would make that
  /// late event look like an unexpected drop of the newer link.
  /// Returns whether the platform settled.
  Future<bool> _closePlatformLink(Link closing) async {
    final transport = closing.transport!;
    if (_link.isLinkUp) {
      _stampWebEmbargo(transport, pickerClears: true);
    }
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
    final bool isActiveDevice =
        _link.platformDeviceId.isNotEmpty && _link.platformDeviceId == deviceId;
    if (!isActiveDevice ||
        (isConnected && _link is! Connecting && !_link.isLinkUp)) {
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

    _acceptDisconnect(_link, err);
  }

  void _acceptDisconnect(Link link, String? err) {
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
    final wasActive = link.isLinkUp;
    // During OTA the update UI owns the failure copy, and an accepted image's
    // reboot is success. A generic lost-link snackbar/outcome would race both.
    final reportConnectionLost =
        wasActive && !(link.transport?.isOtaActive ?? false);
    if (wasActive) {
      _stampAlive(deviceId);
      _stampWebEmbargo(link.transport!, pickerClears: true);
      if (reportConnectionLost) {
        if (err != null && err.isNotEmpty) {
          _outcomes[deviceId] = Disconnected(err);
        } else {
          _outcomes.remove(deviceId);
        }
      }
    }
    _teardownLink(link.transport!);
    if (reportConnectionLost) _events.emit(BleConnectionLost(name));
    notifyListeners();
  }

  Future<void> _runPostConnectSetup(LinkTransport transport) async {
    final String deviceId = transport.deviceId;
    final setup = SettingUp(transport, BtLinkState.connected);
    _link = setup;
    notifyListeners();

    try {
      setup.mtu = await transport.negotiateMtu();
      if (!identical(_link, setup)) return;

      await transport.discoverServices();
      if (!identical(_link, setup)) return;

      final deviceInfo = await transport.readDeviceInfo();
      if (!identical(_link, setup)) return;
      setup.info = deviceInfo;

      // The KVS channel comes up BEFORE the ADC feed subscription: firmware
      // locks the KVS while the feed holds the device lock.
      setup.phase = BtLinkState.readingConstants;
      notifyListeners();

      final AdcConfig adcConfig = await transport.readAdcConfig();
      if (!identical(_link, setup)) return;
      setup.adcConfig = adcConfig;

      await transport.openBackend();
      if (!identical(_link, setup)) return;
      final backend = transport.backend;
      if (backend == null) {
        throw StateError('KVS channel unavailable on $deviceId');
      }
      // The stored name lands before the flash read: the rig's provenance
      // label is read off the link at doc delivery time.
      setup.storedName = await backend.readDeviceName();
      if (!identical(_link, setup)) return;
      notifyListeners();

      final snapshot = await backend.readKvsSnapshot();
      if (!identical(_link, setup)) return;
      // A parse failure is a value (InvalidBoardCalibration), not a link
      // failure.
      final flash = DeviceFlash.fromKvs(snapshot, pgaGains: adcConfig.pgaGains);
      onDeviceFlash(deviceId, setup.displayName, backend, flash);

      setup.phase = BtLinkState.subscribing;
      notifyListeners();

      await transport.subscribeToAdcFeed();
      if (!identical(_link, setup)) return;

      _onSampleRate(adcConfig.sampleRateHz);
      _link = Ready(
        LinkInfo(
          transport: transport,
          storedName: setup.storedName,
          info: deviceInfo,
          mtu: setup.mtu,
          adcConfig: adcConfig,
          telemetry: setup.telemetry,
        ),
      );
      _stampAlive(deviceId);
      notifyListeners();
      _startRssiPolling(transport);
    } catch (e) {
      if (!identical(_link, setup)) {
        debugPrint('Ignoring stale post-connect failure for $deviceId: $e');
        return;
      }
      debugPrint('Post-connect setup failed for $deviceId: $e');
      _stampAlive(deviceId);
      _outcomes[deviceId] = SetupFailed('$e');
      _events.emit(BleConnectionFailed(transport.displayName));
      await _closePlatformLink(Releasing(setup.transport));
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
      if (e is TimeoutException) {
        _stampWebEmbargo(transport, pickerClears: false);
      }
      _outcomes[transport.deviceId] = ConnectRefused(
        e is TimeoutException
            ? ConnectFailureKind.timeout
            : ConnectFailureKind.failed,
      );
      await _closePlatformLink(Releasing(connecting.transport));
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
    final Link link = _link;
    if (link is! Connecting && !link.isLinkUp) return;

    // Stamped here, not in the callback: by the time it runs the state is
    // already `disconnecting`, so its `wasActive` check is false.
    if (link.isLinkUp) _stampAlive(link.platformDeviceId);
    if (link is Connecting) {
      _stampWebEmbargo(link.transport, pickerClears: false);
    }
    final settled = await _closePlatformLink(Closing(link.transport!));
    if (!settled && !(link.transport?.isSimulated ?? true)) {
      _events.emit(BleDisconnectTimeout(link.displayName));
      notifyListeners();
    }
  }

  void _deliverAdcData(Uint8List data) {
    final telemetry = _link.telemetry;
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
    if (!_link.isLinkUp) return;
    if (deviceId != _link.platformDeviceId) {
      logTrace(
        () =>
            'Dropping notification outside an active link: $deviceId, '
            'characteristic $characteristicId (${data.length} B); '
            'platform link is ${_link.platformDeviceId.isEmpty ? '(none)' : _link.platformDeviceId}',
      );
      return;
    }
    // universal_ble canonicalizes deviceId (lower-case on native, verbatim on
    // web) and normalizes characteristicId before invoking this callback, and
    // all our ids are lowercase, so exact matches are safe.
    if (characteristicId == btChrAdcFeedId) {
      _deliverAdcData(data);
    } else if (characteristicId == btChrKvs) {
      _backend?.handleKvsFrame(data);
    } else if (characteristicId == btChrOtaControl) {
      _link.transport?.handleOtaFrame(data);
    } else {
      logTrace(
        () =>
            'Dropping notification from unexpected characteristic '
            '$characteristicId (${data.length} B)',
      );
    }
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
    _onAdcData = _ignoreFeedData;
    _onSampleRate = _ignoreSampleRate;
    final link = _link;
    final transport = link.transport;
    transport?.dispose();
    // Invalidate an in-flight setup before the first await: its continuations
    // use object identity, and teardown callbacks may never arrive.
    _link = const NoLink();
    _stopRssiPolling();
    _freshnessWatcher.dispose();
    _freshnessPoke?.cancel();
    _freshnessPoke = null;
    _reconnectPoke?.cancel();
    _reconnectPoke = null;

    try {
      if (_isScanning) {
        await UniversalBle.stopScan();
      }
      if (transport != null &&
          !transport.isSimulated &&
          (link is Connecting || link.isLinkUp)) {
        await transport.disconnect();
      }
    } catch (_) {
      // Stale-generation teardown must never surface errors.
    }
  }
}
