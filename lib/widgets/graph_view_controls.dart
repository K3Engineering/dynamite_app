import 'package:material_ui/material_ui.dart';

import '../models/display_unit.dart';
import '../models/graph_data_source.dart';
import 'display_unit_picker.dart';
import 'graph_components.dart';

/// The chrome row below a [GraphWorkspace]: derivative and unit selectors on
/// the left, the zoom-window controls at the right. Shared by live and replay.
class GraphViewControls extends StatelessWidget {
  const new({
    super.key,
    required this.showDerivative,
    required this.onToggleDerivative,
    required this.data,
    required this.ctrl,
    required this.unit,
    required this.onUnitChanged,
    this.onConfigureLoadCells,
  });

  /// Whether the derivative pane is shown.
  final bool showDerivative;
  final VoidCallback onToggleDerivative;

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
    final cs = Theme.of(context).colorScheme;
    final left = Row(
      mainAxisSize: .min,
      children: [
        Tooltip(
          message:
              '${showDerivative ? 'Hide' : 'Show'} dF/dt statistics and graph',
          excludeFromSemantics: true,
          child: FilterChip(
            label: const Text('dF/dt'),
            selected: showDerivative,
            // A checkmark grows this tile by ~26dp on selection; the filled
            // selection tint already carries the state.
            showCheckmark: false,
            onSelected: (_) => onToggleDerivative(),
            visualDensity: .compact,
            labelStyle: Theme.of(context).textTheme.labelSmall?.copyWith(
              color: showDerivative ? cs.onSecondaryContainer : null,
            ),
          ),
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
