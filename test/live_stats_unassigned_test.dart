import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:dynamite_app/models/device_flash.dart';
import 'package:dynamite_app/models/device_profile.dart';
import 'package:dynamite_app/models/feed_health.dart';
import 'package:dynamite_app/screens/live_tab.dart';
import 'package:dynamite_app/services/app_events.dart';
import 'package:dynamite_app/services/app_settings.dart';
import 'package:dynamite_app/services/data_hub.dart';
import 'package:dynamite_app/services/demo_calibration.dart';
import 'package:dynamite_app/services/rig_state.dart';
import 'package:dynamite_app/widgets/graph_components.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('demo force stats replace the unassigned CH 3 values', (
    tester,
  ) async {
    SharedPreferences.setMockInitialValues({});
    final prefs = await SharedPreferences.getInstance();
    final settings = AppSettings(prefs: prefs);
    final rig = RigState(
      backend: () => null,
      connectedDeviceName: () => 'Demo Device',
      prefs: prefs,
      events: AppEvents(),
    );
    final hub = DataHub();
    final flash = DeviceFlash.fromKvs(
      demoKvs,
      pgaGains: List.filled(kAdcChannelCount, 1),
    );
    rig.onFlashRead('demo_device', 'Demo Device', flash);
    hub.updateLoadCells(rig.channelCells);
    hub.updateBoardCalibration(rig.boardCalibration);

    expect(hub.calibrationFor(3).loadCell, isNull);
    // No cell only blocks force conversion. The demo's quiet CH 3 remains a
    // valid electrical input in its default mV/V view.
    expect(hub.currentValue(3, .mVv), isNotNull);
    expect(hub.currentValue(3, .kgf), isNull);

    final ctrl = GraphController();
    addTearDown(ctrl.dispose);
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: LiveStats(
            settings: settings,
            rig: rig,
            hub: hub,
            ctrl: ctrl,
            unit: .kgf,
            healthListenable: ValueNotifier<FeedHealth?>(null),
          ),
        ),
      ),
    );

    expect(find.text('CH 3'), findsOneWidget);
    expect(find.text('No cell'), findsOneWidget);
    expect(find.text('Settings ›'), findsOneWidget);
    expect(find.text('Load cells'), findsOneWidget);
  });
}
