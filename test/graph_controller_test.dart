import 'dart:typed_data';

import 'package:flutter/semantics.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'package:dynamite_app/models/analysis_pane.dart';
import 'package:dynamite_app/models/board_calibration.dart';
import 'package:dynamite_app/models/derived_channel.dart';
import 'package:dynamite_app/models/device_profile.dart';
import 'package:dynamite_app/models/display_unit.dart';
import 'package:dynamite_app/models/graph_data_source.dart';
import 'package:dynamite_app/models/load_cell.dart';
import 'package:dynamite_app/services/data_hub.dart';
import 'package:dynamite_app/widgets/graph_components.dart';
import 'package:dynamite_app/widgets/graph_view_controls.dart';

GraphBounds bounds(int totalSamples, int oldestSample, [int generation = 0]) =>
    (
      totalSamples: totalSamples,
      oldestSample: oldestSample,
      generation: generation,
    );

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  /// Unit tests for the [GraphController] viewport state machine. It is pure
  /// Dart (no painting, no widgets): every mutation method takes a data-bounds
  /// snapshot, so we can drive it directly without a GraphDataSource.
  ///
  /// The viewport itself is a sealed union ([GraphLive] / [GraphWindow]); the
  /// tests observe it exclusively through [GraphController.isLive] and
  /// [GraphController.resolve], the same API the app consumes.
  group('GraphController', () {
    group('GraphController initial state', () {
      test('starts live', () {
        final ctrl = GraphController();
        expect(ctrl.isLive, isTrue);
      });

      test('resolve in live mode with no locked span shows all data', () {
        final ctrl = GraphController();
        expect(ctrl.resolve(bounds(1000, 0, 0)).range, (0, 1000));
      });

      test('a positive minLiveSpan locks the initial scrolling window', () {
        final ctrl = GraphController(minLiveSpan: 2000);
        // Enough data: the locked span shows from the right edge.
        expect(ctrl.resolve(bounds(5000, 0, 0)).range, (3000, 5000));
        // Less data than the min span: window extends to a negative start.
        expect(ctrl.resolve(bounds(1000, 0, 0)).range, (-1000, 1000));
      });
    });

    group('GraphController.applyWindow', () {
      test('clamps the left edge to the oldest available sample', () {
        final ctrl = GraphController();
        ctrl.applyWindow(-50, 200, bounds(1000, 0, 0));
        expect(ctrl.isLive, isFalse);
        expect(ctrl.resolve(bounds(1000, 0, 0)).range, (0, 200));
      });

      test(
        'snaps to live mode and locks the current span at the right edge',
        () {
          final ctrl = GraphController();
          ctrl.applyWindow(800, 200, bounds(1000, 0, 0));
          expect(ctrl.isLive, isTrue);
          // Locked to the 200-sample span: the window tracks the right edge.
          expect(ctrl.resolve(bounds(1000, 0, 0)).range, (800, 1000));
          expect(ctrl.resolve(bounds(1200, 0, 0)).range, (1000, 1200));

          ctrl.applyWindow(2000, 200, bounds(1000, 0, 0));
          expect(ctrl.isLive, isTrue);
          expect(ctrl.resolve(bounds(1000, 0, 0)).range, (800, 1000));
        },
      );
    });

    group('GraphController.zoomTo', () {
      test('clamps the span to a ~50 sample minimum', () {
        final ctrl = GraphController();
        ctrl.zoomTo(
          10,
          0.5,
          baseStart: 0,
          baseSpan: 1000,
          anchorLiveEdge: false,
          bounds: bounds(1000, 0),
        );
        final (s, e) = ctrl.resolve(bounds(1000, 0, 0)).range;
        expect(e - s, 50);
        expect(ctrl.isLive, isFalse);
      });

      test('anchors to the live right edge when focalFraction > 0.8', () {
        final ctrl = GraphController();
        ctrl.zoomTo(
          500,
          0.9,
          baseStart: 0,
          baseSpan: 1000,
          anchorLiveEdge: true,
          bounds: bounds(1000, 0),
        );
        expect(ctrl.isLive, isTrue);
        expect(ctrl.resolve(bounds(1000, 0, 0)).range, (500, 1000));
      });

      test('zooming out to the max span auto-expands with the data', () {
        final ctrl = GraphController();
        ctrl.zoomTo(
          10000,
          0.5,
          baseStart: 0,
          baseSpan: 500,
          anchorLiveEdge: false,
          bounds: bounds(500, 0),
        );
        expect(ctrl.isLive, isTrue);
        // No locked span: the window grows as new data arrives.
        expect(ctrl.resolve(bounds(500, 0, 0)).range, (0, 500));
        expect(ctrl.resolve(bounds(700, 0, 0)).range, (0, 700));
      });

      test('a dataset smaller than the 50-sample minimum does not throw', () {
        // Session detail constructs GraphController() with minLiveSpan 0, so a
        // <50-sample parked session makes maxSpan < 50: clamp(50, maxSpan)
        // would have inverted limits and thrown (regression test).
        final ctrl = GraphController();
        ctrl.zoom(1.2, 0.5, bounds(30, 0, 0));
        expect(ctrl.resolve(bounds(30, 0, 0)).range, (0, 30));
        // Zooming out is equally safe.
        ctrl.zoom(1 / 1.2, 0.5, bounds(30, 0, 0));
        expect(ctrl.resolve(bounds(30, 0, 0)).range, (0, 30));
        // And the span never exceeds the data once it grows.
        ctrl.zoom(1.2, 0.5, bounds(100, 0, 0));
        final (s, e) = ctrl.resolve(bounds(100, 0, 0)).range;
        expect(e - s, greaterThan(0));
        expect(e - s, lessThanOrEqualTo(100));
      });
    });

    group('GraphController.pan / centerOn', () {
      test('pan shifts the window by the delta', () {
        final ctrl = GraphController();
        ctrl.applyWindow(100, 200, bounds(1000, 0, 0));
        ctrl.pan(50, bounds(1000, 0, 0));
        expect(ctrl.isLive, isFalse);
        expect(ctrl.resolve(bounds(1000, 0, 0)).range, (150, 350));
      });

      test('centerOn centers the current span on a sample', () {
        final ctrl = GraphController();
        ctrl.applyWindow(100, 200, bounds(1000, 0, 0)); // span 200
        ctrl.centerOn(500, bounds(1000, 0, 0));
        expect(ctrl.resolve(bounds(1000, 0, 0)).range, (400, 600));
      });

      test('a parked window stays pinned through retention eviction', () {
        final ctrl = GraphController();
        ctrl.applyWindow(50, 100, bounds(1000, 0, 0)); // parked on [50, 150)
        // Untouched while inside retention, boundary inclusive.
        expect(ctrl.resolve(bounds(700000, 50, 0)).range, (50, 150));
        // Eviction eats the window's left edge: the window stays pinned in
        // absolute time -- the painters render the evicted part blank.
        expect(ctrl.resolve(bounds(700000, 100, 0)).range, (50, 150));
        // Fully evicted: still pinned (and still parked, so the LIVE button's
        // signal remains truthful); the painters show the "beyond history"
        // state.
        expect(ctrl.resolve(bounds(700000, 200, 0)).range, (50, 150));
        expect(ctrl.isLive, isFalse);
      });

      test('panning a drained window re-anchors onto retention', () {
        final ctrl = GraphController();
        ctrl.applyWindow(50, 100, bounds(1000, 0, 0)); // parked on [50, 150)
        // Window fully evicted; any pan (even a zero-delta one, from a touch
        // that doesn't move) is clamped back onto the retention head, span
        // intact -- the user touches real data again.
        ctrl.pan(0, bounds(700000, 200, 0));
        expect(ctrl.resolve(bounds(700000, 200, 0)).range, (200, 300));
        ctrl.pan(-400, bounds(700000, 200, 0));
        expect(ctrl.resolve(bounds(700000, 200, 0)).range, (200, 300));
        expect(ctrl.isLive, isFalse);
      });
    });

    /// Early in a stream (less data than minLiveSpan) a zoomed window exceeds
    /// the data on hand, e.g. a 17s view over 5s of samples. Any interaction
    /// that snaps to the live edge (minimap tap, pan) must keep the zoom;
    /// comparing the span against the data's size would misread it as "zoomed
    /// out" and snap back to the minLiveSpan default (regression test).
    group('GraphController while under minLiveSpan', () {
      test('zooming in survives a recenter at the live edge', () {
        final ctrl = GraphController(minLiveSpan: 20000);
        ctrl.zoom(1.2, 1.0, bounds(5000, 0, 0));
        expect(ctrl.isLive, isTrue);
        final before = ctrl.resolve(bounds(5000, 0, 0)).range;

        // The tap centers on the middle of the history — right at the data
        // edge since the window overhangs it both ways.
        ctrl.centerOn(2500, bounds(5000, 0, 0));

        expect(ctrl.isLive, isTrue);
        expect(ctrl.resolve(bounds(5000, 0, 0)).range, before);
      });

      test('the untouched default window stays locked to minLiveSpan', () {
        final ctrl = GraphController(minLiveSpan: 20000);
        ctrl.centerOn(2500, bounds(5000, 0, 0));
        expect(ctrl.isLive, isTrue);
        // Locked, not auto-expanding: at 25s of data it shows the trailing
        // 20s, not everything.
        expect(ctrl.resolve(bounds(25000, 0, 0)).range, (5000, 25000));
      });

      test('zooming out to max reverts to the default scrolling window', () {
        final ctrl = GraphController(minLiveSpan: 20000);
        // 5s of data; zoom out as far as possible. The resulting view
        // overhangs the data exactly like the untouched default view, so it
        // must BE that state: a look-alike auto-expanding lock would start
        // squeezing instead of scrolling once the data reaches 20s
        // (regression test).
        ctrl.zoom(0.25, 1.0, bounds(5000, 0, 0));
        expect(ctrl.isLive, isTrue);
        expect(ctrl.resolve(bounds(5000, 0, 0)).range, (-15000, 5000));
        expect(ctrl.resolve(bounds(25000, 0, 0)).range, (5000, 25000));
      });
    });

    group('GraphController notifies listeners', () {
      test('every mutating call fires exactly once', () {
        final ctrl = GraphController();
        var count = 0;
        ctrl.addListener(() => count++);

        ctrl.applyWindow(100, 200, bounds(1000, 0, 0));
        expect(count, 1);
        ctrl.goLive(span: 200, bounds: bounds(1000, 0));
        expect(count, 2);
        ctrl.applyWindow(300, 200, bounds(1000, 0, 0));
        expect(count, 3);
      });
    });

    /// Every viewport carries stream identity. Same-generation corruption fails
    /// in release too; a generation change reconciles to the initial viewport.
    group('GraphController across a stream reset', () {
      test('a stale panned window violates the invariant loudly', () {
        // Without a generation change, evaluating a fixed window against a hub
        // cleared behind its back is an invariant violation, not a silent clamp.
        final ctrl = GraphController(minLiveSpan: 20000);
        ctrl.applyWindow(
          100000,
          100000,
          bounds(300000, 0, 0),
        ); // user panned into history
        expect(
          () => ctrl.resolve(bounds(0, 0, 0)).range,
          throwsA(isA<StateError>()),
        );
        expect(
          () => ctrl.resolve(bounds(50, 0, 0)).range,
          throwsA(isA<StateError>()),
        );
      });

      test('goLive restores a safe live-follow range', () {
        final ctrl = GraphController(minLiveSpan: 20000);
        ctrl.applyWindow(100000, 100000, bounds(300000, 0, 0));

        // Returning to live mode restores a safe range over an empty stream.
        ctrl.goLive(span: 100000, bounds: bounds(0, 0));

        final (start, end) = ctrl.resolve(bounds(0, 0, 0)).range;
        expect(ctrl.isLive, isTrue);
        expect(end, 0);
        expect(start, -20000);
      });

      test(
        'a generation change drops a parked window without a side channel',
        () {
          final ctrl = GraphController(minLiveSpan: 100);
          ctrl.applyWindow(100, 100, bounds(1000, 0, 7));
          expect(ctrl.isLive, isFalse);
          final resolution = ctrl.resolve(bounds(0, 0, 8));
          expect(resolution.viewport, isA<GraphLive>());
          expect(resolution.range, (-100, 0));
        },
      );

      test('a generation change also restores the default live span', () {
        final ctrl = GraphController(minLiveSpan: 100);
        ctrl.zoom(2, 1.0, bounds(1000, 0, 7));
        expect(ctrl.resolve(bounds(1000, 0, 7)).range, (950, 1000));

        final resolution = ctrl.resolve(bounds(0, 0, 8));
        expect(
          resolution.viewport,
          isA<GraphLive>().having((v) => v.span, 'span', 100),
        );
        expect(resolution.range, (-100, 0));
      });

      test(
        'goLive at 0 samples with minLiveSpan 0 does not lock span to 0',
        () {
          final ctrl = GraphController();
          ctrl.goLive(span: 0, bounds: bounds(0, 0));
          expect(ctrl.resolve(bounds(0, 0, 0)).range, (0, 0));
          expect(ctrl.resolve(bounds(1000, 0, 0)).range, (0, 1000));
        },
      );
    });

    group('static source viewport', () {
      test('is never live from construction, reset, or empty data', () {
        final ctrl = GraphController(isLiveSource: false);
        expect(ctrl.isLive, isFalse);
        expect(ctrl.viewport, isA<GraphFull>());

        ctrl.applyWindow(100, 200, bounds(1000, 0, 0));
        ctrl.reset();
        expect(ctrl.isLive, isFalse);
        expect(ctrl.viewport, isA<GraphFull>());
      });

      test('initial zoom is centered and right-edge windows stay parked', () {
        final ctrl = GraphController(isLiveSource: false);
        ctrl.zoom(2, 0.5, bounds(1000, 0, 0));
        expect(ctrl.isLive, isFalse);
        expect(ctrl.resolve(bounds(1000, 0, 0)).range, (250, 750));

        ctrl.applyWindow(750, 250, bounds(1000, 0, 0));
        expect(ctrl.isLive, isFalse);
        expect(ctrl.resolve(bounds(1000, 0, 0)).range, (750, 1000));
        ctrl.zoom(2, 0.5, bounds(1000, 0, 0));
        expect(ctrl.resolve(bounds(1000, 0, 0)).range, (812, 937));
      });

      test('an empty source has an empty range and survives pan/zoom', () {
        final ctrl = GraphController(isLiveSource: false);
        expect(ctrl.resolve(bounds(0, 0, 0)).range, (0, 0));
        expect(ctrl.isLive, isFalse);

        ctrl.pan(10, bounds(0, 0, 0));
        ctrl.zoom(2, 0.5, bounds(0, 0, 0));
        expect(ctrl.resolve(bounds(0, 0, 0)).range, (0, 0));
        expect(ctrl.isLive, isFalse);
      });

      test('pan and recenter clamp past the right edge without going live', () {
        final ctrl = GraphController(isLiveSource: false);
        ctrl.applyWindow(100, 200, bounds(1000, 0, 0));
        ctrl.pan(2000, bounds(1000, 0, 0));
        expect(ctrl.resolve(bounds(1000, 0, 0)).range, (800, 1000));
        ctrl.centerOn(2000, bounds(1000, 0, 0));
        expect(ctrl.resolve(bounds(1000, 0, 0)).range, (800, 1000));
        expect(ctrl.isLive, isFalse);
      });

      test('zoom out from the right edge clamps to the available data', () {
        final ctrl = GraphController(isLiveSource: false);
        ctrl.applyWindow(750, 250, bounds(1000, 0, 0));
        ctrl.zoom(0.5, 0.0, bounds(1000, 0, 0));
        expect(ctrl.resolve(bounds(1000, 0, 0)).range, (500, 1000));
        expect(ctrl.isLive, isFalse);
      });
    });
  });

  group('Graph accessibility', () {
    const nominals = ChannelNominals(
      adcFsrV: 1.2,
      afeGain: 101,
      pgaGain: 1,
      excitationV: 4.53,
    );

    DataHub nominalHub() => DataHub()
      ..updateBoardCalibration(
        ProvisionedBoardCalibration(
          nominals: BoardNominals(
            adcFsrV: nominals.adcFsrV,
            afeGain: nominals.afeGain,
            excitationV: nominals.excitationV,
            pgaGains: const [1, 1, 1, 1],
          ),
        ),
      );

    testWidgets('painted graphs and history controls have actionable names', (
      tester,
    ) async {
      final semantics = tester.ensureSemantics();

      Future<void> pumpGraph(
        GraphDataSource data, {
        bool isLiveSource = true,
        AnalysisPaneSelection analysis = const AnalysisPaneSelection(),
      }) => tester.pumpWidget(
        MaterialApp(
          home: GraphWorkspace(
            data: data,
            ctrl: GraphController(isLiveSource: isLiveSource),
            unit: DisplayUnit.mVv,
            activeChannels: const [0, 1],
            onUnitChanged: (_) {},
            analysis: analysis,
          ),
        ),
      );

      await pumpGraph(nominalHub());
      expect(
        find.bySemanticsLabel(
          'Live force graph. Channels: CH 0, CH 1. Unit: mV/V.',
        ),
        findsOneWidget,
      );

      await pumpGraph(
        nominalHub(),
        isLiveSource: false,
        analysis: const AnalysisPaneSelection(
          kind: AnalysisPaneKind.derivative,
        ),
      );
      expect(
        find.bySemanticsLabel(
          'Recorded force graph. Channels: CH 0, CH 1. Unit: mV/V. '
          'Rate-of-change graph below.',
        ),
        findsOneWidget,
      );

      final minimap = find.bySemanticsLabel('Graph history overview');
      expect(minimap, findsOneWidget);
      expect(
        tester
            .getSemantics(minimap)
            .getSemanticsData()
            .hasAction(SemanticsAction.tap),
        isTrue,
      );

      await tester.pumpWidget(const SizedBox());
      await tester.pump();
      semantics.dispose();
    });

    testWidgets(
      'unit picker keeps all units selectable and previews no cells',
      (tester) async {
        final hub = nominalHub();
        final selected = <DisplayUnit>[];
        var configureCalled = 0;
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: GraphViewControls(
                data: hub,
                ctrl: GraphController(),
                selection: const AnalysisPaneSelection(),
                onPaneChanged: (_) {},
                mathProfile: MathProfile.none(),
                unit: .mVv,
                onUnitChanged: selected.add,
                onConfigureLoadCells: () => configureCalled++,
              ),
            ),
          ),
        );

        await tester.tap(find.byKey(const Key('graph-view-unit-button')));
        await tester.pumpAndSettle();

        for (final unit in DisplayUnit.pickerValues) {
          expect(
            tester
                .getSemantics(
                  find.byKey(ValueKey('display-unit-option-${unit.name}')),
                )
                .getSemanticsData()
                .hasAction(SemanticsAction.tap),
            isTrue,
            reason: unit.symbol,
          );
        }
        expect(find.byKey(const Key('display-unit-option-kN')), findsNothing);
        expect(find.byKey(const Key('no-load-cell-warning')), findsOneWidget);

        await tester.tap(find.byKey(const Key('configure-load-cells-button')));
        await tester.pumpAndSettle();
        expect(configureCalled, 1);
        expect(find.byType(AlertDialog), findsNothing);

        await tester.tap(find.byKey(const Key('graph-view-unit-button')));
        await tester.pumpAndSettle();
        await tester.tap(
          find.byKey(const Key('display-unit-option-kgf'), skipOffstage: false),
        );
        await tester.pumpAndSettle();
        expect(selected, [DisplayUnit.kgf]);
        expect(find.byType(AlertDialog), findsNothing);

        await tester.pumpWidget(const SizedBox());
        await tester.pump();
      },
    );

    testWidgets('missing board constants do not disable converted units', (
      tester,
    ) async {
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: GraphViewControls(
              data: DataHub(),
              ctrl: GraphController(),
              selection: const AnalysisPaneSelection(),
              onPaneChanged: (_) {},
              mathProfile: MathProfile.none(),
              unit: .mVv,
              onUnitChanged: (_) {},
            ),
          ),
        ),
      );

      await tester.tap(find.byKey(const Key('graph-view-unit-button')));
      await tester.pumpAndSettle();

      expect(find.byKey(const Key('board-unavailable-notice')), findsOneWidget);
      expect(find.byKey(const Key('no-load-cell-warning')), findsNothing);
      for (final unit in DisplayUnit.pickerValues) {
        expect(
          tester
              .getSemantics(
                find.byKey(ValueKey('display-unit-option-${unit.name}')),
              )
              .getSemanticsData()
              .hasAction(SemanticsAction.tap),
          isTrue,
          reason: unit.symbol,
        );
      }
      await tester.pumpWidget(const SizedBox());
      await tester.pump();
    });

    testWidgets('graph empty state assigns visible cause and offers recovery', (
      tester,
    ) async {
      final selected = <DisplayUnit>[];
      var configureCalled = 0;
      Future<void> pumpEmpty(
        DataHub hub,
        DisplayUnit unit,
        List<int> channels,
      ) => tester.pumpWidget(
        MaterialApp(
          home: GraphWorkspace(
            data: hub,
            ctrl: GraphController(),
            unit: unit,
            activeChannels: channels,
            analysis: const AnalysisPaneSelection(
              kind: AnalysisPaneKind.derivative,
            ),
            onUnitChanged: selected.add,
            onConfigureLoadCells: () => configureCalled++,
          ),
        ),
      );

      final nominal = nominalHub();
      await pumpEmpty(nominal, .kgf, const [0]);
      expect(find.text('No load cell specs assigned'), findsOneWidget);
      await tester.tap(find.byKey(const Key('graph-assign-load-cells-button')));
      expect(configureCalled, 1);
      await tester.tap(find.byKey(const Key('graph-switch-unit-button')));
      expect(selected, [DisplayUnit.mVv]);

      nominal.updateLoadCells([
        const LoadCellProfile(capacityKg: 200, sensitivityMvV: 2),
        null,
        null,
        null,
      ]);
      await pumpEmpty(nominal, .kgf, const [1]);
      expect(
        find.text('Visible channels have no load cell specs'),
        findsOneWidget,
      );

      await pumpEmpty(DataHub(), .mVv, const [0]);
      expect(find.text('Board constants unavailable'), findsOneWidget);
      await tester.tap(find.byKey(const Key('graph-switch-unit-button')));
      expect(selected, [DisplayUnit.mVv, DisplayUnit.raw]);

      await pumpEmpty(DataHub(), .raw, const []);
      expect(find.text('All channels hidden'), findsOneWidget);
      expect(find.byKey(const Key('graph-switch-unit-button')), findsNothing);
    });

    testWidgets('view controls do not wrap at narrow width and large text', (
      tester,
    ) async {
      await tester.binding.setSurfaceSize(const Size(320, 240));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      await tester.pumpWidget(
        MediaQuery(
          data: const MediaQueryData(textScaler: TextScaler.linear(1.4)),
          child: MaterialApp(
            home: Scaffold(
              body: GraphViewControls(
                data: nominalHub(),
                ctrl: GraphController(),
                selection: const AnalysisPaneSelection(
                  kind: AnalysisPaneKind.derivative,
                ),
                onPaneChanged: (_) {},
                mathProfile: MathProfile.none(),
                unit: .mVv,
                onUnitChanged: (_) {},
              ),
            ),
          ),
        ),
      );
      expect(tester.takeException(), isNull);
      final derivativeChip = tester.widget<FilterChip>(
        find.widgetWithText(FilterChip, 'dF/dt'),
      );
      expect(derivativeChip.showCheckmark, isFalse);
      expect(find.byType(GraphViewControls), findsOneWidget);
      expect(find.byType(GraphZoomControls), findsOneWidget);
    });

    testWidgets('zoom actions carry their names on their tappable nodes', (
      tester,
    ) async {
      final semantics = tester.ensureSemantics();
      await tester.pumpWidget(
        MaterialApp(
          home: GraphZoomControls(data: DataHub(), ctrl: GraphController()),
        ),
      );

      for (final name in ['Zoom out', 'Zoom in']) {
        final button = find.bySemanticsLabel(name);
        expect(button, findsOneWidget);
        expect(
          tester
              .getSemantics(button)
              .getSemanticsData()
              .hasAction(SemanticsAction.tap),
          isTrue,
          reason: '$name must be announced on the tappable node',
        );
      }
      expect(
        find.bySemanticsLabel(RegExp(r'^Visible time window\n\d')),
        findsOneWidget,
      );
      semantics.dispose();
    });
  });

  /// Regression test for "A ticker was started twice" in
  /// `_GraphWorkspaceState._syncTicker`. When the ticker is muted (or on web
  /// when microtask batches arrive before a frame), `isTicking` stays false
  /// while `isActive` is already true, so back-to-back batches would throw if
  /// `_syncTicker` guarded on `isTicking`.
  group('Ticker double-start regression', () {
    testWidgets('back-to-back batches on a muted ticker do not double-start', (
      tester,
    ) async {
      final hub = DataHub();
      final ctrl = GraphController();
      final frame = Int32List(kAdcChannelCount)
        ..fillRange(0, kAdcChannelCount, 100);

      await tester.pumpWidget(
        MaterialApp(
          home: TickerMode(
            enabled: false,
            child: GraphWorkspace(
              data: hub,
              ctrl: ctrl,
              unit: .raw,
              activeChannels: const [0],
              onUnitChanged: (_) {},
            ),
          ),
        ),
      );

      // Two batches in the same turn while the ticker is muted (isActive=true,
      // isTicking=false after the first). Guarding on isTicking would throw
      // "A ticker was started twice" on the second commit.
      hub.addSampleFrame(frame);
      hub.commitBatch(0);
      hub.addSampleFrame(frame);
      hub.commitBatch(1);

      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
      await tester.pump();
    });
  });

  /// Paint smoke test for a parked window that retention eviction overtook
  /// (see [GraphController.resolve]): partially drained windows draw
  /// clipped at the retention head, fully drained ones draw the "beyond
  /// history" label. No pixel assertions -- the point is the paint paths (both
  /// panes, the minimap's clamped viewport box, the segment cache covering
  /// ranges past the ring's head) executing end to end without throwing. This
  /// is the only way to reach these states without waiting out the ring
  /// (~10 min of streaming).
  group('Drained window paint regression', () {
    const channels = kAdcChannelCount;

    testWidgets('parked windows paint through retention eviction', (
      tester,
    ) async {
      final hub = DataHub();
      final frame = Int32List(channels)..fillRange(0, channels, 100);
      // Past the ring capacity the head of retention advances one per sample.
      // commitBatch publishes the feed (repaints the painters); addSampleFrame
      // only stages.
      void feed(int count) {
        final start = hub.totalSamples;
        for (var i = 0; i < count; i++) {
          hub.addSampleFrame(frame);
        }
        hub.commitBatch(start);
      }

      final ctrl = GraphController();
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SizedBox(
              height: 300,
              child: GraphWorkspace(
                data: hub,
                ctrl: ctrl,
                unit: .raw,
                activeChannels: const [0],
                onUnitChanged: (_) {},
                analysis: const AnalysisPaneSelection(
                  kind: AnalysisPaneKind.derivative,
                ),
              ),
            ),
          ),
        ),
      );

      // Park on [0, 5000), then let the ring wrap eat the window from the
      // left (oldestSample lags total by maxDataSz once past capacity).
      feed(10000);
      ctrl.applyWindow(0, 5000, hub.graphBounds);

      // Half drained: samples [0, 2500) of the window are evicted.
      feed(DataHub.maxDataSz + 2500 - hub.totalSamples);
      expect(hub.oldestSample, 2500);
      await tester.pump();
      for (var i = 0; i < 5; i++) {
        await tester.pump(const Duration(milliseconds: 50));
      }
      expect(tester.takeException(), isNull);
      expect(ctrl.isLive, isFalse);

      // Fully drained: the whole window sits left of the retention head, the
      // panes draw the "beyond history" label and the minimap box is
      // off-canvas left.
      feed(2500);
      expect(hub.oldestSample, 5000);
      for (var i = 0; i < 5; i++) {
        await tester.pump(const Duration(milliseconds: 50));
      }
      expect(tester.takeException(), isNull);

      // A pan re-anchors the window onto the retention head (see
      // graph_controller_test), back over drawable data.
      ctrl.pan(0, hub.graphBounds);
      await tester.pump();
      expect(tester.takeException(), isNull);
      expect(find.text('LIVE'), findsOneWidget);

      // A stream clear bumps generation without rebuilding GraphWorkspace's
      // parent: the LIVE button must disappear when the viewport reconciles.
      hub.clear();
      feed(100);
      await tester.pump();
      expect(ctrl.isLive, isTrue);
      expect(find.text('LIVE'), findsNothing);

      // Unmount before the test ends: the live-follow ticker must be disposed
      // before the binding's no-pending-timers check.
      await tester.pumpWidget(const SizedBox());
      await tester.pump();
    });
  });

  /// Paint smoke test for the limit chrome: with a channel pinned at the ADC
  /// rail, the force pane paints the gutter rail bars. No pixel assertions —
  /// the point is the paint path executing end to end without throwing.
  group('Limit chrome paint regression', () {
    const channels = kAdcChannelCount;

    /// Pro-like nominal chain (same fixture as channel_limits_test).
    const testNominals = ChannelNominals(
      adcFsrV: 1.2,
      afeGain: 101,
      pgaGain: 1,
      excitationV: 4.53,
    );

    testWidgets('limit chrome paints with data in the band and at the rail', (
      tester,
    ) async {
      final hub = DataHub();
      hub.updateBoardCalibration(
        ProvisionedBoardCalibration(
          nominals: BoardNominals(
            adcFsrV: testNominals.adcFsrV,
            afeGain: testNominals.afeGain,
            excitationV: testNominals.excitationV,
            pgaGains: const [1, 1, 1, 1],
          ),
        ),
      );
      hub.updateLoadCells([
        const LoadCellProfile(capacityKg: 50, sensitivityMvV: 2.0),
        for (int i = 1; i < channels; i++) null,
      ]);

      final frame = Int32List(channels);
      // Exercise GROSS capacity limits translated onto a NET graph: channel 0
      // carries a bolt/fixture tare, and its signal remains inside FS on the
      // net scale. Regresses the old symmetric ±FS gutter under tare.
      hub.setTareOffset(0, 0.8 * 2.0 * testNominals.countsPerMvV);
      // Channel 0 carries data near capacity; channel 1 is pinned at the rail.
      frame[0] = (0.9 * 2.0 * testNominals.countsPerMvV).round();
      frame[1] = 0x7FFFFF;
      for (var i = 0; i < 200; i++) {
        hub.addSampleFrame(frame);
      }

      final ctrl = GraphController();
      await tester.pumpWidget(
        MaterialApp(
          home: GraphWorkspace(
            data: hub,
            ctrl: ctrl,
            unit: .mVv,
            activeChannels: [for (int i = 0; i < channels; i++) i],
            onUnitChanged: (_) {},
          ),
        ),
      );
      // A few frames: the rolling segment bakes complete.
      for (var i = 0; i < 5; i++) {
        await tester.pump(const Duration(milliseconds: 50));
      }
      expect(tester.takeException(), isNull);

      // Unmount before the test ends: the live-follow ticker must be disposed
      // before the binding's no-pending-timers check.
      await tester.pumpWidget(const SizedBox());
      await tester.pump();
    });
  });

  /// Paint smoke test for the device-clock-floated live views (graph_components
  /// `_GraphGeometry` / `_computeGeometry`): rolling (locked-span), "everything"
  /// (squeeze) and parked viewports, fed at the real link's cadence -- the
  /// device makes one 20-sample batch per 20 ms of device time, surfaced at the
  /// 18.75 ms connection interval, so an event usually delivers one batch,
  /// every ~16th event none, and a jittered backlog flushes two. Frame pumps
  /// BETWEEN deliveries exercise the gliding (ticker-driven) repaints with no
  /// new data; no pixel assertions -- the point is the float-window math and
  /// per-frame paint paths executing end to end without throwing.
  group('Live edge glide regression', () {
    const channels = kAdcChannelCount;

    testWidgets('floating live windows paint across the delivery cadence', (
      tester,
    ) async {
      // Injected PC clock for the DataHub's device-clock fit, advanced
      // manually: widget-test pump time is fake, the fit needs _its_ seconds.
      double nowMs = 0;
      final hub = DataHub(
        now: () => Duration(microseconds: (nowMs * 1000).round()),
      );
      final frame = Int32List(channels)..fillRange(0, channels, 100);

      // One connection event: deliver every batch whose 20 ms device deadline
      // passed (backlog adds one, mimicking a jittered two-packet event).
      int delivered = 0;
      void linkEvent({bool backlog = false}) {
        nowMs += 18.75;
        int ready = nowMs ~/ 20;
        if (backlog) ready += 1;
        while (delivered < ready) {
          final start = hub.totalSamples;
          for (var i = 0; i < 20; i++) {
            hub.addSampleFrame(frame);
          }
          hub.commitBatch(start);
          delivered++;
        }
      }

      final ctrl = GraphController(minLiveSpan: 200);
      Future<void> pumpFrames(int n) async {
        for (var i = 0; i < n; i++) {
          await tester.pump(const Duration(milliseconds: 6));
        }
      }

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SizedBox(
              height: 300,
              child: GraphWorkspace(
                data: hub,
                ctrl: ctrl,
                unit: .raw,
                activeChannels: const [0],
                onUnitChanged: (_) {},
                analysis: const AnalysisPaneSelection(
                  kind: AnalysisPaneKind.derivative,
                ),
              ),
            ),
          ),
        ),
      );

      // Young stream (below the minLiveSpan floor), rolling locked window:
      // the minimap's floored 200-sample window and the graphs glide on the
      // pre-fit fallback projection.
      for (var e = 0; e < 8; e++) {
        linkEvent();
        await pumpFrames(3);
      }
      expect(tester.takeException(), isNull);

      // Fit maturity (past the 1 s minimum span), then squeeze "everything".
      for (var e = 0; e < 60; e++) {
        linkEvent(backlog: e % 25 == 0);
        if (e % 3 == 0) await pumpFrames(2);
      }
      expect(tester.takeException(), isNull);
      // The clock fit's edge runs at or ahead of the confirmed end.
      expect(hub.projectedEndAt(), greaterThanOrEqualTo(hub.totalSamples));

      ctrl.goLive(span: hub.totalSamples, bounds: hub.graphBounds);
      expect(
        ctrl.viewport,
        isA<GraphLive>().having((v) => v.span, 'span', isNull),
      );
      for (var e = 0; e < 10; e++) {
        linkEvent();
        await pumpFrames(2);
      }
      expect(tester.takeException(), isNull);

      // Parked on a fixed window while the stream keeps flowing: the minimap
      // steps per packet, the box stays put.
      ctrl.applyWindow(500, 400, hub.graphBounds);
      expect(ctrl.isLive, isFalse);
      for (var e = 0; e < 6; e++) {
        linkEvent();
        await pumpFrames(2);
      }
      expect(tester.takeException(), isNull);

      // Back to live-rolling, then unmount: the ticker must be disposed before
      // the binding's no-pending-timers check.
      ctrl.goLive(span: 400, bounds: hub.graphBounds);
      linkEvent();
      await pumpFrames(3);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
      await tester.pump();
    });
  });

  /// Pause must pin the floated live edge to the confirmed end before the
  /// 100 ms stall threshold of the ticker, otherwise the viewport would slide
  /// into empty space for a hundred milliseconds after the click (the
  /// graph_components `_kTickerStallMs`, `_kLiveEdgeCapMs` budget).
  group('Pause pinning regression', () {
    const channels = kAdcChannelCount;

    testWidgets('pausing pins the live edge to the confirmed end', (
      tester,
    ) async {
      double nowMs = 0;
      final hub = DataHub(
        now: () => Duration(microseconds: (nowMs * 1000).round()),
      );
      final frame = Int32List(channels)..fillRange(0, channels, 100);

      void linkEvent() {
        nowMs += 18.75;
        for (var i = 0; i < 20; i++) {
          hub.addSampleFrame(frame);
        }
        hub.commitBatch(hub.totalSamples - 20);
      }

      final ctrl = GraphController(minLiveSpan: 200);
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SizedBox(
              height: 300,
              child: GraphWorkspace(
                data: hub,
                ctrl: ctrl,
                unit: .raw,
                activeChannels: const [0],
                analysis: const AnalysisPaneSelection(
                  kind: AnalysisPaneKind.derivative,
                ),
                onUnitChanged: (_) {},
              ),
            ),
          ),
        ),
      );

      // Flow ~1.2 s so the clock fit is mature, then step the injected clock
      // half a packet ahead so the envelope has room to live above the
      // confirmed end.
      for (var e = 0; e < 60; e++) {
        linkEvent();
        if (e % 3 == 0) await tester.pump(const Duration(milliseconds: 6));
      }
      nowMs += 10;
      expect(hub.projectedEndAt(), greaterThan(hub.totalSamples));

      // Hit pause: the pinning commit cannot rely on the ticker stopping
      // (lastDataAt is still fresh inside the 100 ms budget), so the hub must
      // force projectedEndAt to null / totalSamples immediately.
      hub.pause();
      expect(hub.projectedEndAt(), isNull);

      // Any geometry computed after the click must be frozen at totalSamples:
      // simulate a user zoom/pan/triggered _syncTicker at any point during
      // the pause.
      final int frozenTotal = hub.totalSamples;
      ctrl.zoom(1.2, 1.0, hub.graphBounds);
      ctrl.applyWindow(frozenTotal - 400, 400, hub.graphBounds);
      await tester.pump(const Duration(milliseconds: 500));

      hub.resume();
      // Resume drops the paused flag, but the protection is the same null
      // state until the next committed packet re-observes the device clock.
      expect(hub.projectedEndAt(), isNull);

      // The device ran during the pause (discarded), so the next batch lands
      // after a > 250 ms gap and re-anchors from a clean ring: the hub then
      // reports a projection again, and the tracker can glide.
      nowMs += 400;
      linkEvent();
      expect(hub.projectedEndAt(), isNotNull);

      // The graph itself survived all of it, with no pending paints.
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
    });
  });
}
