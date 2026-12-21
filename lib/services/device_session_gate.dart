import 'package:flutter/foundation.dart';

import '../models/load_cell.dart';
import 'ble_link_manager.dart';
import 'device_operation_tracker.dart';
import 'firmware_link.dart';
import 'ota_client.dart';
import 'rig_state.dart';

const _kRecordingError = 'Cannot modify device state while recording';

Future<T> _runDeviceOp<T>(
  bool Function() isRecording,
  DeviceOperationTracker deviceOperations,
  Future<T> Function() body,
) {
  if (isRecording()) {
    return Future<T>.error(StateError(_kRecordingError));
  }
  return deviceOperations.run(body);
}

/// Session-level access control for the rig and maintenance capabilities.
///
/// UI reads capabilities from here: while recording both getters are null, so
/// callbacks that would mutate the rig or interrupt the feed cannot be wired
/// without handling the disabled state. A capability retained across an await
/// or mode change still fails loudly.
class DeviceSessionGate extends ChangeNotifier {
  new({
    required this._recordingChanges,
    required this._isRecording,
    required RigMutator rigMutator,
    required BleLinkMaintenance linkMaintenance,
    required DeviceOperationTracker deviceOperations,
    required String Function() connectedDeviceName,
  }) : _lastRecording = _isRecording() {
    _rigEditor = RigEditor._(
      rigMutator,
      _isRecording,
      deviceOperations,
      connectedDeviceName,
    );
    _maintenance = LinkMaintenance._(
      linkMaintenance,
      _isRecording,
      deviceOperations,
    );
    _recordingChanges.addListener(_onRecordingChanged);
  }

  final Listenable _recordingChanges;
  final bool Function() _isRecording;
  bool _lastRecording;
  late final RigEditor _rigEditor;
  late final LinkMaintenance _maintenance;

  RigEditor? get rigEditor => _isRecording() ? null : _rigEditor;

  LinkMaintenance? get maintenance => _isRecording() ? null : _maintenance;

  void _onRecordingChanged() {
    final next = _isRecording();
    if (next == _lastRecording) return;
    _lastRecording = next;
    notifyListeners();
  }

  @override
  void dispose() {
    _recordingChanges.removeListener(_onRecordingChanged);
    super.dispose();
  }
}

/// Guarded rig mutations exposed by [DeviceSessionGate.rigEditor].
class RigEditor {
  // Private constructor cannot use the lint's `new` shorthand.
  // ignore: unnecessary_type_name_in_constructor
  RigEditor._(
    this._mutator,
    this._isRecording,
    this._deviceOperations,
    this._connectedDeviceName,
  );

  final RigMutator _mutator;
  final bool Function() _isRecording;
  final DeviceOperationTracker _deviceOperations;
  final String Function() _connectedDeviceName;

  void _ensureIdle() {
    if (_isRecording()) {
      throw StateError(_kRecordingError);
    }
  }

  void setSlot(int i, LoadCellProfile cell) {
    _ensureIdle();
    _mutator.setSlot(i, cell, _connectedDeviceName());
  }

  void clearSlot(int i) {
    _ensureIdle();
    _mutator.clearSlot(i);
  }

  void swapSlots(int a, int b) {
    _ensureIdle();
    _mutator.swapSlots(a, b);
  }

  void revert() {
    _ensureIdle();
    _mutator.revert();
  }

  Future<bool> saveToDevice() =>
      _runDeviceOp(_isRecording, _deviceOperations, _mutator.saveToDevice);

  Future<bool> revertUserCalibration() => _runDeviceOp(
    _isRecording,
    _deviceOperations,
    _mutator.revertUserCalibration,
  );
}

/// Guarded link-maintenance actions exposed by
/// [DeviceSessionGate.maintenance].
class LinkMaintenance implements FirmwareFlashAccess {
  // Private constructor cannot use the lint's `new` shorthand.
  // ignore: unnecessary_type_name_in_constructor
  LinkMaintenance._(
    this._maintenance,
    this._isRecording,
    this._deviceOperations,
  );

  final BleLinkMaintenance _maintenance;
  final bool Function() _isRecording;
  final DeviceOperationTracker _deviceOperations;

  /// Runs a multi-step maintenance workflow (such as firmware preparation +
  /// OTA) while holding the device-operation lock so recording cannot start
  /// mid-workflow. Fails immediately if already recording.
  @override
  Future<T> runOperation<T>(Future<T> Function() body) =>
      _runDeviceOp(_isRecording, _deviceOperations, body);

  Future<void> startScan() =>
      _runDeviceOp(_isRecording, _deviceOperations, _maintenance.startScan);

  Future<bool> setDeviceName(String name) => _runDeviceOp(
    _isRecording,
    _deviceOperations,
    () => _maintenance.setDeviceName(name),
  );

  @override
  Future<T> runOta<T>(Future<T> Function(OtaClient client) body) =>
      _runDeviceOp(
        _isRecording,
        _deviceOperations,
        () => _maintenance.runOta(body),
      );
}
