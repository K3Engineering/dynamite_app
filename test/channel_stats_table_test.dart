import 'package:dynamite_app/models/channel_limits.dart';
import 'package:dynamite_app/models/display_unit.dart';
import 'package:dynamite_app/models/stats_table_options.dart';
import 'package:dynamite_app/status_colors.dart';
import 'package:dynamite_app/widgets/channel_stats_table.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  const labels = ['Top Anchor', 'Main Line', 'Auxiliary', 'Unassigned'];
  const active = [true, false, true, true];
  const unassigned = [false, false, false, true];
  const rows = [
    ChannelStatsRow(
      label: 'Live',
      values: [10, 20, null, 40],
      emphasized: true,
    ),
    ChannelStatsRow(label: 'Max', values: [15, 25, 35, 45]),
  ];

  Widget table({
    required StatsTableLayout layout,
    StatsSurfaceStyle surfaceStyle = StatsSurfaceStyle.neutral,
    List<bool> unassignedChannels = unassigned,
    List<LimitStatus>? unassignedLimits,
    List<ChannelStatsRow> statRows = rows,
    DisplayUnit unit = DisplayUnit.raw,
    required ValueChanged<int> onToggle,
    bool scrollable = false,
  }) {
    final child = ChannelStatsTable(
      labels: labels,
      activeChannels: active,
      unassignedChannels: unassignedChannels,
      onToggleChannel: onToggle,
      unit: unit,
      rows: statRows,
      unassignedLimits: unassignedLimits,
      layout: layout,
      surfaceStyle: surfaceStyle,
    );
    return MaterialApp(
      theme: ThemeData(extensions: const [StatusColors.light]),
      home: Scaffold(
        body: scrollable ? SingleChildScrollView(child: child) : child,
      ),
    );
  }

  BoxDecoration panelDecoration(WidgetTester tester, int channel) {
    final widget = tester.widget(
      find.byKey(ValueKey('channel-stats-panel-$channel')),
    );
    final decoration = switch (widget) {
      DecoratedBox(:final decoration) => decoration,
      Container(:final decoration) => decoration,
      _ => throw StateError('unexpected panel widget'),
    };
    return decoration! as BoxDecoration;
  }

  BoxDecoration liveDecoration(WidgetTester tester, int channel) {
    final cell = find.byKey(ValueKey('channel-live-value-$channel'));
    return tester
            .widget<DecoratedBox>(
              find.descendant(of: cell, matching: find.byType(DecoratedBox)),
            )
            .decoration
        as BoxDecoration;
  }

  for (final layout in StatsTableLayout.values) {
    testWidgets('$layout keeps channel behavior', (tester) async {
      await tester.binding.setSurfaceSize(const Size(360, 700));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final toggles = <int>[];
      await tester.pumpWidget(
        table(layout: layout, onToggle: toggles.add, scrollable: true),
      );

      expect(tester.takeException(), isNull);
      expect(find.text(DisplayUnit.raw.formatValueOnly(10)), findsOneWidget);
      expect(find.text(DisplayUnit.raw.formatValueOnly(35)), findsOneWidget);

      await tester.tap(find.byKey(const ValueKey('channel-stats-header-2')));
      await tester.tap(find.byKey(const ValueKey('channel-live-value-0')));
      expect(toggles, [2, 0]);
    });
  }

  testWidgets('rows layout caps at 800 and centers on wide viewports', (
    tester,
  ) async {
    await tester.binding.setSurfaceSize(const Size(1000, 700));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(
      table(layout: StatsTableLayout.channelsAsRows, onToggle: (_) {}),
    );
    final rect = tester.getRect(
      find.byKey(const ValueKey('channel-stats-table-content')),
    );
    expect(rect.width, 800);
    expect(rect.center.dx, 500);
  });

  testWidgets('unassigned columns are tinted with the channel', (tester) async {
    await tester.pumpWidget(
      table(
        layout: StatsTableLayout.channelsAsColumns,
        surfaceStyle: StatsSurfaceStyle.tinted,
        onToggle: (_) {},
      ),
    );
    final scheme = Theme.of(tester.element(find.byType(ChannelStatsTable)))
        .colorScheme;
    final panel = panelDecoration(tester, 3);
    expect(panel.color, isNot(scheme.surface));
  });

  testWidgets('column content ignores surface modes', (tester) async {
    await tester.binding.setSurfaceSize(const Size(360, 700));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    ({Rect header, Rect label, Rect value})? expected;
    for (final surfaceStyle in StatsSurfaceStyle.values) {
      await tester.pumpWidget(
        table(
          layout: StatsTableLayout.channelsAsColumns,
          surfaceStyle: surfaceStyle,
          onToggle: (_) {},
        ),
      );
      final current = (
        header: tester.getRect(
          find.byKey(const ValueKey('channel-stats-header-0')),
        ),
        label: tester.getRect(find.text('Top Anchor')),
        value: tester.getRect(
          find.byKey(const ValueKey('channel-live-value-0')),
        ),
      );
      if (expected != null) expect(current, expected);
      expected = current;
    }
  });

  testWidgets('unassigned panel preserves height and centers its message', (
    tester,
  ) async {
    await tester.pumpWidget(
      table(
        layout: StatsTableLayout.channelsAsColumns,
        unassignedChannels: const [false, false, false, false],
        onToggle: (_) {},
      ),
    );
    final configuredHeight = tester
        .getSize(find.byType(ChannelStatsTable))
        .height;

    await tester.pumpWidget(
      table(layout: StatsTableLayout.channelsAsColumns, onToggle: (_) {}),
    );
    expect(
      tester.getSize(find.byType(ChannelStatsTable)).height,
      configuredHeight,
    );

    final panelRect = tester.getRect(
      find.byKey(const ValueKey('channel-stats-panel-3')),
    );
    final headerRect = tester.getRect(
      find.byKey(const ValueKey('channel-stats-header-3')),
    );
    final messageRect = tester.getRect(find.text('No cell\nspecs'));
    expect(
      messageRect.center.dy,
      closeTo((headerRect.bottom + panelRect.bottom) / 2, 0.01),
    );
  });

  testWidgets('every layout applies per-cell limits', (tester) async {
    for (final layout in StatsTableLayout.values) {
      await tester.pumpWidget(
        table(
          layout: layout,
          onToggle: (_) {},
          statRows: const [
            ChannelStatsRow(
              label: 'Live',
              values: [10, 20, 30, 40],
              emphasized: true,
              limits: [
                LimitStatus.clipped,
                LimitStatus.clipped,
                LimitStatus.overFullScale,
                LimitStatus.ok,
              ],
            ),
            ChannelStatsRow(label: 'Max', values: [15, 25, 35, 45]),
          ],
        ),
      );
      final theme = Theme.of(tester.element(find.byType(ChannelStatsTable)));
      final statusColors = theme.extension<StatusColors>()!;
      expect(liveDecoration(tester, 0).color, theme.colorScheme.error);
      expect(liveDecoration(tester, 1).color, isNull);
      expect(
        liveDecoration(tester, 2).color,
        statusColors.overFullScaleContainer,
      );

      await tester.pumpWidget(
        table(
          layout: layout,
          onToggle: (_) {},
          statRows: const [
            ChannelStatsRow(
              label: 'Live',
              values: [10, 20, 30, 40],
              emphasized: true,
            ),
            ChannelStatsRow(
              label: 'Max',
              values: [15, 25, 35, 45],
              limits: [
                LimitStatus.clipped,
                LimitStatus.ok,
                LimitStatus.ok,
                LimitStatus.ok,
              ],
            ),
          ],
        ),
      );
      expect(liveDecoration(tester, 0).color, isNull);
    }
  });

  testWidgets('every layout highlights only active unassigned rail channels', (
    tester,
  ) async {
    for (final layout in StatsTableLayout.values) {
      await tester.pumpWidget(
        table(
          layout: layout,
          unassignedChannels: const [false, true, false, true],
          unassignedLimits: const [
            LimitStatus.clipped,
            LimitStatus.clipped,
            LimitStatus.ok,
            LimitStatus.clipped,
          ],
          onToggle: (_) {},
        ),
      );
      expect(
        find.byKey(const ValueKey('channel-unassigned-clip-3')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('channel-unassigned-clip-1')),
        findsNothing,
      );

      await tester.pumpWidget(
        table(
          layout: layout,
          unassignedChannels: const [false, true, false, true],
          onToggle: (_) {},
        ),
      );
      expect(
        find.byKey(const ValueKey('channel-unassigned-clip-3')),
        findsNothing,
      );
    }
  });

  testWidgets(
    'all surface appearances paint in every layout and retain channel hit targets',
    (tester) async {
      for (final layout in StatsTableLayout.values) {
        for (final surfaceStyle in StatsSurfaceStyle.values) {
          final toggles = <int>[];
          await tester.pumpWidget(
            table(
              layout: layout,
              surfaceStyle: surfaceStyle,
              onToggle: toggles.add,
              scrollable: true,
            ),
          );
          expect(tester.takeException(), isNull);
          await tester.tap(
            find.byKey(const ValueKey('channel-stats-header-0')),
          );
          expect(toggles, [0]);
        }
      }
    },
  );

  testWidgets('narrow scaled text with four stats does not throw', (
    tester,
  ) async {
    await tester.binding.setSurfaceSize(const Size(320, 700));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    for (final layout in StatsTableLayout.values) {
      await tester.pumpWidget(
        MediaQuery(
          data: const MediaQueryData(textScaler: TextScaler.linear(1.3)),
          child: table(
            layout: layout,
            onToggle: (_) {},
            scrollable: true,
            statRows: const [
              ChannelStatsRow(
                label: 'Live',
                values: [-8388608, -2000, 0, 4000],
                emphasized: true,
              ),
              ChannelStatsRow(
                label: 'Max',
                values: [8388607, 2500, 3500, 4500],
              ),
              ChannelStatsRow(label: 'AC RMS (4 s)', values: [1, 2, 3, 4]),
              ChannelStatsRow(label: 'dF/dt', values: [5, 6, 7, 8]),
            ],
          ),
        ),
      );
      expect(tester.takeException(), isNull);
    }
  });
}
