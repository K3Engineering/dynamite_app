import 'dart:async';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:universal_ble/universal_ble.dart';

import 'package:dynamite_app/models/board_calibration.dart';
import 'package:dynamite_app/models/device_flash.dart';
import 'package:dynamite_app/models/load_cell.dart';
import 'package:dynamite_app/services/app_events.dart';
import 'package:dynamite_app/services/ble_link_manager.dart';
import 'package:dynamite_app/services/data_hub.dart';
import 'package:dynamite_app/services/data_hub_recording_source.dart';
import 'package:dynamite_app/services/device_operation_tracker.dart';
import 'package:dynamite_app/services/device_session_gate.dart';
import 'package:dynamite_app/services/link_backend.dart';
import 'package:dynamite_app/services/recording_controller.dart';
import 'package:dynamite_app/services/rig_state.dart';
import 'package:dynamite_app/services/session_store.dart';
import 'package:dynamite_app/services/session_store_backend.dart';
import 'package:dynamite_app/services/stream_reset_coordinator.dart';
import 'package:dynamite_app/widgets/rig_slots_section.dart';

import 'helpers/flash_docs.dart';
import 'helpers/mockble.dart';

/// Tests for [RigState]: flash reads, pending edits (which die with the
/// link), save/revert, and history. The backend is a fake whose "device"
/// applies slot writes to its stored document the way the real transport
/// mutates User-folder keys; SharedPreferences is mocked.
class _FakeBackend implements LinkBackend {
  String deviceName = 'Bench unit';

  /// What the "device" holds: seeded like the fixture hardware, mutated by
  /// slot writes only (the board half is read-only to the app).
  String deviceDoc = demoBoardCalibrationDoc;

  /// The last slot-key map a save submitted.
  Map<String, String>? lastWrittenSlots;
  bool failWrite = false;

  /// Served on read-back instead of the device doc, to simulate a device
  /// that ignores or rewrites what it received.
  String? readBackDoc;

  /// When true the device has a User recalibration shadowing its Factory
  /// cal-group keys, so a revert reveals the Factory copy again.
  bool hasUserCalibration = false;

  /// When set, the write completes only once this gate does — lets a test
  /// land an edit while a save is in flight.
  Completer<void>? writeGate;

  bool? lastReconcileAll;

  @override
  Future<KvsSnapshot> writeSlots(
    KvsSnapshot base,
    Map<String, String> lcKeys, {
    bool reconcileAll = false,
  }) async {
    base.slotWritePlan(lcKeys, reconcileAll: reconcileAll);
    lastReconcileAll = reconcileAll;
    if (failWrite) throw StateError('write failed');
    final gate = writeGate;
    if (gate != null) await gate.future;
    lastWrittenSlots = lcKeys;
    final kv = parseFlashKv(deviceDoc)
      ..removeWhere((key, _) => rigSlotKeys.contains(key))
      ..addAll(lcKeys);
    deviceDoc = [for (final e in kv.entries) '${e.key}=${e.value}'].join('\n');
    return readKvsSnapshot();
  }

  @override
  Future<KvsSnapshot> readKvsSnapshot() async {
    final snapshot = kvsFromDoc(readBackDoc ?? deviceDoc);
    if (!hasUserCalibration) return snapshot;
    return KvsSnapshot(
      factory: snapshot.factory,
      user: {...snapshot.factory, ...snapshot.user},
    );
  }

  @override
  Future<KvsSnapshot> revertUserCalibration(KvsSnapshot base) {
    base.userCalRevertPlan();
    hasUserCalibration = false;
    return readKvsSnapshot();
  }

  @override
  Future<bool> storeDeviceName(String? name) async => true;

  @override
  Future<String?> readDeviceName() async => null;

  @override
  void handleKvsFrame(Uint8List data) {}
}

class _RigTestHarness {
  new(this.state, this.mutator, this.linkEvents);

  final RigState state;
  final RigMutator mutator;
  final RigLinkEvents linkEvents;

  BoardCalibration? get boardCalibration => state.boardCalibration;
  List<LoadCellProfile?> get channelCells => state.channelCells;
  List<String> get channelTitles => state.channelTitles;
  RigSlots get effectiveSlots => state.effectiveSlots;
  bool get hasDeviceDoc => state.hasDeviceDoc;
  bool get hasPending => state.hasPending;
  List<RigHistoryEntry> get history => state.history;
  KvsSnapshot? get kvsSnapshot => state.kvsSnapshot;

  void onFlashRead(
    String deviceId,
    String deviceName,
    DeviceFlash flash,
    LinkBackend backend,
  ) => linkEvents.onFlashRead(deviceId, deviceName, backend, flash);
  void onLinkDropped() => linkEvents.onLinkDropped();

  void setSlot(int i, LoadCellProfile cell) =>
      mutator.setSlot(i, cell, 'Bench unit');
  void swapSlots(int a, int b) => mutator.swapSlots(a, b);
  void revert() => mutator.revert();
  Future<bool> saveToDevice() => mutator.saveToDevice();
  Future<bool> revertUserCalibration() => mutator.revertUserCalibration();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('RigState', () {
    late _FakeBackend transport;
    late AppEvents events;

    Future<_RigTestHarness> newRig() async {
      final access = RigState.create(
        prefs: await SharedPreferences.getInstance(),
        events: events,
      );
      return _RigTestHarness(access.state, access.mutator, access.linkEvents);
    }

    DeviceFlash fixture() =>
        flashFromDoc(demoBoardCalibrationDoc, pgaGains: const [1, 1, 1, 1]);

    /// The fixture doc with a recalibrated CH 0 cell (sensitivity re-entered).
    String recalibratedDoc() => demoBoardCalibrationDoc.replaceFirst(
      'lc0.sens=1.9993',
      'lc0.sens=1.9985',
    );

    setUp(() {
      SharedPreferences.setMockInitialValues({});
      transport = _FakeBackend();
      events = AppEvents();
    });

    group('flash reads', () {
      test('first read populates slots, titles and history', () async {
        final rig = await newRig();
        rig.onFlashRead('dev1', 'Bench unit', fixture(), transport);

        expect(rig.hasDeviceDoc, isTrue);
        expect(rig.channelTitles, [
          'Thrust cell',
          'Break jig',
          'CH 2 · 100 kg · 2 mV/V',
          'CH 3',
        ]);
        expect(rig.channelCells[0]?.name, 'Thrust cell');
        expect(rig.hasPending, isFalse);
        // 3 channel cells + 1 spare were seen.
        expect(rig.history, hasLength(4));
      });

      test(
        'a flash read without a device id violates the delivery contract',
        () async {
          final rig = await newRig();
          // Delivery is token-gated to a live link upstream, so an identity-
          // less document can never arrive — assert, don't silently ignore.
          expect(
            () => rig.onFlashRead('', '', fixture(), transport),
            throwsA(isA<AssertionError>()),
          );
        },
      );

      test(
        'boardCalibration follows the current connection\'s document',
        () async {
          final rig = await newRig();

          // No flash document read yet.
          expect(rig.boardCalibration, isNull);
          expect(rig.kvsSnapshot, isNull);

          rig.onFlashRead('dev1', 'Bench unit', fixture(), transport);
          expect(rig.boardCalibration, isNotNull);
          expect(rig.kvsSnapshot, isNotNull);

          // The document dies with the link.
          rig.onLinkDropped();
          expect(rig.boardCalibration, isNull);
          expect(rig.kvsSnapshot, isNull);
        },
      );

      test('a changed device wins: readings use the new values', () async {
        final rig = await newRig();
        rig.onFlashRead('dev1', 'Bench unit', fixture(), transport);
        rig.onFlashRead(
          'dev1',
          'Bench unit',
          flashFromDoc(recalibratedDoc(), pgaGains: const [1, 1, 1, 1]),
          transport,
        );

        expect(rig.channelCells[0]?.sensitivityMvV, closeTo(1.9985, 1e-12));
      });

      test(
        'a second read mid-connection discards edits seeded from the replaced '
        'document',
        () async {
          final rig = await newRig();
          rig.onFlashRead('dev1', 'Bench unit', fixture(), transport);
          rig.setSlot(
            3,
            const LoadCellProfile(
              name: 'New',
              capacityKg: 50,
              sensitivityMvV: 1,
            ),
          );
          expect(rig.hasPending, isTrue);

          // Dev/test trips the assert; the discard runs first (it is the
          // release path), so afterwards check the settled state and the event.
          final discarded = events.stream.firstWhere(
            (e) => e is RigEditsDiscarded,
          );
          expect(
            () => rig.onFlashRead(
              'dev1',
              'Bench unit',
              flashFromDoc(recalibratedDoc(), pgaGains: const [1, 1, 1, 1]),
              transport,
            ),
            throwsA(isA<AssertionError>()),
          );
          expect(await discarded, isA<RigEditsDiscarded>());

          // The replaced buffer is gone, NOT rebased onto the new document:
          // the dirty 'New' slot would otherwise be saved to a document it was
          // never diffed against.
          expect(rig.hasPending, isFalse);
          expect(rig.channelTitles[3], 'CH 3');
          expect(rig.channelCells[0]?.sensitivityMvV, closeTo(1.9985, 1e-12));
        },
      );
    });

    group('pending edits', () {
      test(
        'edits take effect immediately; revert restores the flash state',
        () async {
          final rig = await newRig();
          rig.onFlashRead('dev1', 'Bench unit', fixture(), transport);

          rig.setSlot(
            3,
            const LoadCellProfile(
              name: 'New',
              capacityKg: 50,
              sensitivityMvV: 1,
            ),
          );
          expect(rig.hasPending, isTrue);
          expect(rig.channelTitles[3], 'New');
          expect(rig.history, hasLength(5)); // typed-in values are remembered

          rig.revert();
          expect(rig.hasPending, isFalse);
          expect(rig.channelTitles[3], 'CH 3');
        },
      );

      test(
        'swap exchanges slots (assign/unassign across the boundary)',
        () async {
          final rig = await newRig();
          rig.onFlashRead('dev1', 'Bench unit', fixture(), transport);

          // Drag the spare (slot 4) onto CH 1 (slot 1): the two exchange.
          rig.swapSlots(4, 1);
          expect(rig.channelTitles[1], 'Spare 50');
          expect(rig.effectiveSlots[4]?.name, 'Break jig');

          // Drag 'Spare 50' (now on CH 1) onto the empty CH 3: a move — the
          // channel it left goes empty, the evicted 'Break jig' stays put.
          rig.swapSlots(1, 3);
          expect(rig.channelTitles[1], 'CH 1');
          expect(rig.effectiveSlots[1], isNull);
          expect(rig.channelTitles[3], 'Spare 50');
          expect(rig.effectiveSlots[4]?.name, 'Break jig');

          // Self-swap is a no-op.
          rig.swapSlots(3, 3);
          expect(rig.channelTitles[3], 'Spare 50');
        },
      );

      test('a link drop discards the document and pending edits', () async {
        final rig = await newRig();
        rig.onFlashRead('dev1', 'Bench unit', fixture(), transport);
        rig.setSlot(
          3,
          const LoadCellProfile(name: 'New', capacityKg: 50, sensitivityMvV: 1),
        );

        final discarded = events.stream.firstWhere(
          (e) => e is RigEditsDiscarded,
        );
        rig.onLinkDropped();
        expect(rig.hasDeviceDoc, isFalse);
        expect(rig.hasPending, isFalse);
        expect(rig.channelTitles[3], 'CH 3'); // no document: bare channels
        expect(await discarded, isA<RigEditsDiscarded>());

        // The typed-in cell was recorded in history at edit time, so
        // re-entering it after a reconnect is a pick, not a re-type.
        expect(rig.history.map((e) => e.cell.name), contains('New'));

        // Reconnecting re-reads and starts clean.
        rig.onFlashRead('dev1', 'Bench unit', fixture(), transport);
        expect(rig.hasPending, isFalse);
        expect(rig.channelTitles[3], 'CH 3');
      });
    });

    group('save to device', () {
      test('writes slot keys only; the board half is untouched', () async {
        final rig = await newRig();
        rig.onFlashRead('dev1', 'Bench unit', fixture(), transport);
        rig.setSlot(
          3,
          const LoadCellProfile(name: 'New', capacityKg: 50, sensitivityMvV: 1),
        );

        expect(await rig.saveToDevice(), isTrue);
        expect(rig.hasPending, isFalse);
        expect(rig.channelTitles[3], 'New'); // saved state stays effective

        // A save submits slot keys and nothing else — the board half can
        // never be stamped (byte-level or otherwise) by the app.
        final written = transport.lastWrittenSlots!;
        expect(written.keys.every(rigSlotKeys.contains), isTrue);
        expect(written['lc3.name'], 'New');
        expect(written['lc3.cap'], '50');
        expect(written['lc3.sens'], '1');
        expect(parseFlashKv(transport.deviceDoc)['cal.date'], '2026-07-20');
        // The verified read-back refreshes the raw KVS provenance.
        expect(rig.kvsSnapshot!.user['lc3.name'], 'New');
        expect(rig.kvsSnapshot!.factory['cal.date'], '2026-07-20');
        // The commit keeps the read-time (PGA-resolved) board, not a
        // re-parse of the gain-less read-back.
        expect(
          ((rig.boardCalibration! as ProvisionedBoardCalibration).channels[0]
                  as CalibratedChannelBoard)
              .readings,
          ((fixture().board as ProvisionedBoardCalibration).channels[0]
                  as CalibratedChannelBoard)
              .readings,
        );
      });

      test('a failed write keeps the pending edits', () async {
        final rig = await newRig();
        rig.onFlashRead('dev1', 'Bench unit', fixture(), transport);
        rig.setSlot(
          3,
          const LoadCellProfile(name: 'New', capacityKg: 50, sensitivityMvV: 1),
        );
        transport.failWrite = true;

        expect(await rig.saveToDevice(), isFalse);
        expect(rig.hasPending, isTrue);
        expect(rig.channelTitles[3], 'New');
        expect(rig.kvsSnapshot!.user.containsKey('lc3.cap'), isFalse);
      });

      test('a retry after failure fully reconciles the original base', () async {
        final rig = await newRig();
        rig.onFlashRead('dev1', 'Bench unit', fixture(), transport);
        rig.setSlot(
          3,
          const LoadCellProfile(name: 'New', capacityKg: 50, sensitivityMvV: 1),
        );
        transport.failWrite = true;
        expect(await rig.saveToDevice(), isFalse);

        // The uncertainty belongs to the shared base, not one edit buffer:
        // reverting and editing again must not silently return to a stale diff.
        rig.revert();
        rig.setSlot(
          4,
          const LoadCellProfile(
            name: 'Other',
            capacityKg: 10,
            sensitivityMvV: 2,
          ),
        );
        transport.failWrite = false;
        expect(await rig.saveToDevice(), isTrue);
        expect(transport.lastReconcileAll, isTrue);
      });

      test('a link drop mid-save fails the save', () async {
        final rig = await newRig();
        rig.onFlashRead('dev1', 'Bench unit', fixture(), transport);
        rig.setSlot(
          3,
          const LoadCellProfile(name: 'New', capacityKg: 50, sensitivityMvV: 1),
        );

        transport.writeGate = Completer<void>();
        final saveFuture = rig.saveToDevice();
        // The link dies while the write is in flight: the document and the
        // pending session go with it, so the save must NOT commit.
        rig.onLinkDropped();
        transport.writeGate!.complete();

        expect(await saveFuture, isFalse);
        expect(rig.hasDeviceDoc, isFalse);
        expect(rig.hasPending, isFalse);
      });

      test('a read-back mismatch fails the save and keeps the edits', () async {
        final rig = await newRig();
        rig.onFlashRead('dev1', 'Bench unit', fixture(), transport);
        rig.setSlot(
          3,
          const LoadCellProfile(name: 'New', capacityKg: 50, sensitivityMvV: 1),
        );
        // The device silently ignored the write: it serves the OLD document.
        transport.readBackDoc = demoBoardCalibrationDoc;

        expect(await rig.saveToDevice(), isFalse);
        expect(rig.hasPending, isTrue);
        expect(rig.channelTitles[3], 'New');
        // The flash truth was NOT advanced to the unverified write.
        expect(rig.effectiveSlots[3]?.name, 'New');
      });

      test(
        'an edit landing mid-write is kept, not silently discarded',
        () async {
          final rig = await newRig();
          rig.onFlashRead('dev1', 'Bench unit', fixture(), transport);
          rig.setSlot(
            3,
            const LoadCellProfile(
              name: 'New',
              capacityKg: 50,
              sensitivityMvV: 1,
            ),
          );

          transport.writeGate = Completer<void>();
          final saveFuture = rig.saveToDevice();
          // The save has snapshotted its document; this edit lands in the same
          // pending session while the write is in flight.
          rig.setSlot(
            4,
            const LoadCellProfile(
              name: 'Other',
              capacityKg: 10,
              sensitivityMvV: 2,
            ),
          );
          transport.writeGate!.complete();

          // The save refuses to commit: the pending session moved under it.
          expect(await saveFuture, isFalse);
          expect(rig.hasPending, isTrue);
          expect(rig.channelTitles[3], 'New');
          expect(rig.effectiveSlots[4]?.name, 'Other');
        },
      );

      test('a normalized name survives the read-back compare', () async {
        // The dialog commits canonicalLoadCellName, but a profile can also reach
        // saveToDevice from history or a hand-edited doc. The device stores
        // "A B" for "  A   B  ", so an identity compare would fail the save on
        // formatting the app itself normalized.
        final rig = await newRig();
        rig.onFlashRead('dev1', 'Bench unit', fixture(), transport);
        rig.setSlot(
          3,
          const LoadCellProfile(
            name: '  A   B  ',
            capacityKg: 50,
            sensitivityMvV: 1,
          ),
        );

        expect(await rig.saveToDevice(), isTrue);
        expect(rig.channelTitles[3], 'A B');
        expect(transport.lastWrittenSlots!['lc3.name'], 'A B');
      });

      test('an unknown flash key is untouched by a save', () async {
        final rig = await newRig();
        const withExtras = 'hw.rev=3\nfuture.tooling=keep me';
        transport.deviceDoc = withExtras;
        rig.onFlashRead(
          'dev1',
          'Bench unit',
          flashFromDoc(withExtras, pgaGains: const [1, 1, 1, 1]),
          transport,
        );
        rig.setSlot(
          3,
          const LoadCellProfile(name: 'New', capacityKg: 50, sensitivityMvV: 1),
        );

        expect(await rig.saveToDevice(), isTrue);
        // Unknown keys are never submitted — and never deleted, since the
        // write only names slot keys.
        expect(
          transport.lastWrittenSlots!.keys.every((k) => k.startsWith('lc')),
          isTrue,
        );
        expect(transport.deviceDoc, contains('hw.rev=3'));
        expect(transport.deviceDoc, contains('future.tooling=keep me'));
      });
    });

    group('history ordering', () {
      test(
        'batch-seen cells keep first-seen (slot) order across re-reads',
        () async {
          final rig = await newRig();
          rig.onFlashRead('dev1', 'Bench unit', fixture(), transport);
          final firstOrder = rig.history.map((e) => e.cell).toList();
          expect(firstOrder.map((c) => c.name), [
            'Thrust cell',
            'Break jig',
            '',
            'Spare 50',
          ]);

          // Add a typed-in cell so the list has a non-tie member too.
          const typed = LoadCellProfile(
            name: 'New',
            capacityKg: 50,
            sensitivityMvV: 1,
          );
          rig.setSlot(3, typed);
          expect(rig.history, hasLength(5));

          // The typed cell is already in history, so the edits can go away:
          // re-reading while dirty would trip the read-while-dirty path (see
          // 'a second read mid-connection discards pending edits').
          rig.revert();

          // Re-reads re-stamp every fixture cell with one shared `now`. The
          // tie group must keep its original slot order, deterministically,
          // and repeated re-reads must not churn it (Dart's List.sort is
          // unstable — see RigState._sortHistory). The typed cell's absolute
          // position depends on the wall clock's resolution (adjacent nows may
          // tie), so assert the fixture cells' RELATIVE order.
          for (var i = 0; i < 3; ++i) {
            rig.onFlashRead('dev1', 'Bench unit', fixture(), transport);
            expect(
              rig.history.map((e) => e.cell).where((c) => c != typed),
              firstOrder,
            );
          }
          // Value-equal cells upsert in place — re-reads never duplicate.
          expect(rig.history, hasLength(5));
        },
      );
    });

    group('history persistence', () {
      test(
        'history survives a restart (new RigState on the same prefs)',
        () async {
          final rig = await newRig();
          rig.onFlashRead('dev1', 'Bench unit', fixture(), transport);
          expect(rig.history, hasLength(4));

          final rig2 = await newRig();
          expect(rig2.history, hasLength(4));
          expect(rig2.history.map((e) => e.cell.name), contains('Thrust cell'));
        },
      );

      test('a malformed history entry is dropped, the rest survives', () async {
        SharedPreferences.setMockInitialValues({
          'rig_history':
              '[{"cell":{"name":"Good","capacityKg":100,"sensitivityMvV":2},'
              '"lastSeen":1753000000000,"deviceName":"d","origin":"device"},'
              '{"bogus":true}]',
        });
        final rig = await newRig();
        expect(rig.history, hasLength(1));
        expect(rig.history.single.cell.name, 'Good');
      });
    });

    test('calibration revert distinguishes refusal from caller bugs', () async {
      final rig = await newRig();
      await expectLater(rig.revertUserCalibration(), throwsStateError);

      rig.onFlashRead('dev1', 'Bench unit', fixture(), transport);
      expect(await rig.revertUserCalibration(), isFalse);
    });

    test(
      'factory-calibration revert keeps dirty slot edits on the fresh base',
      () async {
        transport.hasUserCalibration = true;
        final rig = await newRig();
        final initial = await transport.readKvsSnapshot();
        rig.onFlashRead(
          'dev1',
          'Bench unit',
          DeviceFlash.fromKvs(initial, pgaGains: const [1, 1, 1, 1]),
          transport,
        );
        rig.setSlot(
          3,
          const LoadCellProfile(name: 'New', capacityKg: 50, sensitivityMvV: 1),
        );

        expect(await rig.revertUserCalibration(), isTrue);

        expect(rig.hasPending, isTrue);
        expect(rig.channelTitles[3], 'New');
        final board = rig.boardCalibration! as ProvisionedBoardCalibration;
        expect(board.calGroup?.namespace, CalNamespace.factory);
        expect(rig.kvsSnapshot!.user.containsKey('cal.date'), isFalse);
        // The pending save still targets the complete desired slot map.
        expect(await rig.saveToDevice(), isTrue);
        expect(rig.channelTitles[3], 'New');
      },
    );

    test(
      'writes use the backend delivered with the current document',
      () async {
        final first = transport;
        final second = _FakeBackend();
        first.hasUserCalibration = true;
        second.hasUserCalibration = true;
        final rig = await newRig();
        rig.onFlashRead(
          'dev1',
          'First',
          DeviceFlash.fromKvs(
            await first.readKvsSnapshot(),
            pgaGains: const [1, 1, 1, 1],
          ),
          first,
        );
        rig.onFlashRead(
          'dev2',
          'Second',
          DeviceFlash.fromKvs(
            await second.readKvsSnapshot(),
            pgaGains: const [1, 1, 1, 1],
          ),
          second,
        );
        rig.setSlot(
          3,
          const LoadCellProfile(name: 'New', capacityKg: 50, sensitivityMvV: 1),
        );

        expect(await rig.saveToDevice(), isTrue);
        expect(second.lastWrittenSlots, isNotNull);
        expect(first.lastWrittenSlots, isNull);
        expect(await rig.revertUserCalibration(), isTrue);
        expect(second.hasUserCalibration, isFalse);
        expect(first.hasUserCalibration, isTrue);
      },
    );
  });

  group('Save link-loss regression', () {
    setUp(() {
      SharedPreferences.setMockInitialValues({});
      UniversalBle.setInstance(MockBlePlatform.instance);
      MockBlePlatform.instance.resetKnobs();
    });

    testWidgets('a timeout-driven link drop discards edits and fails the save', (
      tester,
    ) async {
      final events = AppEvents();
      final seen = <AppEvent>[];
      final sub = events.stream.listen(seen.add);
      addTearDown(() => unawaited(sub.cancel()));
      final rigAccess = RigState.create(
        prefs: await SharedPreferences.getInstance(),
        events: events,
      );
      final rig = rigAccess.state;
      final linkAccess = BleLinkManager.create(
        events: events,
        onAdcData: (_) {},
        onSampleRate: (_) {},
        onDeviceFlash: rigAccess.linkEvents.onFlashRead,
      );
      final link = linkAccess.link;
      final hub = DataHub();
      addTearDown(hub.dispose);
      final deviceOperations = DeviceOperationTracker();
      final recorder = RecordingController(
        dataSource: DataHubRecordingSource(hub),
        store: SessionStore.overFuture(Completer<SessionFilesBackend>().future),
        deviceOperations: deviceOperations,
        streamingChanges: link,
        streamingNow: () => link.isStreaming,
        deviceMetadataSnapshot: () => const {},
        deviceKvsSnapshot: () => null,
        onSessionBoundary: () {},
        events: events,
      );
      addTearDown(recorder.dispose);
      final gate = DeviceSessionGate(
        recordingChanges: recorder,
        isRecording: () => recorder.sessionInProgress,
        rigMutator: rigAccess.mutator,
        linkMaintenance: linkAccess.maintenance,
        deviceOperations: deviceOperations,
        connectedDeviceName: () => link.connectedDeviceName,
      );
      addTearDown(gate.dispose);
      final rigEditor = gate.rigEditor!;
      final reset = StreamResetCoordinator(
        clearHub: hub.clear,
        linkChanges: link,
        streamingNow: () => link.isStreaming,
        linkUpNow: () => link.isLinkUp,
        onLinkDropped: rigAccess.linkEvents.onLinkDropped,
      );
      addTearDown(reset.dispose);

      unawaited(link.connectToDevice('2'));
      await tester.pump(const Duration(seconds: 4));
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: ListenableBuilder(
              listenable: rig,
              builder: (context, _) => rig.hasDeviceDoc
                  ? ListView(
                      children: [RigSlotsSection(rig: rig, editor: rigEditor)],
                    )
                  : const SizedBox(),
            ),
          ),
        ),
      );

      rigEditor.setSlot(
        3,
        const LoadCellProfile(
          name: 'Pending',
          capacityKg: 50,
          sensitivityMvV: 1,
        ),
      );
      await tester.pump();
      MockBlePlatform.instance.kvsDropCommands = true;
      await tester.tap(find.text('Save to device'));
      // One long pump leaves both the KVS timeout and the save continuation's
      // microtask inside the same frame as the coordinator's document discard.
      await tester.pump(const Duration(seconds: 5));
      await tester.pump();

      expect(link.isStreaming, isFalse);
      expect(rig.hasDeviceDoc, isFalse);
      expect(rig.hasPending, isFalse);
      expect(seen.whereType<RigEditsDiscarded>(), hasLength(1));
      expect(
        find.text('Could not write to the device — changes kept.'),
        findsNothing,
      );
      expect(tester.takeException(), isNull);
    });
  });
}
