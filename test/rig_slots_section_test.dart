import 'package:flutter/foundation.dart'
    show debugDefaultTargetPlatformOverride;
import 'package:flutter/gestures.dart'
    show PointerDeviceKind, kLongPressTimeout;
import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:dynamite_app/services/app_events.dart';
import 'package:dynamite_app/models/load_cell.dart';
import 'package:dynamite_app/services/rig_state.dart';

import 'helpers/flash_docs.dart';

import 'package:dynamite_app/widgets/rig_slots_section.dart';

/// Widget tests for the rig slot section: rows from the device flash doc,
/// the add/edit dialogs, and the dirty banner. The harness hands the
/// section a real [RigState] with a flash doc already read. Save behavior
/// itself is covered in rig_state_test.dart, so the backend is absent here.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  Future<RigState> pump(
    WidgetTester tester, {
    bool withFlash = true,
    ValueNotifier<bool>? recording,
  }) async {
    SharedPreferences.setMockInitialValues({});
    final rig = RigState(
      backend: () => null,
      connectedDeviceName: () => 'Bench unit',
      // The rig's prefs load is synchronous in the constructor, so reading
      // the flash right after construction is fine.
      prefs: await SharedPreferences.getInstance(),
      events: AppEvents(),
      isRecording: () => recording?.value ?? false,
    );
    if (withFlash) {
      rig.onFlashRead(
        'dev1',
        'Bench unit',
        flashFromDoc(demoBoardCalibrationDoc, pgaGains: const [1, 1, 1, 1]),
      );
    }
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SingleChildScrollView(
            child: recording == null
                ? RigSlotsSection(rig: rig)
                : ValueListenableBuilder<bool>(
                    valueListenable: recording,
                    builder: (context, recording, _) =>
                        RigSlotsSection(rig: rig, recording: recording),
                  ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    return rig;
  }

  Finder inDialog(Finder matching) =>
      find.descendant(of: find.byType(AlertDialog), matching: matching);

  testWidgets('no flash doc: mounting the section is a bug', (tester) async {
    await pump(tester, withFlash: false);
    expect(tester.takeException(), isA<StateError>());
  });

  testWidgets('rows render the device slots with channel tags', (tester) async {
    await pump(tester);

    expect(find.text('Thrust cell'), findsOneWidget);
    expect(find.text('Break jig'), findsOneWidget);
    // Unnamed CH 2 cell: its title AND subtitle both render the values line.
    expect(find.text('100 kg · 2 mV/V'), findsNWidgets(2));
    expect(find.text('Spare 50'), findsOneWidget); // the spare
    expect(find.text('Empty slot'), findsNWidgets(6));
    // The rotated tags on the four channel rows (in the static gutter).
    for (int i = 0; i < 4; ++i) {
      expect(find.text('CH $i'), findsOneWidget);
    }
    // Nothing dirty yet: the status bar shows its clean state.
    expect(
      find.text('Settings shown are read from the device.'),
      findsOneWidget,
    );
    expect(find.textContaining('Changes not saved to device'), findsNothing);
  });

  testWidgets('add from history fills the slot and raises the dirty banner', (
    tester,
  ) async {
    final rig = await pump(tester);

    await tester.tap(find.text('Empty slot').first);
    await tester.pumpAndSettle();
    expect(inDialog(find.text('Add load cell — CH 3')), findsOneWidget);
    expect(inDialog(find.text('Last seen in this app')), findsOneWidget);

    // A history tap pre-fills the fields; the Save button commits.
    await tester.ensureVisible(inDialog(find.text('Thrust cell')));
    await tester.pump();
    await tester.tap(inDialog(find.text('Thrust cell')));
    await tester.pump();
    await tester.tap(inDialog(find.widgetWithText(FilledButton, 'Save')));
    await tester.pumpAndSettle();

    expect(rig.hasPending, isTrue);
    expect(rig.channelCells[3]?.name, 'Thrust cell');
    expect(find.textContaining('Changes not saved to device'), findsOneWidget);
    // Dirty: the Save button is live (the section only renders while
    // connected — the pending session dies with the link).
    final saveButton = tester.widget<FilledButton>(
      find.widgetWithText(FilledButton, 'Save to device'),
    );
    expect(saveButton.onPressed, isNotNull);

    // Revert restores the flash state and returns the bar to clean.
    await tester.tap(find.text('Revert'));
    await tester.pumpAndSettle();
    expect(rig.hasPending, isFalse);
    expect(rig.channelCells[3], isNull);
    expect(find.textContaining('Changes not saved to device'), findsNothing);
    expect(
      find.text('Settings shown are read from the device.'),
      findsOneWidget,
    );
  });

  testWidgets('recording disables slot editing, saving and revert', (
    tester,
  ) async {
    final recording = ValueNotifier(false);
    final rig = await pump(tester, recording: recording);
    rig.setSlot(
      3,
      const LoadCellProfile(name: 'New', capacityKg: 50, sensitivityMvV: 1),
    );
    await tester.pump();

    recording.value = true;
    await tester.pump();
    expect(
      find.text('Stop the active recording to edit load cells.'),
      findsOneWidget,
    );
    final save = tester.widget<FilledButton>(
      find.widgetWithText(FilledButton, 'Save to device'),
    );
    expect(save.onPressed, isNull);
    await tester.tap(find.text('Empty slot').first);
    await tester.pumpAndSettle();
    expect(find.byType(AlertDialog), findsNothing);

    recording.value = false;
    await tester.pump();
    expect(
      tester
          .widget<FilledButton>(
            find.widgetWithText(FilledButton, 'Save to device'),
          )
          .onPressed,
      isNotNull,
    );
  });

  void expectSwapped(RigState rig) {
    expect(rig.effectiveSlots[1]?.name, 'Spare 50');
    expect(rig.effectiveSlots[4]?.name, 'Break jig');
    // A swap is a pending edit: the dirty state of the bar is up.
    expect(rig.hasPending, isTrue);
    expect(find.textContaining('Changes not saved to device'), findsOneWidget);
  }

  testWidgets('desktop: a mouse drag anywhere on a row swaps it', (
    tester,
  ) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.windows;
    final rig = await pump(tester);

    // Press in the middle of the 'Break jig' row (slot 1, CH 1) — not on the
    // grip icon — and drag three rows down onto 'Spare 50' (slot 4).
    final gesture = await tester.startGesture(
      tester.getCenter(find.text('Break jig')),
      kind: PointerDeviceKind.mouse,
    );
    await tester.pump();
    await gesture.moveBy(const Offset(0, 3 * 72));
    await tester.pump();
    await gesture.up();
    await tester.pumpAndSettle();

    expectSwapped(rig);
    // The binding's invariant check rejects a leftover override (it runs
    // before tearDowns), so reset in the test body.
    debugDefaultTargetPlatformOverride = null;
  });

  testWidgets('touch: tap-and-hold drags; a quick flick scrolls instead', (
    tester,
  ) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    final rig = await pump(tester);

    // A quick vertical flick on the row scrolls the page; it must not start
    // a drag (the drag needs a settled hold first).
    final flick = await tester.startGesture(
      tester.getCenter(find.text('Break jig')),
    );
    await tester.pump(const Duration(milliseconds: 100));
    await flick.moveBy(const Offset(0, -200));
    await flick.up();
    await tester.pumpAndSettle();
    expect(rig.effectiveSlots[1]?.name, 'Break jig');
    expect(rig.hasPending, isFalse);

    // Tap-and-hold on 'Break jig' (slot 1, CH 1), then drag three rows down
    // onto 'Spare 50' (slot 4).
    final gesture = await tester.startGesture(
      tester.getCenter(find.text('Break jig')),
    );
    await tester.pump(kLongPressTimeout + const Duration(milliseconds: 100));
    await gesture.moveBy(const Offset(0, 3 * 72));
    await tester.pump();
    await gesture.up();
    await tester.pumpAndSettle();

    expectSwapped(rig);
    debugDefaultTargetPlatformOverride = null;
  });

  testWidgets('edit a populated slot via the editor', (tester) async {
    final rig = await pump(tester);

    await tester.tap(find.text('Break jig'));
    await tester.pumpAndSettle();
    expect(inDialog(find.text('Edit load cell — CH 1')), findsOneWidget);

    await tester.enterText(
      inDialog(find.widgetWithText(TextField, 'Capacity (kg)')),
      '250',
    );
    await tester.pump();
    await tester.tap(inDialog(find.widgetWithText(FilledButton, 'Save')));
    await tester.pumpAndSettle();

    expect(rig.hasPending, isTrue);
    expect(rig.channelCells[1]?.capacityKg, 250);
    expect(rig.channelCells[1]?.name, 'Break jig'); // name untouched
    expect(find.textContaining('250 kg · 2.0004 mV/V'), findsOneWidget);
  });

  testWidgets('the invert switch commits the flag; the row shows the marker', (
    tester,
  ) async {
    final rig = await pump(tester);

    await tester.tap(find.text('Break jig'));
    await tester.pumpAndSettle();

    // Seeded from the slot's cell: the fixture's cells are not inverted.
    final tile = tester.widget<SwitchListTile>(
      inDialog(find.byType(SwitchListTile)),
    );
    expect(tile.value, isFalse);

    await tester.tap(inDialog(find.byType(SwitchListTile)));
    await tester.pump();
    await tester.tap(inDialog(find.widgetWithText(FilledButton, 'Save')));
    await tester.pumpAndSettle();

    expect(rig.channelCells[1]?.inverted, isTrue);
    expect(find.textContaining('2.0004 mV/V · inverted'), findsOneWidget);
  });

  testWidgets('clear slot empties it', (tester) async {
    final rig = await pump(tester);

    await tester.tap(find.text('Break jig'));
    await tester.pumpAndSettle();
    await tester.tap(inDialog(find.text('Clear slot')));
    await tester.pumpAndSettle();

    expect(rig.channelCells[1], isNull);
    expect(find.text('Empty slot'), findsNWidgets(7));
  });

  testWidgets('typed cells with NaN, Infinity or a negative keep Save off, '
      'and the committed name is canonical', (tester) async {
    final rig = await pump(tester);
    await tester.tap(find.text('Empty slot').first);
    await tester.pumpAndSettle();

    FilledButton saveButton() => tester.widget<FilledButton>(
      inDialog(find.widgetWithText(FilledButton, 'Save')),
    );
    Future<void> type(String label, String value) async {
      await tester.enterText(
        inDialog(find.widgetWithText(TextField, label)),
        value,
      );
      await tester.pump();
    }

    // double.tryParse accepts all of these strings; the graph, the journal
    // and the KVS write path do not accept the values.
    for (final bad in ['NaN', 'Infinity', '-Infinity', '0', '-5']) {
      await type('Capacity (kg)', bad);
      await type('Sensitivity (mV/V at full scale)', '2');
      expect(saveButton().onPressed, isNull, reason: 'capacity "$bad"');
    }
    await type('Capacity (kg)', '50');
    for (final bad in ['NaN', 'Infinity', '0']) {
      await type('Sensitivity (mV/V at full scale)', bad);
      expect(saveButton().onPressed, isNull, reason: 'sensitivity "$bad"');
    }

    // A valid pair enables Save; the committed name is the stored form, so
    // the row after saving matches the device's read-back.
    await type('Sensitivity (mV/V at full scale)', '2');
    await type('Name (optional)', '  Bench   cell  ');
    expect(saveButton().onPressed, isNotNull);
    await tester.tap(inDialog(find.widgetWithText(FilledButton, 'Save')));
    await tester.pumpAndSettle();

    expect(rig.channelCells[3]?.name, 'Bench cell');
    expect(rig.channelCells[3]?.capacityKg, 50);
  });

  testWidgets('add dialog carries the fields; a history tap pre-fills them', (
    tester,
  ) async {
    await pump(tester);

    await tester.tap(find.text('Empty slot').first);
    await tester.pumpAndSettle();

    // Fields and history in one dialog — no second window.
    expect(inDialog(find.text('Add load cell — CH 3')), findsOneWidget);
    expect(
      inDialog(find.widgetWithText(TextField, 'Capacity (kg)')),
      findsOneWidget,
    );
    expect(inDialog(find.text('Last seen in this app')), findsOneWidget);
    expect(find.text('Custom entry…'), findsNothing);
    expect(find.text('New load cell — CH 3'), findsNothing);

    FilledButton saveButton() => tester.widget<FilledButton>(
      inDialog(find.widgetWithText(FilledButton, 'Save')),
    );
    TextField field(String label) => tester.widget<TextField>(
      inDialog(find.widgetWithText(TextField, label)),
    );

    // Save stays off until a capacity AND a sensitivity parse positive…
    expect(saveButton().onPressed, isNull);

    // …a history tap fills them in (Thrust cell: 200 kg, 1.9993 mV/V).
    await tester.ensureVisible(inDialog(find.text('Thrust cell')));
    await tester.pump();
    await tester.tap(inDialog(find.text('Thrust cell')));
    await tester.pump();
    expect(saveButton().onPressed, isNotNull);
    expect(field('Name (optional)').controller!.text, 'Thrust cell');
    expect(field('Capacity (kg)').controller!.text, '200');
    expect(
      field('Sensitivity (mV/V at full scale)').controller!.text,
      '1.9993',
    );
  });
}
