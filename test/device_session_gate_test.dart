import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:dynamite_app/models/load_cell.dart';
import 'package:dynamite_app/services/ble_link_manager.dart';
import 'package:dynamite_app/services/device_operation_tracker.dart';
import 'package:dynamite_app/services/device_session_gate.dart';
import 'package:dynamite_app/services/ota_client.dart';
import 'package:dynamite_app/services/rig_state.dart';

class _RecordingFlag extends ChangeNotifier {
  bool value = false;

  void set(bool next) {
    value = next;
    notifyListeners();
  }
}

class _FakeRigMutator implements RigMutator {
  int setCalls = 0;
  int clearCalls = 0;
  int swapCalls = 0;
  int revertCalls = 0;
  int saveCalls = 0;
  int calibrationCalls = 0;
  String? lastDeviceName;

  @override
  void setSlot(int i, LoadCellProfile cell, String deviceName) {
    setCalls++;
    lastDeviceName = deviceName;
  }

  @override
  void clearSlot(int i) => clearCalls++;

  @override
  void swapSlots(int a, int b) => swapCalls++;

  @override
  void revert() => revertCalls++;

  @override
  Future<bool> saveToDevice() {
    saveCalls++;
    return Future.value(true);
  }

  @override
  Future<bool> revertUserCalibration() {
    calibrationCalls++;
    return Future.value(true);
  }
}

class _FakeLinkMaintenance implements BleLinkMaintenance {
  int scanCalls = 0;
  int nameCalls = 0;
  int otaCalls = 0;
  bool throwOnScan = false;
  Completer<void>? scanCompleter;

  @override
  Future<void> startScan() {
    scanCalls++;
    if (throwOnScan) throw StateError('raw scan failure');
    return scanCompleter?.future ?? Future.value();
  }

  @override
  Future<bool> setDeviceName(String name) {
    nameCalls++;
    return Future.value(true);
  }

  @override
  Future<T> runOta<T>(Future<T> Function(OtaClient client) body) {
    otaCalls++;
    return Future<T>.error(UnimplementedError());
  }
}

typedef _Fixture = ({
  DeviceSessionGate gate,
  _RecordingFlag flag,
  _FakeRigMutator rig,
  _FakeLinkMaintenance link,
  DeviceOperationTracker operations,
});

_Fixture _wire() {
  final flag = _RecordingFlag();
  final rig = _FakeRigMutator();
  final link = _FakeLinkMaintenance();
  final operations = DeviceOperationTracker();
  final gate = DeviceSessionGate(
    recordingChanges: flag,
    isRecording: () => flag.value,
    rigMutator: rig,
    linkMaintenance: link,
    deviceOperations: operations,
    connectedDeviceName: () => 'Bench unit',
  );
  return (gate: gate, flag: flag, rig: rig, link: link, operations: operations);
}

void main() {
  test('capabilities disappear during recording and only edges notify', () {
    final f = _wire();
    addTearDown(f.gate.dispose);
    var notifications = 0;
    f.gate.addListener(() => notifications++);

    expect(f.gate.rigEditor, isNotNull);
    expect(f.gate.maintenance, isNotNull);

    f.flag.set(true);
    expect(f.gate.rigEditor, isNull);
    expect(f.gate.maintenance, isNull);
    expect(notifications, 1);

    // Same-state notifications (e.g. Recording -> Stopping) must not re-fire.
    f.flag.set(true);
    expect(notifications, 1);

    f.flag.set(false);
    expect(f.gate.rigEditor, isNotNull);
    expect(f.gate.maintenance, isNotNull);
    expect(notifications, 2);
  });

  test('retained capabilities fail uniformly while recording', () async {
    final f = _wire();
    addTearDown(f.gate.dispose);
    final editor = f.gate.rigEditor!;
    final maintenance = f.gate.maintenance!;
    f.flag.set(true);

    expect(
      () => editor.setSlot(
        0,
        const LoadCellProfile(capacityKg: 50, sensitivityMvV: 2),
      ),
      throwsStateError,
    );
    expect(() => editor.clearSlot(0), throwsStateError);
    expect(() => editor.swapSlots(0, 1), throwsStateError);
    expect(editor.revert, throwsStateError);

    var operationRan = false;
    final save = editor.saveToDevice();
    final revertCalibration = editor.revertUserCalibration();
    final operation = maintenance.runOperation(() async {
      operationRan = true;
    });
    final scan = maintenance.startScan();
    final rename = maintenance.setDeviceName('Renamed');
    final ota = maintenance.runOta((_) async => 1);

    await expectLater(save, throwsStateError);
    await expectLater(revertCalibration, throwsStateError);
    await expectLater(operation, throwsStateError);
    await expectLater(scan, throwsStateError);
    await expectLater(rename, throwsStateError);
    await expectLater(ota, throwsStateError);

    expect(operationRan, isFalse);
    expect(f.rig.setCalls, 0);
    expect(f.rig.clearCalls, 0);
    expect(f.rig.swapCalls, 0);
    expect(f.rig.revertCalls, 0);
    expect(f.rig.saveCalls, 0);
    expect(f.rig.calibrationCalls, 0);
    expect(f.link.scanCalls, 0);
    expect(f.link.nameCalls, 0);
    expect(f.link.otaCalls, 0);
    expect(f.operations.busy, isFalse);
  });

  test(
    'an in-flight device operation marks the tracker busy until it settles',
    () async {
      final f = _wire();
      addTearDown(f.gate.dispose);
      final maintenance = f.gate.maintenance!;

      f.link.scanCompleter = Completer<void>();
      final first = maintenance.startScan();
      expect(f.operations.busy, isTrue);
      f.link.scanCompleter!.complete();
      await first;
      expect(f.operations.busy, isFalse);

      f.link.scanCompleter = Completer<void>();
      final second = maintenance.startScan();
      expect(f.operations.busy, isTrue);
      f.link.scanCompleter!.completeError(StateError('scan failed'));
      await expectLater(second, throwsStateError);
      expect(f.operations.busy, isFalse);

      final workflow = Completer<void>();
      final op = maintenance.runOperation(() => workflow.future);
      expect(f.operations.busy, isTrue);
      workflow.complete();
      await op;
      expect(f.operations.busy, isFalse);

      f.link.throwOnScan = true;
      await expectLater(maintenance.startScan(), throwsStateError);
      expect(f.operations.busy, isFalse);
    },
  );

  test('slot edits supply the connected device name from the editor', () {
    final f = _wire();
    addTearDown(f.gate.dispose);
    f.gate.rigEditor!.setSlot(
      0,
      const LoadCellProfile(capacityKg: 50, sensitivityMvV: 2),
    );
    expect(f.rig.setCalls, 1);
    expect(f.rig.lastDeviceName, 'Bench unit');
  });
}
