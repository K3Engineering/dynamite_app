import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:dynamite_app/app_theme.dart';
import 'package:dynamite_app/models/channel_limits.dart';
import 'package:dynamite_app/models/device_profile.dart';
import 'package:dynamite_app/models/display_unit.dart';
import 'package:dynamite_app/models/load_cell.dart';
import 'package:dynamite_app/models/stats_table_options.dart';
import 'package:dynamite_app/screens/live_tab.dart';
import 'package:dynamite_app/services/app_events.dart';
import 'package:dynamite_app/services/app_settings.dart';
import 'package:dynamite_app/services/data_hub.dart';
import 'package:dynamite_app/services/rig_state.dart';
import 'package:dynamite_app/status_colors.dart';
import 'package:dynamite_app/widgets/channel_stats_table.dart';
import 'package:dynamite_app/widgets/graph/graph_controller.dart';
import 'package:dynamite_app/widgets/wide_layout.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() => SharedPreferences.setMockInitialValues({}));

  Future<({DataHub hub, GraphController ctrl, Future<void> Function() unmount})>
  pumpStats(
    WidgetTester tester, {
    required Duration Function() now,
    DataHub? existingHub,
    bool showDerivative = false,
  }) async {
    final prefs = await SharedPreferences.getInstance();
    final hub = existingHub ?? DataHub(now: now);
    final ctrl = GraphController(minLiveSpan: 200);
    final stats = LiveStats(
      settings: AppSettings(prefs: prefs),
      rig: RigState.create(prefs: prefs, events: AppEvents()).state,
      hub: hub,
      ctrl: ctrl,
      unit: DisplayUnit.raw,
      showDerivative: showDerivative,
    );
    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.light,
        home: Scaffold(body: stats),
      ),
    );
    addTearDown(ctrl.dispose);
    return (
      hub: hub,
      ctrl: ctrl,
      unmount: () => tester.pumpWidget(const SizedBox.shrink()),
    );
  }

  void feed(DataHub hub, int value, int count) {
    final start = hub.totalSamples;
    final frame = Int32List(kAdcChannelCount)
      ..fillRange(0, kAdcChannelCount, value);
    for (int i = 0; i < count; i++) {
      hub.addSampleFrame(frame);
    }
    hub.commitBatch(start);
  }

  Text liveText(WidgetTester tester, String value) =>
      tester.widget<Text>(find.text(value).first);

  Color? liveColor(WidgetTester tester, String value) =>
      liveText(tester, value).style?.color;

  BoxDecoration decorationOf(WidgetTester tester, String value) =>
      tester
              .widget<DecoratedBox>(
                find
                    .ancestor(
                      of: find.text(value).first,
                      matching: find.byType(DecoratedBox),
                    )
                    .first,
              )
              .decoration
          as BoxDecoration;

  testWidgets('stats content stays full-width until the centered width cap', (
    tester,
  ) async {
    await tester.binding.setSurfaceSize(const Size(1000, 700));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final fixture = await pumpStats(tester, now: () => Duration.zero);
    final content = find.descendant(
      of: find.byType(LiveStats),
      matching: find.byType(IntrinsicHeight),
    );

    expect(tester.getSize(content).width, kContentMaxWidth);
    expect(tester.getRect(content).center.dx, 500);

    await tester.binding.setSurfaceSize(const Size(360, 700));
    await tester.pump();
    expect(tester.getSize(content).width, 360);

    await fixture.unmount();
  });

  testWidgets('Live is the 200 ms mean while Max stays a window statistic', (
    tester,
  ) async {
    const elapsed = Duration.zero;
    final fixture = await pumpStats(tester, now: () => elapsed);
    final hub = fixture.hub;

    feed(hub, 0, 100);
    await tester.pump();
    expect(find.text('+50'), findsNothing);

    feed(hub, 100, 100);
    await tester.pump();
    expect(liveText(tester, '+50'), isNotNull);
    expect(find.text('+100'), findsNWidgets(4));

    // The partial next block must not replace the last valid mean.
    feed(hub, 900, 100);
    await tester.pump();
    expect(liveText(tester, '+50'), isNotNull);
    expect(find.text('+900'), findsNothing);

    await fixture.unmount();
  });

  testWidgets('short gap recovery never dims, and Max remains live history', (
    tester,
  ) async {
    var elapsed = Duration.zero;
    final fixture = await pumpStats(tester, now: () => elapsed);
    final hub = fixture.hub;

    feed(hub, 100, 200);
    await tester.pump();
    final normalColor = liveColor(tester, '+100');
    elapsed = const Duration(milliseconds: 200);
    hub.addDroppedFrames(100);
    feed(
      hub,
      200,
      100,
    ); // Invalid second block: samples 200..399 contain a gap.
    await tester.pump();

    expect(liveText(tester, '+100'), isNotNull);
    expect(liveColor(tester, '+100'), normalColor);
    expect(find.text('+200'), findsNWidgets(4));

    elapsed = const Duration(milliseconds: 400);
    feed(hub, 300, 200); // A clean next block arrives before the deadline.
    await tester.pump();
    expect(liveText(tester, '+300'), isNotNull);
    expect(liveColor(tester, '+300'), normalColor);

    await fixture.unmount();
  });

  testWidgets('invalid blocks do not renew freshness; old numbers dim once', (
    tester,
  ) async {
    var elapsed = Duration.zero;
    final fixture = await pumpStats(tester, now: () => elapsed);
    final hub = fixture.hub;

    feed(hub, 100, 200);
    await tester.pump();
    final normalColor = liveColor(tester, '+100');
    for (final t in [200, 400]) {
      elapsed = Duration(milliseconds: t);
      hub.addDroppedFrames(100);
      feed(hub, 200, 100);
      await tester.pump();
    }
    expect(liveText(tester, '+100'), isNotNull);

    elapsed = const Duration(milliseconds: 649);
    await tester.pump(const Duration(milliseconds: 249));
    expect(liveColor(tester, '+100'), normalColor);

    elapsed = const Duration(milliseconds: 650);
    await tester.pump(const Duration(milliseconds: 1));
    final staleColor = Theme.of(tester.element(find.text('+100').first))
        .colorScheme
        .outline;
    expect(liveColor(tester, '+100'), staleColor);
    // A later timeout does not blank the held number.
    await tester.pump(const Duration(seconds: 2));
    expect(liveText(tester, '+100'), isNotNull);

    await fixture.unmount();
  });

  testWidgets('configuration does not renew freshness', (tester) async {
    var elapsed = Duration.zero;
    final fixture = await pumpStats(tester, now: () => elapsed);
    final hub = fixture.hub;
    feed(hub, 100, 200);
    await tester.pump();
    final normalColor = liveColor(tester, '+100');

    elapsed = const Duration(milliseconds: 600);
    hub.setTareOffset(0, 25); // New display mapping, same block and timestamp.
    await tester.pump();
    expect(liveText(tester, '+75'), isNotNull);
    elapsed = const Duration(milliseconds: 650);
    await tester.pump(const Duration(milliseconds: 50));
    expect(liveColor(tester, '+75'), isNot(normalColor));

    await fixture.unmount();
  });

  testWidgets('resume stays stale until a new valid block arrives', (
    tester,
  ) async {
    var elapsed = Duration.zero;
    final fixture = await pumpStats(tester, now: () => elapsed);
    final hub = fixture.hub;
    feed(hub, 100, 200);
    await tester.pump();
    final normalColor = liveColor(tester, '+100');

    elapsed = const Duration(milliseconds: 100);
    hub.pause();
    await tester.pump();
    expect(liveColor(tester, '+100'), isNot(normalColor));

    elapsed = const Duration(milliseconds: 600);
    hub.resume();
    await tester.pump();
    expect(liveColor(tester, '+100'), isNot(normalColor));

    // The pre-pause mean's original deadline must not briefly revive it.
    elapsed = const Duration(milliseconds: 650);
    await tester.pump(const Duration(milliseconds: 50));
    expect(liveColor(tester, '+100'), isNot(normalColor));

    elapsed = const Duration(milliseconds: 700);
    feed(hub, 200, 199); // Finish the block containing the pause marker.
    await tester.pump();
    expect(liveColor(tester, '+100'), isNot(normalColor));

    feed(hub, 200, 200); // The first clean resumed block renews Live.
    await tester.pump();
    expect(liveColor(tester, '+200'), normalColor);

    await fixture.unmount();
  });

  testWidgets('pause holds dF/dt while dimming it', (tester) async {
    const elapsed = Duration.zero;
    final fixture = await pumpStats(
      tester,
      now: () => elapsed,
      showDerivative: true,
    );
    final hub = fixture.hub;
    feed(hub, 0, 199);
    hub.addSampleFrame(
      Int32List(kAdcChannelCount)..fillRange(0, kAdcChannelCount, 1000),
    );
    hub.commitBatch(199);
    await tester.pump();
    final normalColor = liveColor(tester, '+100');

    hub.pause();
    await tester.pump();

    expect(liveText(tester, '+100'), isNotNull);
    expect(liveColor(tester, '+100'), isNot(normalColor));
    await fixture.unmount();
  });

  testWidgets('a stream without a valid block dims other stats immediately', (
    tester,
  ) async {
    const elapsed = Duration.zero;
    final hub = DataHub(now: () => elapsed);
    hub.addSampleFrame(Int32List(kAdcChannelCount));
    hub.addSampleFrame(
      Int32List(kAdcChannelCount)..fillRange(0, kAdcChannelCount, 1000),
    );
    hub.commitBatch(0);
    final fixture = await pumpStats(
      tester,
      now: () => elapsed,
      existingHub: hub,
      showDerivative: true,
    );

    final staleColor = Theme.of(tester.element(find.text('—').first))
        .colorScheme
        .outline;
    expect(liveColor(tester, '—'), staleColor);
    await fixture.unmount();
  });

  testWidgets('mounting an old hub snapshot preserves its staleness', (
    tester,
  ) async {
    var elapsed = Duration.zero;
    final hub = DataHub(now: () => elapsed);
    feed(hub, 100, 200);
    elapsed = const Duration(milliseconds: 650);
    final fixture = await pumpStats(
      tester,
      now: () => elapsed,
      existingHub: hub,
    );

    final staleColor = Theme.of(tester.element(find.text('+100').first))
        .colorScheme
        .outline;
    expect(liveColor(tester, '+100'), staleColor);
    await fixture.unmount();
  });

  testWidgets('per-value limits color cells without moving the header', (
    tester,
  ) async {
    await tester.binding.setSurfaceSize(const Size(320, 640));
    addTearDown(() => tester.binding.setSurfaceSize(null));

    Widget table(List<LimitStatus> status, ThemeData theme) => MaterialApp(
      theme: theme,
      home: Scaffold(
        body: ChannelStatsTable(
          labels: [for (int i = 0; i < 4; i++) rigSlotTitle(i)],
          activeChannels: const [true, true, false, true],
          unassignedChannels: const [false, false, false, true],
          onToggleChannel: (_) {},
          unit: DisplayUnit.raw,
          rows: [
            ChannelStatsRow(
              label: 'Live',
              values: const [0, 1, 2, null],
              emphasized: true,
              limits: status,
            ),
          ],
          unassignedLimits: status,
          layout: StatsTableLayout.channelsAsColumns,
          surfaceStyle: StatsSurfaceStyle.neutral,
        ),
      ),
    );

    await tester.pumpWidget(
      table(List.filled(4, LimitStatus.ok), AppTheme.light),
    );
    final label = find.text('CH 0');
    final labelRect = tester.getRect(label);
    expect(find.byIcon(Icons.warning_rounded), findsNothing);

    const limitedStatus = [
      LimitStatus.clipped,
      LimitStatus.overFullScale,
      LimitStatus.clipped,
      LimitStatus.clipped,
    ];
    await tester.pumpWidget(table(limitedStatus, AppTheme.light));
    expect(tester.getRect(label), labelRect);
    expect(find.byIcon(Icons.warning_rounded), findsNothing);

    final scheme = AppTheme.light.colorScheme;
    BoxDecoration decorationOf(String text) =>
        tester
                .widget<DecoratedBox>(
                  find
                      .ancestor(
                        of: find.text(text),
                        matching: find.byType(DecoratedBox),
                      )
                      .first,
                )
                .decoration
            as BoxDecoration;
    final lightStatus = AppTheme.light.extension<StatusColors>()!;
    expect(decorationOf('+0').color, scheme.error);
    expect(decorationOf('+1').color, lightStatus.overFullScaleContainer);
    expect(liveColor(tester, '+1'), lightStatus.onOverFullScaleContainer);
    expect(decorationOf('--').color, isNull);

    expect(
      find.byTooltip('CH 0 hit the ADC rail. This reading is clipped.'),
      findsOneWidget,
    );
    expect(
      find.byTooltip('CH 1 exceeded the cell\'s rated capacity (FS).'),
      findsOneWidget,
    );
    expect(
      find.byTooltip('CH 2 hit the ADC rail. This reading is clipped.'),
      findsNothing,
      reason: 'A hidden open Pro channel must not light its -- cell',
    );
    expect(
      find.byTooltip('CH 3 hit the ADC rail. This reading is clipped.'),
      findsOneWidget,
      reason: 'An active channel stays visible even without load-cell specs',
    );

    await tester.pumpWidget(table(limitedStatus, AppTheme.dark));
    await tester.pumpAndSettle();
    final darkStatus = AppTheme.dark.extension<StatusColors>()!;
    expect(decorationOf('+1').color, darkStatus.overFullScaleContainer);
    expect(liveColor(tester, '+1'), darkStatus.onOverFullScaleContainer);
  });

  testWidgets('one rail sample colors its whole Live block and retained Max', (
    tester,
  ) async {
    const elapsed = Duration.zero;
    final fixture = await pumpStats(
      tester,
      now: () => elapsed,
      showDerivative: true,
    );
    final hub = fixture.hub;
    final scheme = AppTheme.light.colorScheme;
    final liveMean = DisplayUnit.raw.formatValueOnly(
      ChannelLimits.clipRawPos / 200,
    );
    final maxText = DisplayUnit.raw.formatValueOnly(
      ChannelLimits.clipRawPos.toDouble(),
    );

    feed(hub, ChannelLimits.clipRawPos, 1);
    feed(hub, 0, 199);
    await tester.pump();
    expect(decorationOf(tester, liveMean).color, scheme.error);
    expect(decorationOf(tester, maxText).color, scheme.error);
    expect(find.byIcon(Icons.warning_rounded), findsNothing);

    // Pause-triggered redraws cannot erase the warning on the held data.
    hub.pause();
    await tester.pump();
    expect(decorationOf(tester, liveMean).color, scheme.error);
    await tester.pump(const Duration(seconds: 1));
    expect(decorationOf(tester, liveMean).color, scheme.error);
    hub.resume();

    // The pause's one-sample marker invalidates one block; feed it to
    // completion plus the first clean resumed one.
    feed(hub, 0, 400);
    await tester.pump();
    final newest = hub.maxReading(
      0,
      DisplayUnit.raw,
      start: 0,
      end: hub.totalSamples,
    );
    // This fixture starts with a 200-sample live viewport, which by now has
    // panned past the spike. Widen to follow everything for the Max check.
    fixture.ctrl.goLive(
      span: hub.totalSamples,
      bounds: (
        totalSamples: hub.totalSamples,
        oldestSample: hub.oldestSample,
        generation: hub.dataGeneration,
      ),
    );
    await tester.pump();
    expect(find.text(liveMean), findsNothing);
    expect(decorationOf(tester, '+0').color, isNull);
    expect(
      decorationOf(tester, maxText).color,
      scheme.error,
      reason: 'Live clears with its new block; Max retains its clipped peak',
    );
    expect(newest!.status, LimitStatus.clipped);

    await fixture.unmount();
  });

  testWidgets('a new stream drops the prior mean and cancels its deadline', (
    tester,
  ) async {
    const elapsed = Duration.zero;
    final fixture = await pumpStats(tester, now: () => elapsed);
    final hub = fixture.hub;
    feed(hub, 100, 200);
    await tester.pump();
    hub.clear();
    await tester.pump();

    expect(find.text('+100'), findsNothing);
    expect(find.text('—'), findsNWidgets(8));
    await tester.pump(const Duration(seconds: 1));

    await fixture.unmount();
  });
}
