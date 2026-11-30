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
import 'package:dynamite_app/services/data_hub.dart';
import 'package:dynamite_app/services/recording_controller.dart';
import 'package:dynamite_app/services/rig_state.dart';

import 'helpers/flash_docs.dart';
import 'helpers/mockble.dart';

class _TestLink extends BleLinkManager {
  new({
    this.refuseRevert = false,
    required super.events,
    required super.onDeviceFlash,
    required super.onAdcData,
    required super.onSampleRate,
    required super.onBoardCalibrationUpdated,
  });

  final bool refuseRevert;

  @override
  Future<bool> revertUserCalibration() =>
      refuseRevert ? Future.value(false) : super.revertUserCalibration();
}

class _TestRecordingController extends RecordingController {
  new(
    this._active, {
    required DataHub hub,
    required BleLinkManager link,
    required super.events,
  }) : super(
         dataHub: hub,
         streamingChanges: link,
         streamingNow: () => link.isStreaming,
         deviceMetadataSnapshot: () => const {},
         deviceKvsSnapshot: () => null,
         onSessionBoundary: () {},
       );

  final bool _active;

  @override
  bool get sessionInProgress => _active;
}

typedef _Harness = ({
  RigState rig,
  BleLinkManager link,
  RecordingController recording,
  List<AppEvent> seen,
});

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

  Future<_Harness> pumpScreen(
    WidgetTester tester, {
    bool recording = false,
    bool refuseRevert = false,
  }) async {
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

    link = _TestLink(
      refuseRevert: refuseRevert,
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
    final activeRecording = _TestRecordingController(
      recording,
      hub: DataHub(),
      link: link,
      events: events,
    );
    addTearDown(() async {
      unawaited(link.disconnectSelectedDevice());
      await tester.pump(const Duration(seconds: 6));
      activeRecording.dispose();
    });

    await tester.pumpWidget(
      MultiProvider(
        providers: [
          ChangeNotifierProvider<RigState>.value(value: rig),
          ChangeNotifierProvider<BleLinkManager>.value(value: link),
          ChangeNotifierProvider<RecordingController>.value(
            value: activeRecording,
          ),
        ],
        child: const MaterialApp(home: CalibrationScreen(deviceId: '2')),
      ),
    );
    unawaited(link.connectToDevice('2'));
    await tester.pump(const Duration(seconds: 4));
    await tester.pump();
    expect(link.isStreaming, isTrue);
    await tester.pumpAndSettle();
    // The long calibration view is a lazily-built ListView: scroll its tail
    // into the element tree before searching for the revert card.
    await tester.drag(find.byType(ListView), const Offset(0, -10000));
    await tester.pumpAndSettle();
    final revertFinder = find.text('Revert to factory calibration');
    await tester.ensureVisible(revertFinder);
    await tester.pumpAndSettle();
    expect(revertFinder, findsOneWidget);
    final board = rig.boardCalibration! as ProvisionedBoardCalibration;
    expect(board.calGroup?.namespace, CalNamespace.user);

    return (rig: rig, link: link, recording: activeRecording, seen: seen);
  }

  ListTile revertTile(WidgetTester tester) => tester.widget(
    find.ancestor(
      of: find.text('Revert to factory calibration'),
      matching: find.byType(ListTile),
    ),
  );

  testWidgets('factory-calibration revert preserves unsaved slot edits', (
    tester,
  ) async {
    final h = await pumpScreen(tester);
    h.rig.setSlot(
      3,
      const LoadCellProfile(
        name: 'Unsigned',
        capacityKg: 50,
        sensitivityMvV: 1,
      ),
    );
    await tester.pump();

    await tester.tap(find.text('Revert to factory calibration'));
    await tester.pump(const Duration(seconds: 4));
    await tester.pump();

    final reverted = h.rig.boardCalibration! as ProvisionedBoardCalibration;
    expect(reverted.calGroup!.namespace, CalNamespace.factory);
    expect(h.rig.hasPending, isTrue);
    expect(h.rig.effectiveSlots[3]?.name, 'Unsigned');
    expect(find.text('Reverted to the factory calibration'), findsOneWidget);
    expect(h.seen.whereType<RigEditsDiscarded>(), isEmpty);
    expect(tester.takeException(), isNull);
  });

  testWidgets('a double tap runs one revert without a follow-up failure', (
    tester,
  ) async {
    final h = await pumpScreen(tester);
    MockBlePlatform.instance.kvsCommandDelay = const Duration(milliseconds: 20);
    final revert = find.text('Revert to factory calibration');

    await tester.tap(revert);
    await tester.tap(revert);
    await tester.pump();
    expect(revertTile(tester).enabled, isFalse);
    await tester.pump(const Duration(seconds: 4));
    await tester.pump();

    expect(
      MockBlePlatform.instance.gattOpLog
          .where((op) => op == 'adc:unsub')
          .length,
      // One revert pauses once for deletion and once for the snapshot re-read.
      2,
    );
    expect(h.rig.boardCalibration, isA<ProvisionedBoardCalibration>());
    expect(find.text('Reverted to the factory calibration'), findsOneWidget);
    expect(
      find.textContaining('Could not revert the calibration'),
      findsNothing,
    );
  });

  testWidgets('link loss during revert leaves failure UX to the global path', (
    tester,
  ) async {
    final h = await pumpScreen(tester);
    MockBlePlatform.instance.kvsCommandDelay = const Duration(milliseconds: 20);

    await tester.tap(find.text('Revert to factory calibration'));
    await tester.pump(const Duration(milliseconds: 50));
    unawaited(h.link.disconnectSelectedDevice());
    await tester.pump(const Duration(seconds: 6));
    await tester.pump();

    expect(h.link.isStreaming, isFalse);
    expect(
      find.textContaining('Could not revert the calibration'),
      findsNothing,
    );
    expect(find.text('Reverted to the factory calibration'), findsNothing);
  });

  testWidgets('recording disables revert without touching the device', (
    tester,
  ) async {
    final h = await pumpScreen(tester, recording: true);
    MockBlePlatform.instance.kvsCommandLog.clear();
    MockBlePlatform.instance.gattOpLog.clear();

    final revert = find.text('Revert to factory calibration');
    expect(revertTile(tester).enabled, isFalse);
    expect(
      find.text(
        'Stop the active recording before reverting to factory calibration.',
      ),
      findsOneWidget,
    );
    await tester.tap(revert);
    await tester.pump(const Duration(seconds: 1));

    expect(MockBlePlatform.instance.kvsCommandLog, isEmpty);
    expect(MockBlePlatform.instance.gattOpLog, isEmpty);
    expect(h.recording.sessionInProgress, isTrue);
  });

  testWidgets('a refused revert still shows the local failure', (tester) async {
    await pumpScreen(tester, refuseRevert: true);

    await tester.tap(find.text('Revert to factory calibration'));
    await tester.pump(const Duration(seconds: 4));
    await tester.pump();

    expect(find.text('Could not revert the calibration'), findsOneWidget);
    expect(find.text('Reverted to the factory calibration'), findsNothing);
  });
}
