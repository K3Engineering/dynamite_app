import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:universal_ble/universal_ble.dart';

import 'package:dynamite_app/models/board_calibration.dart';
import 'package:dynamite_app/models/device_flash.dart';
import 'package:dynamite_app/models/load_cell.dart';
import 'package:dynamite_app/screens/calibration_screen.dart';
import 'package:dynamite_app/services/app_events.dart';
import 'package:dynamite_app/services/ble_link_manager.dart';
import 'package:dynamite_app/services/rig_state.dart';

import 'helpers/flash_docs.dart';
import 'helpers/mockble.dart';

void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues({});
    UniversalBle.setInstance(MockBlePlatform.instance);
    MockBlePlatform.instance.resetKnobs();
    MockBlePlatform.instance.seedKvs(
      KvsSnapshot(
        factory: demoKvs.factory,
        user: {...demoKvs.user, ...demoKvs.factory},
      ),
    );
  });

  testWidgets('factory-calibration revert preserves unsaved slot edits', (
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

    await tester.pumpWidget(
      MultiProvider(
        providers: [
          ChangeNotifierProvider<RigState>.value(value: rig),
          ChangeNotifierProvider<BleLinkManager>.value(value: link),
        ],
        child: const MaterialApp(home: CalibrationScreen(deviceId: '2')),
      ),
    );
    unawaited(link.connectToDevice('2'));
    await tester.pump(const Duration(seconds: 4));
    await tester.pump();
    expect(link.isStreaming, isTrue);
    final initialBoard = rig.boardCalibration! as ProvisionedBoardCalibration;
    expect(initialBoard.calGroup?.namespace, CalNamespace.user);
    await tester.pumpAndSettle();
    // The long calibration view is a lazily-built ListView: scroll its tail
    // into the element tree before searching for the revert card.
    await tester.drag(find.byType(ListView), const Offset(0, -10000));
    await tester.pumpAndSettle();
    final revertFinder = find.text('Revert to factory calibration');
    await tester.ensureVisible(revertFinder);
    await tester.pumpAndSettle();
    expect(revertFinder, findsOneWidget);

    rig.setSlot(
      3,
      const LoadCellProfile(
        name: 'Unsigned',
        capacityKg: 50,
        sensitivityMvV: 1,
      ),
    );
    await tester.pump();

    final board = rig.boardCalibration! as ProvisionedBoardCalibration;
    expect(board.calGroup!.namespace, CalNamespace.user);
    await tester.tap(revertFinder);
    await tester.pump(const Duration(seconds: 4));
    await tester.pump();

    final reverted = rig.boardCalibration! as ProvisionedBoardCalibration;
    expect(reverted.calGroup!.namespace, CalNamespace.factory);
    expect(rig.hasPending, isTrue);
    expect(rig.effectiveSlots[3]?.name, 'Unsigned');
    expect(find.text('Reverted to the factory calibration'), findsOneWidget);
    expect(seen.whereType<RigEditsDiscarded>(), isEmpty);
    expect(tester.takeException(), isNull);

    unawaited(link.disconnectSelectedDevice());
    await tester.pump(const Duration(seconds: 6));
  });
}
