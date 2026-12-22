import 'dart:typed_data';

import 'package:flutter/semantics.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:dynamite_app/models/app_meta.dart';
import 'package:dynamite_app/models/device_profile.dart';
import 'package:dynamite_app/models/display_unit.dart';
import 'package:dynamite_app/models/stats_table_options.dart';
import 'package:dynamite_app/screens/live_tab.dart';
import 'package:dynamite_app/screens/settings_tab.dart';
import 'package:dynamite_app/services/app_events.dart';
import 'package:dynamite_app/services/app_settings.dart';
import 'package:dynamite_app/services/data_hub.dart';
import 'package:dynamite_app/services/rig_state.dart';
import 'package:dynamite_app/status_colors.dart';
import 'package:dynamite_app/widgets/tare_sheet.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() => SharedPreferences.setMockInitialValues({}));

  group('AppSettings persistence', () {
    test(
      'live preferences survive reconstruction from the same store',
      () async {
        final prefs = await SharedPreferences.getInstance();
        final settings = AppSettings(prefs: prefs);
        expect(settings.displayUnit, DisplayUnit.mVv);
        expect(settings.activeChannels, everyElement(isTrue));

        await settings.setDisplayUnit(DisplayUnit.kgf);
        await settings.setChannelActive(1, false);
        await settings.setWakelockEnabled(true);
        await settings.setShowDebugLiveValues(true);
        await settings.setStatsTableLayout(StatsTableLayout.twoDeckHeader);
        await settings.setChannelHeaderStyle(ChannelHeaderStyle.pills);
        await settings.setClipIndicatorStyle(ClipIndicatorStyle.liveCell);

        final restored = AppSettings(prefs: prefs);
        expect(restored.displayUnit, DisplayUnit.kgf);
        expect(restored.activeChannels, [true, false, true, true]);
        expect(restored.activeChannelIndices, [0, 2, 3]);
        expect(restored.wakelockEnabled, isTrue);
        expect(restored.showDebugLiveValues, isTrue);
        expect(restored.statsTableLayout, StatsTableLayout.twoDeckHeader);
        expect(restored.channelHeaderStyle, ChannelHeaderStyle.pills);
        expect(restored.clipIndicatorStyle, ClipIndicatorStyle.liveCell);
      },
    );

    test(
      'unknown experimental presentation names use the current UI',
      () async {
        SharedPreferences.setMockInitialValues({
          'stats_table_layout': 'removed-layout',
          'channel_header_style': 'removed-header',
          'clip_indicator_style': 'removed-indicator',
        });
        final prefs = await SharedPreferences.getInstance();
        final settings = AppSettings(prefs: prefs);
        expect(settings.statsTableLayout, StatsTableLayout.channelsAsColumns);
        expect(settings.channelHeaderStyle, ChannelHeaderStyle.eyeIcons);
        expect(settings.clipIndicatorStyle, ClipIndicatorStyle.headerIcon);
      },
    );
  });

  group('stats table experiments', () {
    testWidgets('settings controls update all three presentation choices', (
      tester,
    ) async {
      final prefs = await SharedPreferences.getInstance();
      final settings = AppSettings(prefs: prefs);
      await tester.pumpWidget(
        MultiProvider(
          providers: [
            ChangeNotifierProvider<AppSettings>.value(value: settings),
            ChangeNotifierProvider<DataHub>.value(value: DataHub()),
            Provider<AppMeta>.value(
              value: const AppMeta(version: '0.0.0', buildNumber: 'test'),
            ),
          ],
          child: const MaterialApp(home: Scaffold(body: SettingsTab())),
        ),
      );

      Future<void> choose(String key) async {
        final finder = find.byKey(ValueKey(key));
        await tester.ensureVisible(finder);
        await tester.tap(finder);
        await tester.pump();
      }

      await choose('stats-choice-layout-twoDeckHeader');
      await choose('stats-choice-header-pills');
      await choose('stats-choice-clip-liveCell');
      expect(settings.statsTableLayout, StatsTableLayout.twoDeckHeader);
      expect(settings.channelHeaderStyle, ChannelHeaderStyle.pills);
      expect(settings.clipIndicatorStyle, ClipIndicatorStyle.liveCell);

      await choose('stats-choice-layout-channelsAsRows');
      expect(settings.statsTableLayout, StatsTableLayout.channelsAsRows);
    });
  });

  group('live action safety', () {
    Finder byIcon(IconData icon) => find.ancestor(
      of: find.byIcon(icon),
      matching: find.bySubtype<IconButton>(),
    );

    Finder tareButton() => find.ancestor(
      of: find.text('TARE'),
      matching: find.bySubtype<OutlinedButton>(),
    );

    Finder tareOptionsButton() => find.ancestor(
      of: find.byIcon(Icons.tune),
      matching: find.bySubtype<OutlinedButton>(),
    );

    Future<void> pumpButtons(
      WidgetTester tester, {
      bool isRecording = false,
      bool isPaused = false,
      VoidCallback? onToggleRecord,
      VoidCallback? onTogglePause,
      VoidCallback? onTare,
      VoidCallback? onTareSettings,
    }) => tester.pumpWidget(
      ChangeNotifierProvider<DataHub>.value(
        value: DataHub(),
        child: MaterialApp(
          theme: ThemeData(extensions: const [StatusColors.light]),
          home: Scaffold(
            body: ActionButtons(
              isRecording: isRecording,
              isPaused: isPaused,
              onToggleRecord: onToggleRecord ?? () {},
              onTogglePause: onTogglePause ?? () {},
              onTare: onTare ?? () {},
              onTareSettings: onTareSettings ?? () {},
            ),
          ),
        ),
      ),
    );

    testWidgets('recording disables pause and both tare actions', (
      tester,
    ) async {
      var pauseCalls = 0;
      var tareCalls = 0;
      var optionsCalls = 0;
      await pumpButtons(
        tester,
        isRecording: true,
        onTogglePause: () => pauseCalls++,
        onTare: () => tareCalls++,
        onTareSettings: () => optionsCalls++,
      );

      expect(byIcon(Icons.pause), findsOneWidget);
      expect(tester.widget<IconButton>(byIcon(Icons.pause)).onPressed, isNull);
      final tare = tareButton();
      expect(tester.widget<OutlinedButton>(tare).onPressed, isNull);
      final options = tareOptionsButton();
      expect(tester.widget<OutlinedButton>(options).onPressed, isNull);
      await tester.tap(byIcon(Icons.pause));
      await tester.tap(tare);
      await tester.tap(options);
      expect(pauseCalls, 0);
      expect(tareCalls, 0);
      expect(optionsCalls, 0);
    });

    testWidgets('paused disables record and both tare actions', (tester) async {
      var recordCalls = 0;
      var tareCalls = 0;
      var optionsCalls = 0;
      await pumpButtons(
        tester,
        isPaused: true,
        onToggleRecord: () => recordCalls++,
        onTare: () => tareCalls++,
        onTareSettings: () => optionsCalls++,
      );

      expect(
        tester.widget<IconButton>(byIcon(Icons.fiber_manual_record)).onPressed,
        isNull,
      );
      final tare = tareButton();
      expect(tester.widget<OutlinedButton>(tare).onPressed, isNull);
      final options = tareOptionsButton();
      expect(tester.widget<OutlinedButton>(options).onPressed, isNull);
      await tester.tap(byIcon(Icons.fiber_manual_record));
      await tester.tap(tare);
      await tester.tap(options);
      expect(recordCalls, 0);
      expect(tareCalls, 0);
      expect(optionsCalls, 0);
    });

    testWidgets('unblocked mode and tare controls invoke their callbacks', (
      tester,
    ) async {
      var recordCalls = 0;
      var pauseCalls = 0;
      var tareCalls = 0;
      await pumpButtons(
        tester,
        onToggleRecord: () => recordCalls++,
        onTogglePause: () => pauseCalls++,
        onTare: () => tareCalls++,
      );

      await tester.tap(byIcon(Icons.fiber_manual_record));
      await tester.tap(byIcon(Icons.pause));
      await tester.tap(tareButton());
      expect((recordCalls, pauseCalls, tareCalls), (1, 1, 1));
    });

    testWidgets('touch long-press on TARE shows help without taring', (
      tester,
    ) async {
      var tareCalls = 0;
      await pumpButtons(tester, onTare: () => tareCalls++);

      await tester.longPress(tareButton());
      await tester.pump();
      expect(tareCalls, 0);
      expect(find.text('Tare all channels'), findsOneWidget);

      await tester.tap(tareButton());
      expect(tareCalls, 1);
    });

    testWidgets('action button centers are vertically aligned', (tester) async {
      await pumpButtons(tester);

      final monitoringCenter = tester.getCenter(byIcon(Icons.pause)).dy;
      for (final finder in [
        byIcon(Icons.fiber_manual_record),
        tareButton(),
        tareOptionsButton(),
      ]) {
        expect(tester.getCenter(finder).dy, closeTo(monitoringCenter, 0.01));
      }
    });

    testWidgets('tare options is named on its actionable semantics node', (
      tester,
    ) async {
      final semantics = tester.ensureSemantics();
      await pumpButtons(tester);

      final options = find.bySemanticsLabel('Tare options');
      expect(options, findsOneWidget);
      expect(
        tester
            .getSemantics(options)
            .getSemanticsData()
            .hasAction(SemanticsAction.tap),
        isTrue,
      );
      semantics.dispose();
    });
  });

  group('tare sheet', () {
    Finder offsetCell(int channel) => find.byKey(Key('tare-offset-$channel'));

    Future<DataHub> openSheet(WidgetTester tester) async {
      final prefs = await SharedPreferences.getInstance();
      final hub = DataHub();
      final rig = RigState.create(prefs: prefs, events: AppEvents()).state;
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Builder(
              builder: (context) => FilledButton(
                onPressed: () => showTareSheet(
                  context,
                  hub: hub,
                  rig: rig,
                  settings: AppSettings(prefs: prefs),
                  unit: .raw,
                ),
                child: const Text('open'),
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.text('open'));
      await tester.pumpAndSettle();
      return hub;
    }

    void feed(DataHub hub, int value) {
      final frame = Int32List(kAdcChannelCount)
        ..fillRange(0, kAdcChannelCount, value);
      final start = hub.totalSamples;
      for (var i = 0; i < 1000; i++) {
        hub.addSampleFrame(frame);
      }
      hub.commitBatch(start);
    }

    testWidgets('per-channel tare masks its commit and reset clears it', (
      tester,
    ) async {
      final hub = await openSheet(tester);
      await tester.tap(find.byTooltip('Tare this channel').first);
      await tester.pump();
      expect(hub.taring, isTrue);

      // A running sampled tare also blocks manual entry, which its pending
      // average would overwrite.
      await tester.tap(offsetCell(0));
      await tester.pump();
      expect(find.byType(TextField), findsNothing);

      feed(hub, 1000);
      await tester.pump();
      expect(hub.taring, isFalse);
      expect(hub.tare[0], 1000);
      expect(hub.tare.sublist(1), everyElement(isNull));

      await tester.tap(find.byTooltip('Reset this channel').first);
      await tester.pump();
      expect(hub.tare[0], isNull);
    });

    testWidgets(
      'manual offsets replace absolutely; invalid input does nothing',
      (tester) async {
        final hub = await openSheet(tester);

        Future<void> enter(String value) async {
          await tester.enterText(find.byType(TextField), value);
          await tester.testTextInput.receiveAction(TextInputAction.done);
          await tester.pump();
        }

        await tester.tap(offsetCell(1));
        await tester.pump();
        await enter('250');
        expect(hub.tare[1], 250);
        expect(hub.tare[0], isNull);
        expect(find.byType(TextField), findsNothing);

        await tester.tap(offsetCell(1));
        await tester.pump();
        await enter('-75');
        expect(hub.tare[1], -75);

        await tester.tap(offsetCell(1));
        await tester.pump();
        await enter('12,5');
        expect(hub.tare[1], 12.5);

        await tester.tap(offsetCell(1));
        await tester.pump();
        await enter('NaN');
        expect(hub.tare[1], 12.5);
        expect(find.byType(TextField), findsOneWidget);
      },
    );
  });
}
