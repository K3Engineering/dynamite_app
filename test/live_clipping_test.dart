import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:dynamite_app/models/board_calibration.dart';
import 'package:dynamite_app/models/device_profile.dart';
import 'package:dynamite_app/models/feed_health.dart';
import 'package:dynamite_app/screens/live_tab.dart';
import 'package:dynamite_app/services/app_events.dart';
import 'package:dynamite_app/services/app_settings.dart';
import 'package:dynamite_app/services/data_hub.dart';
import 'package:dynamite_app/services/rig_state.dart';
import 'package:dynamite_app/widgets/graph_components.dart';

void main() {
  testWidgets('a rail hit before the 5 Hz refresh still shows the warning', (
    tester,
  ) async {
    SharedPreferences.setMockInitialValues({});
    final prefs = await SharedPreferences.getInstance();
    final hub = DataHub();
    final frame = Int32List(kAdcChannelCount);
    // One rail sample, followed by ordinary samples. The instantaneous sample
    // is no longer clipped by the time the readout is built.
    frame[0] = adcMaxValue;
    hub.addSampleFrame(frame);
    frame[0] = 0;
    for (var i = 0; i < 100; i++) {
      hub.addSampleFrame(frame);
    }
    hub.commitBatch(0);
    expect(hub.currentRawFor(0), 0);

    await tester.pumpWidget(
      MaterialApp(
        home: LiveStats(
          settings: AppSettings(prefs: prefs),
          rig: RigState(
            backend: () => null,
            connectedDeviceName: () => 'Bench',
            prefs: prefs,
            events: AppEvents(),
          ),
          hub: hub,
          ctrl: GraphController(),
          unit: .raw,
          healthListenable: ValueNotifier<FeedHealth?>(null),
        ),
      ),
    );
    expect(find.byIcon(Icons.warning_rounded), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
    await tester.pump();
  });
}
