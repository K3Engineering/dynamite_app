import 'package:material_ui/material_ui.dart';

import '../models/display_unit.dart';
import '../status_colors.dart';

/// Choose the unit used to present graphs and their channel statistics.
/// Selection applies immediately; cancellation means dismissing the dialog.
///
/// All units stay selectable even when the data source can't convert some of
/// them: the picker isn't a separate availability policy. An already-selected
/// unplottable unit shows its reason at the plot with a one-tap fix, and the
/// warnings here preview that same reason before switching to it.
Future<void> showDisplayUnitPicker(
  BuildContext context, {
  required DisplayUnit selected,
  required bool hasBoardNominals,
  required bool hasAnyLoadCell,
  required ValueChanged<DisplayUnit> onSelected,
  VoidCallback? onConfigureLoadCells,
}) {
  return showDialog<void>(
    context: context,
    builder: (dialogContext) => AlertDialog(
      title: const Text('Display Units'),
      // The two section groups stack vertically: at 320dp each row is a
      // symbol plus its full meaning, rather than abbreviation-only buttons.
      content: SizedBox(
        width: 340,
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: .min,
            crossAxisAlignment: .start,
            children: [
              if (!hasBoardNominals) ...[
                const _BoardUnavailableNotice(),
                const SizedBox(height: 12),
              ],
              for (final force in [true, false]) ...[
                _UnitSection(
                  force: force,
                  selected: selected,
                  highlightNoCell: force && hasBoardNominals && !hasAnyLoadCell,
                  onSelected: (unit) {
                    Navigator.of(dialogContext).pop();
                    onSelected(unit);
                  },
                  onConfigureLoadCells: onConfigureLoadCells == null
                      ? null
                      : () {
                          Navigator.of(dialogContext).pop();
                          onConfigureLoadCells();
                        },
                ),
                if (force) const SizedBox(height: 12),
              ],
            ],
          ),
        ),
      ),
    ),
  );
}

/// One unit family's radio group. When no channel has load-cell specs the
/// FORCE container itself is tinted (not just a detached note): the whole
/// family's rows are affected, while electrical units below remain unaffected.
class _UnitSection extends StatelessWidget {
  const new({
    required this.force,
    required this.selected,
    required this.highlightNoCell,
    required this.onSelected,
    required this.onConfigureLoadCells,
  });

  final bool force;
  final DisplayUnit selected;
  final bool highlightNoCell;
  final ValueChanged<DisplayUnit> onSelected;
  final VoidCallback? onConfigureLoadCells;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final status = theme.extension<StatusColors>() ?? StatusColors.light;
    return Container(
      key: highlightNoCell ? const Key('no-load-cell-warning') : null,
      decoration: highlightNoCell
          ? BoxDecoration(
              color: status.warningContainer.withValues(alpha: 0.13),
              border: Border(
                left: BorderSide(color: status.warningContainer, width: 3),
              ),
              borderRadius: BorderRadius.circular(8),
            )
          : null,
      padding: highlightNoCell
          ? const EdgeInsets.symmetric(vertical: 4)
          : EdgeInsets.zero,
      child: Material(
        // RadioListTile draws ink on its nearest Material, so the translucent
        // section tint must sit *outside* that Material rather than cover it.
        type: .transparency,
        child: RadioGroup<DisplayUnit>(
          groupValue: selected.isForce == force ? selected : null,
          onChanged: (unit) {
            if (unit != null) onSelected(unit);
          },
          child: Column(
            mainAxisSize: .min,
            crossAxisAlignment: .start,
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(12, 6, 8, 4),
                child: Text(
                  force ? 'Force' : 'Electrical',
                  style: theme.textTheme.labelMedium,
                ),
              ),
              if (highlightNoCell)
                _NoLoadCellNotice(onConfigure: onConfigureLoadCells),
              for (final unit in DisplayUnit.pickerValues.where(
                (u) => u.isForce == force,
              ))
                RadioListTile<DisplayUnit>(
                  key: ValueKey('display-unit-option-${unit.name}'),
                  value: unit,
                  dense: true,
                  visualDensity: .compact,
                  contentPadding: const EdgeInsets.only(left: 10, right: 8),
                  title: Text(
                    unit.symbol,
                    style: theme.textTheme.bodyLarge?.copyWith(
                      fontWeight: .w600,
                    ),
                  ),
                  subtitle: Text(
                    unit.label,
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: theme.colorScheme.onSurfaceVariant,
                    ),
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }
}

class _NoLoadCellNotice extends StatelessWidget {
  const new({this.onConfigure});

  final VoidCallback? onConfigure;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final status = theme.extension<StatusColors>() ?? StatusColors.light;
    // Text on the soft tint is onSurface (dark-mode safe), not a fixed black.
    final text = theme.textTheme.bodySmall?.copyWith(
      color: theme.colorScheme.onSurface,
    );
    return Padding(
      key: const Key('no-load-cell-notice'),
      padding: const EdgeInsets.fromLTRB(12, 8, 10, 6),
      child: Row(
        children: [
          Icon(
            Icons.warning_amber_rounded,
            size: 18,
            color: status.warningContainer,
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Text('No load cell specs on any channel', style: text),
          ),
          if (onConfigure != null) ...[
            const SizedBox(width: 8),
            OutlinedButton(
              key: const Key('configure-load-cells-button'),
              style: OutlinedButton.styleFrom(
                visualDensity: .compact,
                tapTargetSize: .shrinkWrap,
                padding: const EdgeInsets.symmetric(horizontal: 10),
              ),
              onPressed: onConfigure,
              child: const Text('Assign'),
            ),
          ],
        ],
      ),
    );
  }
}

class _BoardUnavailableNotice extends StatelessWidget {
  const new();

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    return Row(
      key: const Key('board-unavailable-notice'),
      children: [
        Icon(Icons.info_outline, size: 16, color: colors.onSurfaceVariant),
        const SizedBox(width: 8),
        Expanded(
          child: Text(
            'Board constants unavailable — converted units need board\n'
            'calibration. Raw always converts.',
            style: theme.textTheme.bodySmall?.copyWith(
              color: colors.onSurfaceVariant,
            ),
          ),
        ),
      ],
    );
  }
}
