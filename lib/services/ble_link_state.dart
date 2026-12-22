import 'package:meta/meta.dart';
import 'package:universal_ble/universal_ble.dart' show AvailabilityState;

import '../models/bt_scan.dart';
import '../models/device_info.dart';
import 'app_events.dart';

/// Why a connect attempt failed; the Devices row renders the hint.
enum ConnectFailureKind {
  /// Platform refused the connect. On web usually a stale device handle (a
  /// row left from an earlier session; universal_ble wraps the NetworkError
  /// as unknownError) — rescan + repick mints a fresh handle.
  failed,

  /// Exceeded `BleLinkManager.connectTimeout`; the platform attempt may still
  /// land late (see the unwanted-link guard in [reduceBleState]).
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

/// Stages of post-connect setup before the ADC feed is streaming.
enum SetupPhase {
  connected(BtLinkState.connected),
  readingConstants(BtLinkState.readingConstants),
  subscribing(BtLinkState.subscribing);

  new(this.state);

  final BtLinkState state;
}

/// Why a link is in [ClosingPhase]. Determines screen visibility and whether a
/// close timeout surfaces [BleDisconnectTimeout].
enum CloseKind {
  /// User-requested disconnect (or pre-scan disconnect). Shown as
  /// [BtLinkState.disconnecting]; timeout emits [BleDisconnectTimeout].
  userDisconnect,

  /// Accepted OTA image rebooting the device. Shown as
  /// [BtLinkState.disconnecting]; timeout is silent (reboot already won).
  otaReboot,

  /// Background platform release after a failed connect/setup or broken link.
  /// Hidden from screens as [BtLinkState.idle] while keeping `linkBusy` true.
  releasing,
}

/// Per-device "do not reconnect before" embargo on web. `universal_ble_web`
/// reserves a cancelled pending connect for 5 s; that reservation survives a
/// picker result (`pickerClears: false`), while the settling period after a
/// live-link teardown does not (`pickerClears: true`).
typedef WebEmbargo = ({int untilMs, bool pickerClears});

/// Per-device state accumulated across scans, connect attempts, and teardowns.
@immutable
class DeviceRecord {
  const new({this.discovered, this.outcome, this.lastAliveMs, this.embargo});

  final DiscoveredDevice? discovered;
  final DeviceOutcome? outcome;
  final int? lastAliveMs;
  final WebEmbargo? embargo;

  bool get isEmpty =>
      discovered == null &&
      outcome == null &&
      lastAliveMs == null &&
      embargo == null;
}

/// Live connection metrics updated independently of [LinkPhase] transitions.
@immutable
class LinkTelemetryView {
  const new({this.rssi, this.minAdcPacketBytes, this.maxAdcPacketBytes});

  final int? rssi;
  final int? minAdcPacketBytes;
  final int? maxAdcPacketBytes;

  LinkTelemetryView copyWith({
    int? rssi,
    int? minAdcPacketBytes,
    int? maxAdcPacketBytes,
  }) => LinkTelemetryView(
    rssi: rssi ?? this.rssi,
    minAdcPacketBytes: minAdcPacketBytes ?? this.minAdcPacketBytes,
    maxAdcPacketBytes: maxAdcPacketBytes ?? this.maxAdcPacketBytes,
  );

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is LinkTelemetryView &&
          other.rssi == rssi &&
          other.minAdcPacketBytes == minAdcPacketBytes &&
          other.maxAdcPacketBytes == maxAdcPacketBytes;

  @override
  int get hashCode => Object.hash(rssi, minAdcPacketBytes, maxAdcPacketBytes);
}

/// Adapter availability, scan status, and discovered devices for the Devices
/// tab.
@immutable
class BleDirectoryView {
  const new({
    required this.bluetoothState,
    required this.isScanning,
    required this.devices,
    required this.records,
  });

  final AvailabilityState bluetoothState;
  final bool isScanning;
  final List<DiscoveredDevice> devices;
  final Map<String, DeviceRecord> records;
}

/// Lifecycle phase of the single managed link slot. Every active attempt is
/// tagged with a monotonic [BoundPhase.attemptId] so stale async completions
/// are rejected in one check.
@immutable
sealed class LinkPhase {
  const new();

  /// Screen-facing state; [ClosingPhase] with [CloseKind.releasing] maps to
  /// [BtLinkState.idle] so background cleanup never paints an active row.
  BtLinkState get screenState;
}

final class IdleLink extends LinkPhase {
  const new();

  @override
  BtLinkState get screenState => BtLinkState.idle;
}

/// A phase that owns a platform or simulated link slot, including while closing
/// or releasing.
@immutable
sealed class BoundPhase extends LinkPhase {
  const new({
    required this.attemptId,
    required this.deviceId,
    required this.advertisedName,
    required this.isSimulated,
  });

  final int attemptId;
  final String deviceId;
  final String advertisedName;
  final bool isSimulated;

  String get fallbackName => advertisedName.isEmpty ? deviceId : advertisedName;

  String get displayName => fallbackName;
}

final class ConnectingPhase extends BoundPhase {
  const new({
    required super.attemptId,
    required super.deviceId,
    required super.advertisedName,
    required super.isSimulated,
  });

  @override
  BtLinkState get screenState => BtLinkState.connecting;
}

/// Post-connect phases ([SettingUpPhase] and [StreamingPhase]): GATT is up and
/// device metadata is accumulating or complete.
@immutable
sealed class ActiveLinkPhase extends BoundPhase {
  const new({
    required super.attemptId,
    required super.deviceId,
    required super.advertisedName,
    required super.isSimulated,
    required this.storedName,
  });

  final String? storedName;

  DeviceInfo? get deviceInfo;
  int? get mtu;

  @override
  String get displayName => storedName ?? super.displayName;
}

final class SettingUpPhase extends ActiveLinkPhase {
  const new({
    required super.attemptId,
    required super.deviceId,
    required super.advertisedName,
    required super.isSimulated,
    required this.phase,
    super.storedName,
    this.deviceInfo,
    this.mtu,
  });

  final SetupPhase phase;

  @override
  final DeviceInfo? deviceInfo;

  @override
  final int? mtu;

  @override
  BtLinkState get screenState => phase.state;
}

/// Fully set up and streaming: [deviceInfo] is non-null by construction.
final class StreamingPhase extends ActiveLinkPhase {
  const new({
    required super.attemptId,
    required super.deviceId,
    required super.advertisedName,
    required super.isSimulated,
    required this.deviceInfo,
    required this.mtu,
    super.storedName,
    this.otaActive = false,
  });

  @override
  final DeviceInfo deviceInfo;

  @override
  final int? mtu;

  final bool otaActive;

  @override
  BtLinkState get screenState => BtLinkState.streaming;
}

final class ClosingPhase extends BoundPhase {
  const new({
    required super.attemptId,
    required super.deviceId,
    required super.advertisedName,
    required super.isSimulated,
    required this.kind,
    required this.storedName,
  });

  final CloseKind kind;
  final String? storedName;

  @override
  String get displayName => storedName ?? super.displayName;

  @override
  BtLinkState get screenState => kind == CloseKind.releasing
      ? BtLinkState.idle
      : BtLinkState.disconnecting;
}

/// Immutable snapshot of the BLE link manager's state machine.
@immutable
class BleState {
  const new({
    this.bluetoothState = AvailabilityState.unknown,
    this.isScanning = false,
    this.link = const IdleLink(),
    this.nextAttemptId = 1,
    this.devices = const {},
  });

  final AvailabilityState bluetoothState;
  final bool isScanning;
  final LinkPhase link;
  final int nextAttemptId;
  final Map<String, DeviceRecord> devices;

  bool get isStreaming => link is StreamingPhase;

  bool get isLinkUp => link is ActiveLinkPhase;

  bool get linkBusy => link is! IdleLink;

  BtLinkState get linkState => link.screenState;

  bool get canStartScan => !linkBusy || isStreaming;

  String get connectedDeviceId => switch (link) {
    final ActiveLinkPhase p => p.deviceId,
    _ => '',
  };

  String get activeDeviceId => switch (link) {
    IdleLink() || ClosingPhase(kind: CloseKind.releasing) => '',
    final BoundPhase p => p.deviceId,
  };

  String get connectedDeviceName => switch (link) {
    IdleLink() || ClosingPhase(kind: CloseKind.releasing) => '',
    final BoundPhase p => p.displayName,
  };

  String? get connectedStoredDeviceName => switch (link) {
    final ActiveLinkPhase p => p.storedName,
    _ => null,
  };

  DeviceInfo? get connectedDeviceInfo => switch (link) {
    final ActiveLinkPhase p => p.deviceInfo,
    _ => null,
  };

  int? get negotiatedMtu => switch (link) {
    final ActiveLinkPhase p => p.mtu,
    _ => null,
  };

  bool get linkIsSimulated => switch (link) {
    final ActiveLinkPhase p => p.isSimulated,
    _ => false,
  };

  List<DiscoveredDevice> get discoveredDevices =>
      List.unmodifiable([for (final r in devices.values) ?r.discovered]);

  DeviceOutcome? outcomeFor(String deviceId) => devices[deviceId]?.outcome;

  bool reconnectPendingFor(String deviceId, {required int nowMs}) {
    final embargo = devices[deviceId]?.embargo;
    return embargo != null && embargo.untilMs > nowMs;
  }

  bool canConnectTo(String deviceId, {required int nowMs}) =>
      !linkBusy && !reconnectPendingFor(deviceId, nowMs: nowMs);

  int? lastAliveMs(String deviceId, {required bool isWeb}) {
    final record = devices[deviceId];
    final stamp = record?.lastAliveMs;
    // Web scan results are picker picks, not adverts.
    if (isWeb) return stamp;
    final scanTs = record?.discovered?.timestamp;
    if (stamp == null) return scanTs;
    if (scanTs == null) return stamp;
    return stamp > scanTs ? stamp : scanTs;
  }

  /// Earliest active embargo deadline across all devices, or null if none.
  int? nextEmbargoExpiryMs({required int nowMs}) {
    int? earliest;
    for (final record in devices.values) {
      final until = record.embargo?.untilMs;
      if (until == null || until <= nowMs) continue;
      if (earliest == null || until < earliest) earliest = until;
    }
    return earliest;
  }

  BleDirectoryView toDirectoryView() => BleDirectoryView(
    bluetoothState: bluetoothState,
    isScanning: isScanning,
    devices: discoveredDevices,
    records: Map.unmodifiable(devices),
  );

  BleState _copyWith({
    AvailabilityState? bluetoothState,
    bool? isScanning,
    LinkPhase? link,
    int? nextAttemptId,
    Map<String, DeviceRecord>? devices,
  }) => BleState(
    bluetoothState: bluetoothState ?? this.bluetoothState,
    isScanning: isScanning ?? this.isScanning,
    link: link ?? this.link,
    nextAttemptId: nextAttemptId ?? this.nextAttemptId,
    devices: devices ?? this.devices,
  );
}

/// Inputs to [reduceBleState].
@immutable
sealed class BleEvent {
  const new();
}

final class AvailabilityChanged extends BleEvent {
  const new(this.state);

  final AvailabilityState state;
}

final class ScanStarted extends BleEvent {
  const new({required this.clearDevices});

  final bool clearDevices;
}

final class ScanStartFailed extends BleEvent {
  const new({required this.restoreDevices});

  final Map<String, DiscoveredDevice> restoreDevices;
}

final class ScanStopped extends BleEvent {
  const new();
}

final class DeviceScanned extends BleEvent {
  const new(this.device);

  final DiscoveredDevice device;
}

final class ConnectRequested extends BleEvent {
  const new({
    required this.deviceId,
    required this.advertisedName,
    required this.isSimulated,
    this.clearPickerEmbargo = false,
  });

  final String deviceId;
  final String advertisedName;
  final bool isSimulated;
  final bool clearPickerEmbargo;
}

final class ConnectSucceeded extends BleEvent {
  const new(this.attemptId);

  final int attemptId;
}

final class ConnectFailed extends BleEvent {
  const new(this.attemptId, {required this.timedOut});

  final int attemptId;
  final bool timedOut;
}

final class SetupUpdated extends BleEvent {
  const new(
    this.attemptId, {
    this.phase,
    this.mtu,
    this.hasMtu = false,
    this.deviceInfo,
    this.storedName,
    this.hasStoredName = false,
  });

  final int attemptId;
  final SetupPhase? phase;
  final int? mtu;
  final bool hasMtu;
  final DeviceInfo? deviceInfo;
  final String? storedName;
  final bool hasStoredName;
}

final class SetupSucceeded extends BleEvent {
  const new(
    this.attemptId, {
    required this.deviceInfo,
    required this.mtu,
    required this.storedName,
  });

  final int attemptId;
  final DeviceInfo deviceInfo;
  final int? mtu;
  final String? storedName;
}

final class SetupFailedEvent extends BleEvent {
  const new(this.attemptId, {required this.detail});

  final int attemptId;
  final String detail;
}

final class StoredNameChanged extends BleEvent {
  const new(this.attemptId, this.storedName);

  final int attemptId;
  final String? storedName;
}

final class OtaActivityChanged extends BleEvent {
  const new(this.attemptId, {required this.active});

  final int attemptId;
  final bool active;
}

final class OtaAccepted extends BleEvent {
  const new(this.attemptId);

  final int attemptId;
}

final class SessionBroken extends BleEvent {
  const new(this.attemptId);

  final int attemptId;
}

final class DisconnectRequested extends BleEvent {
  const new();
}

final class PlatformConnectionChanged extends BleEvent {
  const new({required this.deviceId, required this.isConnected, this.error});

  final String deviceId;
  final bool isConnected;
  final String? error;
}

final class CloseSettled extends BleEvent {
  const new(this.attemptId, {required this.settled});

  final int attemptId;
  final bool settled;
}

final class EmbargoExpired extends BleEvent {
  const new();
}

final class LocalResetRequested extends BleEvent {
  const new();
}

/// Side effects requested by [reduceBleState] and executed by `BleLinkManager`.
@immutable
sealed class BleEffect {
  const new();
}

final class EmitAppEvent extends BleEffect {
  const new(this.event);

  final AppEvent event;
}

final class AbortAttemptLocally extends BleEffect {
  const new(this.attemptId);

  final int attemptId;
}

final class ClosePlatformAttempt extends BleEffect {
  const new(this.attemptId);

  final int attemptId;
}

final class ReleaseOrphanGatt extends BleEffect {
  const new(this.deviceId);

  final String deviceId;
}

final class ScheduleEmbargoPoke extends BleEffect {
  const new();
}

final class StartRssiPolling extends BleEffect {
  const new(this.attemptId);

  final int attemptId;
}

final class StopRssiPolling extends BleEffect {
  const new();
}

typedef BleTransition = ({BleState state, List<BleEffect> effects});

/// Pure state transition function for [BleLinkManager].
BleTransition reduceBleState(
  BleState state,
  BleEvent event, {
  required int nowMs,
  required bool isWeb,
  required Duration reconnectSettleDelay,
}) {
  switch (event) {
    case AvailabilityChanged(state: final nextAvailability):
      final cleared = nextAvailability == AvailabilityState.poweredOff
          ? _clearDiscovered(state.devices)
          : state.devices;
      return (
        state: state._copyWith(
          bluetoothState: nextAvailability,
          isScanning: nextAvailability == AvailabilityState.poweredOff
              ? false
              : state.isScanning,
          devices: cleared,
        ),
        effects: const [],
      );

    case ScanStarted(:final clearDevices):
      return (
        state: state._copyWith(
          isScanning: true,
          devices: clearDevices
              ? _clearDiscovered(state.devices)
              : state.devices,
        ),
        effects: const [],
      );

    case ScanStartFailed(:final restoreDevices):
      return (
        state: state._copyWith(
          isScanning: false,
          devices: _restoreDiscovered(state.devices, restoreDevices),
        ),
        effects: const [],
      );

    case ScanStopped():
      return (state: state._copyWith(isScanning: false), effects: const []);

    case DeviceScanned(:final device):
      final existing = state.devices[device.deviceId];
      // Plain ADV packets often omit the name (it may only ride in SCAN_RSP),
      // so a nameless re-advertisement must not blank the row title.
      final mapped = DiscoveredDevice(
        deviceId: device.deviceId,
        name: device.name ?? existing?.discovered?.name,
        rssi: device.rssi,
        timestamp: device.timestamp,
      );
      // A re-discovered device is a fresh platform handle; SetupFailed and
      // Disconnected describe the link and survive a re-find.
      final outcome = existing?.outcome is ConnectRefused
          ? null
          : existing?.outcome;
      final nextRecord = DeviceRecord(
        discovered: mapped,
        outcome: outcome,
        lastAliveMs: existing?.lastAliveMs,
        embargo: existing?.embargo,
      );
      final nextDevices = Map<String, DeviceRecord>.of(state.devices);
      // Re-insert newly discovered entries at the tail so fresh rows keep scan
      // order even if an earlier outcome/stamp existed for the same deviceId.
      if (existing?.discovered == null) {
        nextDevices.remove(device.deviceId);
      }
      nextDevices[device.deviceId] = nextRecord;
      return (state: state._copyWith(devices: nextDevices), effects: const []);

    case ConnectRequested(
      :final deviceId,
      :final advertisedName,
      :final isSimulated,
      :final clearPickerEmbargo,
    ):
      var working = state;
      if (clearPickerEmbargo &&
          (working.devices[deviceId]?.embargo?.pickerClears ?? false)) {
        working = working._copyWith(
          devices: _updateRecord(working.devices, deviceId, clearEmbargo: true),
        );
      }
      if (!working.canConnectTo(deviceId, nowMs: nowMs)) {
        return (state: working, effects: const []);
      }
      final attemptId = working.nextAttemptId;
      final nextDevices = _updateRecord(
        working.devices,
        deviceId,
        clearOutcome: true,
      );
      return (
        state: working._copyWith(
          link: ConnectingPhase(
            attemptId: attemptId,
            deviceId: deviceId,
            advertisedName: advertisedName,
            isSimulated: isSimulated,
          ),
          nextAttemptId: attemptId + 1,
          devices: nextDevices,
        ),
        effects: const [],
      );

    case ConnectSucceeded(:final attemptId):
      final link = state.link;
      if (link is! ConnectingPhase || link.attemptId != attemptId) {
        return (state: state, effects: const []);
      }
      return (
        state: state._copyWith(
          link: SettingUpPhase(
            attemptId: link.attemptId,
            deviceId: link.deviceId,
            advertisedName: link.advertisedName,
            isSimulated: link.isSimulated,
            phase: SetupPhase.connected,
          ),
        ),
        effects: const [],
      );

    case ConnectFailed(:final attemptId, :final timedOut):
      final link = state.link;
      if (link is! ConnectingPhase || link.attemptId != attemptId) {
        return (state: state, effects: const []);
      }
      return _exitLink(
        state,
        link,
        nowMs: nowMs,
        isWeb: isWeb,
        reconnectSettleDelay: reconnectSettleDelay,
        closeKind: CloseKind.releasing,
        stampConnectingEmbargo: timedOut,
        outcome: ConnectRefused(
          timedOut ? ConnectFailureKind.timeout : ConnectFailureKind.failed,
        ),
        setOutcome: true,
      );

    case SetupUpdated(
      :final attemptId,
      :final phase,
      :final mtu,
      :final hasMtu,
      :final deviceInfo,
      :final storedName,
      :final hasStoredName,
    ):
      final link = state.link;
      if (link is! SettingUpPhase || link.attemptId != attemptId) {
        return (state: state, effects: const []);
      }
      return (
        state: state._copyWith(
          link: SettingUpPhase(
            attemptId: link.attemptId,
            deviceId: link.deviceId,
            advertisedName: link.advertisedName,
            isSimulated: link.isSimulated,
            phase: phase ?? link.phase,
            mtu: hasMtu ? mtu : link.mtu,
            deviceInfo: deviceInfo ?? link.deviceInfo,
            storedName: hasStoredName ? storedName : link.storedName,
          ),
        ),
        effects: const [],
      );

    case SetupSucceeded(
      :final attemptId,
      :final deviceInfo,
      :final mtu,
      :final storedName,
    ):
      final link = state.link;
      if (link is! SettingUpPhase || link.attemptId != attemptId) {
        return (state: state, effects: const []);
      }
      final nextDevices = (!link.isSimulated && link.deviceId.isNotEmpty)
          ? _updateRecord(state.devices, link.deviceId, lastAliveMs: nowMs)
          : state.devices;
      return (
        state: state._copyWith(
          link: StreamingPhase(
            attemptId: link.attemptId,
            deviceId: link.deviceId,
            advertisedName: link.advertisedName,
            isSimulated: link.isSimulated,
            deviceInfo: deviceInfo,
            mtu: mtu,
            storedName: storedName,
          ),
          devices: nextDevices,
        ),
        effects: [StartRssiPolling(link.attemptId)],
      );

    case SetupFailedEvent(:final attemptId, :final detail):
      final link = state.link;
      if (link is! SettingUpPhase || link.attemptId != attemptId) {
        return (state: state, effects: const []);
      }
      return _exitLink(
        state,
        link,
        nowMs: nowMs,
        isWeb: isWeb,
        reconnectSettleDelay: reconnectSettleDelay,
        closeKind: CloseKind.releasing,
        outcome: SetupFailed(detail),
        setOutcome: true,
        appEvent: BleConnectionFailed(link.fallbackName),
      );

    case StoredNameChanged(:final attemptId, :final storedName):
      final link = state.link;
      if (link is! StreamingPhase || link.attemptId != attemptId) {
        return (state: state, effects: const []);
      }
      return (
        state: state._copyWith(
          link: StreamingPhase(
            attemptId: link.attemptId,
            deviceId: link.deviceId,
            advertisedName: link.advertisedName,
            isSimulated: link.isSimulated,
            deviceInfo: link.deviceInfo,
            mtu: link.mtu,
            storedName: storedName,
            otaActive: link.otaActive,
          ),
        ),
        effects: const [],
      );

    case OtaActivityChanged(:final attemptId, :final active):
      final link = state.link;
      if (link is! StreamingPhase ||
          link.attemptId != attemptId ||
          link.otaActive == active) {
        return (state: state, effects: const []);
      }
      return (
        state: state._copyWith(
          link: StreamingPhase(
            attemptId: link.attemptId,
            deviceId: link.deviceId,
            advertisedName: link.advertisedName,
            isSimulated: link.isSimulated,
            deviceInfo: link.deviceInfo,
            mtu: link.mtu,
            storedName: link.storedName,
            otaActive: active,
          ),
        ),
        effects: const [],
      );

    case OtaAccepted(:final attemptId):
      final link = state.link;
      if (link is! StreamingPhase || link.attemptId != attemptId) {
        return (state: state, effects: const []);
      }
      return _exitLink(
        state,
        link,
        nowMs: nowMs,
        isWeb: isWeb,
        reconnectSettleDelay: reconnectSettleDelay,
        closeKind: CloseKind.otaReboot,
      );

    case SessionBroken(:final attemptId):
      final link = state.link;
      if (link is! StreamingPhase || link.attemptId != attemptId) {
        return (state: state, effects: const []);
      }
      return _exitLink(
        state,
        link,
        nowMs: nowMs,
        isWeb: isWeb,
        reconnectSettleDelay: reconnectSettleDelay,
        closeKind: CloseKind.releasing,
        appEvent: BleConnectionLost(link.displayName),
      );

    case DisconnectRequested():
      final link = state.link;
      switch (link) {
        case IdleLink() || ClosingPhase():
          return (state: state, effects: const []);
        case ConnectingPhase():
          return _exitLink(
            state,
            link,
            nowMs: nowMs,
            isWeb: isWeb,
            reconnectSettleDelay: reconnectSettleDelay,
            closeKind: CloseKind.userDisconnect,
            stampConnectingEmbargo: true,
          );
        case ActiveLinkPhase():
          return _exitLink(
            state,
            link,
            nowMs: nowMs,
            isWeb: isWeb,
            reconnectSettleDelay: reconnectSettleDelay,
            closeKind: CloseKind.userDisconnect,
          );
      }

    case PlatformConnectionChanged(
      :final deviceId,
      :final isConnected,
      :final error,
    ):
      final link = state.link;
      // Unwanted-link guard: events for another device, or connected events
      // when no link is expected (idle or closing). A platform connect can
      // complete after we timed out or cancelled; release it so it can't leak.
      if (link is! BoundPhase ||
          link.deviceId != deviceId ||
          (isConnected && link is ClosingPhase)) {
        if (isConnected) {
          return (state: state, effects: [ReleaseOrphanGatt(deviceId)]);
        }
        return (state: state, effects: const []);
      }
      if (isConnected) {
        // The connect() continuation owns post-connect setup; duplicate
        // connected events while active are ignored.
        return (state: state, effects: const []);
      }
      switch (link) {
        case ConnectingPhase():
          // Native refusal callback arrives before connect() errors.
          return _exitLink(
            state,
            link,
            nowMs: nowMs,
            isWeb: isWeb,
            reconnectSettleDelay: reconnectSettleDelay,
            closeKind: null,
            outcome: const ConnectRefused(ConnectFailureKind.failed),
            setOutcome: true,
          );
        case ActiveLinkPhase():
          // During OTA the update UI owns failure copy, and an accepted
          // image's reboot is success.
          final reportLost = link is! StreamingPhase || !link.otaActive;
          return _exitLink(
            state,
            link,
            nowMs: nowMs,
            isWeb: isWeb,
            reconnectSettleDelay: reconnectSettleDelay,
            closeKind: null,
            outcome: reportLost && error != null && error.isNotEmpty
                ? Disconnected(error)
                : null,
            setOutcome: reportLost,
            appEvent: reportLost ? BleConnectionLost(link.displayName) : null,
          );
        case ClosingPhase():
          // Platform disconnect settled cleanly; stamps were recorded when
          // entering ClosingPhase.
          return (
            state: state._copyWith(link: const IdleLink()),
            effects: [
              AbortAttemptLocally(link.attemptId),
              const StopRssiPolling(),
            ],
          );
      }

    case CloseSettled(:final attemptId, :final settled):
      final link = state.link;
      if (link is! ClosingPhase || link.attemptId != attemptId) {
        return (state: state, effects: const []);
      }
      final timeoutNotice =
          !settled && link.kind == CloseKind.userDisconnect && !link.isSimulated
          ? BleDisconnectTimeout(link.displayName)
          : null;
      return (
        state: state._copyWith(link: const IdleLink()),
        effects: [
          AbortAttemptLocally(link.attemptId),
          const StopRssiPolling(),
          if (timeoutNotice != null) EmitAppEvent(timeoutNotice),
        ],
      );

    case EmbargoExpired():
      var changed = false;
      final nextDevices = Map<String, DeviceRecord>.of(state.devices);
      for (final entry in state.devices.entries) {
        final embargo = entry.value.embargo;
        if (embargo != null && embargo.untilMs <= nowMs) {
          changed = true;
          final updated = DeviceRecord(
            discovered: entry.value.discovered,
            outcome: entry.value.outcome,
            lastAliveMs: entry.value.lastAliveMs,
          );
          if (updated.isEmpty) {
            nextDevices.remove(entry.key);
          } else {
            nextDevices[entry.key] = updated;
          }
        }
      }
      if (!changed) return (state: state, effects: const []);
      return (state: state._copyWith(devices: nextDevices), effects: const []);

    case LocalResetRequested():
      final link = state.link;
      if (link is! BoundPhase) return (state: state, effects: const []);
      return (
        state: state._copyWith(link: const IdleLink()),
        effects: [AbortAttemptLocally(link.attemptId), const StopRssiPolling()],
      );
  }
}

/// Single funnel for every transition leaving [ConnectingPhase] or
/// [ActiveLinkPhase]. Enforces proof-of-life stamping, web reconnect embargoes,
/// outcome recording, and teardown effects in one place.
BleTransition _exitLink(
  BleState state,
  BoundPhase link, {
  required int nowMs,
  required bool isWeb,
  required Duration reconnectSettleDelay,
  required CloseKind? closeKind,
  bool stampConnectingEmbargo = false,
  DeviceOutcome? outcome,
  bool setOutcome = false,
  AppEvent? appEvent,
}) {
  final wasActive = link is ActiveLinkPhase;
  final stampAlive = wasActive && !link.isSimulated && link.deviceId.isNotEmpty;
  final shouldStampEmbargo =
      isWeb && !link.isSimulated && (wasActive || stampConnectingEmbargo);

  final nextDevices = _updateRecord(
    state.devices,
    link.deviceId,
    lastAliveMs: stampAlive ? nowMs : null,
    outcome: outcome,
    setOutcome: setOutcome,
    embargo: shouldStampEmbargo
        ? (
            untilMs: nowMs + reconnectSettleDelay.inMilliseconds,
            pickerClears: wasActive,
          )
        : null,
  );

  final nextLink = closeKind != null
      ? ClosingPhase(
          attemptId: link.attemptId,
          deviceId: link.deviceId,
          advertisedName: link.advertisedName,
          isSimulated: link.isSimulated,
          kind: closeKind,
          storedName: link is ActiveLinkPhase ? link.storedName : null,
        )
      : const IdleLink();

  return (
    state: state._copyWith(link: nextLink, devices: nextDevices),
    effects: [
      AbortAttemptLocally(link.attemptId),
      const StopRssiPolling(),
      if (shouldStampEmbargo) const ScheduleEmbargoPoke(),
      if (appEvent != null) EmitAppEvent(appEvent),
      if (closeKind != null) ClosePlatformAttempt(link.attemptId),
    ],
  );
}

Map<String, DeviceRecord> _clearDiscovered(Map<String, DeviceRecord> devices) {
  final next = <String, DeviceRecord>{};
  for (final entry in devices.entries) {
    final stripped = DeviceRecord(
      outcome: entry.value.outcome,
      lastAliveMs: entry.value.lastAliveMs,
      embargo: entry.value.embargo,
    );
    if (!stripped.isEmpty) {
      next[entry.key] = stripped;
    }
  }
  return next;
}

Map<String, DeviceRecord> _restoreDiscovered(
  Map<String, DeviceRecord> devices,
  Map<String, DiscoveredDevice> restored,
) {
  final next = _clearDiscovered(devices);
  for (final entry in restored.entries) {
    final existing = next[entry.key];
    next[entry.key] = DeviceRecord(
      discovered: entry.value,
      outcome: existing?.outcome,
      lastAliveMs: existing?.lastAliveMs,
      embargo: existing?.embargo,
    );
  }
  return next;
}

Map<String, DeviceRecord> _updateRecord(
  Map<String, DeviceRecord> devices,
  String deviceId, {
  int? lastAliveMs,
  DeviceOutcome? outcome,
  bool setOutcome = false,
  bool clearOutcome = false,
  WebEmbargo? embargo,
  bool clearEmbargo = false,
}) {
  if (deviceId.isEmpty) return devices;
  final existing = devices[deviceId];
  final nextRecord = DeviceRecord(
    discovered: existing?.discovered,
    outcome: clearOutcome
        ? null
        : setOutcome
        ? outcome
        : existing?.outcome,
    lastAliveMs: lastAliveMs ?? existing?.lastAliveMs,
    embargo: clearEmbargo ? null : (embargo ?? existing?.embargo),
  );
  final next = Map<String, DeviceRecord>.of(devices);
  if (nextRecord.isEmpty) {
    next.remove(deviceId);
  } else {
    next[deviceId] = nextRecord;
  }
  return next;
}
