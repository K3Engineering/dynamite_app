import 'dart:async';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:dynamite_app/models/board_calibration.dart';
import 'package:dynamite_app/models/device_flash.dart';
import 'package:dynamite_app/models/load_cell.dart';
import 'package:dynamite_app/services/app_events.dart';
import 'package:dynamite_app/services/link_backend.dart';

import 'helpers/flash_docs.dart';

import 'package:dynamite_app/services/rig_state.dart';

/// Tests for [RigState]: flash reads, retained same-device edits, save/revert,
/// and history. The backend is a fake whose "device"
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

  /// When set, the write completes only once this gate does — lets a test
  /// land an edit while a save is in flight.
  Completer<void>? writeGate;

  @override
  Future<void> writeSlots(Map<String, String> lcKeys) async {
    if (failWrite) throw StateError('write failed');
    final gate = writeGate;
    if (gate != null) await gate.future;
    lastWrittenSlots = lcKeys;
    final kv = parseFlashKv(deviceDoc)
      ..removeWhere((key, _) => rigSlotKeys.contains(key))
      ..addAll(lcKeys);
    deviceDoc = [for (final e in kv.entries) '${e.key}=${e.value}'].join('\n');
  }

  @override
  Future<KvsSnapshot> readKvsSnapshot() async =>
      kvsFromDoc(readBackDoc ?? deviceDoc);

  @override
  Future<void> revertUserCalibration() async {
    final kv = parseFlashKv(deviceDoc)
      ..removeWhere((key, _) => calGroupKeys.contains(key));
    deviceDoc = [for (final e in kv.entries) '${e.key}=${e.value}'].join('\n');
  }

  @override
  Future<bool> storeDeviceName(String? name) async => true;

  @override
  Future<String?> readDeviceName() async => null;

  @override
  void handleKvsFrame(Uint8List data) {}
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late _FakeBackend transport;
  late AppEvents events;

  Future<RigState> newRig({bool backendAvailable = true}) async => RigState(
    backend: () => backendAvailable ? transport : null,
    connectedDeviceName: () => transport.deviceName,
    prefs: await SharedPreferences.getInstance(),
    events: events,
  );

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
      rig.onFlashRead('dev1', 'Bench unit', fixture());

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
          () => rig.onFlashRead('', '', fixture()),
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

        rig.onFlashRead('dev1', 'Bench unit', fixture());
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
      rig.onFlashRead('dev1', 'Bench unit', fixture());
      rig.onFlashRead(
        'dev1',
        'Bench unit',
        flashFromDoc(recalibratedDoc(), pgaGains: const [1, 1, 1, 1]),
      );

      expect(rig.channelCells[0]?.sensitivityMvV, closeTo(1.9985, 1e-12));
    });

    test('a second read mid-connection discards edits seeded from the replaced '
        'document', () async {
      final rig = await newRig();
      rig.onFlashRead('dev1', 'Bench unit', fixture());
      rig.setSlot(
        3,
        const LoadCellProfile(name: 'New', capacityKg: 50, sensitivityMvV: 1),
      );
      expect(rig.hasPending, isTrue);

      // Dev/test trips the assert; the discard runs first (it is the
      // release path), so afterwards check the settled state and the event.
      final discarded = events.stream.firstWhere((e) => e is RigEditsDiscarded);
      expect(
        () => rig.onFlashRead(
          'dev1',
          'Bench unit',
          flashFromDoc(recalibratedDoc(), pgaGains: const [1, 1, 1, 1]),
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
    });
  });

  group('pending edits', () {
    test(
      'edits take effect immediately; revert restores the flash state',
      () async {
        final rig = await newRig();
        rig.onFlashRead('dev1', 'Bench unit', fixture());

        rig.setSlot(
          3,
          const LoadCellProfile(name: 'New', capacityKg: 50, sensitivityMvV: 1),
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
        rig.onFlashRead('dev1', 'Bench unit', fixture());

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

    test('a link drop retains dirty slots for a same-device read', () async {
      final rig = await newRig();
      rig.onFlashRead('dev1', 'Bench unit', fixture());
      rig.setSlot(
        3,
        const LoadCellProfile(name: 'New', capacityKg: 50, sensitivityMvV: 1),
      );
      final discarded = <AppEvent>[];
      final sub = events.stream.listen(discarded.add);
      addTearDown(() => unawaited(sub.cancel()));

      rig.onLinkDropped();
      expect(rig.hasDeviceDoc, isFalse);
      expect(rig.boardCalibration, isNull);
      expect(rig.hasPending, isTrue);
      expect(rig.channelTitles[3], 'CH 3'); // no live doc: bare channels
      // No backend may receive a detached map, even if a stale backend object
      // is still reachable through the callback.
      expect(await rig.saveToDevice(), isFalse);
      expect(transport.lastWrittenSlots, isNull);
      expect(discarded.whereType<RigEditsDiscarded>(), isEmpty);

      // The typed-in cell was recorded in history at edit time, so
      // re-entering it after a reconnect is a pick, not a re-type.
      expect(rig.history.map((e) => e.cell.name), contains('New'));

      // Reconnecting re-reads fresh board/KVS state and rebases the complete
      // desired map. Merely adopting the document writes nothing.
      rig.onFlashRead(
        'dev1',
        'Bench unit',
        flashFromDoc(recalibratedDoc(), pgaGains: const [1, 1, 1, 1]),
      );
      expect(rig.hasPending, isTrue);
      expect(rig.channelTitles[3], 'New');
      expect(rig.kvsSnapshot!.user['lc0.sens'], '1.9985');
      expect(rig.kvsSnapshot!.user.containsKey('lc3.name'), isFalse);
      // The complete desired map also retains slot 0's old sensitivity, even
      // though the freshly read KVS underneath it now says 1.9985.
      expect(rig.channelCells[0]?.sensitivityMvV, closeTo(1.9993, 1e-12));
      expect(transport.lastWrittenSlots, isNull);
      expect(discarded.whereType<RigEditsDiscarded>(), isEmpty);
    });

    test('a different-device read discards the retained map', () async {
      final rig = await newRig();
      rig.onFlashRead('dev1', 'Bench unit', fixture());
      rig.setSlot(
        3,
        const LoadCellProfile(name: 'New', capacityKg: 50, sensitivityMvV: 1),
      );
      rig.onLinkDropped();
      final discarded = events.stream.firstWhere((e) => e is RigEditsDiscarded);

      rig.onFlashRead('dev2', 'Other unit', fixture());

      expect(await discarded, isA<RigEditsDiscarded>());
      expect(rig.hasPending, isFalse);
      expect(rig.channelTitles[3], 'CH 3');
      expect(transport.lastWrittenSlots, isNull);
    });

    test('explicit revert discards a retained map', () async {
      final rig = await newRig();
      rig.onFlashRead('dev1', 'Bench unit', fixture());
      rig.setSlot(
        3,
        const LoadCellProfile(name: 'New', capacityKg: 50, sensitivityMvV: 1),
      );
      rig.onLinkDropped();
      final discarded = <AppEvent>[];
      final sub = events.stream.listen(discarded.add);
      addTearDown(() => unawaited(sub.cancel()));

      rig.revert();
      expect(rig.hasPending, isFalse);
      rig.onFlashRead('dev1', 'Bench unit', fixture());
      expect(rig.hasPending, isFalse);
      expect(rig.channelTitles[3], 'CH 3');
      expect(discarded.whereType<RigEditsDiscarded>(), isEmpty);
    });

    test('a detached draft with no backend makes save return false', () async {
      final rig = await newRig(backendAvailable: false);
      rig.onFlashRead('dev1', 'Bench unit', fixture());
      rig.setSlot(
        3,
        const LoadCellProfile(name: 'New', capacityKg: 50, sensitivityMvV: 1),
      );
      rig.onLinkDropped();

      expect(rig.hasPending, isTrue);
      expect(await rig.saveToDevice(), isFalse);
      expect(rig.hasPending, isTrue);
    });
  });

  group('save to device', () {
    test('writes slot keys only; the board half is untouched', () async {
      final rig = await newRig();
      rig.onFlashRead('dev1', 'Bench unit', fixture());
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
      rig.onFlashRead('dev1', 'Bench unit', fixture());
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

    test('a link drop mid-save fails the save', () async {
      final rig = await newRig();
      rig.onFlashRead('dev1', 'Bench unit', fixture());
      rig.setSlot(
        3,
        const LoadCellProfile(name: 'New', capacityKg: 50, sensitivityMvV: 1),
      );

      transport.writeGate = Completer<void>();
      final saveFuture = rig.saveToDevice();
      // The document becomes stale while the map is retained; the old save
      // cannot commit against a different state object.
      rig.onLinkDropped();
      transport.writeGate!.complete();

      expect(await saveFuture, isFalse);
      expect(rig.hasDeviceDoc, isFalse);
      expect(rig.hasPending, isTrue);
    });

    test('a late save cannot overwrite a same-device rebased map', () async {
      final rig = await newRig();
      rig.onFlashRead('dev1', 'Bench unit', fixture());
      rig.setSlot(
        3,
        const LoadCellProfile(name: 'New', capacityKg: 50, sensitivityMvV: 1),
      );

      transport.writeGate = Completer<void>();
      final saveFuture = rig.saveToDevice();
      rig.onLinkDropped();
      rig.onFlashRead('dev1', 'Bench unit', fixture());
      rig.setSlot(
        4,
        const LoadCellProfile(name: 'Other', capacityKg: 10, sensitivityMvV: 2),
      );
      transport.writeGate!.complete();

      expect(await saveFuture, isFalse);
      expect(rig.hasPending, isTrue);
      expect(rig.effectiveSlots[3]?.name, 'New');
      expect(rig.effectiveSlots[4]?.name, 'Other');
      // The old save's successful read-back was not adopted as document truth.
      expect(rig.kvsSnapshot!.user.containsKey('lc3.name'), isFalse);
      expect(rig.kvsSnapshot!.user['lc4.name'], 'Spare 50');
    });

    test('a read-back mismatch fails the save and keeps the edits', () async {
      final rig = await newRig();
      rig.onFlashRead('dev1', 'Bench unit', fixture());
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

    test('an edit landing mid-write is kept, not silently discarded', () async {
      final rig = await newRig();
      rig.onFlashRead('dev1', 'Bench unit', fixture());
      rig.setSlot(
        3,
        const LoadCellProfile(name: 'New', capacityKg: 50, sensitivityMvV: 1),
      );

      transport.writeGate = Completer<void>();
      final saveFuture = rig.saveToDevice();
      // The save has snapshotted its document; this edit lands in the same
      // pending session while the write is in flight.
      rig.setSlot(
        4,
        const LoadCellProfile(name: 'Other', capacityKg: 10, sensitivityMvV: 2),
      );
      transport.writeGate!.complete();

      // The save refuses to commit: the pending session moved under it.
      expect(await saveFuture, isFalse);
      expect(rig.hasPending, isTrue);
      expect(rig.channelTitles[3], 'New');
      expect(rig.effectiveSlots[4]?.name, 'Other');
    });

    test('a normalized name survives the read-back compare', () async {
      // The dialog commits canonicalLoadCellName, but a profile can also reach
      // saveToDevice from history or a hand-edited doc. The device stores
      // "A B" for "  A   B  ", so an identity compare would fail the save on
      // formatting the app itself normalized.
      final rig = await newRig();
      rig.onFlashRead('dev1', 'Bench unit', fixture());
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
        rig.onFlashRead('dev1', 'Bench unit', fixture());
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
          rig.onFlashRead('dev1', 'Bench unit', fixture());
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
        rig.onFlashRead('dev1', 'Bench unit', fixture());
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

  test('a board calibration refresh keeps dirty slot edits on the new base', () async {
    final rig = await newRig();
    rig.onFlashRead('dev1', 'Bench unit', fixture());
    rig.setSlot(
      3,
      const LoadCellProfile(name: 'New', capacityKg: 50, sensitivityMvV: 1),
    );
    final discarded = <AppEvent>[];
    final sub = events.stream.listen(discarded.add);
    addTearDown(() => unawaited(sub.cancel()));

    rig.onBoardCalibrationUpdated(
      flashFromDoc(recalibratedDoc(), pgaGains: const [1, 1, 1, 1]),
    );

    expect(rig.hasPending, isTrue);
    expect(rig.channelTitles[3], 'New');
    // The clean base moved, but effectiveSlots deliberately still shows the
    // unsaved values seeded from the previous full document.
    expect(rig.kvsSnapshot!.user['lc0.sens'], '1.9985');
    expect(rig.channelCells[0]?.sensitivityMvV, closeTo(1.9993, 1e-12));
    expect(discarded.whereType<RigEditsDiscarded>(), isEmpty);
    // The user can still save the edits against the refreshed snapshot, and
    // can separately discard just those edits without restoring the old board.
    expect(await rig.saveToDevice(), isTrue);
    expect(rig.hasPending, isFalse);
    expect(rig.channelCells[0]?.sensitivityMvV, closeTo(1.9993, 1e-12));
  });
}
