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
  });
}
