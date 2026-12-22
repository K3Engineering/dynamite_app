import 'package:flutter/foundation.dart';

import '../models/device_info.dart';
import 'ota_client.dart';

/// The link notifications and identity reads used by firmware checks.
abstract interface class FirmwareLink {
  Listenable get linkPhase;

  String get connectedDeviceId;

  DeviceInfo? get connectedDeviceInfo;

  bool get linkIsSimulated;
}

/// The session-gated operations needed by the firmware flash workflow.
abstract interface class FirmwareFlashAccess {
  Future<T> runOperation<T>(Future<T> Function() body);

  Future<T> runOta<T>(Future<T> Function(OtaClient client) body);
}
