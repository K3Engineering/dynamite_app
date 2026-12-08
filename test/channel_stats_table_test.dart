import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'package:dynamite_app/widgets/channel_stats_table.dart';

void main() {
  testWidgets('the whole channel header toggles visibility', (tester) async {
    var active = true;
    var toggleCount = 0;

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: StatefulBuilder(
            builder: (context, setState) => ChannelStatsTable(
              labels: const ['Load'],
              activeChannels: [active],
              unassignedChannels: const [false],
              clipped: const [true],
              onToggleChannel: (_) => setState(() {
                active = !active;
                toggleCount++;
              }),
              unit: .raw,
              rows: const [
                ChannelStatsRow(label: 'Live', values: [1]),
              ],
            ),
          ),
        ),
      ),
    );

    final header = find.byKey(const ValueKey('channel-stats-header-0'));
    expect(find.byIcon(Icons.visibility_outlined), findsOneWidget);
    expect(find.byIcon(Icons.visibility_off_outlined), findsNothing);
    expect(find.byTooltip('Hide CH 0'), findsOneWidget);

    // The top-left corner is padding, not any of the header's visual widgets.
    await tester.tapAt(tester.getTopLeft(header) + const Offset(2, 2));
    await tester.pump();
    expect(toggleCount, 1);
    expect(find.byIcon(Icons.visibility_off_outlined), findsOneWidget);
    expect(find.byIcon(Icons.visibility_outlined), findsNothing);
    expect(find.byTooltip('Show CH 0'), findsOneWidget);

    // The visibility icon is an affordance inside the same toggle target.
    await tester.tap(find.byIcon(Icons.visibility_off_outlined));
    await tester.pump();
    expect(toggleCount, 2);

    // So is the clipping warning: a normal tap toggles rather than opening its
    // tooltip; hover/long-press still shows the warning explanation.
    await tester.tap(find.byIcon(Icons.warning_rounded));
    await tester.pump();
    expect(toggleCount, 3);

    // The underline and its bottom padding belong to the same rectangle.
    await tester.tapAt(tester.getBottomRight(header) - const Offset(2, 2));
    await tester.pump();
    expect(toggleCount, 4);
    expect(find.byIcon(Icons.visibility_outlined), findsOneWidget);

    // A value cell is the full channel-column width, not just its right-
    // aligned glyphs: tap the opposite edge of that same column.
    await tester.tapAt(
      Offset(
        tester.getRect(header).left + 2,
        tester.getCenter(find.text('+1')).dy,
      ),
    );
    await tester.pump();
    expect(toggleCount, 5);
    expect(find.byIcon(Icons.visibility_off_outlined), findsOneWidget);
  });

  testWidgets(
    'unassigned panels fit a narrow phone and retain the tap toggle',
    (tester) async {
      tester.view.physicalSize = const Size(360, 700);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);

      final active = List<bool>.filled(4, true);
      int? toggledChannel;
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: StatefulBuilder(
              builder: (context, setState) => ChannelStatsTable(
                labels: const ['Golden', 'CH 1', 'CH 2', 'CH 3'],
                activeChannels: active,
                unassignedChannels: const [false, true, true, true],
                showLoadCellSettingsHint: true,
                hatchUnassignedChannels: true,
                onToggleChannel: (i) => setState(() {
                  active[i] = !active[i];
                  toggledChannel = i;
                }),
                unit: .kgf,
                rows: const [
                  ChannelStatsRow(
                    label: 'Live',
                    values: [1, null, null, null],
                    emphasized: true,
                  ),
                  ChannelStatsRow(label: 'Peak', values: [2, null, null, null]),
                  ChannelStatsRow(
                    label: 'Tare offset',
                    values: [0, null, null, null],
                  ),
                ],
              ),
            ),
          ),
        ),
      );

      expect(find.text('No cell'), findsNWidgets(3));
      expect(find.text('Settings ›'), findsNWidgets(3));
      expect(find.text('Load cells'), findsNWidgets(3));
      expect(tester.takeException(), isNull);

      // The label and larger Live value remain centered in their shared row.
      expect(
        tester.getCenter(find.text('Live')).dy,
        closeTo(tester.getCenter(find.text('+1.000')).dy, 0.1),
      );

      await tester.tap(find.text('No cell').first);
      await tester.pump();
      expect(toggledChannel, 1);
      expect(find.text('No cell'), findsNWidgets(2));
      expect(find.text('--'), findsNWidgets(3));
    },
  );
}
