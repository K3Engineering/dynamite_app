import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:material_ui/material_ui.dart';
import 'package:provider/provider.dart';

import '../models/app_meta.dart';
import '../services/app_settings.dart';
import '../models/board_calibration.dart';
import '../models/bt_scan.dart';
import '../models/derived_channel.dart';
import '../models/device_info.dart';
import '../models/device_name.dart';
import '../models/device_profile.dart';
import '../models/display_unit.dart';
import '../services/ble_link_manager.dart';
import '../services/data_hub.dart';
import '../services/derived_channels.dart';
import '../services/firmware_update_service.dart';
import '../services/recording_controller.dart';
import '../services/rig_state.dart';
import '../status_colors.dart';
import '../widgets/bt_icon.dart';
import '../widgets/calibration_text.dart';
import '../widgets/info_cards.dart';
import '../widgets/middle_click_autoscroll.dart';
import '../widgets/rig_slots_section.dart';
import '../widgets/section_header.dart';
import '../widgets/snackbars.dart';
import '../widgets/wide_layout.dart';
import 'calibration_screen.dart';
import 'firmware_update_screen.dart';

class SettingsTab extends StatefulWidget {
  const new({super.key, required this.onGoToDevices});

  /// The "Connect" action shown while no device is linked.
  final VoidCallback onGoToDevices;

  @override
  State<SettingsTab> createState() => _SettingsTabState();
}

class _SettingsTabState extends State<SettingsTab> {
  final _scrollController = ScrollController();

  @override
  void dispose() {
    _scrollController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final settings = context.watch<AppSettings>();
    final appMeta = context.read<AppMeta>();
    final recording = context.select<RecordingController, bool>(
      (r) => r.sessionInProgress,
    );
    final linkState = context.select<BleLinkManager, BtLinkState>(
      (l) => l.linkState,
    );
    // Narrow selects: the link manager notifies per RSSI poll.
    final deviceId = context.select<BleLinkManager, String>(
      (l) => l.connectedDeviceId,
    );
    final storedName = context.select<BleLinkManager, String?>(
      (l) => l.connectedStoredDeviceName,
    );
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
    const bool dart2wasm = bool.fromEnvironment('dart.tool.dart2wasm');
    final availability = context.select<DataHub, UnitAvailability>(
      (h) => h.unitAvailability,
    );
    final unit = settings.displayUnit.effective(availability);
    final enabledUnits = {
      for (final u in DisplayUnit.values)
        if (u.isAvailable(availability)) u,
    };
    const buildMode = kDebugMode
        ? 'Debug'
        : (kProfileMode ? 'Profile' : 'Release');
    const targetInfo = kIsWeb
        ? 'Target: Web (${dart2wasm ? "WASM" : "JS"})'
        : 'Target: Native';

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
                'Settings',
                style: Theme.of(context).textTheme.headlineSmall,
              ),
              const SizedBox(height: 16),

              const SectionHeader('App settings'),
              const SizedBox(height: 16),

              Text(
                'Display Units',
                style: Theme.of(context).textTheme.titleSmall,
              ),
              const SizedBox(height: 8),
              _UnitGroup(
                label: 'Force',
                units: [
                  for (final u in DisplayUnit.values)
                    if (u.isForce) u,
                ],
                selected: unit,
                enabled: enabledUnits,
              ),
              _UnitGroup(
                label: 'Electrical',
                units: [
                  for (final u in DisplayUnit.values)
                    if (!u.isForce) u,
                ],
                selected: unit,
                enabled: enabledUnits,
              ),
              const SizedBox(height: 16),

              Text('Channels', style: Theme.of(context).textTheme.titleSmall),
              const SizedBox(height: 8),
              SegmentedButton<ChannelFamily>(
                segments: [
                  for (final f in ChannelFamily.values)
                    ButtonSegment(value: f, label: Text(f.label)),
                ],
                selected: {settings.channelFamily},
                onSelectionChanged: (selection) =>
                    settings.setChannelFamily(selection.first),
              ),
              const SizedBox(height: 16),

              SwitchListTile(
                title: const Text('Keep screen awake'),
                subtitle: const Text(
                  'Prevents the screen from turning off while connected to a device.',
                ),
                value: settings.wakelockEnabled,
                onChanged: settings.setWakelockEnabled,
                contentPadding: EdgeInsets.zero,
              ),

              SwitchListTile(
                title: const Text('Show debug values in Live view'),
                subtitle: const Text(
                  'Adds a per-channel AC RMS row to the live view.',
                ),
                value: settings.showDebugLiveValues,
                onChanged: settings.setShowDebugLiveValues,
                contentPadding: EdgeInsets.zero,
              ),
              const SizedBox(height: 24),

              const SectionHeader('Device settings'),
              const SizedBox(height: 16),

              if (linkState == BtLinkState.idle)
                Card(
                  child: ListTile(
                    leading: Icon(
                      Icons.bluetooth_disabled,
                      color: Theme.of(context).colorScheme.outline,
                    ),
                    title: const Text('No device connected'),
                    subtitle: const Text(
                      'Connect to a device to manage its settings',
                    ),
                    trailing: FilledButton(
                      onPressed: widget.onGoToDevices,
                      child: const Text('Connect'),
                    ),
                  ),
                )
              else if (linkState != BtLinkState.streaming)
                // A link in transition: device-owned facts aren't readable
                // yet, so don't mount against placeholders.
                Card(
                  child: ListTile(
                    leading: Icon(
                      Icons.bluetooth_searching,
                      color: Theme.of(context).colorScheme.outline,
                    ),
                    title: Text(btLinkStateLabel(linkState)!),
                    subtitle: const Text(
                      'Device settings appear when the device is ready',
                    ),
                  ),
                )
              else ...[
                Text(
                  'Device info',
                  style: Theme.of(context).textTheme.titleSmall,
                ),
                const SizedBox(height: 8),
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

                // Keyed by device and stored value so the editor resets on
                // connect and save.
                _DeviceNameEditor(
                  key: ValueKey('$deviceId/${storedName ?? ''}'),
                  storedName: storedName,
                ),
                const SizedBox(height: 16),

                Text(
                  'Load cells',
                  style: Theme.of(context).textTheme.titleSmall,
                ),
                const SizedBox(height: 8),
                RigSlotsSection(
                  rig: context.read<RigState>(),
                  recording: recording,
                ),
                const SizedBox(height: 16),

                Text(
                  'Math channels',
                  style: Theme.of(context).textTheme.titleSmall,
                ),
                const SizedBox(height: 8),
                const _MathChannelsSection(),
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

                _FirmwareCard(onGoToDevices: widget.onGoToDevices),
                const SizedBox(height: 16),
              ],
              const SizedBox(height: 8),

              const SectionHeader('About'),
              const SizedBox(height: 16),
              Text(
                'Dynamite App v${appMeta.versionLabel}\n'
                'Build Mode: $buildMode\n'
                '$targetInfo',
                style: Theme.of(context).textTheme.bodySmall?.copyWith(
                  color: Theme.of(context).colorScheme.onSurfaceVariant,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// The "Connection info" card fed its live values: the wire facts arrive as
/// constructor params (the tab rebuilds on link-manager notification), while
/// the stream rows (uptime, samples lost) are read from
/// [DataHub] on a 1 s ticker — the hub notifies at packet rate, far too hot
/// for a settings page, and not at all while the monitoring pause freezes
/// commits, which is exactly when uptime should keep counting.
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

/// The OTA firmware card.
class _FirmwareCard extends StatelessWidget {
  const new({required this.onGoToDevices});

  /// Passed through to the update screen's "Done".
  final VoidCallback onGoToDevices;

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
        onTap: () => openFirmwareUpdate(context, onDone: onGoToDevices),
      ),
    );
  }
}

/// The device-name editor: an explicit save (not fire-on-change). Empty input
/// reverts the device to its factory name.
class _DeviceNameEditor extends StatefulWidget {
  const new({super.key, required this.storedName});

  /// The device's stored name, null when unset.
  final String? storedName;

  @override
  State<_DeviceNameEditor> createState() => _DeviceNameEditorState();
}

class _DeviceNameEditorState extends State<_DeviceNameEditor> {
  late final TextEditingController _controller;
  bool _saving = false;

  @override
  void initState() {
    super.initState();
    _controller = TextEditingController(text: widget.storedName ?? '');
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  Future<void> _save() async {
    final link = context.read<BleLinkManager>();
    setState(() => _saving = true);
    final ok = await link.setDeviceName(_controller.text);
    if (!mounted) return;
    setState(() => _saving = false);
    if (!ok && link.isStreaming) {
      // A dead link already produced its own lost/discard notices.
      showErrorSnackBar(
        ScaffoldMessenger.of(context),
        'Could not save the device name.',
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final trimmed = _controller.text.trim();
    final dirty = trimmed != (widget.storedName ?? '');
    final invalid = trimmed.isNotEmpty && !isValidDeviceName(trimmed);
    final recording = context.select<RecordingController, bool>(
      (r) => r.sessionInProgress,
    );
    return Column(
      crossAxisAlignment: .start,
      children: [
        TextField(
          controller: _controller,
          maxLength: deviceNameMaxLength,
          enabled: !_saving && !recording,
          onChanged: (_) => setState(() {}),
          decoration: InputDecoration(
            labelText: 'Device name',
            border: const OutlineInputBorder(),
            counterText: '',
            helperText: recording
                ? 'Stop the active recording to rename the device.'
                : 'Empty reverts to the factory name.',
            errorText: invalid
                ? 'Up to $deviceNameMaxLength characters: start with a '
                      "letter or digit, then letters, digits, spaces or . _ ( ) - '"
                : null,
          ),
        ),
        Visibility(
          visible: dirty,
          maintainSize: true,
          maintainAnimation: true,
          maintainState: true,
          child: Row(
            mainAxisAlignment: .end,
            children: [
              TextButton(
                key: const Key('device_name_revert'),
                onPressed: _saving || recording
                    ? null
                    : () => setState(
                        () => _controller.text = widget.storedName ?? '',
                      ),
                child: const Text('Revert'),
              ),
              const SizedBox(width: 8),
              FilledButton(
                key: const Key('device_name_save'),
                onPressed: dirty && !invalid && !_saving && !recording
                    ? _save
                    : null,
                child: Text(_saving ? 'Saving…' : 'Save to device'),
              ),
            ],
          ),
        ),
      ],
    );
  }
}

/// The rig's math-channel setup (see `derived_channel.dart`). UX prototype
/// of the future device-KVS-backed config: edits hit [DerivedChannels] —
/// in-memory, so nothing here survives a restart yet.
class _MathChannelsSection extends StatelessWidget {
  const new();

  /// Corner positions of the plate profile, in [MathProfile.forcePlate]
  /// corner order [TL, TR, BL, BR].
  static const _cornerNames = [
    'Top-left',
    'Top-right',
    'Bottom-left',
    'Bottom-right',
  ];

  /// Set corner [pos] to hardware channel [ch]; the channel's previous
  /// corner takes [pos]'s old channel (a swap), so an invalid permutation
  /// is unrepresentable.
  void _pickCorner(List<int> corners, int pos, int ch) {
    final next = [...corners];
    next[next.indexOf(ch)] = next[pos];
    next[pos] = ch;
    DerivedChannels.instance.setProfile(MathProfile.forcePlate(next));
  }

  @override
  Widget build(BuildContext context) {
    final titles = context.watch<RigState>().channelTitles;
    return ListenableBuilder(
      listenable: DerivedChannels.instance,
      builder: (context, _) {
        final profile = DerivedChannels.instance.profile;
        final corners = profile.plateCorners;
        return Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            SegmentedButton<bool>(
              segments: const [
                ButtonSegment(value: false, label: Text('None')),
                ButtonSegment(value: true, label: Text('Force plate')),
              ],
              selected: {corners != null},
              showSelectedIcon: false,
              onSelectionChanged: (selection) =>
                  DerivedChannels.instance.setProfile(
                    selection.first
                        ? MathProfile.forcePlate(const [0, 1, 2, 3])
                        : MathProfile.none(),
                  ),
            ),
            if (corners != null) ...[
              const SizedBox(height: 8),
              Text(
                'Which channel sits at each plate corner',
                style: Theme.of(context).textTheme.labelMedium,
              ),
              const SizedBox(height: 4),
              for (final (pos, name) in _cornerNames.indexed)
                Row(
                  children: [
                    SizedBox(width: 84, child: Text(name)),
                    Expanded(
                      child: DropdownButton<int>(
                        isExpanded: true,
                        value: corners[pos],
                        items: [
                          for (int ch = 0; ch < kAdcChannelCount; ch++)
                            DropdownMenuItem(
                              value: ch,
                              child: Text(titles[ch]),
                            ),
                        ],
                        onChanged: (ch) {
                          if (ch != null) _pickCorner(corners, pos, ch);
                        },
                      ),
                    ),
                  ],
                ),
            ],
          ],
        );
      },
    );
  }
}

/// One unit family's row in the display-units picker.
class _UnitGroup extends StatelessWidget {
  const new({
    required this.label,
    required this.units,
    required this.selected,
    required this.enabled,
  });

  final String label;
  final List<DisplayUnit> units;

  /// The effective unit; the other group shows an empty selection.
  final DisplayUnit selected;

  /// The units the board/rig can convert right now.
  final Set<DisplayUnit> enabled;

  @override
  Widget build(BuildContext context) {
    // read: the tab above already watches [AppSettings] and passes the resolved
    // selection in.
    final settings = context.read<AppSettings>();
    return Column(
      crossAxisAlignment: .start,
      children: [
        Text(label, style: Theme.of(context).textTheme.labelMedium),
        const SizedBox(height: 4),
        SegmentedButton<DisplayUnit>(
          segments: [
            for (final u in units)
              ButtonSegment(
                value: u,
                label: Text(u.symbol),
                enabled: enabled.contains(u),
              ),
          ],
          selected: {if (units.contains(selected)) selected},
          emptySelectionAllowed: true,
          showSelectedIcon: false,
          onSelectionChanged: (set) {
            if (set.isEmpty) return;
            unawaited(settings.setDisplayUnit(set.first));
          },
        ),
        const SizedBox(height: 8),
      ],
    );
  }
}
