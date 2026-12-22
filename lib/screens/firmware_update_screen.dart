import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:provider/provider.dart';

import '../models/firmware_release.dart';
import '../services/ble_link_manager.dart';
import '../services/device_session_gate.dart';
import '../services/firmware_update_service.dart';
import '../status_colors.dart';
import '../utils/format.dart';
import '../widgets/wide_layout.dart';

/// Push the OTA update screen; [onDone] is the shell jump it runs after a
/// flash completes. Every entry point (the Live and Devices update notices, the
/// device-details firmware card) goes through here, so there is one push to change.
void openFirmwareUpdate(BuildContext context, {required VoidCallback onDone}) {
  Navigator.of(context).push<void>(
    MaterialPageRoute<void>(
      builder: (_) => FirmwareUpdateScreen(onDone: onDone),
    ),
  );
}

/// The OTA update flow, pushed from the device-details firmware card or an
/// update-available notice.
///
/// Offer rule (see `firmware_release.dart`): the device should run the
/// channel's target whatever the direction — "differs" flashes it, same-tag
/// included. [FirmwareUpdateService] owns the complete flash workflow; this
/// screen supplies confirmation and renders its stages. An accepted image ends
/// at the done banner (the device reboots on its own, so no modal state past
/// the transfer);
/// a taken flash is confirmed by the next check's [FirmwareFlashVerified], one
/// that didn't re-flags the banner.
class FirmwareUpdateScreen extends StatefulWidget {
  const new({super.key, required this.onDone});

  /// Where "Done" goes once the screen pops: the app shell's Devices-tab
  /// jump. The device reboots into the flashed image, so the user re-finds
  /// it in the device list.
  final VoidCallback onDone;

  @override
  State<FirmwareUpdateScreen> createState() => _FirmwareUpdateScreenState();
}

class _FirmwareUpdateScreenState extends State<FirmwareUpdateScreen> {
  late final FirmwareUpdateService _updates = context
      .read<FirmwareUpdateService>();

  @override
  void initState() {
    super.initState();
    final flashState = _updates.flashState;
    if (flashState is FlashDone || flashState is FlashFailed) {
      _updates.clearFlashResult();
    }
    if (_updates.checkState is CheckNeverRan) {
      unawaited(_updates.checkForUpdates());
    }
  }

  Future<void> _flashRelease(
    FirmwareRelease release,
    LinkMaintenance maintenance,
  ) async {
    final confirmed = await _confirmFlash(
      'Flash ${release.tag} to this device?',
      'Keep the app open during the flashing process. The process typically takes several minutes. '
          'The device will reboot when done. Your settings will not be erased.',
    );
    if (!confirmed || !mounted) return;
    await _updates.flashRelease(release, maintenance: maintenance);
  }

  Future<void> _flashFromFile(
    LinkMaintenance maintenance,
  ) => _updates.flashLocal(
    maintenance: maintenance,
    confirm: (name, byteCount) async {
      if (!mounted) return false;
      final confirmed = await _confirmFlash(
        'Flash $name?',
        '$byteCount bytes. Keep the app open. The device reboots when done. ',
      );
      return confirmed && mounted;
    },
  );

  Future<bool> _confirmFlash(String title, String body) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(title),
        content: Text(body),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(ctx).pop(true),
            child: const Text('Flash'),
          ),
        ],
      ),
    );
    return confirmed ?? false;
  }

  @override
  Widget build(BuildContext context) {
    final service = context.watch<FirmwareUpdateService>();
    final maintenance = context.select<DeviceSessionGate, LinkMaintenance?>(
      (g) => g.maintenance,
    );
    final stage = service.flashState;
    final busy = stage is FlashPreparing || stage is Flashing;
    final inProgress = stage is! FlashIdle;

    return ValueListenableBuilder<LinkPhase>(
      valueListenable: context.read<BleLinkManager>().linkPhase,
      builder: (context, phase, _) {
        final linkUp = phase is ActiveLinkPhase;
        final hardwareRev = phase is ActiveLinkPhase
            ? phase.deviceInfo?.hardwareRev
            : null;
        return PopScope(
          canPop: !busy,
          child: Scaffold(
            appBar: AppBar(
              // A blocked pop that looks tappable reads as a dead button.
              // BackButton(onPressed: null) is not disabled — null means "use
              // Navigator.maybePop", so the disabled state needs a plain
              // IconButton.
              leading: busy
                  ? const IconButton(icon: BackButtonIcon(), onPressed: null)
                  : null,
              title: const Text('Firmware update'),
            ),
            body: SafeArea(
              child: LayoutBuilder(
                builder: (context, constraints) {
                  final hPad = contentSideInset(constraints.maxWidth);
                  if (inProgress) {
                    // The flash page is a single moment of attention: centered
                    // and narrow rather than stretched across a desktop window.
                    return Center(
                      child: SingleChildScrollView(
                        padding: EdgeInsets.symmetric(
                          horizontal: hPad,
                          vertical: 24,
                        ),
                        child: Column(
                          mainAxisSize: .min,
                          crossAxisAlignment: .stretch,
                          children: _buildProgress(stage),
                        ),
                      ),
                    );
                  }
                  return ListView(
                    padding: EdgeInsets.symmetric(
                      horizontal: hPad,
                      vertical: 16,
                    ),
                    children: _buildOverview(
                      service,
                      linkUp: linkUp,
                      maintenance: maintenance,
                      hardwareRev: hardwareRev,
                    ),
                  );
                },
              ),
            ),
          ),
        );
      },
    );
  }

  /// The in-progress page for the current stage (only called off the
  /// overview page).
  List<Widget> _buildProgress(FirmwareFlashState stage) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    switch (stage) {
      case FlashDone():
        return [
          Icon(Icons.check_circle_outline, color: scheme.primary, size: 48),
          const SizedBox(height: 16),
          Text(
            'Image accepted — the device is rebooting. It should be back on '
            'the Devices tab in a few seconds.',
            style: theme.textTheme.titleMedium,
            textAlign: .center,
          ),
          const SizedBox(height: 24),
          FilledButton(
            onPressed: () {
              _updates.clearFlashResult();
              Navigator.of(context).pop();
              widget.onDone();
            },
            child: const Text('Done'),
          ),
        ];
      case FlashFailed(:final error):
        return [
          Icon(Icons.error_outline, color: scheme.error, size: 48),
          const SizedBox(height: 16),
          Text(
            '$error',
            style: TextStyle(color: scheme.error),
            textAlign: .center,
          ),
          const SizedBox(height: 24),
          OutlinedButton(
            onPressed: _updates.clearFlashResult,
            child: const Text('Back'),
          ),
        ];
      case FlashPreparing(:final headline, :final step):
        return _transferPage(headline, step, null);
      case Flashing(:final progress):
        return _transferPage(
          'Flashing - do not disconnect…',
          'Step 2 of 2, flashing · ${(progress * 100).toStringAsFixed(0)}%',
          progress,
        );
      case FlashIdle():
        throw StateError('idle flashes never reach the progress page');
    }
  }

  /// Transfer page shared by preparation and OTA: headline, progress bar
  /// ([value] null = indeterminate), step caption.
  List<Widget> _transferPage(String headline, String step, double? value) {
    final theme = Theme.of(context);
    return [
      Text(headline, style: theme.textTheme.titleMedium, textAlign: .center),
      const SizedBox(height: 24),
      // explicit track: the scheme's secondaryContainer declares no
      // separate tonal container (see main.dart), and the M3 default track
      // reads that role — identical to the fill here.
      LinearProgressIndicator(
        value: value,
        backgroundColor: theme.colorScheme.surfaceContainerHighest,
      ),
      const SizedBox(height: 12),
      Text(step, style: theme.textTheme.bodySmall, textAlign: TextAlign.center),
      Text(
        'Keep this page open while the firmware transfers.',
        style: theme.textTheme.bodySmall,
        textAlign: .center,
      ),
    ];
  }

  /// The headline of the overview card: installed -> target, or the plain
  /// state when there is no comparison to draw.
  String _heroLine(FirmwareUpdateService service, {required bool linkUp}) {
    switch (service.checkState) {
      // With a link up, "never ran" is only the transient window before the
      // auto-check's DIS read lands — visually it is "checking".
      case CheckNeverRan():
      case CheckRunning():
        return linkUp ? 'Checking…' : 'No device connected';
      case CheckUnsupported():
        return 'Unavailable on the demo device';
      case CheckFailed():
        return 'Could not check for updates';
      case CheckOk(:final result):
        final target = result.target;
        if (target == null) {
          return result.candidates.isEmpty
              ? 'No release published yet'
              // Only reachable on stable with prereleases published: the
              // picker still offers them, one at a time.
              : 'No release on this channel';
        }
        return result.differsFromDevice
            ? '${result.installedDescribe}  ›  ${target.tag}'
            : '${result.installedDescribe} - up to date';
    }
  }

  List<Widget> _buildOverview(
    FirmwareUpdateService service, {
    required bool linkUp,
    required LinkMaintenance? maintenance,
    required String? hardwareRev,
  }) {
    final theme = Theme.of(context);
    final status = theme.extension<StatusColors>()!;
    final state = service.checkState;
    final check = state is CheckOk ? state.result : null;
    final target = check?.target;
    final running = state is CheckRunning;
    final supported = service.firmwareUpdateSupported;
    final flashMaintenance = linkUp && supported && !running
        ? maintenance
        : null;
    final flashLabel = target == null
        ? 'No release to flash'
        : check!.differsFromDevice
        ? 'Update to ${target.tag}'
        : 'Reflash ${target.tag}';

    return [
      Card(
        child: Padding(
          padding: const EdgeInsets.all(16),
          child: Column(
            crossAxisAlignment: .start,
            children: [
              Text(
                _heroLine(service, linkUp: linkUp),
                style: theme.textTheme.titleLarge?.copyWith(
                  color: state is CheckFailed ? theme.colorScheme.error : null,
                ),
              ),
              if (state is CheckFailed)
                Text(
                  '${state.error}',
                  style: TextStyle(color: theme.colorScheme.error),
                ),
              if (hardwareRev != null)
                Text('Board: $hardwareRev', style: theme.textTheme.bodySmall),
              const SizedBox(height: 16),
              Text('Channel', style: theme.textTheme.titleSmall),
              const SizedBox(height: 8),
              SegmentedButton<FirmwareChannel>(
                segments: [
                  for (final c in FirmwareChannel.values)
                    ButtonSegment(value: c, label: Text(c.label)),
                ],
                selected: {service.channel},
                showSelectedIcon: false,
                onSelectionChanged: (set) =>
                    unawaited(service.setChannel(set.first)),
              ),
              const SizedBox(height: 16),
              OutlinedButton(
                onPressed: running || !linkUp || !supported
                    ? null
                    : () => unawaited(service.checkForUpdates()),
                child: const Text('Check now'),
              ),
            ],
          ),
        ),
      ),
      const SizedBox(height: 16),
      Card(
        child: Padding(
          padding: const EdgeInsets.all(16),
          child: Column(
            crossAxisAlignment: .stretch,
            children: [
              if (maintenance == null)
                Padding(
                  padding: const EdgeInsets.only(bottom: 16),
                  child: Container(
                    padding: const EdgeInsets.all(16),
                    decoration: BoxDecoration(
                      color: status.warningContainer,
                      borderRadius: BorderRadius.circular(12),
                    ),
                    child: Row(
                      crossAxisAlignment: .start,
                      children: [
                        Icon(
                          Icons.fiber_manual_record,
                          color: status.onWarningContainer,
                        ),
                        const SizedBox(width: 12),
                        Expanded(
                          child: Column(
                            crossAxisAlignment: .start,
                            children: [
                              Text(
                                'Recording in progress',
                                style: theme.textTheme.titleSmall?.copyWith(
                                  color: status.onWarningContainer,
                                ),
                              ),
                              const SizedBox(height: 4),
                              Text(
                                'Stop the recording on the Live tab to enable '
                                'firmware updates.',
                                style: theme.textTheme.bodyMedium?.copyWith(
                                  color: status.onWarningContainer,
                                ),
                              ),
                            ],
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              FilledButton(
                onPressed: flashMaintenance != null && target != null
                    ? () => unawaited(_flashRelease(target, flashMaintenance))
                    : null,
                child: Text(flashLabel),
              ),
              Padding(
                padding: const EdgeInsets.only(top: 8),
                child: OutlinedButton(
                  onPressed: flashMaintenance != null
                      ? () =>
                            unawaited(_openVersions(service, flashMaintenance))
                      : null,
                  child: const Text('Choose another version…'),
                ),
              ),
              if (!supported)
                Padding(
                  padding: const EdgeInsets.only(top: 8),
                  child: Text(
                    'Firmware update is unavailable for the demo device.',
                    style: theme.textTheme.bodySmall,
                  ),
                ),
            ],
          ),
        ),
      ),
      const SizedBox(height: 24),
      Text('Developer', style: theme.textTheme.titleSmall),
      const SizedBox(height: 8),
      Card(
        child: Padding(
          padding: const EdgeInsets.all(16),
          child: OutlinedButton(
            onPressed: flashMaintenance != null
                ? () => unawaited(_flashFromFile(flashMaintenance))
                : null,
            child: const Text('Flash image from file…'),
          ),
        ),
      ),
    ];
  }

  /// Offer the whole fetched release list and flash whichever row the user
  /// taps. This is an action, not a setting: the channel stays the channel, so
  /// a device flashed from here is simply "not the channel target" to the next
  /// check (see [FirmwareCheck.differsFromDevice]) — and gets the nag.
  ///
  /// With no candidate list (check in flight, failed, or an empty catalog)
  /// the dialog explains why instead of listing — the button never hides.
  Future<void> _openVersions(
    FirmwareUpdateService service,
    LinkMaintenance maintenance,
  ) async {
    final state = service.checkState;
    if (state case CheckOk(:final result) when result.candidates.isNotEmpty) {
      final release = await showDialog<FirmwareRelease>(
        context: context,
        builder: (_) => _ReleasePicker(
          candidates: result.candidates,
          target: result.target,
        ),
      );
      if (release == null || !mounted) return;
      await _flashRelease(release, maintenance);
      return;
    }
    final message = switch (state) {
      CheckOk() => 'No flashable releases published yet.',
      CheckFailed(:final error) =>
        'No version list — the check failed.\n$error',
      CheckUnsupported() =>
        'Firmware update is unavailable for the demo device.',
      CheckNeverRan() || CheckRunning() =>
        'No version list yet — the release check has not produced one. '
            'Tap "Check now" to retry.',
    };
    await showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Choose a version'),
        content: SizedBox(width: 360, child: Text(message)),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(),
            child: const Text('OK'),
          ),
        ],
      ),
    );
  }
}

/// The release picker: one row per flashable release, newest first, tagged with
/// its stream and size so the list is readable without the channel context.
/// Picking a row goes straight to [_FirmwareUpdateScreenState._flashRelease],
/// whose confirm dialog names the tag before anything is downloaded.
class _ReleasePicker extends StatelessWidget {
  const new({required this.candidates, required this.target});

  /// The check's list: every flashable release, newest first.
  final List<FirmwareRelease> candidates;

  /// The channel's target, marked in the list. Null on a stable channel with
  /// only prereleases published.
  final FirmwareRelease? target;

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: const Text('Choose a version'),
      // Scrolls rather than grows: the list can be as deep as a GitHub page.
      content: SizedBox(
        width: 360,
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: .min,
            crossAxisAlignment: .stretch,
            children: [
              for (final release in candidates)
                ListTile(
                  title: Text(release.tag),
                  subtitle: Text(
                    [
                      release.prerelease ? 'Beta' : 'Stable',
                      formatBytes(release.size),
                      if (release.tag == target?.tag) 'channel target',
                    ].join(' · '),
                  ),
                  onTap: () => Navigator.of(context).pop(release),
                ),
            ],
          ),
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('Cancel'),
        ),
      ],
    );
  }
}
