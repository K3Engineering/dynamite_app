import 'package:material_ui/material_ui.dart';

import '../models/display_unit.dart';

/// Choose the unit used to present a graph and its readings. Selection applies
/// immediately; cancellation means dismissing the dialog without choosing.
Future<void> showDisplayUnitPicker(
  BuildContext context, {
  required DisplayUnit selected,
  required UnitAvailability availability,
  required ValueChanged<DisplayUnit> onSelected,
}) {
  return showDialog<void>(
    context: context,
    builder: (dialogContext) => AlertDialog(
      title: const Text('Display Units'),
      content: SizedBox(
        width: 360,
        child: SingleChildScrollView(
          child: RadioGroup<DisplayUnit>(
            groupValue: selected,
            onChanged: (unit) {
              if (unit == null) return;
              Navigator.of(dialogContext).pop();
              onSelected(unit);
            },
            child: Column(
              mainAxisSize: .min,
              crossAxisAlignment: .start,
              children: [
                for (final force in [true, false]) ...[
                  Text(
                    force ? 'Force' : 'Electrical',
                    style: Theme.of(dialogContext).textTheme.labelMedium,
                  ),
                  const SizedBox(height: 4),
                  for (final unit in DisplayUnit.values.where(
                    (unit) => unit.isForce == force,
                  ))
                    _UnitOption(
                      unit: unit,
                      enabled: unit.isAvailable(availability),
                    ),
                  if (force) const SizedBox(height: 8),
                ],
                const SizedBox(height: 8),
                Text(
                  'Axis prefixes adjust automatically to the plotted range.',
                  style: Theme.of(dialogContext).textTheme.bodySmall?.copyWith(
                    color: Theme.of(dialogContext).colorScheme.onSurfaceVariant,
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    ),
  );
}

class _UnitOption extends StatelessWidget {
  const new({required this.unit, required this.enabled});

  final DisplayUnit unit;
  final bool enabled;

  @override
  Widget build(BuildContext context) {
    final unavailableReason = unit.isForce
        ? 'Requires board calibration and an assigned load cell'
        : 'Requires board calibration data';
    return RadioListTile<DisplayUnit>(
      value: unit,
      enabled: enabled,
      dense: true,
      contentPadding: EdgeInsets.zero,
      title: Text(unit.symbol),
      subtitle: Text(
        enabled ? unit.label : '${unit.label}\n$unavailableReason',
      ),
    );
  }
}
