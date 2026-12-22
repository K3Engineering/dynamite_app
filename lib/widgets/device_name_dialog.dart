import 'package:material_ui/material_ui.dart';
import 'package:provider/provider.dart';

import '../models/device_name.dart';
import '../services/ble_link_manager.dart';
import '../services/device_session_gate.dart';
import 'snackbars.dart';

/// Edit the connected device's stored name. Empty input restores its factory
/// name; the write happens only on Save.
Future<void> showDeviceNameEditor(BuildContext context) {
  final storedName = context.read<BleLinkManager>().connectedStoredDeviceName;
  return showDialog<void>(
    context: context,
    builder: (_) => _DeviceNameEditorDialog(storedName: storedName),
  );
}

class _DeviceNameEditorDialog extends StatefulWidget {
  const new({required this.storedName});

  final String? storedName;

  @override
  State<_DeviceNameEditorDialog> createState() =>
      _DeviceNameEditorDialogState();
}

class _DeviceNameEditorDialogState extends State<_DeviceNameEditorDialog> {
  late final TextEditingController _controller = TextEditingController(
    text: widget.storedName ?? '',
  );
  bool _saving = false;

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  Future<void> _save(LinkMaintenance maintenance) async {
    final link = context.read<BleLinkManager>();
    setState(() => _saving = true);
    final ok = await maintenance.setDeviceName(_controller.text);
    if (!mounted) return;
    if (ok) {
      Navigator.of(context).pop();
      return;
    }
    setState(() => _saving = false);
    if (link.isStreaming) {
      // A dead link already produced its own lost/discard notices.
      showErrorSnackBar(
        ScaffoldMessenger.of(context),
        'Could not save the device name.',
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final maintenance = context.select<DeviceSessionGate, LinkMaintenance?>(
      (g) => g.maintenance,
    );
    return ValueListenableBuilder<LinkPhase>(
      valueListenable: context.read<BleLinkManager>().linkPhase,
      builder: (context, phase, _) {
        final streaming = phase is StreamingPhase;
        final trimmed = _controller.text.trim();
        final dirty = trimmed != (widget.storedName ?? '');
        final invalid = trimmed.isNotEmpty && !isValidDeviceName(trimmed);
        final enabled = streaming && maintenance != null && !_saving;
        final saveMaintenance = enabled && dirty && !invalid
            ? maintenance
            : null;

        return AlertDialog(
          title: const Text('Device name'),
          content: TextField(
            controller: _controller,
            autofocus: true,
            maxLength: deviceNameMaxLength,
            enabled: enabled,
            onChanged: (_) => setState(() {}),
            decoration: InputDecoration(
              border: const OutlineInputBorder(),
              counterText: '',
              helperText: maintenance == null
                  ? 'Stop the active recording to rename the device.'
                  : streaming
                  ? 'Empty reverts to the factory name.'
                  : 'Reconnect to the device to rename it.',
              errorText: invalid
                  ? 'Up to $deviceNameMaxLength characters: start with a '
                        "letter or digit, then letters, digits, spaces or . _ ( ) - '"
                  : null,
            ),
          ),
          actions: [
            TextButton(
              onPressed: _saving ? null : () => Navigator.of(context).pop(),
              child: const Text('Cancel'),
            ),
            FilledButton(
              key: const Key('device_name_save'),
              onPressed: saveMaintenance != null
                  ? () => _save(saveMaintenance)
                  : null,
              child: Text(_saving ? 'Saving…' : 'Save to device'),
            ),
          ],
        );
      },
    );
  }
}
