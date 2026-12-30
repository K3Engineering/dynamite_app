import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'package:dynamite_app/models/analysis_pane.dart';
import 'package:dynamite_app/models/board_calibration.dart';
import 'package:dynamite_app/models/cell_comparison.dart';
import 'package:dynamite_app/models/derived_channel.dart';
import 'package:dynamite_app/models/display_unit.dart';
import 'package:dynamite_app/models/device_profile.dart';
import 'package:dynamite_app/models/load_cell.dart';
import 'package:dynamite_app/services/data_hub.dart';
import 'package:dynamite_app/widgets/analysis_pane_bar.dart';
import 'package:dynamite_app/widgets/graph_components.dart';

/// Paint smoke tests for the analysis panes: every pane kind renders over
/// real hub data without throwing, and the selector bar edits the
/// selection. No pixel assertions — the point is the paint paths executing
/// end to end.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const channels = kAdcChannelCount;

  /// Same nominal-chain fixture as channel_limits_test.
  const testNominals = ChannelNominals(
    adcFsrV: 1.2,
    afeGain: 101,
    pgaGain: 1,
    excitationV: 4.53,
  );

  /// A hub with the force-plate profile configured and a few seconds of
  /// positive-going tones per channel (positive so the plate ratio has
  /// load to place). [cells] binds the derived channels.
  DataHub hubWithData({bool cells = false}) {
    final hub = DataHub();
    hub.updateMathProfile(MathProfile.forcePlate(const [0, 1, 2, 3]));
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
    if (cells) {
      hub.updateLoadCells([
        for (int i = 0; i < channels; i++)
          const LoadCellProfile(capacityKg: 200, sensitivityMvV: 2),
      ]);
    }
    final frame = Int32List(channels);
    final cpmv = testNominals.countsPerMvV;
    for (var i = 0; i < 3000; i++) {
      for (var ch = 0; ch < channels; ch++) {
        final base = (ch + 2) * 0.3 * cpmv;
        final wobble = 0.02 * cpmv * math.sin(2 * math.pi * 10 * i / 1000);
        frame[ch] =
            (base * (1 + 0.05 * math.sin(2 * math.pi * 0.5 * i / 1000)) +
                    wobble)
                .round();
      }
      hub.addSampleFrame(frame);
    }
    return hub;
  }

  testWidgets('every analysis pane paints over session-like data', (
    tester,
  ) async {
    final semantics = tester.ensureSemantics();
    final hub = hubWithData(cells: true);
    final ctrl = GraphController();

    const variants = <AnalysisPaneSelection>[
      AnalysisPaneSelection(kind: AnalysisPaneKind.derivative),
      AnalysisPaneSelection(kind: AnalysisPaneKind.plate),
      AnalysisPaneSelection(kind: AnalysisPaneKind.compare),
      AnalysisPaneSelection(
        kind: AnalysisPaneKind.compare,
        comparisonMode: ComparisonPlotMode.residual,
      ),
      AnalysisPaneSelection(
        kind: AnalysisPaneKind.compare,
        comparisonFullScaleX: true,
      ),
      AnalysisPaneSelection(kind: AnalysisPaneKind.fft),
      AnalysisPaneSelection(
        kind: AnalysisPaneKind.fft,
        fftN: 4096,
        fftAsd: true,
      ),
    ];

    const semanticLabels = {
      AnalysisPaneKind.plate: 'Two-axis position view below',
      AnalysisPaneKind.compare: 'Load-cell comparison graph below',
    };

    for (final analysis in variants) {
      await tester.pumpWidget(
        MaterialApp(
          home: GraphWorkspace(
            data: hub,
            ctrl: ctrl,
            unit: DisplayUnit.kgf,
            activeChannels: [for (int i = 0; i < kMaxChannelCount; i++) i],
            analysis: analysis,
            onUnitChanged: (_) {},
          ),
        ),
      );
      for (var i = 0; i < 3; i++) {
        await tester.pump(const Duration(milliseconds: 50));
      }
      final semanticLabel = semanticLabels[analysis.kind];
      if (semanticLabel != null) {
        expect(find.bySemanticsLabel(RegExp(semanticLabel)), findsOneWidget);
      }
      expect(
        tester.takeException(),
        isNull,
        reason: 'pane failed to paint: $analysis',
      );
    }

    semantics.dispose();
    await tester.pumpWidget(const SizedBox());
    await tester.pump();
  });

  testWidgets('unbound derived channels keep the panes painting', (
    tester,
  ) async {
    // No load cells: the derived channels can't bind; every pane must say
    // so without throwing (the hardware channels still do).
    final hub = hubWithData();
    await tester.pumpWidget(
      MaterialApp(
        home: GraphWorkspace(
          data: hub,
          ctrl: GraphController(),
          unit: DisplayUnit.mVv,
          activeChannels: const [0, 1, 2, 3],
          analysis: const AnalysisPaneSelection(kind: AnalysisPaneKind.plate),
          onUnitChanged: (_) {},
        ),
      ),
    );
    for (var i = 0; i < 3; i++) {
      await tester.pump(const Duration(milliseconds: 50));
    }
    expect(tester.takeException(), isNull);

    await tester.pumpWidget(const SizedBox());
    await tester.pump();
  });

  testWidgets('the pane bar selects panes and edits their parameters', (
    tester,
  ) async {
    var selection = const AnalysisPaneSelection();
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: StatefulBuilder(
            builder: (context, setState) => AnalysisPaneBar(
              selection: selection,
              onChanged: (s) => setState(() => selection = s),
              mathProfile: MathProfile.forcePlate(const [0, 1, 2, 3]),
            ),
          ),
        ),
      ),
    );

    // FFT params: N and mode (the channels come from the workspace's
    // stats-table selection, not the pane).
    await tester.tap(find.text('FFT'));
    await tester.pump();
    expect(selection.kind, AnalysisPaneKind.fft);
    await tester.tap(find.text('4k'));
    await tester.pump();
    expect(selection.fftN, 4096);
    await tester.tap(find.text('/√Hz'));
    await tester.pump();
    expect(selection.fftAsd, isTrue);

    // Tapping the active pane chip collapses the slot.
    await tester.tap(find.text('FFT'));
    await tester.pump();
    expect(selection.kind, isNull);

    await tester.tap(find.text('Compare'));
    await tester.pump();
    expect(selection.kind, AnalysisPaneKind.compare);
    await tester.tap(find.text('Residual'));
    await tester.pump();
    expect(selection.comparisonMode, ComparisonPlotMode.residual);
    await tester.tap(find.text('±FS X'));
    await tester.pump();
    expect(selection.comparisonFullScaleX, isTrue);

    await tester.tap(find.text('A: CH 0'));
    await tester.pump();
    await tester.tap(find.text('A: CH 2').last);
    await tester.pump();
    expect((selection.comparisonA, selection.comparisonB), (2, 1));

    // Selecting the other pair member swaps instead of producing A == B.
    await tester.tap(find.text('B: CH 1'));
    await tester.pump();
    await tester.tap(find.text('B: CH 2').last);
    await tester.pump();
    expect((selection.comparisonA, selection.comparisonB), (1, 2));

    expect(tester.takeException(), isNull);
  });

  testWidgets('a none math profile hides the Plate chip', (tester) async {
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: AnalysisPaneBar(
            selection: const AnalysisPaneSelection(),
            onChanged: (_) {},
            mathProfile: MathProfile.none(),
          ),
        ),
      ),
    );
    expect(find.text('Plate'), findsNothing);
    expect(find.text('dF/dt'), findsOneWidget);

    expect(tester.takeException(), isNull);
  });
}
