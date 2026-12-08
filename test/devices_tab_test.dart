import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:provider/provider.dart';
import 'package:universal_ble/universal_ble.dart';

import 'package:dynamite_app/app_theme.dart';
import 'package:dynamite_app/models/device_info.dart';
import 'package:dynamite_app/screens/devices_tab.dart';
import 'package:dynamite_app/screens/load_cell_wiring_screen.dart';
import 'package:dynamite_app/services/app_events.dart';
import 'package:dynamite_app/services/ble_link_manager.dart';
import 'package:dynamite_app/services/data_hub.dart';
import 'package:dynamite_app/services/demo_device.dart';
import 'package:dynamite_app/services/recording_controller.dart';
import 'package:dynamite_app/services/session_metadata.dart';

import 'helpers/mockble.dart';

void main() {
  setUp(() {
    UniversalBle.setInstance(MockBlePlatform.instance);
    MockBlePlatform.instance.resetKnobs();
  });

  testWidgets('DevicesTab opens LoadCellWiringScreen without a linked device', (
    tester,
  ) async {
    final events = AppEvents();
    final hub = DataHub();
    final demo = DemoDevice();
    final link = BleLinkManager(
      events: events,
      demo: demo,
      onDeviceFlash: (_) {},
      onAdcData: (_) {},
      onSampleRate: (_) {},
    );
    final streaming = ValueNotifier<bool>(false);
    final recording = RecordingController(
      dataHub: hub,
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
    addTearDown(() {
      recording.dispose();
      streaming.dispose();
      link.dispose();
      demo.dispose();
      hub.dispose();
    });

    await tester.pumpWidget(
      MultiProvider(
        providers: [
          ChangeNotifierProvider.value(value: link),
          ChangeNotifierProvider.value(value: recording),
        ],
        child: MaterialApp(
          theme: AppTheme.light,
          home: Scaffold(body: DevicesTab(onGoToSettings: () {})),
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
