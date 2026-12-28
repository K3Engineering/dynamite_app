import 'package:material_ui/material_ui.dart';

import '../models/analysis_pane.dart';
import '../models/derived_channel.dart';
import '../models/display_unit.dart';
import '../models/graph_data_source.dart';
import 'analysis_pane_bar.dart';
import 'display_unit_picker.dart';
import 'graph_components.dart';

/// The analysis/unit selectors followed by [GraphZoomControls]. Shared by
/// live and replay.
class GraphViewControls extends StatelessWidget {
  const new({
    super.key,
    required this.selection,
    required this.onPaneChanged,
    required this.mathProfile,
    required this.data,
    required this.ctrl,
    required this.unit,
    required this.onUnitChanged,
    this.onConfigureLoadCells,
  });

  /// The analysis pane slot's selection, displayed by the pane bar.
  final AnalysisPaneSelection selection;
  final ValueChanged<AnalysisPaneSelection> onPaneChanged;

  /// Forwarded to [AnalysisPaneBar]: gates which pane chips exist.
  final MathProfile mathProfile;

  /// The plotted source and its viewport, driven by the zoom controls.
  final GraphDataSource data;
  final GraphController ctrl;

  /// Unit shown by [ChannelStatsTable] and scaled by the graph axes.
  final DisplayUnit unit;
  final ValueChanged<DisplayUnit> onUnitChanged;

  /// Live only; a recording's load-cell snapshot cannot be edited here.
  final VoidCallback? onConfigureLoadCells;

  Future<void> _pickUnit(BuildContext context) => showDisplayUnitPicker(
    context,
    selected: unit,
    hasBoardNominals: data.hasBoardNominals,
    hasAnyLoadCell: data.hasAnyLoadCell,
    onSelected: onUnitChanged,
    onConfigureLoadCells: onConfigureLoadCells,
  );

  @override
  Widget build(BuildContext context) {
    final left = Row(
      mainAxisSize: .min,
      children: [
        AnalysisPaneBar(
          selection: selection,
          onChanged: onPaneChanged,
          mathProfile: mathProfile,
        ),
        const SizedBox(width: 8),
        ActionChip(
          key: const Key('graph-view-unit-button'),
          tooltip: 'Change display unit',
          visualDensity: .compact,
          padding: const EdgeInsets.symmetric(horizontal: 4),
          label: Row(
            mainAxisSize: .min,
            children: [
              Text(
                unit.symbol,
                style: Theme.of(context).textTheme.labelSmall
                    ?.copyWith(fontWeight: .w600),
              ),
              const Icon(Icons.arrow_drop_down, size: 16),
            ],
          ),
          onPressed: () => _pickUnit(context),
        ),
      ],
    );

    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 4),
      child: LayoutBuilder(
        builder: (context, constraints) => FittedBox(
          // One control row is the layout invariant. The natural row fits at
          // normal phone widths; a narrower viewport or a larger OS font
          // scales the entire bar down rather than wrapping or clipping it.
          fit: .scaleDown,
          child: ConstrainedBox(
            constraints: BoxConstraints(minWidth: constraints.maxWidth),
            child: Row(
              mainAxisSize: .min,
              mainAxisAlignment: .spaceBetween,
              children: [
                left,
                const SizedBox(width: 12),
                GraphZoomControls(data: data, ctrl: ctrl),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
