import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'package:dynamite_app/models/analysis_pane.dart';
import 'package:dynamite_app/models/derived_channel.dart';
import 'package:dynamite_app/services/data_hub.dart';
import 'package:dynamite_app/widgets/analysis_pane_bar.dart';
import 'package:dynamite_app/widgets/graph_components.dart';
import 'package:dynamite_app/widgets/graph_view_controls.dart';

void main() {
  testWidgets('analysis moves below zoom only when the controls overflow', (
    tester,
  ) async {
    Future<({Rect analysis, Rect zoom})> pumpAt(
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
                ),
              ),
            ),
          ),
        ),
      );
      expect(tester.takeException(), isNull);
      return (
        analysis: tester.getRect(find.byType(AnalysisPaneBar)),
        zoom: tester.getRect(find.byType(GraphZoomControls)),
      );
    }

    for (final kind in [null, AnalysisPaneKind.fft, AnalysisPaneKind.compare]) {
      final narrow = await pumpAt(360, AnalysisPaneSelection(kind: kind));
      expect(narrow.zoom.bottom, lessThanOrEqualTo(narrow.analysis.top));
      expect(narrow.zoom.right, 360 - kGraphRightSpace);
    }

    final wide = await pumpAt(800, const AnalysisPaneSelection());
    expect(wide.analysis.top, wide.zoom.top);
    expect(wide.zoom.right, 800 - kGraphRightSpace);
  });
}
