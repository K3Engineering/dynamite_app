import 'package:material_ui/material_ui.dart';

import '../models/display_unit.dart';
import '../status_colors.dart';

/// Choose the unit used to present a graph and its readings. Selection applies
/// immediately; cancellation means dismissing the dialog without choosing.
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
      content: SizedBox(
        width: 320,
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
                Text(
                  force ? 'Force' : 'Electrical',
                  style: Theme.of(dialogContext).textTheme.labelMedium,
                ),
                const SizedBox(height: 4),
                if (force && hasBoardNominals && !hasAnyLoadCell) ...[
                  _NoLoadCellWarning(
                    onConfigure: onConfigureLoadCells == null
                        ? null
                        : () {
                            Navigator.of(dialogContext).pop();
                            onConfigureLoadCells();
                          },
                  ),
                  const SizedBox(height: 6),
                ],
                for (final unit in DisplayUnit.pickerValues.where(
                  (unit) => unit.isForce == force,
                ))
                  _UnitOption(
                    unit: unit,
                    selected: unit == selected,
                    enabled: unit.isAvailable(
                      boardHasNominals: hasBoardNominals,
                    ),
                    onTap: () {
                      Navigator.of(dialogContext).pop();
                      onSelected(unit);
                    },
                  ),
                if (force) const SizedBox(height: 8),
              ],
            ],
          ),
        ),
      ),
    ),
  );
}

class _UnitOption extends StatelessWidget {
  const new({
    required this.unit,
    required this.selected,
    required this.enabled,
    required this.onTap,
  });

  final DisplayUnit unit;
  final bool selected;
  final bool enabled;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    return ListTile(
      key: ValueKey('display-unit-option-${unit.name}'),
      dense: true,
      visualDensity: .compact,
      enabled: enabled,
      selected: selected,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
      selectedTileColor: colors.primary.withValues(alpha: 0.10),
      contentPadding: const EdgeInsets.symmetric(horizontal: 10),
      title: Text(
        unit.symbol,
        style: Theme.of(context).textTheme.bodyMedium?.copyWith(
          fontWeight: selected ? .w600 : .w400,
          color: enabled
              ? colors.onSurface
              : colors.onSurface.withValues(alpha: 0.38),
        ),
      ),
      trailing: selected
          ? Icon(Icons.check, size: 18, color: colors.primary)
          : null,
      onTap: enabled ? onTap : null,
    );
  }
}

class _NoLoadCellWarning extends StatelessWidget {
  const new({this.onConfigure});

  final VoidCallback? onConfigure;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final status = theme.extension<StatusColors>() ?? StatusColors.light;
    final fg = status.onWarningContainer;
    return Container(
      key: const Key('no-load-cell-warning'),
      width: double.infinity,
      padding: const EdgeInsets.all(10),
      decoration: BoxDecoration(
        color: status.warningContainer,
        borderRadius: BorderRadius.circular(8),
      ),
      child: Column(
        crossAxisAlignment: .start,
        children: [
          Row(
            crossAxisAlignment: .start,
            children: [
              Icon(Icons.warning_amber_rounded, size: 18, color: fg),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  'No load cell specs assigned on any channel.',
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: fg,
                    fontWeight: .w600,
                  ),
                ),
              ),
            ],
          ),
          if (onConfigure != null) ...[
            const SizedBox(height: 8),
            Align(
              alignment: .centerRight,
              child: OutlinedButton(
                key: const Key('configure-load-cells-button'),
                style: OutlinedButton.styleFrom(
                  foregroundColor: fg,
                  side: BorderSide(color: fg.withValues(alpha: 0.5)),
                  visualDensity: .compact,
                ),
                onPressed: onConfigure,
                child: const Text('Assign load cells'),
              ),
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
            'Board constants unavailable — raw counts only.',
            style: theme.textTheme.bodySmall?.copyWith(
              color: colors.onSurfaceVariant,
            ),
          ),
        ),
      ],
    );
  }
}
