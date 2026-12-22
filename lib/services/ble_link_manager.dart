import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:meta/meta.dart';
import 'package:universal_ble/universal_ble.dart';

import '../models/bt_scan.dart';
import '../models/device_flash.dart';
import '../models/device_info.dart';
import '../models/device_name.dart';
import '../utils/log.dart';
import 'app_events.dart';
import 'ble_link_state.dart';
import 'ble_radio_port.dart';
import 'bt_device_config.dart';
import 'firmware_link.dart';
import 'link_backend.dart';
import 'link_session.dart';
import 'ota_client.dart';

export 'ble_link_state.dart'
    show
        ActiveLinkPhase,
        BleDirectoryView,
        BoundPhase,
        CloseKind,
        ClosingPhase,
        ConnectFailureKind,
        ConnectRefused,
        ConnectingPhase,
        DeviceOutcome,
        DeviceRecord,
        Disconnected,
        IdleLink,
        LinkPhase,
        LinkTelemetryView,
        SettingUpPhase,
        SetupFailed,
        SetupPhase,
        StreamingPhase;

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

/// Imperative shell around the pure [reduceBleState] state machine: drives
/// scanning, connect/setup/teardown via [LinkConnector], web reconnect embargo
/// timers, and live RSSI polling over an injectable [BleRadioPort].
///
/// Reactive outputs are split by update frequency — [linkPhase], [telemetry],
/// and [directory] — so streaming consumers do not wake on scan adverts or
/// RSSI polls.
class BleLinkManager implements FirmwareLink {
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
    LinkConnector? demo,
    BleRadioPort? radio,
    bool isWeb = kIsWeb,
    DateTime Function()? now,
  }) {
    final link = BleLinkManager._(
      events: events,
      onDeviceFlash: onDeviceFlash,
      onAdcData: onAdcData,
      onSampleRate: onSampleRate,
      demo: demo,
      radio: radio ?? UniversalBleRadioPort(),
      isWeb: isWeb,
      now: now,
    );
    return BleLinkAccess(link: link, maintenance: BleLinkMaintenance._(link));
  }

  /// universal_ble's disconnect() applies this timeout to its own completer
  /// over the connection-event stream, then drives the connection callback
  /// (even in the already-disconnected case).
  static const Duration disconnectTimeout = Duration(milliseconds: 2500);

  /// connect() bypasses the package's command queue — [UniversalBle.timeout]
  /// does NOT cover it — and defaults to 60 s. A timed-out attempt may still
  /// complete late; see the unwanted-link guard in [reduceBleState].
  static const Duration connectTimeout = Duration(seconds: 5);

  static const Duration rssiPollInterval = Duration(seconds: 2);

  static const Duration deviceStaleAfter = Duration(seconds: 10);

  /// Web Bluetooth needs time after both live-link teardown and cancellation
  /// of a pending connect. universal_ble_web reserves a cancelled device for
  /// 5 s, so a retry in that window is rejected even if the picker supplies a
  /// fresh-looking result.
  static const Duration reconnectSettleDelay = Duration(seconds: 5);

  /// [UniversalBle.timeout] (5 s) is shorter than a human reading a dialog.
  static const Duration _enableDialogTimeout = Duration(minutes: 2);

  // Private constructor needs the type name for the lint's `new` shorthand.
  // ignore: unnecessary_type_name_in_constructor
  BleLinkManager._({
    required this._events,
    required this.onDeviceFlash,
    required this._onAdcData,
    required this._onSampleRate,
    required this._radio,
    this._demo,
    this.isWeb = kIsWeb,
    DateTime Function()? now,
  }) : _now = now ?? DateTime.now {
    _radioSub = _radio.events.listen(_onRadioEvent);
    _radio.start();
  }

  final AppEvents _events;
  final BleRadioPort _radio;
  late final StreamSubscription<RadioEvent> _radioSub;

  /// Null only in tests.
  final LinkConnector? _demo;

  /// Platform/clock seams for lifecycle tests on a VM.
  final bool isWeb;
  final DateTime Function() _now;

  /// A flash document, its identity, and its originating backend arrived
  /// during connect-time setup. Runs while the link is still [SettingUpPhase]
  /// so `RigState.boardCalibration` exists by the first streaming notification.
  final void Function(
    String deviceId,
    String deviceName,
    LinkBackend backend,
    DeviceFlash flash,
  )
  onDeviceFlash;

  void Function(Uint8List data) _onAdcData;
  void Function(int sampleRateHz) _onSampleRate;

  BleState _state = const BleState();
  late final ValueNotifier<LinkPhase> _linkPhase = ValueNotifier(_state.link);
  final ValueNotifier<LinkTelemetryView?> _telemetry = ValueNotifier(null);
  late final ValueNotifier<BleDirectoryView> _directory = ValueNotifier(
    _state.toDirectoryView(),
  );

  /// Active and closing attempts keyed by [BoundPhase.attemptId].
  final Map<int, LinkAttempt> _attempts = {};
  final Map<int, Completer<void>> _closeWaiters = {};
  ConnectedSession? _session;
  int? _sessionAttemptId;

  Timer? _rssiPollTimer;
  Timer? _reconnectPoke;
  bool _disposed = false;

  // -- Reactive outputs -------------------------------------------------------

  /// Fires only on link lifecycle and stored-name changes (never RSSI, packet
  /// size telemetry, or scan adverts).
  @override
  ValueListenable<LinkPhase> get linkPhase => _linkPhase;

  /// Fires only on live RSSI or ADC packet-size watermark changes (and resets
  /// to null when leaving an active link).
  ValueListenable<LinkTelemetryView?> get telemetry => _telemetry;

  /// Fires on adapter availability, scan state, discovered devices, outcomes,
  /// proof-of-life stamps, and web reconnect embargoes.
  ValueListenable<BleDirectoryView> get directory => _directory;

  // -- Read accessors ---------------------------------------------------------

  /// Presentation timestamp from the same clock used for device freshness.
  int get nowMs => _now().millisecondsSinceEpoch;

  AvailabilityState get bluetoothState => _state.bluetoothState;

  List<DiscoveredDevice> get devices => _state.discoveredDevices;

  bool get isScanning => _state.isScanning;

  /// Feed subscribed. Not proof of data flow — see `deriveFeedHealth`.
  bool get isStreaming => _state.isStreaming;

  /// True during post-connect setup and while streaming.
  bool get isLinkUp => _state.isLinkUp;

  BtLinkState get linkState => _state.linkState;

  /// A link transition is in flight. The per-device reconnect embargo is NOT
  /// folded in — callers deciding whether a given device can be connected
  /// must use [canConnectTo].
  bool get linkBusy => _state.linkBusy;

  @override
  String get connectedDeviceId => _state.connectedDeviceId;

  String get activeDeviceId => _state.activeDeviceId;

  bool get canStartScan => _state.canStartScan;

  String get connectedDeviceName => _state.connectedDeviceName;

  String? get connectedStoredDeviceName => _state.connectedStoredDeviceName;

  @override
  DeviceInfo? get connectedDeviceInfo => _state.connectedDeviceInfo;

  int? get negotiatedMtu => _state.negotiatedMtu;

  int? get minAdcPacketBytes => _telemetry.value?.minAdcPacketBytes;

  int? get maxAdcPacketBytes => _telemetry.value?.maxAdcPacketBytes;

  int? get connectedRssi => _state.isStreaming ? _telemetry.value?.rssi : null;

  @override
  bool get linkIsSimulated => _state.linkIsSimulated;

  /// On web scan results never carry RSSI: the "scan" is Chrome's
  /// requestDevice() picker, which has no RSSI, and the only other path
  /// (watchAdvertisements) is flag-gated and abandoned by Chrome.
  bool get supportsScanRssi => !isWeb;

  DeviceOutcome? outcomeFor(String deviceId) => _state.outcomeFor(deviceId);

  bool reconnectPendingFor(String deviceId) =>
      _state.reconnectPendingFor(deviceId, nowMs: nowMs);

  bool canConnectTo(String deviceId) =>
      _state.canConnectTo(deviceId, nowMs: nowMs);

  int? lastAliveMs(String deviceId) =>
      _state.lastAliveMs(deviceId, isWeb: isWeb);

  // -- State machine dispatch -------------------------------------------------

  void _dispatch(BleEvent event) {
    if (_disposed) return;
    final prev = _state;
    final dispatchNowMs = nowMs;
    final (:state, :effects) = reduceBleState(
      prev,
      event,
      nowMs: dispatchNowMs,
      isWeb: isWeb,
      reconnectSettleDelay: reconnectSettleDelay,
    );
    if (identical(state, prev) && effects.isEmpty) return;
    _state = state;
    final prevLink = prev.link;
    final nextLink = state.link;

    final prevUp = prevLink is ActiveLinkPhase;
    final nextUp = nextLink is ActiveLinkPhase;
    if (prevUp && !nextUp) {
      _telemetry.value = null;
    } else if (!prevUp && nextUp) {
      _telemetry.value = const LinkTelemetryView();
    }

    // Synchronous local cleanup runs before notifying listeners so timers and
    // protocol handlers are already silenced when observers react.
    if (prevLink case final BoundPhase bound
        when (bound is ConnectingPhase || bound is ActiveLinkPhase) &&
            nextLink is! ConnectingPhase &&
            nextLink is! ActiveLinkPhase) {
      _abortAttemptLocally(bound.attemptId);
    }
    if (prevLink is StreamingPhase && nextLink is! StreamingPhase) {
      _stopRssiPolling();
    }
    // Re-schedule only when the earliest deadline changed. Scan adverts also
    // replace the device map and must not keep postponing the same deadline.
    if (!identical(prev.devices, state.devices) &&
        prev.nextEmbargoExpiryMs(nowMs: dispatchNowMs) !=
            state.nextEmbargoExpiryMs(nowMs: dispatchNowMs)) {
      _scheduleEmbargoPoke();
    }

    // Drop the attempt handle once the link returns to IdleLink without an
    // active close waiter (e.g. a remote disconnect).
    if (prevLink case final BoundPhase oldBound
        when nextLink is IdleLink &&
            !_closeWaiters.containsKey(oldBound.attemptId)) {
      _attempts.remove(oldBound.attemptId);
    }

    final linkChanged = !identical(prevLink, nextLink);
    final dirChanged =
        prev.bluetoothState != state.bluetoothState ||
        prev.isScanning != state.isScanning ||
        !identical(prev.devices, state.devices);

    if (dirChanged) {
      _directory.value = state.toDirectoryView();
    }
    if (linkChanged) {
      _linkPhase.value = nextLink;
    }

    for (final effect in effects) {
      switch (effect) {
        case EmitAppEvent(:final event):
          _events.emit(event);
        case ReleaseOrphanGatt(:final deviceId):
          debugPrint('Releasing unexpected GATT link for $deviceId');
          unawaited(releaseOrphanGatt(_radio, deviceId, disconnectTimeout));
      }
    }
    if (prevLink is! StreamingPhase && nextLink is StreamingPhase) {
      _startRssiPolling(nextLink.attemptId);
    }
    if (prevLink is! ClosingPhase && nextLink is ClosingPhase) {
      _startPlatformClose(nextLink.attemptId);
    }
  }

  void _abortAttemptLocally(int attemptId) {
    _attempts[attemptId]?.abortLocal();
    if (_sessionAttemptId == attemptId) {
      _session = null;
      _sessionAttemptId = null;
    }
  }

  void _startPlatformClose(int attemptId) {
    final attempt = _attempts[attemptId];
    if (attempt == null) {
      _dispatch(CloseFinishedUnconfirmed(attemptId));
      return;
    }
    final done = Completer<void>();
    _closeWaiters[attemptId] = done;
    unawaited(_runPlatformClose(attemptId, attempt, done));
  }

  Future<void> _runPlatformClose(
    int attemptId,
    LinkAttempt attempt,
    Completer<void> done,
  ) async {
    try {
      await attempt.closePlatform();
      if (!_disposed) {
        final link = _state.link;
        if (link is ClosingPhase &&
            link.attemptId == attemptId &&
            !attempt.isSimulated) {
          debugPrint(
            'Disconnect did not settle for ${attempt.deviceId}; forcing idle',
          );
        }
        _dispatch(CloseFinishedUnconfirmed(attemptId));
      }
    } finally {
      _attempts.remove(attemptId);
      _closeWaiters.remove(attemptId);
      if (!done.isCompleted) done.complete();
    }
  }

  Future<void> _waitForClose(int attemptId) async {
    final waiter = _closeWaiters[attemptId];
    if (waiter != null) await waiter.future;
  }

  void _scheduleEmbargoPoke() {
    _reconnectPoke?.cancel();
    _reconnectPoke = null;
    final nextExpiry = _state.nextEmbargoExpiryMs(nowMs: nowMs);
    if (nextExpiry == null) return;
    final delayMs = nextExpiry - nowMs;
    _reconnectPoke = Timer(
      Duration(milliseconds: delayMs > 0 ? delayMs : 0),
      () {
        _reconnectPoke = null;
        _dispatch(const EmbargoExpired());
        if (!_disposed) _scheduleEmbargoPoke();
      },
    );
  }

  // -- Radio events -----------------------------------------------------------

  void _onRadioEvent(RadioEvent event) {
    if (_disposed) return;
    switch (event) {
      case RadioAvailabilityChanged(:final state):
        _dispatch(AvailabilityChanged(state));
      case RadioScanResult(:final device):
        _recordScanResult(device);
      case RadioConnectionChanged(:final change):
        final BleConnectionChange(:deviceId, :isConnected, error: err) = change;
        debugPrint(
          'isConnected $deviceId, $isConnected ${(err == null) ? '' : err}',
        );
        final link = _state.link;
        if (!isConnected &&
            (link is! BoundPhase || link.deviceId != deviceId)) {
          debugPrint(
            'Ignoring connection change for non-active device $deviceId',
          );
        }
        _dispatch(
          PlatformConnectionChanged(
            deviceId: deviceId,
            isConnected: isConnected,
            error: err,
          ),
        );
      case RadioConnectionParametersChanged(:final change):
        final link = _state.link;
        if (link is BoundPhase && link.deviceId != change.deviceId) return;
        debugPrint(
          'connParams ${change.deviceId}: '
          'interval=${change.intervalMs}ms, '
          'latency=${change.latency}, '
          'supervisionTimeout=${change.supervisionTimeoutMs}ms, '
          'estimatedPriority=${change.estimatedPriority}, '
          'success=${change.isSuccess}',
        );
      case RadioCharacteristicValueChanged(:final value):
        final link = _state.link;
        if (link is! ActiveLinkPhase) return;
        if (value.deviceId != link.deviceId) {
          logTrace(
            () =>
                'Dropping notification outside an active link: '
                '${value.deviceId}, characteristic ${value.characteristicId} '
                '(${value.value.length} B); platform link is ${link.deviceId}',
          );
          return;
        }
        _attempts[link.attemptId]?.handleNotification(value);
    }
  }

  DiscoveredDevice _recordScanResult(BleDevice result) {
    final mapped = DiscoveredDevice(
      deviceId: result.deviceId,
      name: result.name,
      rssi: result.rssi,
      timestamp: result.timestamp,
    );
    _dispatch(DeviceScanned(mapped));
    return _state.devices[result.deviceId]?.discovered ?? mapped;
  }

  // -- Scanning ---------------------------------------------------------------

  Future<void> _updateBluetoothState() async {
    final next = await _radio.getAvailabilityState();
    _dispatch(AvailabilityChanged(next));
  }

  /// Permissions first: a clean install doesn't hold them, and the enable
  /// intent is rejected with a SecurityException without BLUETOOTH_CONNECT.
  /// Throws when permissions are denied; a dismissed enable dialog completes
  /// normally with the radio still off.
  Future<void> _requestEnableBluetooth() async {
    if (isWeb) return;
    await _radio.requestPermissions();
    if (_radio.supportsBluetoothEnableApi) {
      await _radio.enableBluetooth(timeout: _enableDialogTimeout);
    }
    await _updateBluetoothState();
  }

  Future<void> _stopScan() async {
    await _radio.stopScan();
    _dispatch(const ScanStopped());
  }

  Future<void> _startScan() async {
    if (_state.bluetoothState != AvailabilityState.poweredOn) {
      await _requestEnableBluetooth();
      if (_state.bluetoothState != AvailabilityState.poweredOn) {
        return;
      }
    }
    if (!canStartScan) return;
    await disconnectSelectedDevice();
    // Web picker results stay connectable for the page session, so unlike a
    // native advertisement scan a new picker does not clear earlier rows.
    final previousDevices = {
      for (final d in _state.discoveredDevices) d.deviceId: d,
    };
    _dispatch(ScanStarted(clearDevices: !isWeb));
    try {
      if (isWeb) {
        final result = await _radio.requestDevice(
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
        // native-only "stop scanning before connect" path stays native.
        _dispatch(const ScanStopped());
        final device = _recordScanResult(result);
        unawaited(_connectPickedWebDevice(device));
      } else {
        await _radio.startScan(
          scanFilter: ScanFilter(withServices: [btServiceId]),
        );
      }
    } catch (e) {
      // Plain catch: the web picker errors are Errors, not Exceptions.
      _dispatch(ScanStartFailed(restoreDevices: previousDevices));
      if (isWeb && isWebPickerDismissal(e)) {
        debugPrint('Device picker closed without a selection: $e');
        return;
      }
      rethrow;
    } finally {
      if (isWeb && _state.isScanning) {
        _dispatch(const ScanStopped());
      }
    }
  }

  /// Stop an active scan. Safe in every mode: it never interrupts the link.
  Future<void> stopScan() => _stopScan();

  // -- Connect / setup / disconnect -------------------------------------------

  Future<void> connectToDemoDevice() async {
    final demo = _demo;
    if (demo == null) {
      throw StateError('connectToDemoDevice with no simulated link wired');
    }
    await _beginLink(demo);
  }

  Future<void> connectToDevice(String deviceId) {
    final device = _state.devices[deviceId]?.discovered;
    return _beginLink(
      GattLinkConnector(
        radio: _radio,
        deviceId: deviceId,
        advertisedName: device?.name ?? deviceId,
        connectTimeout: connectTimeout,
        disconnectTimeout: disconnectTimeout,
        isWeb: isWeb,
      ),
    );
  }

  Future<void> _connectPickedWebDevice(DiscoveredDevice device) async {
    try {
      await _beginLink(
        GattLinkConnector(
          radio: _radio,
          deviceId: device.deviceId,
          advertisedName: device.name ?? device.deviceId,
          connectTimeout: connectTimeout,
          disconnectTimeout: disconnectTimeout,
          isWeb: isWeb,
        ),
        clearPickerEmbargo: true,
      );
    } catch (e) {
      debugPrint('Auto-connect to ${device.deviceId} failed: $e');
    }
  }

  Future<void> _beginLink(
    LinkConnector connector, {
    bool clearPickerEmbargo = false,
  }) async {
    final attempt = connector.startAttempt();
    final prevLink = _state.link;
    _dispatch(
      ConnectRequested(
        deviceId: attempt.deviceId,
        advertisedName: attempt.advertisedName,
        isSimulated: attempt.isSimulated,
        clearPickerEmbargo: clearPickerEmbargo,
      ),
    );
    final current = _state.link;
    if (identical(current, prevLink) || current is! ConnectingPhase) return;
    final attemptId = current.attemptId;
    _attempts[attemptId] = attempt;

    try {
      // Stop scanning before connecting (the package advises it).
      if (_state.isScanning) {
        await _stopScan();
      }
      await attempt.connect();
    } catch (e) {
      // Already torn down by a cancel, a newer attempt, or a native refusal
      // callback that arrived via [PlatformConnectionChanged] first.
      final nowLink = _state.link;
      if (_disposed ||
          nowLink is! ConnectingPhase ||
          nowLink.attemptId != attemptId) {
        return;
      }
      _dispatch(ConnectFailed(attemptId, timedOut: e is TimeoutException));
      await _waitForClose(attemptId);
      rethrow;
    }

    // A refusal callback or cancel may have torn the attempt down during connect.
    final afterConnect = _state.link;
    if (_disposed ||
        afterConnect is! ConnectingPhase ||
        afterConnect.attemptId != attemptId) {
      return;
    }
    _dispatch(ConnectSucceeded(attemptId));
    unawaited(_runSetup(attemptId, attempt));
  }

  Future<void> _runSetup(int attemptId, LinkAttempt attempt) async {
    try {
      final session = await attempt.setup((
        onMtu: (mtu) =>
            _dispatch(SetupUpdated(attemptId, mtu: mtu, hasMtu: true)),
        onDeviceInfo: (info) =>
            _dispatch(SetupUpdated(attemptId, deviceInfo: info)),
        onPhase: (phase) => _dispatch(SetupUpdated(attemptId, phase: phase)),
        onStoredName: (name) => _dispatch(
          SetupUpdated(attemptId, storedName: name, hasStoredName: true),
        ),
        onFlash: (backend, flash) {
          final link = _state.link;
          if (_disposed ||
              link is! SettingUpPhase ||
              link.attemptId != attemptId) {
            return;
          }
          onDeviceFlash(attempt.deviceId, link.displayName, backend, flash);
        },
        onAdcData: (data) => _deliverAdcData(attemptId, data),
        onBroken: () => _dispatch(SessionBroken(attemptId)),
        onOtaActiveChanged: (active) =>
            _dispatch(OtaActivityChanged(attemptId, active: active)),
        onOtaAccepted: () => _onOtaAccepted(attemptId),
      ));
      if (_disposed) return;
      final link = _state.link;
      if (link is! SettingUpPhase || link.attemptId != attemptId) return;

      _session = session;
      _sessionAttemptId = attemptId;
      _onSampleRate(session.sampleRateHz);
      _dispatch(
        SetupSucceeded(
          attemptId,
          deviceInfo: session.deviceInfo,
          mtu: session.mtu,
          storedName: session.storedName,
        ),
      );
      if (!_disposed && _sessionAttemptId == attemptId) {
        session.enableFeedDelivery();
      }
    } on AttemptAbortedException {
      return;
    } catch (e) {
      if (_disposed) return;
      final link = _state.link;
      if (link is! SettingUpPhase || link.attemptId != attemptId) {
        debugPrint(
          'Ignoring stale post-connect failure for ${attempt.deviceId}: $e',
        );
        return;
      }
      debugPrint('Post-connect setup failed for ${attempt.deviceId}: $e');
      _dispatch(SetupFailedEvent(attemptId, detail: '$e'));
    }
  }

  Future<void> disconnectSelectedDevice() async {
    final link = _state.link;
    if (link is! BoundPhase || link is ClosingPhase) return;
    final attemptId = link.attemptId;
    _dispatch(const DisconnectRequested());
    await _waitForClose(attemptId);
  }

  // -- Live operations (RSSI, ADC telemetry, name, OTA) -----------------------

  void _startRssiPolling(int attemptId) {
    _stopRssiPolling();
    final readRssi = _sessionAttemptId == attemptId ? _session?.readRssi : null;
    if (readRssi == null) return;

    bool isCurrent() {
      final link = _state.link;
      return !_disposed &&
          link is StreamingPhase &&
          link.attemptId == attemptId;
    }

    Future<void> poll() async {
      if (!isCurrent()) return;
      try {
        final int rssi = await readRssi();
        if (isCurrent()) {
          final current = _telemetry.value ?? const LinkTelemetryView();
          _telemetry.value = current.copyWith(rssi: rssi);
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

  void _deliverAdcData(int attemptId, Uint8List data) {
    if (_disposed) return;
    final link = _state.link;
    if (link is! StreamingPhase || link.attemptId != attemptId) return;
    final current = _telemetry.value ?? const LinkTelemetryView();
    final n = data.length;
    final prevMin = current.minAdcPacketBytes;
    final prevMax = current.maxAdcPacketBytes;
    final nextMin = prevMin == null || n < prevMin ? n : prevMin;
    final nextMax = prevMax == null || n > prevMax ? n : prevMax;
    if (nextMin != prevMin || nextMax != prevMax) {
      _telemetry.value = current.copyWith(
        minAdcPacketBytes: nextMin,
        maxAdcPacketBytes: nextMax,
      );
    }
    _onAdcData(data);
  }

  /// Input is trimmed; empty (post-trim) CLEARS the name. Returns false when
  /// the device rejects the write, the transport fails, or the link drops.
  /// Throws on invalid input or no ready link.
  @useResult
  Future<bool> _setDeviceName(String name) async {
    final link = _state.link;
    final session = _session;
    if (link is! StreamingPhase ||
        session == null ||
        _sessionAttemptId != link.attemptId) {
      throw StateError('setDeviceName with no device connected');
    }
    final trimmed = name.trim();
    if (trimmed.isNotEmpty && !isValidDeviceName(trimmed)) {
      throw ArgumentError.value(name, 'name', 'invalid device name');
    }
    final stored = trimmed.isEmpty ? null : trimmed;
    final attemptId = link.attemptId;
    final bool ok;
    try {
      ok = await session.backend.storeDeviceName(stored);
    } catch (_) {
      return false;
    }
    final current = _state.link;
    if (_disposed ||
        current is! StreamingPhase ||
        current.attemptId != attemptId) {
      return false;
    }
    if (ok) {
      _dispatch(StoredNameChanged(attemptId, stored));
    }
    return ok;
  }

  Future<T> _runOta<T>(Future<T> Function(OtaClient client) body) {
    final link = _state.link;
    final session = _session;
    if (link is! StreamingPhase ||
        session == null ||
        _sessionAttemptId != link.attemptId) {
      throw StateError('OTA requires a ready device');
    }
    final runOta = session.runOta;
    if (runOta == null) {
      throw StateError('OTA is not available on this device');
    }
    return runOta(body);
  }

  Future<void> _onOtaAccepted(int attemptId) async {
    _dispatch(OtaAccepted(attemptId));
    await _waitForClose(attemptId);
  }

  // -- Disposal & web hot restart ---------------------------------------------

  /// Synchronous teardown shared by [dispose] and [shutdownForHotRestart].
  /// Returns the previous link phase and attempt handle so hot restart can
  /// release a live platform connection.
  (LinkPhase, LinkAttempt?) _silenceAndReleaseLocally() {
    _onAdcData = _ignoreFeedData;
    _onSampleRate = _ignoreSampleRate;
    final prevLink = _state.link;
    final prevAttempt = prevLink is BoundPhase
        ? _attempts[prevLink.attemptId]
        : null;
    // Invalidate an in-flight setup synchronously before any await.
    _dispatch(const LocalResetRequested());
    _attempts.clear();
    for (final waiter in _closeWaiters.values) {
      if (!waiter.isCompleted) waiter.complete();
    }
    _closeWaiters.clear();
    _session = null;
    _sessionAttemptId = null;
    _stopRssiPolling();
    _reconnectPoke?.cancel();
    _reconnectPoke = null;
    return (prevLink, prevAttempt);
  }

  void dispose() {
    if (_disposed) return;
    _silenceAndReleaseLocally();
    _disposed = true;
    unawaited(_radioSub.cancel());
    _radio.dispose();
    _linkPhase.dispose();
    _telemetry.dispose();
    _directory.dispose();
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
    if (_disposed) return;
    final wasScanning = _state.isScanning;
    final (prevLink, prevAttempt) = _silenceAndReleaseLocally();
    _disposed = true;
    unawaited(_radioSub.cancel());

    try {
      if (wasScanning) {
        await _radio.stopScan();
      }
      if (prevAttempt != null &&
          !prevAttempt.isSimulated &&
          (prevLink is ConnectingPhase || prevLink is ActiveLinkPhase)) {
        await prevAttempt.closePlatform();
      }
    } catch (_) {
      // Stale-generation teardown must never surface errors.
    } finally {
      _radio.dispose();
    }
  }
}
