import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'package:dynamite_app/app_theme.dart';
import 'package:dynamite_app/models/channel_readout.dart';
import 'package:dynamite_app/models/device_profile.dart';
import 'package:dynamite_app/services/app_settings.dart';
import 'package:dynamite_app/services/data_hub.dart';
import 'package:dynamite_app/widgets/channel_stats_table.dart';

void main() {
  DataHub data({int value = 1200000}) {
    final hub = DataHub();
    final frame = Int32List(kAdcChannelCount);
    for (int i = 0; i < 1000; i++) {
      for (int ch = 0; ch < kAdcChannelCount; ch++) {
        frame[ch] = value + (i % 2 == 0 ? 1 : -1) + ch;
      }
      hub.addSampleFrame(frame);
    }
    return hub;
  }

  testWidgets('all layouts preserve channel identity and noise mode', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(360, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    final hub = data();
    final active = [true, true, false, true];
    final labels = ['North cell', 'East cell', 'CH 2', 'Overload sensor'];
    var metric = NoiseMetric.rms;
    int? toggledChannel;
    for (final layout in LiveReadoutLayout.values) {
      final snapshot = computeReadout(
        hub,
        start: 100,
        end: 850,
        followingLiveEdge: false,
        unit: .raw,
        activeChannels: active,
        noiseMetric: metric,
      );
      await tester.pumpWidget(
        MaterialApp(
          theme: AppTheme.dark,
          home: Scaffold(
            body: ChannelStatsTable(
              labels: labels,
              activeChannels: active,
              onToggleChannel: (i) => toggledChannel = i,
              snapshot: snapshot,
              layout: layout,
              confidenceDimming: true,
              stale: false,
              showNoise: true,
              onToggleNoise: (next) => metric = next,
            ),
          ),
        ),
      );
      await tester.pump();
      expect(tester.takeException(), isNull, reason: '$layout overflow');

      expect(find.byType(Chip), findsNothing);
      expect(find.textContaining('--'), findsWidgets);

      if (layout != LiveReadoutLayout.columns) {
        final activeCard = find
            .ancestor(
              of: find.text('East cell'),
              matching: find.byType(GestureDetector),
            )
            .first;
        final inactiveCard = find
            .ancestor(
              of: find.text('CH 2'),
              matching: find.byType(GestureDetector),
            )
            .first;
        expect(
          tester.getSize(inactiveCard).width,
          tester.getSize(activeCard).width,
        );
        expect(
          find.descendant(of: inactiveCard, matching: find.byType(Row)),
          findsNWidgets(
            find
                .descendant(of: activeCard, matching: find.byType(Row))
                .evaluate()
                .length,
          ),
        );
        expect(
          find.descendant(of: inactiveCard, matching: find.byType(FittedBox)),
          findsNWidgets(
            find
                .descendant(of: activeCard, matching: find.byType(FittedBox))
                .evaluate()
                .length,
          ),
        );
      }

      await tester.tap(find.text('East cell'));
      expect(toggledChannel, 1);
      await tester.tap(find.text('CH 2'));
      expect(toggledChannel, 2);
      expect(find.text('RMS (Raw)'), findsOneWidget);
      await tester.tap(find.byType(InkWell).first);
      expect(metric, NoiseMetric.peakToPeak);
      metric = NoiseMetric.rms;
    }
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('all-disabled layouts retain headings and channels', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(320, 700);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    final hub = data();
    const active = [false, false, false, false];
    const labels = ['A', 'B', 'C', 'D'];
    final snapshot = computeReadout(
      hub,
      start: 0,
      end: 1000,
      followingLiveEdge: true,
      unit: .raw,
      activeChannels: active,
      noiseMetric: .rms,
    );
    for (final layout in LiveReadoutLayout.values) {
      await tester.pumpWidget(
        MaterialApp(
          theme: AppTheme.dark,
          home: Scaffold(
            body: ChannelStatsTable(
              labels: labels,
              activeChannels: active,
              onToggleChannel: (_) {},
              snapshot: snapshot,
              layout: layout,
              confidenceDimming: true,
              showNoise: true,
              onToggleNoise: (_) {},
            ),
          ),
        ),
      );
      await tester.pump();

      expect(tester.takeException(), isNull, reason: '$layout overflow');
      expect(find.text('Live'), findsOneWidget);
      expect(find.text('Peak'), findsOneWidget);
      expect(find.text('RMS (Raw)'), findsOneWidget);
      for (final label in labels) {
        expect(find.text(label), findsOneWidget);
      }
    }
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('derivative remains available in every layout', (tester) async {
    tester.view.physicalSize = const Size(320, 700);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final hub = DataHub();
    final frame = Int32List(kAdcChannelCount);
    for (var i = 0; i < 1000; i++) {
      frame.fillRange(0, kAdcChannelCount, 50 + i * 3);
      hub.addSampleFrame(frame);
    }
    for (final layout in LiveReadoutLayout.values) {
      await tester.pumpWidget(
        MaterialApp(
          home: ChannelStatsTable(
            labels: const ['A', 'B', 'C', 'D'],
            activeChannels: const [true, true, true, true],
            onToggleChannel: (_) {},
            snapshot: computeReadout(
              hub,
              start: 0,
              end: 1000,
              followingLiveEdge: false,
              unit: .raw,
              activeChannels: const [true, true, true, true],
              noiseMetric: .rms,
              includeDerivative: true,
            ),
            layout: layout,
            confidenceDimming: false,
            showNoise: false,
            onToggleNoise: (_) {},
          ),
        ),
      );
      expect(tester.takeException(), isNull, reason: '$layout overflow');
      expect(find.text('3000'), findsNWidgets(4));
    }
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('full-scale raw values and long labels fit every phone window', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(320, 700);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    final hub = data(value: 8388600);
    final labels = [
      'Very long fixture and load-cell name',
      'West actuator / full-scale fixture',
      'Upper platform calibration point',
      'CH 3 with extra metadata',
    ];
    for (final layout in LiveReadoutLayout.values) {
      await tester.pumpWidget(
        MaterialApp(
          theme: AppTheme.light,
          home: Scaffold(
            body: ChannelStatsTable(
              labels: labels,
              activeChannels: const [true, true, true, true],
              onToggleChannel: (_) {},
              snapshot: computeReadout(
                hub,
                start: 0,
                end: 1000,
                followingLiveEdge: false,
                unit: .raw,
                activeChannels: const [true, true, true, true],
                noiseMetric: .peakToPeak,
              ),
              layout: layout,
              confidenceDimming: true,
              stale: false,
              showNoise: true,
              onToggleNoise: (_) {},
            ),
          ),
        ),
      );
      await tester.pump();
      expect(tester.takeException(), isNull, reason: '$layout overflow');
      // Ellipsis may be used for a user label, but measurement strings remain
      // complete: Raw readouts scale down instead of displaying 8,388,60….
      for (int ch = 0; ch < kAdcChannelCount; ch++) {
        expect(find.textContaining('838860${ch + 1}'), findsWidgets);
      }
    }
    await tester.pumpWidget(const SizedBox());
  });
}
