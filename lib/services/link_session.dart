import 'dart:async';
import 'dart:convert';
import 'dart:math' show min;

import 'package:flutter/foundation.dart';
import 'package:universal_ble/universal_ble.dart';

import '../models/device_flash.dart';
import '../models/device_info.dart';
import '../utils/future_chain.dart';
import '../utils/log.dart';
import 'adc_protocol.dart';
import 'ble_link_state.dart';
import 'ble_radio_port.dart';
import 'bt_device_config.dart';
import 'gatt_link_backend.dart';
import 'kvs_client.dart';
import 'kvs_protocol.dart';
import 'link_backend.dart';
import 'ota_client.dart';

/// Thrown internally by [LinkAttempt.setup] when [LinkAttempt.abortLocal]
/// cancelled the attempt before setup finished.
final class AttemptAbortedException implements Exception {
  const new();
}

/// Progress and live-link callbacks wired into a [LinkAttempt] during setup.
typedef SetupCallbacks = ({
  void Function(int? mtu) onMtu,
  void Function(DeviceInfo info) onDeviceInfo,
  void Function(SetupPhase phase) onPhase,
  void Function(String? storedName) onStoredName,
  void Function(LinkBackend backend, DeviceFlash flash) onFlash,
  void Function(Uint8List data) onAdcData,
  VoidCallback onBroken,
  void Function(bool active) onOtaActiveChanged,
  Future<void> Function() onOtaAccepted,
});

/// Capabilities of an established, streaming link. Non-null fields are guaranteed
/// by construction; unsupported capabilities (web/demo RSSI, demo OTA) are null
/// instead of throwing at call time.
class ConnectedSession {
  const new({
    required this.deviceInfo,
    required this.mtu,
    required this.storedName,
    required this.sampleRateHz,
    required this.backend,
    required this.readRssi,
    required this.runOta,
    required this.enableFeedDelivery,
  });

  final DeviceInfo deviceInfo;
  final int? mtu;
  final String? storedName;
  final int sampleRateHz;
  final LinkBackend backend;

  /// Null when the link has no radio or the platform cannot read RSSI.
  final Future<int> Function()? readRssi;

  /// Null when the link has no OTA service (the demo device).
  final Future<T> Function<T>(Future<T> Function(OtaClient client) body)?
  runOta;

  /// Opens the ADC packet gate once the manager has pushed [sampleRateHz] and
  /// entered [StreamingPhase].
  final VoidCallback enableFeedDelivery;
}

/// One in-flight or active connection attempt created by a [LinkConnector].
abstract interface class LinkAttempt {
  String get deviceId;
  String get advertisedName;
  bool get isSimulated;

  /// Bring the underlying link up. Completes when connected; throws on failure.
  Future<void> connect();

  /// Run post-connect setup and return a fully populated [ConnectedSession].
  Future<ConnectedSession> setup(SetupCallbacks callbacks);

  /// Route one platform characteristic notification for [deviceId].
  void handleNotification(BleCharacteristicValue update);

  /// Synchronously silence local protocol work and mark this attempt dead.
  /// Idempotent.
  void abortLocal();

  /// Best-effort platform disconnect / feed teardown. Never throws.
  Future<void> closePlatform();
}

/// Factory for one [LinkAttempt] per connect (implemented by [GattLinkConnector]
/// and `DemoDevice`).
abstract interface class LinkConnector {
  LinkAttempt startAttempt();
}

/// Best-effort release of an orphaned platform GATT link with no live attempt.
Future<void> releaseOrphanGatt(
  BleRadioPort radio,
  String deviceId,
  Duration timeout,
) async {
  try {
    // universal_ble.disconnect() bypasses its command queue. Drop queued GATT
    // work so it cannot be dispatched after the release or against a
    // replacement connection; an operation already in flight is not
    // interrupted.
    radio.clearQueue(deviceId);
    await radio.disconnect(deviceId, timeout: timeout);
    // Workaround for a universal_ble bug: its disconnect path can leave the
    // availability stream stale without this extra query.
    await radio.getAvailabilityState();
  } catch (_) {
    // Best effort: the platform link is unwanted either way.
  }
}

/// Real GATT connector: spawns one [_GattLinkAttempt] per connect attempt.
class GattLinkConnector implements LinkConnector {
  const new({
    required this.radio,
    required this.deviceId,
    required this.advertisedName,
    required this.connectTimeout,
    required this.disconnectTimeout,
    required this.isWeb,
  });

  final BleRadioPort radio;
  final String deviceId;
  final String advertisedName;
  final Duration connectTimeout;
  final Duration disconnectTimeout;
  final bool isWeb;

  @override
  LinkAttempt startAttempt() => _GattLinkAttempt(
    radio: radio,
    deviceId: deviceId,
    advertisedName: advertisedName,
    connectTimeout: connectTimeout,
    disconnectTimeout: disconnectTimeout,
    isWeb: isWeb,
  );
}

class _GattLinkAttempt implements LinkAttempt {
  new({
    required this.radio,
    required this.deviceId,
    required this.advertisedName,
    required this.connectTimeout,
    required this.disconnectTimeout,
    required this.isWeb,
  });

  static const Duration _disconnectUnsubscribeTimeout = Duration(
    milliseconds: 500,
  );

  /// The firmware releases its device lock inside the CCC-write callback,
  /// ahead of the unsubscribe's completion — but only when the platform
  /// actually ordered and awaited the descriptor write. A KVS write that lands
  /// before release gets a busy response; if NimBLE cannot allocate the
  /// response mbuf, no notification arrives and the command times out instead.
  /// 300 ms is a guess, not measured.
  static const Duration _feedPauseSettle = Duration(milliseconds: 300);

  final BleRadioPort radio;

  @override
  final String deviceId;

  @override
  final String advertisedName;

  final Duration connectTimeout;
  final Duration disconnectTimeout;
  final bool isWeb;

  @override
  bool get isSimulated => false;

  /// Successful or still-in-flight subscribe operations. Entries are removed
  /// before unsubscribing: a failed teardown unsubscribe is not useful to
  /// retry, while an in-flight subscribe still needs that teardown attempt.
  final Set<(String, String)> _subscriptions = {};
  final FutureChain _feedMaintenance = FutureChain();

  KvsClient? _kvsClient;
  OtaClient? _otaClient;
  int? _mtu;
  bool _disposed = false;
  bool _feedOpen = false;

  void Function(Uint8List data)? _onAdcData;
  VoidCallback? _onBroken;
  void Function(bool active)? _onOtaActiveChanged;
  Future<void> Function()? _onOtaAccepted;

  Future<T> _step<T>(Future<T> operation) async {
    final result = await operation;
    if (_disposed) throw const AttemptAbortedException();
    return result;
  }

  @override
  Future<void> connect() async {
    try {
      await radio.connect(deviceId, timeout: connectTimeout);
    } on UniversalBleException catch (e) {
      // Web reports a connect timeout as a package-specific exception, not the
      // TimeoutException the native connect timeout throws.
      if (e.code == UniversalBleErrorCode.connectionTimeout) {
        throw TimeoutException(e.message, connectTimeout);
      }
      rethrow;
    }
  }

  @override
  Future<ConnectedSession> setup(SetupCallbacks callbacks) async {
    if (_disposed) throw const AttemptAbortedException();
    _onAdcData = callbacks.onAdcData;
    _onBroken = callbacks.onBroken;
    _onOtaActiveChanged = callbacks.onOtaActiveChanged;
    _onOtaAccepted = callbacks.onOtaAccepted;

    final mtu = await _step(_negotiateMtu());
    callbacks.onMtu(mtu);

    await _step(_discoverServices());

    final deviceInfo = await _step(_readDeviceInfo());
    callbacks.onDeviceInfo(deviceInfo);

    // The KVS channel comes up BEFORE the ADC feed subscription: firmware
    // locks the KVS while the feed holds the device lock.
    callbacks.onPhase(SetupPhase.readingConstants);

    final adcConfig = await _step(_readAdcConfig());
    final kvsClient = await _step(_openKvsClient());

    // Connect-time KVS reads run directly before the ADC feed is subscribed
    // (no feed pause needed). Stored name lands before the flash read so the
    // rig's provenance label is ready at doc delivery time.
    final storedName = await _step(
      kvsClient.get(kvsFolderSettings, kvsKeyDeviceName),
    );
    callbacks.onStoredName(storedName);

    final snapshot = await _step(
      KvsFlashTransport(kvsClient).readKvsSnapshot(),
    );
    // A parse failure is a value (InvalidBoardCalibration), not a link failure.
    final flash = DeviceFlash.fromKvs(snapshot, pgaGains: adcConfig.pgaGains);
    final backend = GattLinkBackend(
      client: kvsClient,
      withFeedPaused: _withFeedPaused,
    );
    callbacks.onFlash(backend, flash);

    callbacks.onPhase(SetupPhase.subscribing);
    await _step(_subscribe(btServiceId, btChrAdcFeedId));

    return ConnectedSession(
      deviceInfo: deviceInfo,
      mtu: mtu,
      storedName: storedName,
      sampleRateHz: adcConfig.sampleRateHz,
      backend: backend,
      readRssi: isWeb ? null : () => radio.readRssi(deviceId),
      runOta: _runOta,
      enableFeedDelivery: () {
        if (!_disposed) _feedOpen = true;
      },
    );
  }

  Future<int?> _negotiateMtu() async {
    if (isWeb) return null;
    _mtu = await radio.requestMtu(deviceId, 517);
    return _mtu;
  }

  Future<void> _discoverServices() async {
    // TODO(ble): consider AndroidDiscoverServicesOptions(clearGattCache: true)
    // after an OTA flash — Android caches the GATT table per device and can
    // serve a stale layout if firmware ever moves services around between
    // versions. Not needed while the layout is stable.
    final discovered = await radio.discoverServices(deviceId);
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

  Future<DeviceInfo> _readDeviceInfo() async {
    Future<String> readString(String characteristic) async => utf8.decode(
      await _retryOnce(
        () => radio.read(deviceId, btSvcDeviceInfo, characteristic),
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

  Future<AdcConfig> _readAdcConfig() async {
    final bytes = await _retryOnce(
      () => radio.read(deviceId, btServiceId, btChrAdcConfig),
    );
    final config = parseAdcConfig(bytes);
    if (config == null) {
      throw StateError('ADC config parse failed for $deviceId');
    }
    return config;
  }

  Future<KvsClient> _openKvsClient() => _retryOnce(() async {
    final client = KvsClient(
      write: (bytes) => radio.write(deviceId, btServiceId, btChrKvs, bytes),
      onBrokenLink: () {
        // During setup the ordinary setup-failure path owns teardown and its
        // outcome; only a streaming link converts a broken KVS into link loss.
        if (_feedOpen && !_disposed) _onBroken?.call();
      },
    );
    await _subscribe(btServiceId, btChrKvs);
    if (_disposed) {
      client.abort();
      throw const AttemptAbortedException();
    }
    _kvsClient = client;
    return client;
  });

  Future<void> _subscribe(String service, String characteristic) async {
    final subscription = (service, characteristic);
    _subscriptions.add(subscription);
    try {
      await radio.subscribeNotifications(deviceId, service, characteristic);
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
    await radio.unsubscribe(
      deviceId,
      service,
      characteristic,
      timeout: timeout,
    );
  }

  /// Firmware rejects KVS/OTA commands while the ADC feed subscription holds
  /// the device lock. Each post-setup operation serializes on this link's own
  /// [_feedMaintenance] chain: unsubscribe, settle, run, resubscribe. A failed
  /// pause or resume leaves the live feed in an unknown state and ends the link.
  Future<T> _withFeedPaused<T>(Future<T> Function() body) =>
      _feedMaintenance.run(() async {
        if (_disposed) {
          throw StateError('KVS/OTA operation on a torn-down link');
        }
        try {
          await _unsubscribe(btServiceId, btChrAdcFeedId);
        } catch (_) {
          if (!_disposed) _onBroken?.call();
          rethrow;
        }
        await Future.pause(_feedPauseSettle);
        if (_disposed) {
          throw StateError('KVS/OTA operation on a torn-down link');
        }
        try {
          return await body();
        } finally {
          if (!_disposed) {
            try {
              await _subscribe(btServiceId, btChrAdcFeedId);
            } catch (_) {
              if (!_disposed) _onBroken?.call();
              rethrow;
            }
          }
        }
      });

  Future<T> _runOta<T>(
    Future<T> Function(OtaClient client) body,
  ) => _withFeedPaused(() async {
    _onOtaActiveChanged?.call(true);
    OtaClient? session;
    try {
      if (_disposed) throw StateError('OTA on a disposed link');
      await _subscribe(otaServiceId, btChrOtaControl);
      if (_disposed) throw StateError('OTA on a disposed link');

      // Fill two DLE payloads: 495 + ATT(3) + L2CAP(4) = 2 * 251.
      // Web has no reported MTU; keep the single-payload 247 -> 244 fallback.
      final mtu = _mtu;
      final client = OtaClient(
        chunkSize: mtu == null ? 244 : min(mtu - 3, 495),
        writeControl: (bytes) =>
            radio.write(deviceId, otaServiceId, btChrOtaControl, bytes),
        writeData: (bytes) =>
            radio.write(deviceId, otaServiceId, btChrOtaData, bytes),
      );
      session = client;
      _otaClient = client;
      final result = await body(client);
      // An accepted image reboots the device ~0.5 s later: close the link now
      // so the feed does not resume into the dying radio.
      if (!_disposed) {
        await _onOtaAccepted?.call();
      }
      return result;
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
      if (!_disposed) {
        _onOtaActiveChanged?.call(false);
      }
    }
  });

  @override
  void handleNotification(BleCharacteristicValue update) {
    if (_disposed) return;
    final BleCharacteristicValue(:characteristicId, value: data) = update;
    // universal_ble normalizes characteristicId before invoking callbacks, and
    // all our ids are lowercase, so exact matches are safe.
    if (characteristicId == btChrAdcFeedId) {
      if (_feedOpen) _onAdcData?.call(data);
    } else if (characteristicId == btChrKvs) {
      _kvsClient?.handleNotification(data);
    } else if (characteristicId == btChrOtaControl) {
      _otaClient?.handleNotification(data);
    } else {
      logTrace(
        () =>
            'Dropping notification from unexpected characteristic '
            '$characteristicId (${data.length} B)',
      );
    }
  }

  /// One retry on failure. A transient BLE hiccup is not a broken board, so the
  /// link's essential reads and channel bring-up get a second chance; a
  /// persistent failure still propagates. Characteristic absence is permanent
  /// within this service discovery and handled by the caller.
  Future<T> _retryOnce<T>(Future<T> Function() op) async {
    try {
      return await op();
    } on UniversalBleException catch (e) {
      if (_disposed || e.code == UniversalBleErrorCode.characteristicNotFound) {
        rethrow;
      }
      debugPrint('Link read failed, retrying once: $e');
      return op();
    } catch (e) {
      if (_disposed) rethrow;
      debugPrint('Link read failed, retrying once: $e');
      return op();
    }
  }

  @override
  void abortLocal() {
    _disposed = true;
    _feedOpen = false;
    _kvsClient?.abort();
    _kvsClient = null;
    _otaClient?.abort();
    _otaClient = null;
  }

  @override
  Future<void> closePlatform() async {
    // Don't let older queued GATT work consume the unsubscribe deadline.
    radio.clearQueue(deviceId);

    // Firmware releases its KVS lock when the ADC CCCD is disabled, so the feed
    // goes first. Every characteristic needs a CCCD cleanup on Windows; closing
    // the WinRT objects alone can leave notifications holding the link.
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
    await releaseOrphanGatt(radio, deviceId, disconnectTimeout);
  }
}
