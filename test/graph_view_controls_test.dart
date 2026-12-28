import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'package:dynamite_app/models/analysis_pane.dart';
import 'package:dynamite_app/models/derived_channel.dart';
import 'package:dynamite_app/services/data_hub.dart';
import 'package:dynamite_app/widgets/analysis_pane_bar.dart';
import 'package:dynamite_app/widgets/graph_components.dart';
import 'package:dynamite_app/widgets/graph_view_controls.dart';

void main() {
  testWidgets('every pane keeps its controls within the viewport', (
    tester,
  ) async {
    Future<({Rect analysis, Rect unit, Rect zoom})> pumpAt(
      double width,
      AnalysisPaneSelection selection,
    ) async {
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SingleChildScrollView(
              child: SizedBox(
                width: width,
                child: GraphViewControls(
                  selection: selection,
                  onPaneChanged: (_) {},
                  mathProfile: MathProfile.forcePlate(const [0, 1, 2, 3]),
                  data: DataHub(),
                  ctrl: GraphController(),
                  unit: .raw,
                  onUnitChanged: (_) {},
                ),
              ),
            ),
          ),
        ),
      );
      expect(tester.takeException(), isNull);
      return (
        analysis: tester.getRect(find.byType(AnalysisPaneBar)),
        unit: tester.getRect(find.byKey(const Key('graph-view-unit-button'))),
        zoom: tester.getRect(find.byType(GraphZoomControls)),
      );
    }

    for (final width in [360.0, 800.0]) {
      for (final kind in [
        null,
        AnalysisPaneKind.fft,
        AnalysisPaneKind.compare,
      ]) {
        final rects = await pumpAt(width, AnalysisPaneSelection(kind: kind));
        for (final rect in [rects.analysis, rects.unit, rects.zoom]) {
          expect(rect.left, greaterThanOrEqualTo(0));
          expect(rect.right, lessThanOrEqualTo(width));
        }
      }
    }
  });
}
