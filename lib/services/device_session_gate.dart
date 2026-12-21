import 'package:flutter/foundation.dart';

import '../models/load_cell.dart';
import 'ble_link_manager.dart';
import 'device_operation_tracker.dart';
import 'ota_client.dart';
import 'rig_state.dart';

/// Session-level access control for the rig and maintenance capabilities.
///
/// UI reads capabilities from here: while recording both getters are null, so
/// callbacks that would mutate the rig or interrupt the feed cannot be wired
/// without handling the disabled state. A capability retained across an await
/// or mode change still fails loudly.
class DeviceSessionGate extends ChangeNotifier {
  new({
    required this.recordingChanges,
    required bool Function() isRecording,
    required RigMutator rigMutator,
    required BleLinkMaintenance linkMaintenance,
    required DeviceOperationTracker deviceOperations,
    required String Function() connectedDeviceName,
  }) : _isRecording = isRecording,
       _deviceOperations = deviceOperations {
    _rigEditor = RigEditor(
      rigMutator,
      isRecording,
      deviceOperations,
      connectedDeviceName,
    );
    _maintenance = LinkMaintenance(
      linkMaintenance,
      isRecording,
      deviceOperations,
    );
    recordingChanges.addListener(_onRecordingChanged);
  }

  final Listenable recordingChanges;
  final bool Function() _isRecording;
  final DeviceOperationTracker _deviceOperations;
  late final RigEditor _rigEditor;
  late final LinkMaintenance _maintenance;

  bool get recording => _isRecording();

  /// True when no recording or device operation is already in flight.
  bool get canStartRecording => !recording && !_deviceOperations.busy;

  RigEditor? get rigEditor => recording ? null : _rigEditor;

  LinkMaintenance? get maintenance => recording ? null : _maintenance;

  /// The guarded maintenance capability for app-lifetime services that retain
  /// it across session transitions; each call still checks recording.
  LinkMaintenance get requireMaintenance => _maintenance;

  void _onRecordingChanged() => notifyListeners();

  @override
  void dispose() {
    recordingChanges.removeListener(_onRecordingChanged);
    super.dispose();
  }
}

/// Guarded rig mutations exposed by [DeviceSessionGate.rigEditor].
class RigEditor {
  new(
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
      throw StateError('Cannot modify device state while recording');
    }
  }

  Future<T> _runDevice<T>(Future<T> Function() body) {
    if (_isRecording()) {
      return Future<T>.error(
        StateError('Cannot modify device state while recording'),
      );
    }
    return _deviceOperations.run(body);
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

  Future<bool> saveToDevice() => _runDevice(_mutator.saveToDevice);

  Future<bool> revertUserCalibration() =>
      _runDevice(_mutator.revertUserCalibration);
}

/// Guarded link-maintenance actions exposed by
/// [DeviceSessionGate.maintenance].
class LinkMaintenance {
  new(this._maintenance, this._isRecording, this._deviceOperations);

  final BleLinkMaintenance _maintenance;
  final bool Function() _isRecording;
  final DeviceOperationTracker _deviceOperations;

  Future<T> _runDevice<T>(Future<T> Function() body) {
    if (_isRecording()) {
      return Future<T>.error(
        StateError('Cannot modify device state while recording'),
      );
    }
    return _deviceOperations.run(body);
  }

  Future<void> startScan() => _runDevice(_maintenance.startScan);

  Future<bool> setDeviceName(String name) =>
      _runDevice(() => _maintenance.setDeviceName(name));

  Future<T> runOta<T>(Future<T> Function(OtaClient client) body) =>
      _runDevice(() => _maintenance.runOta(body));
}
