import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:universal_ble/universal_ble.dart';

import 'package:dynamite_app/models/load_cell.dart';
import 'package:dynamite_app/services/app_events.dart';
import 'package:dynamite_app/services/ble_link_manager.dart';
import 'package:dynamite_app/services/rig_link_guard.dart';
import 'package:dynamite_app/services/rig_state.dart';
import 'package:dynamite_app/widgets/rig_slots_section.dart';

import 'helpers/mockble.dart';

void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues({});
    UniversalBle.setInstance(MockBlePlatform.instance);
    MockBlePlatform.instance.resetKnobs();
  });

  testWidgets('a timeout-driven link drop retains edits and fails the save', (
    tester,
  ) async {
    final events = AppEvents();
    final seen = <AppEvent>[];
    final sub = events.stream.listen(seen.add);
    addTearDown(() => unawaited(sub.cancel()));
    late final BleLinkManager link;
    final rig = RigState(
      backend: () => link.backend,
      connectedDeviceName: () => link.connectedDeviceName,
      prefs: await SharedPreferences.getInstance(),
      events: events,
    );
    link = BleLinkManager(
      events: events,
      onAdcData: (_) {},
      onSampleRate: (_) {},
      onDeviceFlash: (flash) {
        rig.onFlashRead(
          link.connectedDeviceId,
          link.connectedDeviceName,
          flash,
        );
      },
      onBoardCalibrationUpdated: rig.onBoardCalibrationUpdated,
    );
    RigLinkGuard(rig: rig, linkChanges: link, linkUpNow: () => link.isLinkUp);

    unawaited(link.connectToDevice('2'));
    await tester.pump(const Duration(seconds: 4));
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: ListenableBuilder(
            listenable: rig,
            builder: (context, _) => rig.hasDeviceDoc
                ? ListView(children: [RigSlotsSection(rig: rig)])
                : const SizedBox(),
          ),
        ),
      ),
    );

    rig.setSlot(
      3,
      const LoadCellProfile(name: 'Pending', capacityKg: 50, sensitivityMvV: 1),
    );
    await tester.pump();
    MockBlePlatform.instance.kvsDropCommands = true;
    await tester.tap(find.text('Save to device'));
    // One long pump leaves both the KVS timeout and the save continuation's
    // microtask inside the same frame as RigLinkGuard's document drop/draft
    // retention.
    await tester.pump(const Duration(seconds: 5));
    await tester.pump();

    expect(link.isStreaming, isFalse);
    expect(rig.hasDeviceDoc, isFalse);
    expect(rig.hasPending, isTrue);
    expect(seen.whereType<RigEditsDiscarded>(), isEmpty);
    expect(
      find.text('Could not write to the device — changes kept.'),
      findsOneWidget,
    );
    expect(tester.takeException(), isNull);
  });
}
