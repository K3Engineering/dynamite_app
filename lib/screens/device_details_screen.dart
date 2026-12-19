import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:provider/provider.dart';

import '../models/board_calibration.dart';
import '../models/bt_scan.dart';
import '../models/device_info.dart';
import '../services/ble_link_manager.dart';
import '../services/data_hub.dart';
import '../services/firmware_update_service.dart';
import '../services/rig_state.dart';
import '../status_colors.dart';
import '../widgets/calibration_text.dart';
import '../widgets/empty_placeholder.dart';
import '../widgets/info_cards.dart';
import '../widgets/middle_click_autoscroll.dart';
import '../widgets/wide_layout.dart';
import 'calibration_screen.dart';
import 'firmware_update_screen.dart';

void openDeviceDetails(BuildContext context) {
  Navigator.of(context).push<void>(
    MaterialPageRoute<void>(builder: (_) => const DeviceDetailsScreen()),
  );
}

/// Device-owned identity, connection telemetry, calibration, and firmware.
/// App-wide preferences stay in Settings.
class DeviceDetailsScreen extends StatefulWidget {
  const new({super.key});

  @override
  State<DeviceDetailsScreen> createState() => _DeviceDetailsScreenState();
}

class _DeviceDetailsScreenState extends State<DeviceDetailsScreen> {
  final _scrollController = ScrollController();

  @override
  void dispose() {
    _scrollController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final streaming = context.select<BleLinkManager, bool>(
      (link) => link.linkState == BtLinkState.streaming,
    );
    return Scaffold(
      appBar: AppBar(title: const Text('Device details')),
      body: SafeArea(
        child: streaming ? _buildConnected(context) : _buildDisconnected(),
      ),
    );
  }

  Widget _buildDisconnected() => const Padding(
    padding: EdgeInsets.all(24),
    child: EmptyPlaceholder(
      icon: Icons.bluetooth_disabled,
      title: 'Device disconnected',
      hint: 'Reconnect on the Devices tab to view its details.',
    ),
  );

  Widget _buildConnected(BuildContext context) {
    // Narrow selects: the link manager also notifies for every RSSI poll.
    final deviceInfo = context.select<BleLinkManager, DeviceInfo?>(
      (l) => l.connectedDeviceInfo,
    );
    final negotiatedMtu = context.select<BleLinkManager, int?>(
      (l) => l.negotiatedMtu,
    );
    final minPacketBytes = context.select<BleLinkManager, int?>(
      (l) => l.minAdcPacketBytes,
    );
    final maxPacketBytes = context.select<BleLinkManager, int?>(
      (l) => l.maxAdcPacketBytes,
    );
    final boardCal = context.select<RigState, BoardCalibration?>(
      (r) => r.boardCalibration,
    );

    return LayoutBuilder(
      builder: (context, constraints) => MiddleClickAutoscroll(
        controller: _scrollController,
        child: ListView(
          controller: _scrollController,
          padding: EdgeInsets.symmetric(
            horizontal: contentSideInset(constraints.maxWidth),
            vertical: 16,
          ),
          children: [
            Text('Device info', style: Theme.of(context).textTheme.titleSmall),
            const SizedBox(height: 8),
            // Connect-time setup reads DIS before entering streaming.
            DeviceInfoCard(info: deviceInfo!),
            const SizedBox(height: 16),

            Text(
              'Connection info',
              style: Theme.of(context).textTheme.titleSmall,
            ),
            const SizedBox(height: 8),
            _LiveConnectionInfoCard(
              mtu: negotiatedMtu,
              minPacketBytes: minPacketBytes,
              maxPacketBytes: maxPacketBytes,
            ),
            const SizedBox(height: 16),

            // Tappable whenever a board object is held, invalid included.
            Card(
              child: ListTile(
                title: const Text('Board calibration'),
                subtitle: Text(boardCalibrationStatusLine(boardCal)),
                trailing: boardCal == null
                    ? null
                    : const Icon(Icons.chevron_right),
                onTap: boardCal == null
                    ? null
                    : () => Navigator.of(context).push<void>(
                        MaterialPageRoute<void>(
                          builder: (_) => const CalibrationScreen(),
                        ),
                      ),
              ),
            ),
            const SizedBox(height: 16),
            const _FirmwareCard(),
          ],
        ),
      ),
    );
  }
}

/// The wire facts arrive as constructor params, while the stream rows (uptime,
/// samples lost) are read from [DataHub] on a 1 s ticker: the hub notifies at
/// packet rate, and not at all while a monitoring pause freezes commits.
class _LiveConnectionInfoCard extends StatefulWidget {
  const new({this.mtu, this.minPacketBytes, this.maxPacketBytes});

  final int? mtu;
  final int? minPacketBytes;
  final int? maxPacketBytes;

  @override
  State<_LiveConnectionInfoCard> createState() =>
      _LiveConnectionInfoCardState();
}

class _LiveConnectionInfoCardState extends State<_LiveConnectionInfoCard> {
  Timer? _ticker;

  @override
  void initState() {
    super.initState();
    _ticker = Timer.periodic(const Duration(seconds: 1), (_) {
      if (mounted) setState(() {});
    });
  }

  @override
  void dispose() {
    _ticker?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final hub = context.read<DataHub>();
    final started = hub.streamStartedAt;
    return ConnectionInfoCard(
      mtu: widget.mtu,
      minPacketBytes: widget.minPacketBytes,
      maxPacketBytes: widget.maxPacketBytes,
      uptime: started == null ? null : DateTime.now().difference(started),
      lostSamples: hub.totalLostSamples,
    );
  }
}

class _FirmwareCard extends StatelessWidget {
  const new();

  @override
  Widget build(BuildContext context) {
    final service = context.watch<FirmwareUpdateService>();
    final state = service.checkState;
    final updateAvailable = state is CheckOk && state.result.differsFromDevice;
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final status = theme.extension<StatusColors>()!;
    final (subtitle, failed) = switch (state) {
      CheckNeverRan() => ('Tap to check for updates', false),
      CheckRunning() => ('Checking for updates…', false),
      CheckUnsupported() => ('Unavailable on the demo device', false),
      CheckOk(:final result) when result.target == null => (
        'No release available',
        false,
      ),
      CheckOk(:final result) when result.differsFromDevice => (
        'Update available · ${result.target!.tag}',
        false,
      ),
      CheckOk() => ('Up to date', false),
      CheckFailed() => ('Check failed — tap for details', true),
    };
    // Availability fills the card: the app's "device is in this state, act on
    // it" surface treatment (the connected row and the Live banner). Colors are
    // explicit because the tinted card drops the ListTile's onSurface defaults
    // to unreadable.
    final onContainer = updateAvailable ? status.onStateContainer : null;
    return Card(
      color: updateAvailable ? status.stateContainer : null,
      child: ListTile(
        leading: updateAvailable
            ? Icon(Icons.system_update_alt, color: status.stateAccent)
            : null,
        title: Text('Firmware', style: TextStyle(color: onContainer)),
        subtitle: Text(
          subtitle,
          style: TextStyle(color: failed ? scheme.error : onContainer),
        ),
        trailing: Icon(Icons.chevron_right, color: onContainer),
        onTap: () => openFirmwareUpdate(
          context,
          // The update screen pops first; leave this page too, returning to the
          // Devices tab where the rebooted device will reappear.
          onDone: () => Navigator.of(context).pop(),
        ),
      ),
    );
  }
}
