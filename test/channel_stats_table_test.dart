import 'package:dynamite_app/models/display_unit.dart';
import 'package:dynamite_app/models/stats_table_options.dart';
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
    ChannelStatsRow(label: 'Peak', values: [15, 25, 35, 45]),
  ];

  Widget table({
    required StatsTableLayout layout,
    ChannelHeaderStyle headerStyle = ChannelHeaderStyle.eyeIcons,
    ClipIndicatorStyle clipStyle = ClipIndicatorStyle.headerIcon,
    List<bool>? clipped = const [true, true, false, true],
    List<ChannelStatsRow> statRows = rows,
    DisplayUnit unit = DisplayUnit.raw,
    required ValueChanged<int> onToggle,
    bool scrollable = false,
  }) {
    final child = ChannelStatsTable(
      labels: labels,
      activeChannels: active,
      unassignedChannels: unassigned,
      onToggleChannel: onToggle,
      unit: unit,
      rows: statRows,
      clipped: clipped,
      layout: layout,
      channelHeaderStyle: headerStyle,
      clipIndicatorStyle: clipStyle,
    );
    return MaterialApp(
      home: Scaffold(
        body: scrollable ? SingleChildScrollView(child: child) : child,
      ),
    );
  }

  for (final layout in StatsTableLayout.values) {
    for (final headerStyle in ChannelHeaderStyle.values) {
      testWidgets('$layout / $headerStyle keeps channel behavior', (
        tester,
      ) async {
        await tester.binding.setSurfaceSize(const Size(360, 700));
        addTearDown(() => tester.binding.setSurfaceSize(null));
        final toggles = <int>[];
        await tester.pumpWidget(
          table(
            layout: layout,
            headerStyle: headerStyle,
            onToggle: toggles.add,
            scrollable: true,
          ),
        );

        expect(tester.takeException(), isNull);
        expect(find.text(DisplayUnit.raw.formatValueOnly(10)), findsOneWidget);
        expect(find.text(DisplayUnit.raw.formatValueOnly(35)), findsOneWidget);

        await tester.tap(find.byKey(const ValueKey('channel-stats-header-2')));
        await tester.tap(find.byKey(const ValueKey('channel-live-value-0')));
        expect(toggles, [2, 0]);
      });
    }
  }

  testWidgets('unit caption stays outside the first channel header', (
    tester,
  ) async {
    await tester.binding.setSurfaceSize(const Size(360, 700));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    for (final layout in [
      StatsTableLayout.channelsAsColumns,
      StatsTableLayout.twoDeckHeader,
    ]) {
      await tester.pumpWidget(
        table(layout: layout, unit: DisplayUnit.mVv, onToggle: (_) {}),
      );
      final unitRect = tester.getRect(
        find.byKey(const ValueKey('channel-stats-unit')),
      );
      final headerRect = tester.getRect(
        find.byKey(const ValueKey('channel-stats-header-0')),
      );
      expect(unitRect.right, lessThanOrEqualTo(headerRect.left));
    }
  });

  testWidgets('header rail mode ignores hidden channels', (tester) async {
    await tester.pumpWidget(
      table(layout: StatsTableLayout.channelsAsColumns, onToggle: (_) {}),
    );
    for (final channel in [0, 3]) {
      expect(
        find.byKey(ValueKey('channel-header-clip-$channel')),
        findsOneWidget,
      );
    }
    expect(find.byKey(const ValueKey('channel-header-clip-1')), findsNothing);
  });

  testWidgets('Live rail mode covers hidden and unconfigured raw channels', (
    tester,
  ) async {
    await tester.pumpWidget(
      table(
        layout: StatsTableLayout.channelsAsColumns,
        clipStyle: ClipIndicatorStyle.liveCell,
        onToggle: (_) {},
      ),
    );

    // CH 1 is hidden and CH 3 has no force conversion, but both still have a
    // raw ADC input whose rail condition must remain visible.
    for (final channel in [0, 1, 3]) {
      expect(
        find.byKey(ValueKey('channel-live-clip-$channel')),
        findsOneWidget,
      );
    }
    expect(find.byKey(const ValueKey('channel-live-clip-2')), findsNothing);
    for (var channel = 0; channel < labels.length; channel++) {
      expect(
        find.byKey(ValueKey('channel-header-clip-$channel')),
        findsNothing,
      );
    }
  });

  testWidgets('transposed Live rail mode follows clipping, not visibility', (
    tester,
  ) async {
    await tester.pumpWidget(
      table(
        layout: StatsTableLayout.channelsAsRows,
        clipStyle: ClipIndicatorStyle.liveCell,
        onToggle: (_) {},
      ),
    );
    for (final channel in [0, 1, 3]) {
      expect(
        find.byKey(ValueKey('channel-live-clip-$channel')),
        findsOneWidget,
      );
    }
    expect(find.byKey(const ValueKey('channel-live-clip-2')), findsNothing);
  });

  testWidgets('recorded stats have no invented rail warnings', (tester) async {
    for (final layout in StatsTableLayout.values) {
      await tester.pumpWidget(
        table(
          layout: layout,
          clipStyle: ClipIndicatorStyle.liveCell,
          clipped: null,
          onToggle: (_) {},
        ),
      );
      expect(find.byKey(const ValueKey('channel-live-clip-0')), findsNothing);
      expect(find.byType(AnimatedContainer), findsNothing);
    }
  });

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
            statRows: const [
              ChannelStatsRow(
                label: 'Live',
                values: [-8388608, -2000, 0, 4000],
                emphasized: true,
              ),
              ChannelStatsRow(
                label: 'Peak',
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
