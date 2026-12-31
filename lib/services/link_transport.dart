import 'dart:async';
import 'dart:convert';
import 'dart:math' show min;

import 'package:flutter/foundation.dart';
import 'package:universal_ble/universal_ble.dart';

import '../models/device_info.dart';
import 'adc_protocol.dart';
import 'bt_device_config.dart';
import 'gatt_link_backend.dart';
import 'kvs_client.dart';
import 'link_backend.dart';
import 'ota_client.dart';
import 'tx_power_protocol.dart';

/// The platform-facing half of one link: everything [BleLinkManager] drives
/// during connect, post-connect setup, and teardown — one shape for a real BLE
/// link ([BleLinkTransport]) and the simulated demo device (`DemoDevice`). The
/// manager never branches on which kind: the differences (RSSI, lifetime
/// attestation, platform release) are declared as [isSimulated].
abstract interface class LinkTransport {
  /// The platform device id (a synthetic constant for the demo).
  String get deviceId;

  /// The advertised/human name, before any stored name lands.
  String get displayName;

  /// False only for the simulated demo device (no radio): it attests no
  /// lifetime, has no RSSI, needs no platform-level GATT release, and (on web)
  /// no reconnect-settle embargo.
  bool get isSimulated;

  /// Bring the platform link up. Completes once the GATT link is usable;
  /// throws on failure.
  Future<void> connect();

  /// Unsubscribe the ADC feed, then release the platform link. Best-effort —
  /// never throws; a failed unsubscribe does not prevent platform release.
  Future<void> disconnect();

  /// Negotiate the ATT MTU, or null when the platform/link doesn't (web, demo).
  /// Throws on failure.
  Future<int?> negotiateMtu();

  /// Discover services and locate the ADC feed. Throws when the sampler
  /// service or ADC feed characteristic is absent — an unusable link.
  Future<void> discoverServices();

  /// Read the Device Information identity. Throws on failure — current
  /// firmware publishes every field. `serial` is null on web,
  /// where 0x2A25 is GATT-blocklisted; `frameworkRev` is null on firmware
  /// predating 0x2A28.
  Future<DeviceInfo> readDeviceInfo();

  /// Read the ADC boot config. Throws when unreadable — the conversions and
  /// the sample timeline both derive from it.
  Future<AdcConfig> readAdcConfig();

  /// Bring up the KVS channel backing [backend]. Throws on failure.
  Future<void> openBackend();

  /// The active backend, or null before [openBackend].
  LinkBackend? get backend;

  /// Subscribe to the ADC feed; throws on failure.
  Future<void> subscribeToAdcFeed();

  /// Unsubscribe from the ADC feed (the feed-maintenance pause).
  Future<void> unsubscribeFromAdcFeed();

  /// Read the live RSSI. Only called when ![isSimulated].
  Future<int> readRssi();

  /// Read the device's current transmit power in dBm.
  Future<int> readTxPowerDbm();

  /// Set the device's transmit power. Throws on a level the firmware won't
  /// accept.
  Future<void> setTxPowerDbm(int dbm);

  /// Route one OTA control notification to the live flash session's client.
  /// Frames only arrive during [runOta]; anything else drops like any
  /// unexpected characteristic.
  void handleOtaFrame(Uint8List data);

  /// True from session startup through cleanup. The manager uses this to leave
  /// disconnect reporting to the firmware-update flow, including the expected
  /// reboot after an accepted image.
  bool get isOtaActive;

  /// Run [body] as an OTA flash session: subscribe to the control
  /// characteristic, hand [body] a wired [OtaClient], then unwind. The ADC feed
  /// stays paused throughout (firmware rejects OTA writes while the streaming
  /// subscription holds the device lock). Throws on a transport with no OTA
  /// service (the demo).
  Future<T> runOta<T>(Future<T> Function(OtaClient client) body);

  /// Provide the sink the simulated feed pushes packets into. GATT transports
  /// ignore it — notifications arrive through the platform callback.
  void attachFeedSink(void Function(Uint8List data) sink);

  /// Release per-link resources (KVS client / feed). Idempotent.
  void dispose();
}

/// The real BLE link: every per-link platform call the manager makes, wrapped
/// in one object created per connect. It also owns the KVS channel
/// ([GattLinkBackend]) and the feed-pause hook the backend needs.
class BleLinkTransport implements LinkTransport {
  new({
    required this.deviceId,
    required this.displayName,
    required this.withFeedPaused,
    required this.onBrokenLink,
    required this.connectTimeout,
    required this.disconnectTimeout,
    this.isWeb = kIsWeb,
  });

  @override
  final String deviceId;

  @override
  final String displayName;

  /// Matches the manager's injected platform mode in tests.
  final bool isWeb;

  /// Run a KVS operation with the ADC feed subscription briefly paused,
  /// supplied by the link manager (which owns the subscription).
  final WithFeedPaused withFeedPaused;

  /// A failed KVS round trip leaves ambiguous wire state, so its link must end.
  final void Function(BleLinkTransport transport) onBrokenLink;

  final Duration connectTimeout;
  final Duration disconnectTimeout;
  static const Duration _disconnectUnsubscribeTimeout = Duration(
    milliseconds: 500,
  );

  /// Successful or still-in-flight subscribe operations. Entries are removed
  /// before unsubscribing: a failed teardown unsubscribe is not useful to
  /// retry, while an in-flight subscribe still needs that teardown attempt.
  final Set<(String, String)> _subscriptions = {};
  KvsClient? _client;
  GattLinkBackend? _backend;
  int? _mtu;
  OtaClient? _otaClient;
  bool _disposed = false;
  bool _otaActive = false;

  @override
  bool get isSimulated => false;

  @override
  bool get isOtaActive => _otaActive;

  @override
  LinkBackend? get backend => _backend;

  @override
  Future<void> connect() async {
    try {
      await UniversalBle.connect(deviceId, timeout: connectTimeout);
    } on UniversalBleException catch (e) {
      // Web reports a connect timeout as a package-specific exception, not
      // the TimeoutException the native connect timeout throws.
      if (e.code == UniversalBleErrorCode.connectionTimeout) {
        throw TimeoutException(e.message, connectTimeout);
      }
      rethrow;
    }
  }

  @override
  Future<void> disconnect() async {
    // Don't let older queued GATT work consume the unsubscribe deadline.
    UniversalBle.clearQueue(deviceId);

    // Firmware releases its KVS lock when the ADC CCCD is disabled, so the feed
    // goes first. Every characteristic needs a CCCD cleanup on Windows;
    // closing the WinRT objects alone can leave notifications holding the link.
    const order = [
      (btServiceId, btChrAdcFeedId),
      (btServiceId, btChrKvs),
      (otaServiceId, btChrOtaControl),
    ];
    for (final (service, characteristic) in order) {
      try {
        await _unsubscribe(
          service,
          characteristic,
          timeout: _disconnectUnsubscribeTimeout,
        );
      } catch (_) {}
    }
    await releaseOrphanGatt(deviceId, disconnectTimeout);
  }

  /// Best-effort release of a real platform link, also used for an orphaned
  /// GATT connection with no live transport object.
  static Future<void> releaseOrphanGatt(
    String deviceId,
    Duration timeout,
  ) async {
    try {
      // universal_ble.disconnect() bypasses its command queue. Drop queued
      // GATT work so it cannot be dispatched after the release or against a
      // replacement connection; an operation already in flight is not
      // interrupted.
      UniversalBle.clearQueue(deviceId);
      await UniversalBle.disconnect(deviceId, timeout: timeout);
      // Workaround for a universal_ble bug: its disconnect path can leave the
      // availability stream stale without this extra query.
      await UniversalBle.getBluetoothAvailabilityState();
    } catch (_) {
      // Best effort: the platform link is unwanted either way.
    }
  }

  @override
  Future<int?> negotiateMtu() async {
    if (isWeb) return null;
    _mtu = await UniversalBle.requestMtu(deviceId, 517);
    return _mtu;
  }

  @override
  Future<void> discoverServices() async {
    // TODO(ble): consider AndroidDiscoverServicesOptions(clearGattCache: true)
    // after an OTA flash — Android caches the GATT table per device and can
    // serve a stale layout if firmware ever moves services around between
    // versions. Not needed while the layout is stable.
    final discovered = await UniversalBle.discoverServices(deviceId);
    for (final service in discovered) {
      if (service.uuid != btServiceId) continue;
      for (final characteristic in service.characteristics) {
        if (characteristic.uuid == btChrAdcFeedId &&
            characteristic.properties.contains(CharacteristicProperty.notify)) {
          return;
        }
      }
    }
    throw StateError('ADC feed characteristic not found on $deviceId');
  }

  @override
  Future<DeviceInfo> readDeviceInfo() async {
    Future<String> readString(String characteristic) async => utf8.decode(
      await _retryOnce(
        () => UniversalBle.read(deviceId, btSvcDeviceInfo, characteristic),
      ),
    );

    Future<String?> readSoftwareRev() async {
      try {
        return await readString(btChrDisSoftwareRev);
      } on UniversalBleException catch (e) {
        if (e.code == UniversalBleErrorCode.characteristicNotFound) {
          return null;
        }
        rethrow;
      }
    }

    return DeviceInfo(
      manufacturer: await readString(btChrDisManufacturer),
      model: await readString(btChrDisModel),
      serial: isWeb ? null : await readString(btChrDisSerial),
      hardwareRev: await readString(btChrDisHardwareRev),
      firmwareRev: await readString(btChrDisFirmwareRev),
      frameworkRev: await readSoftwareRev(),
    );
  }

  @override
  Future<AdcConfig> readAdcConfig() async {
    final bytes = await _retryOnce(
      () => UniversalBle.read(deviceId, btServiceId, btChrAdcConfig),
    );
    final config = parseAdcConfig(bytes);
    if (config == null) {
      throw StateError('ADC config parse failed for $deviceId');
    }
    return config;
  }

  @override
  Future<void> openBackend() => _retryOnce(() async {
    final client = KvsClient(
      write: (bytes) =>
          UniversalBle.write(deviceId, btServiceId, btChrKvs, bytes),
      onBrokenLink: () => onBrokenLink(this),
    );
    await _subscribe(btServiceId, btChrKvs);
    if (_disposed) {
      client.abort();
      return;
    }
    _client = client;
    _backend = GattLinkBackend(client: client, withFeedPaused: withFeedPaused);
  });

  Future<void> _subscribe(String service, String characteristic) async {
    final subscription = (service, characteristic);
    _subscriptions.add(subscription);
    try {
      await UniversalBle.subscribeNotifications(
        deviceId,
        service,
        characteristic,
      );
    } catch (_) {
      _subscriptions.remove(subscription);
      rethrow;
    }
  }

  Future<void> _unsubscribe(
    String service,
    String characteristic, {
    Duration? timeout,
  }) async {
    final subscription = (service, characteristic);
    if (!_subscriptions.remove(subscription)) return;
    await UniversalBle.unsubscribe(
      deviceId,
      service,
      characteristic,
      timeout: timeout,
    );
  }

  @override
  Future<void> subscribeToAdcFeed() => _subscribe(btServiceId, btChrAdcFeedId);

  @override
  Future<void> unsubscribeFromAdcFeed() =>
      _unsubscribe(btServiceId, btChrAdcFeedId);

  @override
  Future<int> readRssi() => UniversalBle.readRssi(deviceId);

  @override
  Future<int> readTxPowerDbm() async => decodeTxPowerDbm(
    await UniversalBle.read(deviceId, btSvcTxPower, btChrTxPowerLevel),
  );

  @override
  Future<void> setTxPowerDbm(int dbm) => UniversalBle.write(
    deviceId,
    btSvcTxPowerSet,
    btChrTxPowerSet,
    encodeTxPowerDbm(dbm),
  );

  @override
  void handleOtaFrame(Uint8List data) => _otaClient?.handleNotification(data);

  @override
  Future<T> runOta<T>(
    Future<T> Function(OtaClient client) body,
  ) => withFeedPaused(() async {
    _otaActive = true;
    OtaClient? session;
    try {
      // An earlier feed-maintenance operation or a disconnect during the
      // subscribe may have disposed this transport.
      if (_disposed) throw StateError('OTA on a disposed link transport');
      await _subscribe(otaServiceId, btChrOtaControl);
      if (_disposed) throw StateError('OTA on a disposed link transport');

      // Fill two DLE payloads: 495 + ATT(3) + L2CAP(4) = 2 * 251.
      // Web has no reported MTU; keep the single-payload 247 -> 244 fallback.
      final mtu = _mtu;
      final client = OtaClient(
        chunkSize: mtu == null ? 244 : min(mtu - 3, 495),
        writeControl: (bytes) =>
            UniversalBle.write(deviceId, otaServiceId, btChrOtaControl, bytes),
        writeData: (bytes) =>
            UniversalBle.write(deviceId, otaServiceId, btChrOtaData, bytes),
      );
      session = client;
      _otaClient = client;
      return await body(client);
    } finally {
      final client = session;
      if (client != null) {
        _otaClient = null;
        client.abort();
        if (!_disposed) {
          try {
            await _unsubscribe(otaServiceId, btChrOtaControl);
          } catch (_) {
            // Teardown hygiene only; the session already settled.
          }
        }
      }
      _otaActive = false;
    }
  });

  @override
  void attachFeedSink(void Function(Uint8List data) sink) {}

  /// One retry on failure. A transient BLE hiccup is not a broken board, so the
  /// link's essential reads and channel bring-up get a second chance; a
  /// persistent failure still propagates (the caller fails the connection).
  /// Characteristic absence is permanent within this service discovery and is
  /// handled by the caller (optional Software Revision, or setup failure).
  Future<T> _retryOnce<T>(Future<T> Function() op) async {
    try {
      return await op();
    } on UniversalBleException catch (e) {
      if (_disposed || e.code == UniversalBleErrorCode.characteristicNotFound) {
        rethrow;
      }
      debugPrint('Link transport read failed, retrying once: $e');
      return op();
    } catch (e) {
      if (_disposed) rethrow;
      debugPrint('Link transport read failed, retrying once: $e');
      return op();
    }
  }

  @override
  void dispose() {
    _disposed = true;
    _client?.abort();
    _client = null;
    _backend = null;
    _otaClient?.abort();
    _otaClient = null;
  }
}
