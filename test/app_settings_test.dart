import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:dynamite_app/services/app_settings.dart';
import 'package:dynamite_app/models/display_unit.dart';

/// Tests for [AppSettings] persistence (SharedPreferences backed by the
/// in-memory mock). The constructor loads synchronously from the injected
/// prefs instance, so no settle is needed.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  Future<AppSettings> newSettings() async =>
      AppSettings(prefs: await SharedPreferences.getInstance());

  setUp(() => SharedPreferences.setMockInitialValues({}));

  test(
    'defaults: mV/V unit, all channels active, standard live readout',
    () async {
      final s = await newSettings();
      expect(s.displayUnit, DisplayUnit.mVv);
      expect(s.activeChannels, everyElement(isTrue));
      expect(s.liveReadoutLayout, LiveReadoutLayout.columns);
      expect(s.liveConfidenceDimming, isFalse);
      expect(s.livePeakToPeak, isFalse);
    },
  );

  test('display unit persists across instances', () async {
    final s = await newSettings();
    await s.setDisplayUnit(DisplayUnit.kgf);

    final s2 = await newSettings();
    expect(s2.displayUnit, DisplayUnit.kgf);
  });

  test('every live readout layout persists by its readable name', () async {
    final s = await newSettings();

    for (final layout in LiveReadoutLayout.values) {
      await s.setLiveReadoutLayout(layout);

      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getString('live_readout_layout'), layout.name);
      expect((await newSettings()).liveReadoutLayout, layout);
    }
  });

  test('unknown live readout layout falls back to columns', () async {
    SharedPreferences.setMockInitialValues({
      'live_readout_layout': 'not_a_layout',
    });

    expect((await newSettings()).liveReadoutLayout, LiveReadoutLayout.columns);
  });

  test('live confidence dimming and peak-to-peak persist', () async {
    final s = await newSettings();
    await s.setLiveConfidenceDimming(true);
    await s.setLivePeakToPeak(true);

    final s2 = await newSettings();
    expect(s2.liveConfidenceDimming, isTrue);
    expect(s2.livePeakToPeak, isTrue);
  });
}
