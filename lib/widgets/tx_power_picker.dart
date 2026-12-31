import 'package:material_ui/material_ui.dart';
import 'package:provider/provider.dart';

import '../services/ble_link_manager.dart';
import '../services/tx_power_protocol.dart';
import 'rssi_indicator.dart';
import 'snackbars.dart';

/// Live status-bar action: native shows the current RSSI, web names the
/// setting directly because web cannot read RSSI.
class TxPowerActionChip extends StatelessWidget {
  const new({
    super.key,
    required this.rssi,
    required this.showRssi,
    required this.onPressed,
  });

  final int? rssi;

  /// Whether to show [rssi] instead of the generic TX-power label.
  final bool showRssi;
  final VoidCallback onPressed;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final labelStyle = theme.textTheme.labelSmall?.copyWith(
      color: colors.onSurface,
    );
    final showSignal = showRssi && rssi != null;
    return Padding(
      padding: const EdgeInsets.only(right: 8),
      child: ActionChip(
        key: const Key('tx-power-button'),
        tooltip: 'Change device TX power',
        visualDensity: .compact,
        padding: const EdgeInsets.symmetric(horizontal: 4),
        backgroundColor: colors.surface,
        side: BorderSide(color: colors.outlineVariant),
        labelStyle: labelStyle,
        label: Row(
          mainAxisSize: .min,
          children: [
            if (showSignal)
              DefaultTextStyle.merge(
                style: labelStyle,
                child: RssiIndicator(
                  rssi: rssi,
                  color: colors.onSurface,
                  size: 14,
                ),
              )
            else
              const Text('TX power'),
            Icon(Icons.arrow_drop_down, size: 16, color: colors.onSurface),
          ],
        ),
        onPressed: onPressed,
      ),
    );
  }
}

/// Read the device's current TX power, let the user pick a supported level,
/// and write it without pausing the live feed.
Future<void> showTxPowerPicker(BuildContext context) async {
  final link = context.read<BleLinkManager>();
  final selected = await showDialog<int>(
    context: context,
    builder: (_) => TxPowerPickerDialog(current: link.readTxPowerDbm()),
  );
  if (selected == null || !context.mounted) return;
  final messenger = ScaffoldMessenger.of(context);
  try {
    await link.setTxPowerDbm(selected);
    if (!context.mounted) return;
    showNoticeSnackBar(messenger, 'TX power set to $selected dBm');
  } catch (error) {
    if (!context.mounted) return;
    showErrorSnackBar(messenger, 'Could not set TX power: $error');
  }
}

@visibleForTesting
class TxPowerPickerDialog extends StatelessWidget {
  const new({required this.current});

  /// Device-reported current level; resolves after the dialog opens.
  final Future<int> current;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return AlertDialog(
      title: const Text('TX power'),
      content: FutureBuilder<int>(
        future: current,
        builder: (context, snapshot) {
          if (snapshot.hasError) {
            return SizedBox(
              width: 280,
              child: Text('Could not read TX power: ${snapshot.error}'),
            );
          }
          final selected = snapshot.data;
          if (selected == null) {
            return const SizedBox(
              width: 280,
              height: 80,
              child: Center(child: CircularProgressIndicator()),
            );
          }
          return SizedBox(
            width: 280,
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxHeight: 360),
              child: SingleChildScrollView(
                child: RadioGroup<int>(
                  groupValue: selected,
                  onChanged: (dbm) {
                    if (dbm != null) Navigator.of(context).pop(dbm);
                  },
                  child: Column(
                    mainAxisSize: .min,
                    crossAxisAlignment: .start,
                    children: [
                      for (final dbm in txPowerLevelsDbm)
                        RadioListTile<int>(
                          key: ValueKey('tx-power-option-$dbm'),
                          value: dbm,
                          dense: true,
                          visualDensity: .compact,
                          contentPadding: const EdgeInsets.symmetric(
                            horizontal: 4,
                          ),
                          title: Text(
                            '$dbm dBm',
                            style: theme.textTheme.bodyMedium,
                          ),
                        ),
                    ],
                  ),
                ),
              ),
            ),
          );
        },
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('Close'),
        ),
      ],
    );
  }
}
