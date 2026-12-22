import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';

import '../models/board_calibration.dart';
import '../services/ble_link_manager.dart';
import '../services/device_session_gate.dart';
import '../services/export_delivery.dart';
import '../services/report_export.dart';
import '../services/rig_state.dart';
import '../widgets/calibration_text.dart';
import '../widgets/calibration_view.dart';
import '../widgets/share_delivery.dart';
import '../widgets/snackbars.dart';

/// The board calibration page: the factory calibration view
/// ([CalibrationView]) plus the export row for the plain-text calibration
/// report.
class CalibrationScreen extends StatefulWidget {
  const new({super.key});

  @override
  State<CalibrationScreen> createState() => _CalibrationScreenState();
}

class _CalibrationScreenState extends State<CalibrationScreen> {
  bool _reverting = false;

  @override
  Widget build(BuildContext context) {
    final board = context.select<RigState, BoardCalibration?>(
      (r) => r.boardCalibration,
    );
    final editor = context.select<DeviceSessionGate, RigEditor?>(
      (g) => g.rigEditor,
    );
    final link = context.read<BleLinkManager>();
    return ValueListenableBuilder<LinkPhase>(
      valueListenable: link.linkPhase,
      builder: (context, _, _) {
        final deviceName = link.connectedDeviceName;
        return Scaffold(
          appBar: AppBar(title: const Text('Board calibration')),
          body: ListView(
            padding: const EdgeInsets.all(16),
            children: [
              // The report needs the chain and (nominal or measured) maps —
              // an unprovisioned unit has nothing to report.
              if (board is ProvisionedBoardCalibration) ...[
                _exportButtons(context, board, deviceName),
                const SizedBox(height: 16),
              ],
              CalibrationView(board: board),
              if (board is ProvisionedBoardCalibration &&
                  board.calGroup?.namespace == CalNamespace.user) ...[
                const SizedBox(height: 16),
                _revertCard(context, editor: editor),
              ],
              // TODO: surface both calibrations side by side (Factory vs User)
              // and/or their per-point delta, instead of only the effective one.
            ],
          ),
        );
      },
    );
  }

  Future<void> _revertUserCalibration(RigEditor editor) async {
    if (_reverting) return;
    final rig = context.read<RigState>();
    if (!rig.hasDeviceDoc) return;
    setState(() => _reverting = true);

    final ok = await editor.revertUserCalibration();
    if (!mounted) return;
    setState(() => _reverting = false);

    // Pushed route stays mounted on link drop; global loss notice owns that
    // failure.
    if (!ok && !rig.hasDeviceDoc) return;
    final messenger = ScaffoldMessenger.of(context);
    if (ok) {
      showNoticeSnackBar(messenger, 'Reverted to the factory calibration');
    } else {
      showErrorSnackBar(messenger, 'Could not revert the calibration');
    }
  }

  /// The way back from a User recalibration: delete it, Factory applies again.
  Widget _revertCard(BuildContext context, {required RigEditor? editor}) {
    final hasDoc = context.select<RigState, bool>((r) => r.hasDeviceDoc);
    final activeEditor = hasDoc && !_reverting ? editor : null;
    return Card(
      child: ListTile(
        enabled: activeEditor != null,
        leading: const Icon(Icons.restore),
        title: const Text('Revert to factory calibration'),
        subtitle: editor == null
            ? const Text(
                'Stop the active recording before reverting to factory '
                'calibration.',
              )
            : const Text(
                'Deletes the recalibration from the device. The factory '
                'calibration applies again.',
              ),
        onTap: activeEditor != null
            ? () => _revertUserCalibration(activeEditor)
            : null,
      ),
    );
  }

  /// The export row.
  Widget _exportButtons(
    BuildContext context,
    ProvisionedBoardCalibration board,
    String deviceName,
  ) {
    // The report's owner label: the link's stored/advertised name, with its
    // device id already applied as the fallback while the link was live.
    final report = calibrationReport(board, deviceName);

    /// Build the report artifact and hand it to one delivery path
    /// (download or share), surfacing the outcome as a snackbar.
    void deliver(ExportDelivery delivery) => runExportAction(
      context,
      () =>
          delivery(calibrationReportArtifact(report, deviceLabel: deviceName)),
      errorTitle: 'Report export',
    );

    return Row(
      children: [
        Expanded(
          child: OutlinedButton.icon(
            onPressed: () => runExportAction(context, () async {
              await Clipboard.setData(ClipboardData(text: report));
              return 'Calibration report copied to clipboard';
            }, errorTitle: 'Report export'),
            icon: const Icon(Icons.copy),
            label: const Text('Copy'),
          ),
        ),
        const SizedBox(width: 12),
        Expanded(
          child: OutlinedButton.icon(
            onPressed: () =>
                deliver(downloadDelivery('Download calibration report')),
            icon: const Icon(Icons.download),
            label: const Text('Download'),
          ),
        ),
        const SizedBox(width: 12),
        Expanded(
          child: OutlinedButton.icon(
            onPressed: fileShareSupportedHere
                ? () => deliver(
                    shareDelivery('Share calibration report', context),
                  )
                : null,
            icon: const Icon(Icons.share),
            label: const Text('Share'),
          ),
        ),
      ],
    );
  }
}
