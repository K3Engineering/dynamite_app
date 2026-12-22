import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:universal_ble/universal_ble.dart';

import 'package:dynamite_app/app_theme.dart';
import 'package:dynamite_app/models/device_info.dart';
import 'package:dynamite_app/models/load_cell.dart';
import 'package:dynamite_app/screens/device_details_screen.dart';
import 'package:dynamite_app/screens/devices_tab.dart';
import 'package:dynamite_app/screens/load_cell_wiring_screen.dart';
import 'package:dynamite_app/services/app_events.dart';
import 'package:dynamite_app/services/ble_link_manager.dart';
import 'package:dynamite_app/services/data_hub.dart';
import 'package:dynamite_app/services/demo_device.dart';
import 'package:dynamite_app/services/device_operation_tracker.dart';
import 'package:dynamite_app/services/device_session_gate.dart';
import 'package:dynamite_app/services/feed_health_tracker.dart';
import 'package:dynamite_app/services/firmware_catalog.dart';
import 'package:dynamite_app/services/firmware_update_service.dart';
import 'package:dynamite_app/services/recording_controller.dart';
import 'package:dynamite_app/services/rig_state.dart';
import 'package:dynamite_app/services/stream_reset_coordinator.dart';
import 'package:dynamite_app/services/session_metadata.dart';
import 'package:dynamite_app/services/session_store.dart';
import 'package:dynamite_app/services/session_store_backend.dart';
import 'package:dynamite_app/status_colors.dart';
import 'package:dynamite_app/utils/format.dart';
import 'package:dynamite_app/widgets/rig_slots_section.dart';

import 'helpers/mockble.dart';

void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues({});
    UniversalBle.setInstance(MockBlePlatform.instance);
    MockBlePlatform.instance.resetKnobs();
  });

  testWidgets('DevicesTab refreshes relative device ages only while visible', (
    tester,
  ) async {
    var nowMs = 1_000_000;
    final fixture = await _DevicesFixture.create(
      now: () => DateTime.fromMillisecondsSinceEpoch(nowMs),
    );
    addTearDown(fixture.dispose);

    // Seed one stale discovered device just before a bucket boundary.
    final advertTs = nowMs - 14_000;
    MockBlePlatform.instance.updateScanResult(
      BleDevice(deviceId: '2', name: 'Bench 2', rssi: -60, timestamp: advertTs),
    );

    String ageText(int elapsedSec) =>
        'Last seen ${formatRelativeAge(Duration(seconds: elapsedSec))}';

    await tester.pumpWidget(fixture.wrap(const DevicesTab(isVisible: true)));
    await tester.pump();
    expect(find.text(ageText(14)), findsOneWidget);

    nowMs += 2_000;
    await tester.pump(const Duration(seconds: 2));
    expect(find.text(ageText(16)), findsOneWidget);

    // Hidden tab stops ticking; crossing the next boundary does not rebuild.
    await tester.pumpWidget(fixture.wrap(const DevicesTab(isVisible: false)));
    await tester.pump();
    nowMs += 20_000;
    await tester.pump(const Duration(seconds: 5));
    expect(find.text(ageText(16)), findsOneWidget);

    // Becoming visible again resumes periodic refreshes.
    await tester.pumpWidget(fixture.wrap(const DevicesTab(isVisible: true)));
    await tester.pump(const Duration(seconds: 1));
    expect(find.text(ageText(36)), findsOneWidget);
  });

  testWidgets('DevicesTab opens LoadCellWiringScreen without a linked device', (
    tester,
  ) async {
    final events = AppEvents();
    final hub = DataHub();
    final demo = DemoDevice();
    final deviceOperations = DeviceOperationTracker();
    final rigAccess = RigState.create(
      prefs: await SharedPreferences.getInstance(),
      events: events,
    );
    final linkAccess = BleLinkManager.create(
      events: events,
      demo: demo,
      onDeviceFlash: (_, _, _, _) {},
      onAdcData: (_) {},
      onSampleRate: (_) {},
    );
    final link = linkAccess.link;
    final streaming = ValueNotifier<bool>(false);
    final recording = RecordingController(
      dataSource: hub,
      store: SessionStore.overFuture(Completer<SessionFilesBackend>().future)
          .recorder,
      deviceOperations: deviceOperations,
      streamingChanges: streaming,
      streamingNow: () => streaming.value,
      deviceMetadataSnapshot: () => toSessionDeviceMetadata(
        name: null,
        info: const DeviceInfo(
          manufacturer: 'K3',
          model: 'Sampler',
          hardwareRev: 'v1',
          firmwareRev: 'v1',
        ),
      ),
      deviceKvsSnapshot: () => null,
      onSessionBoundary: () {},
      events: events,
    );
    final gate = DeviceSessionGate(
      recordingChanges: recording,
      isRecording: () => recording.sessionInProgress,
      rigMutator: rigAccess.mutator,
      linkMaintenance: linkAccess.maintenance,
      deviceOperations: deviceOperations,
      connectedDeviceName: () => link.connectedDeviceName,
    );
    addTearDown(() {
      gate.dispose();
      recording.dispose();
      rigAccess.state.dispose();
      streaming.dispose();
      link.dispose();
      demo.dispose();
      hub.dispose();
    });

    await tester.pumpWidget(
      MultiProvider(
        providers: [
          ChangeNotifierProvider.value(value: gate),
          Provider.value(value: link),
          ChangeNotifierProvider.value(value: recording),
        ],
        child: MaterialApp(
          theme: AppTheme.light,
          home: const Scaffold(body: DevicesTab()),
        ),
      ),
    );
    await tester.pump(const Duration(milliseconds: 300));

    final entry = find.widgetWithText(ListTile, 'Load cell wiring');
    await tester.scrollUntilVisible(entry, 200);
    await tester.tap(entry);
    await tester.pumpAndSettle();

    expect(find.byType(LoadCellWiringScreen), findsOneWidget);
  });

  testWidgets('load cell wiring precedes the connected rig editor', (
    tester,
  ) async {
    final fixture = await _DevicesFixture.create();
    addTearDown(fixture.dispose);
    await fixture.link.connectToDemoDevice();
    await tester.pumpWidget(fixture.wrap(const DevicesTab()));
    await tester.pump(const Duration(seconds: 5));

    final wiring = find.widgetWithText(ListTile, 'Load cell wiring');
    final rig = find.byType(RigSlotsSection);
    await tester.scrollUntilVisible(rig, 200);

    expect(tester.getTopLeft(wiring).dy, lessThan(tester.getTopLeft(rig).dy));
  });

  testWidgets('narrow rig status gives the message room and stacks actions', (
    tester,
  ) async {
    await tester.binding.setSurfaceSize(const Size(320, 800));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final fixture = await _DevicesFixture.create();
    addTearDown(fixture.dispose);
    await fixture.link.connectToDemoDevice();
    await tester.pumpWidget(
      MediaQuery(
        data: const MediaQueryData(textScaler: TextScaler.linear(1.3)),
        child: fixture.wrap(const DevicesTab()),
      ),
    );
    await tester.pump(const Duration(seconds: 5));

    final cleanMessage = find.text('Read from device.');
    await tester.scrollUntilVisible(cleanMessage, 200);
    expect(tester.getSize(cleanMessage).width, greaterThan(160));
    expect(tester.takeException(), isNull);

    fixture.rigEditor.setSlot(
      0,
      const LoadCellProfile(capacityKg: 50, sensitivityMvV: 2),
    );
    await tester.pump();

    final dirtyMessage = find.text(
      'Changes not saved to device — readings in this app already use them.',
    );
    final save = find.widgetWithText(FilledButton, 'Save to device');
    expect(
      tester.getTopLeft(save).dy,
      greaterThan(tester.getBottomLeft(dirtyMessage).dy),
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('tonne presets enter their values in the kg field', (
    tester,
  ) async {
    final fixture = await _DevicesFixture.create();
    addTearDown(fixture.dispose);
    await fixture.link.connectToDemoDevice();
    await tester.pumpWidget(fixture.wrap(const DevicesTab()));
    await tester.pump(const Duration(seconds: 5));

    await tester.scrollUntilVisible(find.byType(RigSlotsSection), 200);
    final emptySlot = find.text('Empty slot').first;
    await tester.ensureVisible(emptySlot);
    await tester.pumpAndSettle();
    await tester.tap(emptySlot);
    await tester.pumpAndSettle();

    final capacityField = tester
        .widgetList<TextField>(
          find.descendant(
            of: find.byType(AlertDialog),
            matching: find.byType(TextField),
          ),
        )
        .elementAt(1);
    await tester.tap(find.widgetWithText(ActionChip, '1T'));
    expect(capacityField.controller!.text, '1000');
    await tester.tap(find.widgetWithText(ActionChip, '10T'));
    expect(capacityField.controller!.text, '10000');
  });

  testWidgets('connected device info opens the device-details page', (
    tester,
  ) async {
    final fixture = await _DevicesFixture.create();
    addTearDown(fixture.dispose);
    await fixture.link.connectToDemoDevice();
    await tester.pumpWidget(fixture.wrap(const DevicesTab()));
    await tester.pump();

    expect(find.byType(RigSlotsSection, skipOffstage: false), findsOneWidget);

    await tester.tap(find.byKey(const Key('device_details')));
    await tester.pumpAndSettle();

    expect(find.byType(DeviceDetailsScreen), findsOneWidget);
    expect(find.text('Device info'), findsOneWidget);
    expect(find.text('Connection info'), findsOneWidget);
    expect(find.text('Board calibration'), findsOneWidget);
    expect(find.widgetWithText(ListTile, 'Firmware'), findsOneWidget);
  });

  testWidgets('connected device actions use their intended styles', (
    tester,
  ) async {
    final fixture = await _DevicesFixture.create();
    addTearDown(fixture.dispose);
    await fixture.link.connectToDemoDevice();

    for (final theme in [AppTheme.light, AppTheme.dark]) {
      await tester.pumpWidget(fixture.wrap(const DevicesTab(), theme: theme));
      await tester.pump();

      final info = find.widgetWithText(OutlinedButton, 'Info');
      expect(
        find.descendant(of: info, matching: find.byIcon(Icons.info_outline)),
        findsOneWidget,
      );
      final disconnect = find.widgetWithText(OutlinedButton, 'Disconnect');
      for (final button in [info, disconnect]) {
        final color = tester
            .widget<OutlinedButton>(button)
            .style
            ?.foregroundColor
            ?.resolve({});
        expect(color, theme.extension<StatusColors>()!.onStateContainer);
      }
    }
    await tester.pump(const Duration(seconds: 5));
  });

  testWidgets('connected device row aligns text and edits name', (
    tester,
  ) async {
    final fixture = await _DevicesFixture.create();
    addTearDown(fixture.dispose);
    await fixture.link.connectToDemoDevice();

    // Active-row text must share its left X with standard ListTile rows under
    // both mobile (standard) and desktop (compact) visual densities, and
    // Disconnect must stay locked to Scan's right edge.
    for (final density in [VisualDensity.standard, VisualDensity.compact]) {
      await tester.pumpWidget(
        fixture.wrap(
          const DevicesTab(),
          theme: AppTheme.light.copyWith(visualDensity: density),
        ),
      );
      await tester.pump();

      final name = find.text('Demo Device');
      final connected = find.text(
        'Connected • Dynamite Sampler Demo',
        findRichText: true,
      );
      final wiringTitle = find.text('Load cell wiring');
      expect(tester.getRect(name).left, tester.getRect(connected).left);
      expect(tester.getRect(name).left, tester.getRect(wiringTitle).left);

      final scan = find.widgetWithText(FilledButton, 'Scan');
      final disconnect = find.widgetWithText(OutlinedButton, 'Disconnect');
      expect(tester.getRect(disconnect).right, tester.getRect(scan).right);
    }

    final nameEditor = find.byKey(const Key('edit_device_name'));
    expect(
      find.descendant(
        of: nameEditor,
        matching: find.byIcon(Icons.edit_outlined),
      ),
      findsOneWidget,
    );

    await tester.binding.setSurfaceSize(const Size(390, 844));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pump();
    final scan = find.widgetWithText(FilledButton, 'Scan');
    final disconnect = find.widgetWithText(OutlinedButton, 'Disconnect');
    expect(tester.getRect(disconnect).right, tester.getRect(scan).right);
    expect(tester.takeException(), isNull);

    // The name text itself, not just its trailing pencil, opens the dialog.
    await tester.tap(find.text('Demo Device'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField), 'Bench 2');
    await tester.pump();
    await tester.tap(find.byKey(const Key('device_name_save')));
    await tester.pumpAndSettle();

    expect(fixture.link.connectedStoredDeviceName, 'Bench 2');
    expect(fixture.link.connectedDeviceName, 'Bench 2');
    expect(find.text('Bench 2'), findsOneWidget);
    expect(find.byType(AlertDialog), findsNothing);
  });

  testWidgets(
    'LoadCellWiringScreen lays out without overflow across viewports and themes',
    (tester) async {
      final cases = [
        (size: const Size(320, 640), scale: 1.3, theme: AppTheme.light),
        (size: const Size(1024, 768), scale: 1.0, theme: AppTheme.dark),
      ];
      for (final c in cases) {
        await tester.binding.setSurfaceSize(c.size);
        await tester.pumpWidget(
          MediaQuery(
            data: MediaQueryData(
              size: c.size,
              textScaler: TextScaler.linear(c.scale),
            ),
            child: MaterialApp(
              theme: c.theme,
              home: const LoadCellWiringScreen(),
            ),
          ),
        );
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
      }
      await tester.binding.setSurfaceSize(null);
    },
  );
}

class _DevicesFixture {
  new _(this.prefs, {DateTime Function()? now}) {
    streaming = ValueNotifier(false);
    final rigAccess = RigState.create(prefs: prefs, events: events);
    rig = rigAccess.state;
    final linkAccess = BleLinkManager.create(
      events: events,
      demo: demo,
      onDeviceFlash: rigAccess.linkEvents.onFlashRead,
      onAdcData: (_) {},
      onSampleRate: hub.setSampleRate,
      now: now,
    );
    link = linkAccess.link;
    recording = RecordingController(
      dataSource: hub,
      store: SessionStore.overFuture(Completer<SessionFilesBackend>().future)
          .recorder,
      deviceOperations: deviceOperations,
      streamingChanges: streaming,
      streamingNow: () => streaming.value,
      deviceMetadataSnapshot: () => toSessionDeviceMetadata(
        name: link.connectedDeviceName,
        info: link.connectedDeviceInfo!,
      ),
      deviceKvsSnapshot: () => rig.kvsSnapshot,
      onSessionBoundary: () {},
      events: events,
    );
    gate = DeviceSessionGate(
      recordingChanges: recording,
      isRecording: () => recording.sessionInProgress,
      rigMutator: rigAccess.mutator,
      linkMaintenance: linkAccess.maintenance,
      deviceOperations: deviceOperations,
      connectedDeviceName: () => link.connectedDeviceName,
    );
    rigEditor = gate.rigEditor!;
    reset = StreamResetCoordinator(
      clearHub: hub.clear,
      linkChanges: link.linkPhase,
      streamingNow: () => link.isStreaming,
      linkUpNow: () => link.isLinkUp,
      onLinkDropped: rigAccess.linkEvents.onLinkDropped,
    );
    feedHealth = FeedHealthTracker(
      source: hub,
      streamingChanges: link.linkPhase,
      streamingNow: () => link.isStreaming,
    );
    firmware = FirmwareUpdateService(
      prefs: prefs,
      link: link,
      events: events,
      catalog: GithubReleaseCatalog(),
    );
  }

  static Future<_DevicesFixture> create({DateTime Function()? now}) async =>
      _DevicesFixture._(await SharedPreferences.getInstance(), now: now);

  final events = AppEvents();
  final hub = DataHub();
  final demo = DemoDevice();
  final SharedPreferences prefs;
  final DeviceOperationTracker deviceOperations = DeviceOperationTracker();
  late final DeviceSessionGate gate;
  late final ValueNotifier<bool> streaming;
  late final RecordingController recording;
  late final BleLinkManager link;
  late final RigState rig;
  late final RigEditor rigEditor;
  late final StreamResetCoordinator reset;
  late final FeedHealthTracker feedHealth;
  late final FirmwareUpdateService firmware;

  Widget wrap(Widget child, {ThemeData? theme}) => MultiProvider(
    providers: [
      Provider.value(value: feedHealth),
      ChangeNotifierProvider.value(value: hub),
      ChangeNotifierProvider.value(value: gate),
      Provider.value(value: link),
      ChangeNotifierProvider.value(value: rig),
      ChangeNotifierProvider.value(value: recording),
      ChangeNotifierProvider.value(value: firmware),
    ],
    child: MaterialApp(
      theme: theme ?? AppTheme.light,
      home: Scaffold(body: child),
    ),
  );

  Future<void> dispose() async {
    await link.disconnectSelectedDevice();
    feedHealth.dispose();
    reset.dispose();
    firmware.dispose();
    rig.dispose();
    recording.dispose();
    gate.dispose();
    streaming.dispose();
    link.dispose();
    demo.dispose();
    hub.dispose();
  }
}
