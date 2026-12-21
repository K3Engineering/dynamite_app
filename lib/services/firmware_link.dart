import 'package:flutter/foundation.dart';

import '../models/device_info.dart';
import 'ota_client.dart';

/// The link reads used by firmware checks. Callbacks keep current identity
/// reads live without exposing the link's connection and maintenance methods.
class FirmwareLink {
  const new({
    required this.changes,
    required this.connectedDeviceId,
    required this.connectedDeviceInfo,
    required this.linkIsSimulated,
  });

  final Listenable changes;
  final String Function() connectedDeviceId;
  final DeviceInfo? Function() connectedDeviceInfo;
  final bool Function() linkIsSimulated;
}

/// The session-gated operations needed by the firmware flash workflow.
abstract interface class FirmwareFlashAccess {
  Future<T> runOperation<T>(Future<T> Function() body);

  Future<T> runOta<T>(Future<T> Function(OtaClient client) body);
}
