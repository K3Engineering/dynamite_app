import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:material_ui/material_ui.dart';
import 'package:provider/provider.dart';
import 'package:universal_ble/universal_ble.dart';

import '../models/bt_scan.dart';
import '../services/ble_link_manager.dart';
import '../services/demo_device.dart';
import '../services/device_session_gate.dart';
import '../services/feed_health_tracker.dart';
import '../services/rig_state.dart';
import '../utils/edge_watcher.dart';
import '../utils/format.dart';
import '../widgets/bt_icon.dart';
import '../widgets/device_name_dialog.dart';
import '../widgets/empty_placeholder.dart';
import '../widgets/feed_health_indicator.dart';
import '../widgets/firmware_update_notice.dart';
import '../widgets/middle_click_autoscroll.dart';
import '../widgets/rig_slots_section.dart';
import '../widgets/rssi_indicator.dart';
import '../widgets/section_header.dart';
import '../widgets/snackbars.dart';
import '../status_colors.dart';
import '../widgets/wide_layout.dart';
import 'device_details_screen.dart';
import 'firmware_update_screen.dart';
import 'load_cell_wiring_screen.dart';

class DevicesTab extends StatefulWidget {
  const new({super.key, this.isVisible = true});

  /// Whether this tab is currently shown in [AppShell]'s IndexedStack. Drives
  /// the 1 s relative-age refresh timer for discovered device rows.
  final bool isVisible;

  @override
  State<DevicesTab> createState() => _DevicesTabState();
}

class _DevicesTabState extends State<DevicesTab> {
  final _scrollController = ScrollController();
  late final BleLinkManager _bt = context.read<BleLinkManager>();
  late final Listenable _linkAndDirectory = Listenable.merge([
    _bt.directory,
    _bt.linkPhase,
  ]);
  late final EdgeWatcher<bool> _freshnessWatcher;
  Timer? _freshnessTimer;

  @override
  void initState() {
    super.initState();
    _freshnessWatcher = EdgeWatcher<bool>(
      sources: [_bt.directory],
      now: () => widget.isVisible && _bt.directory.value.devices.isNotEmpty,
      seed: false,
      effect: _setFreshnessRunning,
    );
    _freshnessWatcher.check();
  }

  @override
  void didUpdateWidget(DevicesTab oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.isVisible != widget.isVisible) {
      _freshnessWatcher.check();
    }
  }

  void _setFreshnessRunning(bool running) {
    if (running) {
      _freshnessTimer = Timer.periodic(const Duration(seconds: 1), (_) {
        if (mounted) setState(() {});
      });
    } else {
      _freshnessTimer?.cancel();
      _freshnessTimer = null;
    }
  }

  @override
  void dispose() {
    _freshnessWatcher.dispose();
    _freshnessTimer?.cancel();
    _freshnessTimer = null;
    _scrollController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final gate = context.watch<DeviceSessionGate>();
    final maintenance = gate.maintenance;
    final scheme = Theme.of(context).colorScheme;
    final status = Theme.of(context).extension<StatusColors>()!;

    return ListenableBuilder(
      listenable: _linkAndDirectory,
      builder: (context, _) {
        final bt = _bt;
        final directory = bt.directory.value;
        final devices = directory.devices;
        final activeId = bt.activeDeviceId;
        final nowMs = bt.nowMs;
        // The top indicator reflects adapter/scan state only; link state lives
        // on the rows.
        final visual = btAdapterScanVisual(
          availability: directory.bluetoothState,
          isScanning: directory.isScanning,
          hasConnectableDevices: devices.isNotEmpty && !bt.linkBusy,
          isWeb: bt.isWeb,
          status: status,
          colors: scheme,
        );

        final isEmpty = devices.isEmpty;
        final showEmptyBlock = isEmpty && !directory.isScanning;

        final indicatorMode = topIndicatorMode(
          availability: directory.bluetoothState,
          isScanning: directory.isScanning,
          emptyBlockVisible: showEmptyBlock,
        );

        // Rows are resolved once, as device+visual pairs: the stale/fresh
        // split and the row widgets read the same visual instead of a keyed
        // lookup.
        final rows = [
          for (final d in devices)
            (
              device: d,
              visual: inactiveRowVisual(
                scanRssi: d.rssi,
                scanTs: d.timestamp,
                lastAliveMs: bt.lastAliveMs(d.deviceId),
                nowMs: nowMs,
                supportsScanRssi: bt.supportsScanRssi,
                // Transient beats history: the reconnect embargo outranks the
                // last outcome.
                reconnectHint: bt.reconnectPendingFor(d.deviceId)
                    ? 'Waiting after disconnect…'
                    : null,
                failureHint: switch (bt.outcomeFor(d.deviceId)) {
                  ConnectRefused(:final kind) => connectFailureHint(
                    kind,
                    isWeb: bt.isWeb,
                  ),
                  SetupFailed(:final detail) => 'Setup failed: $detail',
                  Disconnected(:final error) => 'Disconnected: $error',
                  null => null,
                },
                status: status,
                colors: scheme,
              ),
            ),
        ];
        // Fresh keep scan order, stale sink and sort by recency; the active row
        // is never stale.
        final freshRows = <_DeviceRow>[];
        final staleRows = <_DeviceRow>[];
        for (final row in rows) {
          final stale =
              row.device.deviceId != activeId &&
              row.visual.mood == InactiveRowMood.stale;
          (stale ? staleRows : freshRows).add(row);
        }
        staleRows.sort(
          (a, b) => compareStaleRowsByRecency(
            bt.lastAliveMs(a.device.deviceId),
            bt.lastAliveMs(b.device.deviceId),
          ),
        );

        return SafeArea(
          child: LayoutBuilder(
            builder: (context, constraints) => MiddleClickAutoscroll(
              controller: _scrollController,
              child: ListView(
                controller: _scrollController,
                padding: EdgeInsets.symmetric(
                  horizontal: contentSideInset(constraints.maxWidth),
                  vertical: 16,
                ),
                children: [
                  Text(
                    'Devices',
                    style: Theme.of(context).textTheme.headlineSmall,
                  ),
                  const SizedBox(height: 16),

                  const SectionHeader('BLE devices'),
                  const SizedBox(height: 8),

                  Padding(
                    padding: const EdgeInsets.only(left: 4, right: 28),
                    child: Row(
                      children: [
                        Expanded(
                          child: BluetoothIndicator(
                            visual: visual,
                            mode: indicatorMode,
                          ),
                        ),
                        const SizedBox(width: 12),
                        SizedBox(
                          width: deviceActionButtonWidth,
                          child: FilledButton(
                            onPressed: directory.isScanning
                                ? () => _runScanAction(context, bt.stopScan)
                                : maintenance != null && bt.canStartScan
                                ? () => _runScanAction(
                                    context,
                                    maintenance.startScan,
                                  )
                                : null,
                            child: Text(directory.isScanning ? 'Stop' : 'Scan'),
                          ),
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(height: 8),

                  if (showEmptyBlock)
                    _buildEmptyBlock(
                      visual,
                      directory.bluetoothState,
                      bt.isWeb,
                    ),

                  // The active row is found in the scan list, which no path
                  // clears while a link is up.
                  for (final row in [...freshRows, ...staleRows])
                    row.device.deviceId == activeId
                        ? _ActiveDeviceRow(
                            name: bt.connectedDeviceName,
                            model: bt.connectedDeviceInfo?.model,
                            linkState: bt.linkState,
                            telemetry: bt.telemetry,
                            onDisconnect: bt.disconnectSelectedDevice,
                            // Already on Devices, the tab a completed flash
                            // lands on, so "Done" has nowhere to jump.
                            onReviewUpdate: () =>
                                openFirmwareUpdate(context, onDone: () {}),
                          )
                        : _InactiveDeviceRow(
                            name: row.device.name ?? 'Unknown device',
                            visual: row.visual,
                            canConnect: bt.canConnectTo(row.device.deviceId),
                            onConnect: () => _connectWithFeedback(
                              () => bt.connectToDevice(row.device.deviceId),
                              row.device.name ?? 'device',
                            ),
                          ),
                  const SizedBox(height: 16),

                  // Demo devices section.
                  const SectionHeader('Demo devices'),
                  const SizedBox(height: 8),
                  if (activeId == demoDeviceId)
                    _ActiveDeviceRow(
                      name: bt.connectedDeviceName,
                      icon: Icons.science,
                      model: bt.connectedDeviceInfo?.model,
                      linkState: bt.linkState,
                      telemetry: null,
                      onDisconnect: bt.disconnectSelectedDevice,
                      onReviewUpdate: () =>
                          openFirmwareUpdate(context, onDone: () {}),
                    )
                  else
                    _InactiveDeviceRow(
                      name: 'Demo Device',
                      visual: (
                        mood: .normal,
                        icon: Icons.science,
                        iconColor: Colors.teal,
                        subtitle: 'Simulated data — no hardware',
                        subtitleColor: null,
                        cardColor: null,
                        titleColor: null,
                      ),
                      canConnect: bt.canConnectTo(demoDeviceId),
                      onConnect: () => _connectWithFeedback(
                        bt.connectToDemoDevice,
                        'Demo Device',
                      ),
                    ),
                  const SizedBox(height: 16),

                  const SectionHeader('Load cells'),
                  const SizedBox(height: 8),
                  Card(
                    child: ListTile(
                      leading: Icon(Icons.cable, color: scheme.outline),
                      title: const Text('Load cell wiring'),
                      subtitle: const Text(
                        'Terminal block pinout and connector guide',
                      ),
                      trailing: const Icon(Icons.chevron_right),
                      onTap: () => Navigator.of(context).push<void>(
                        MaterialPageRoute<void>(
                          builder: (_) => const LoadCellWiringScreen(),
                        ),
                      ),
                    ),
                  ),
                  if (bt.linkState == BtLinkState.streaming) ...[
                    const SizedBox(height: 16),
                    RigSlotsSection(
                      rig: context.read<RigState>(),
                      editor: gate.rigEditor,
                    ),
                  ],
                ],
              ),
            ),
          ),
        );
      },
    );
  }

  /// The state-aware empty block.
  Widget _buildEmptyBlock(
    BtStatusVisual visual,
    AvailabilityState availability,
    bool isWeb,
  ) {
    final (title, hint) = switch (availability) {
      .poweredOn => (
        'No devices found',
        'Tap Scan to search for nearby devices',
      ),
      .poweredOff => (visual.label, 'Turn on Bluetooth to find devices'),
      .unauthorized => (
        visual.label,
        'Grant Bluetooth permission to find devices',
      ),
      .unsupported => (visual.label, unsupportedHint(isWeb: isWeb)),
      .unknown ||
      .resetting => (visual.label, 'This should only take a moment'),
    };
    final poweredOn = availability == AvailabilityState.poweredOn;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 24),
      child: EmptyPlaceholder(
        icon: poweredOn ? Icons.bluetooth_searching : visual.icon,
        // Neutral for the not-a-failure "no devices found"; the failure
        // modes keep the visual's semantic color.
        color: poweredOn ? null : visual.color,
        title: title,
        hint: hint,
      ),
    );
  }
}

/// Map a connect-failure [kind] to the per-row hint.
String connectFailureHint(ConnectFailureKind kind, {required bool isWeb}) =>
    switch (kind) {
      .failed => isWeb ? "Couldn't connect — tap Scan and pick it again" : "Couldn't connect — check that it's on, nearby, and not connected to another device",
      .timeout => 'Timed out — check that the device is on, nearby, and not connected to another device',
    };

/// The empty block's hint for [AvailabilityState.unsupported], per platform.
String unsupportedHint({required bool isWeb}) => isWeb
    ? "This browser doesn't support Web Bluetooth.\n"
          'Use one of these instead:\n'
          '• Windows / macOS: Chrome, Edge, or native app\n'
          '• Android: Chrome or native app\n'
          '• iOS / iPadOS: Bluefy browser or native app'
    : 'No Bluetooth hardware detected on this device. Connect a USB Bluetooth adapter or use another device.';

/// The liveness subtitle for inactive BLE rows (RSSI when fresh, else "Last
/// seen" age).
@visibleForTesting
({String text, bool stale})? bleRowSubtitle({
  required int? scanRssi,
  required int? scanTs,
  required int? lastAliveMs,
  required int nowMs,
  required bool supportsScanRssi,
}) {
  final rssiText = scanRssi == null ? null : 'RSSI: $scanRssi dBm';
  final stamp = lastAliveMs;
  if (stamp == null) {
    final text = rssiText ?? (supportsScanRssi ? 'RSSI: --' : null);
    return text == null ? null : (text: text, stale: false);
  }
  final age = Duration(milliseconds: nowMs - stamp);
  final stale = age > BleLinkManager.deviceStaleAfter;
  final advertFresh =
      scanTs != null &&
      Duration(milliseconds: nowMs - scanTs) <= BleLinkManager.deviceStaleAfter;
  if (!stale && supportsScanRssi && advertFresh) {
    return (text: rssiText ?? 'RSSI: --', stale: false);
  }
  // One label on both platforms; "Last connected" read wrong for a stamp taken
  // at disconnect time.
  return (text: 'Last seen ${formatRelativeAge(age)}', stale: stale);
}

/// Stale rows: most recently seen first. A null stamp (defensive) sinks.
@visibleForTesting
int compareStaleRowsByRecency(int? aAliveMs, int? bAliveMs) =>
    (bAliveMs ?? 0).compareTo(aAliveMs ?? 0);

/// An inactive row's device and its already-resolved visual (see
/// [inactiveRowVisual]).
typedef _DeviceRow = ({DiscoveredDevice device, InactiveRowVisual visual});

/// Grouping and dimming state of an inactive row (see [inactiveRowVisual]).
@visibleForTesting
enum InactiveRowMood { normal, stale, failed }

/// An inactive row's resolved visual; null colors mean "theme default".
@visibleForTesting
typedef InactiveRowVisual = ({
  InactiveRowMood mood,
  IconData icon,
  Color iconColor,
  String? subtitle,
  Color? subtitleColor,
  Color? cardColor,
  Color? titleColor,
});

/// Shared action-button width, sized to fit "Disconnecting…".
@visibleForTesting
const double deviceActionButtonWidth = 136;

/// Card width below which the active row moves its buttons onto their own row.
/// Approximate: fixed chrome and both action buttons take ~306px, leaving
/// ~214px for the name and status text.
const double _activeRowSingleRowWidth = 520;

/// Map platform/liveness/failure state to the inactive row's visual.
@visibleForTesting
InactiveRowVisual inactiveRowVisual({
  required int? scanRssi,
  required int? scanTs,
  required int? lastAliveMs,
  required int nowMs,
  required bool supportsScanRssi,
  required String? reconnectHint,
  required String? failureHint,
  required StatusColors status,
  required ColorScheme colors,
}) {
  // Web only: a just-disconnected device not ready to reconnect. Not an error,
  // and the mood stays normal so it keeps fresh-group ordering.
  if (reconnectHint != null) {
    return (
      mood: .normal,
      icon: Icons.bluetooth_searching,
      iconColor: status.linkActive,
      subtitle: reconnectHint,
      subtitleColor: null,
      cardColor: null,
      titleColor: null,
    );
  }
  final freshness = bleRowSubtitle(
    scanRssi: scanRssi,
    scanTs: scanTs,
    lastAliveMs: lastAliveMs,
    nowMs: nowMs,
    supportsScanRssi: supportsScanRssi,
  );
  final stale = freshness?.stale ?? false;
  if (failureHint != null) {
    final failureColor = stale
        ? colors.onSurface.withValues(alpha: 0.38)
        : colors.error;
    return (
      mood: stale ? .stale : .failed,
      icon: Icons.error_outline,
      iconColor: failureColor,
      subtitle: failureHint,
      subtitleColor: failureColor,
      cardColor: stale ? colors.surfaceContainerHighest : null,
      titleColor: stale ? failureColor : null,
    );
  }
  if (stale) {
    final dim = colors.onSurface.withValues(alpha: 0.38);
    return (
      mood: .stale,
      icon: Icons.bluetooth,
      iconColor: dim,
      subtitle: freshness!.text,
      subtitleColor: dim,
      cardColor: colors.surfaceContainerHighest,
      titleColor: dim,
    );
  }
  return (
    mood: .normal,
    icon: Icons.bluetooth,
    iconColor: colors.outline,
    subtitle: freshness?.text,
    subtitleColor: null,
    cardColor: null,
    titleColor: null,
  );
}

/// Run a connect attempt; failures surface as a per-row marker, so this only
/// logs the detail.
Future<void> _connectWithFeedback(
  Future<void> Function() connect,
  String deviceName,
) async {
  try {
    await connect();
  } catch (e) {
    debugPrint('Connect to $deviceName failed: $e');
  }
}

/// Run a scan action, surfacing a genuine start failure as a snackbar. Web
/// picker dismissals are already swallowed by the manager.
Future<void> _runScanAction(
  BuildContext context,
  Future<void> Function() action,
) async {
  try {
    await action();
  } catch (e) {
    debugPrint('Scan toggle failed: $e');
    if (context.mounted) {
      showErrorSnackBar(
        ScaffoldMessenger.of(context),
        'Failed to start scan: $e',
      );
    }
  }
}

/// An inactive device row, declarative over a precomputed [InactiveRowVisual].
/// The Connect button stays enabled across moods and is disabled only per
/// [canConnect].
class _InactiveDeviceRow extends StatelessWidget {
  const new({
    required this.name,
    required this.visual,
    required this.canConnect,
    required this.onConnect,
  });

  final String name;

  final InactiveRowVisual visual;

  /// From [BleLinkManager.canConnectTo].
  final bool canConnect;

  final VoidCallback onConnect;

  @override
  Widget build(BuildContext context) {
    final subtitle = visual.subtitle;
    return Card(
      color: visual.cardColor,
      child: ListTile(
        leading: Icon(visual.icon, color: visual.iconColor),
        title: Text(
          name,
          style: visual.titleColor == null
              ? null
              : TextStyle(color: visual.titleColor),
        ),
        subtitle: subtitle == null
            ? null
            : Text(
                subtitle,
                // Merges over the tile's subtitle style, overriding only color.
                style: visual.subtitleColor == null
                    ? null
                    : TextStyle(color: visual.subtitleColor),
              ),
        // Fixed width: same column/shape as the Scan and Disconnect buttons
        // (see [deviceActionButtonWidth]).
        trailing: SizedBox(
          width: deviceActionButtonWidth,
          child: FilledButton(
            onPressed: canConnect ? onConnect : null,
            child: const Text('Connect'),
          ),
        ),
      ),
    );
  }
}

/// Active-row button chrome on [StatusColors.stateContainer]; reduced padding
/// fits the labels.
ButtonStyle activeRowActionButtonStyle({required Color color}) =>
    OutlinedButton.styleFrom(
      foregroundColor: color,
      disabledForegroundColor: color.withValues(alpha: 0.5),
      padding: const EdgeInsets.symmetric(horizontal: 12),
    ).copyWith(
      side: WidgetStateProperty.resolveWith(
        (states) => BorderSide(
          color: states.contains(WidgetState.disabled)
              ? color.withValues(alpha: 0.5)
              : color,
        ),
      ),
    );

/// Horizontal padding inside [_DeviceNameChip]; subtracted from the icon-to-text
/// gap and mirrored on the subtitle so the chip's tint breathes left of the
/// glyphs while both text columns still start at [ListTile]'s title X.
const double _nameChipHorizontalPadding = 6;

/// Intrinsic-width pill that opens [showDeviceNameEditor].
class _DeviceNameChip extends StatelessWidget {
  const new({required this.name, required this.enabled});

  final String name;
  final bool enabled;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final onContainer = theme.extension<StatusColors>()!.onStateContainer;
    return Semantics(
      button: true,
      enabled: enabled,
      label: 'Edit device name',
      child: Tooltip(
        message: 'Edit device name',
        child: Material(
          color: onContainer.withValues(alpha: enabled ? 0.12 : 0.0),
          borderRadius: BorderRadius.circular(6),
          clipBehavior: .antiAlias,
          child: InkWell(
            key: const Key('edit_device_name'),
            onTap: enabled ? () => showDeviceNameEditor(context) : null,
            child: Padding(
              padding: const EdgeInsets.symmetric(
                horizontal: _nameChipHorizontalPadding,
                vertical: 3,
              ),
              child: Row(
                mainAxisSize: .min,
                children: [
                  Flexible(
                    child: Text(
                      name,
                      maxLines: 1,
                      overflow: .ellipsis,
                      style: theme.textTheme.bodyLarge?.copyWith(
                        color: onContainer,
                        fontWeight: .w600,
                      ),
                    ),
                  ),
                  const SizedBox(width: 6),
                  Icon(
                    Icons.edit_outlined,
                    size: 15,
                    color: onContainer.withValues(alpha: enabled ? 0.85 : 0.5),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// The active device row. Built without [ListTile] so [_DeviceNameChip]'s
/// vertical padding cannot trip [ListTile]'s baseline-overflow fallback.
class _ActiveDeviceRow extends StatelessWidget {
  const new({
    required this.name,
    this.icon,
    this.model,
    required this.linkState,
    required this.telemetry,
    required this.onDisconnect,
    required this.onReviewUpdate,
  });

  final String name;

  /// Leading icon override; null uses the state-driven Bluetooth icon.
  final IconData? icon;

  /// The device model from the connect-time DIS read; null until it lands.
  final String? model;

  final BtLinkState linkState;

  /// Live RSSI source; null for simulated devices.
  final ValueListenable<LinkTelemetryView?>? telemetry;

  final VoidCallback onDisconnect;

  /// Opens the firmware update screen from the notice line.
  final VoidCallback onReviewUpdate;

  Widget _buildSubtitle(
    ThemeData theme,
    BtStatusVisual visual,
    Color subtitleColor,
    int? rssi,
  ) => Text.rich(
    // One Text.rich with only the bars glyph in a WidgetSpan keeps the dBm
    // text on the paragraph's alphabetic baseline and lets narrow viewports
    // wrap cleanly at word boundaries.
    style: theme.textTheme.bodyMedium?.copyWith(color: subtitleColor),
    TextSpan(
      children: [
        TextSpan(text: visual.label),
        if (model != null) TextSpan(text: ' • $model'),
        if (rssi != null) ...[
          const TextSpan(text: ' • '),
          WidgetSpan(
            alignment: .middle,
            child: Icon(rssiIcon(rssi), size: 15, color: subtitleColor),
          ),
          TextSpan(text: '\u00A0$rssi\u00A0dBm'),
        ],
      ],
    ),
  );

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final status = theme.extension<StatusColors>()!;
    final visual = btActiveLinkVisual(linkState: linkState, status: status);
    final onContainer = status.onStateContainer;
    final subtitleColor = onContainer.withValues(alpha: 0.85);
    final isConnecting = linkState == BtLinkState.connecting;
    final isDisconnecting = linkState == BtLinkState.disconnecting;
    final isStreaming = linkState == BtLinkState.streaming;
    final telemetryListenable = telemetry;

    // Match M3 ListTile's effective horizontalTitleGap (16 + density.dx * 2)
    // once [_nameChipHorizontalPadding] is added back inside the column.
    final leadingToChipGap =
        16.0 +
        theme.visualDensity.horizontal * 2.0 -
        _nameChipHorizontalPadding;

    final actions = Wrap(
      spacing: 8,
      runSpacing: 8,
      alignment: .end,
      children: [
        OutlinedButton.icon(
          key: const Key('device_details'),
          style: activeRowActionButtonStyle(color: onContainer),
          icon: const Icon(Icons.info_outline, size: 18),
          label: const Text('Info'),
          onPressed: isStreaming ? () => openDeviceDetails(context) : null,
        ),
        SizedBox(
          width: deviceActionButtonWidth,
          child: OutlinedButton(
            style: activeRowActionButtonStyle(color: onContainer),
            onPressed: isDisconnecting ? null : onDisconnect,
            child: Text(
              isDisconnecting
                  ? 'Disconnecting…'
                  : isConnecting
                  ? 'Cancel'
                  : 'Disconnect',
            ),
          ),
        ),
      ],
    );

    final leading = SizedBox.square(
      dimension: 24,
      child: Stack(
        clipBehavior: .none,
        alignment: .center,
        children: [
          Icon(icon ?? visual.icon, color: visual.color),
          if (visual.showSpinner)
            SizedBox.square(
              dimension: 28,
              child: CircularProgressIndicator(
                strokeWidth: 2,
                valueColor: AlwaysStoppedAnimation(onContainer),
              ),
            ),
        ],
      ),
    );

    final details = Column(
      crossAxisAlignment: .start,
      mainAxisSize: .min,
      children: [
        _DeviceNameChip(name: name, enabled: isStreaming),
        const SizedBox(height: 2),
        Padding(
          padding: const EdgeInsets.only(left: _nameChipHorizontalPadding),
          child: Column(
            crossAxisAlignment: .start,
            mainAxisSize: .min,
            children: [
              if (telemetryListenable != null && isStreaming)
                ValueListenableBuilder<LinkTelemetryView?>(
                  valueListenable: telemetryListenable,
                  builder: (context, view, _) =>
                      _buildSubtitle(theme, visual, subtitleColor, view?.rssi),
                )
              else
                _buildSubtitle(theme, visual, subtitleColor, null),
              FeedHealthIndicator(
                health: context.read<FeedHealthTracker>().health,
              ),
              FirmwareUpdateNotice(onReview: onReviewUpdate),
            ],
          ),
        ),
      ],
    );

    return Card(
      color: status.stateContainer,
      child: LayoutBuilder(
        builder: (context, constraints) {
          final wide = constraints.maxWidth >= _activeRowSingleRowWidth;
          final mainRow = Row(
            children: [
              leading,
              SizedBox(width: leadingToChipGap),
              Expanded(child: details),
              if (wide) ...[const SizedBox(width: 12), actions],
            ],
          );
          return Padding(
            // Match M3 ListTile's 16 start / 24 end inset and 72px two-line
            // height (9 top + 3 chip pad = 12 above title, 11 below subtitle).
            padding: const EdgeInsets.fromLTRB(16, 9, 24, 11),
            child: wide
                ? mainRow
                : Column(
                    crossAxisAlignment: .stretch,
                    children: [
                      mainRow,
                      const SizedBox(height: 8),
                      Align(alignment: .centerRight, child: actions),
                    ],
                  ),
          );
        },
      ),
    );
  }
}
