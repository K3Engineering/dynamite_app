import 'dart:async';

import 'package:flutter/scheduler.dart';
import 'package:material_ui/material_ui.dart';
import 'package:provider/provider.dart';

import '../services/app_settings.dart';
import '../models/board_calibration.dart';
import '../models/display_unit.dart';

import '../models/bt_scan.dart';
import '../models/device_profile.dart';
import '../models/graph_data_source.dart';
import '../services/ble_link_manager.dart';
import '../services/data_hub.dart';
import '../services/feed_health_tracker.dart';
import '../models/feed_health.dart';
import '../widgets/feed_health_text.dart';
import '../services/recording_controller.dart';
import '../services/rig_state.dart';
import '../widgets/bt_icon.dart';
import '../widgets/channel_stats_table.dart';
import '../widgets/firmware_update_notice.dart';
import '../widgets/tare_sheet.dart';
import '../widgets/session_flows.dart';
import '../widgets/empty_placeholder.dart';
import '../widgets/graph_components.dart';
import '../widgets/graph_view_controls.dart';
import '../widgets/rssi_indicator.dart';
import '../widgets/snackbars.dart';
import '../status_colors.dart';
import '../utils/format.dart';
import 'firmware_update_screen.dart';

// ---------------------------------------------------------------------------
// LiveTab
// ---------------------------------------------------------------------------

class LiveTab extends StatefulWidget {
  const new({super.key, required this.onGoToDevices});

  /// The idle prompt's "Connect a device" action; the shell owns the tab index.
  final VoidCallback onGoToDevices;

  @override
  State<LiveTab> createState() => _LiveTabState();
}

class _LiveTabState extends State<LiveTab> {
  // Live window floor: 20 s at 1 kHz (a UI anchor, not read from the device).
  final GraphController _graphCtrl = GraphController(minLiveSpan: 20 * 1000);

  /// dF/dt row + derivative graph visibility; a notifier so toggling doesn't
  /// rebuild the tab.
  final ValueNotifier<bool> _showDerivative = ValueNotifier(false);

  @override
  void dispose() {
    _showDerivative.dispose();
    _graphCtrl.dispose();
    super.dispose();
  }

  void _onTare() {
    // A session freezes tares at record start; refuse re-zeroing mid-recording.
    if (context.read<RecordingController>().sessionInProgress) {
      showErrorSnackBar(
        ScaffoldMessenger.of(context),
        'Stop recording to tare',
      );
      return;
    }
    context.read<DataHub>().requestTare();
  }

  void _onTogglePause() {
    final hub = context.read<DataHub>();
    hub.paused ? hub.resume() : hub.pause();
  }

  Future<void> _onToggleRecord() async {
    final recording = context.read<RecordingController>();

    if (recording.sessionInProgress) {
      final result = await recording.stopSession();

      if (!mounted) return;

      switch (result) {
        // Only a cleanly saved session is announced; errors surface via the
        // shell.
        case StopSessionSaved(:final sessionId, :final name):
          showNoticeSnackBar(
            ScaffoldMessenger.of(context),
            'Session saved',
            action: SnackBarAction(
              label: 'Name it',
              onPressed: () => _showRenameDialog(sessionId, name),
            ),
          );
        case StopSessionNothingRecorded() ||
            StopSessionFailed() ||
            StopSessionRefused():
          // Refused means a second stop ran while finalize was in flight;
          // the first call's outcome is what the user hears about.
          break;
      }
    } else {
      final settings = context.read<AppSettings>();
      final hub = context.read<DataHub>();
      final result = recording.startSession(
        channelLabels: context.read<RigState>().channelTitles,
        visibleChannels: settings.activeChannels,
        // The unit the instrument is drawing, as the export's default.
        displayUnit: settings.displayUnit.effective(hub.unitAvailability),
      );

      switch (result) {
        case StartSessionOk() || StartSessionBusy():
          break;
        case StartSessionTareInProgress():
          showErrorSnackBar(
            ScaffoldMessenger.of(context),
            'Taring in progress — try again in a moment',
          );
        case StartSessionNoData():
          showErrorSnackBar(
            ScaffoldMessenger.of(context),
            'No data from device — recording not started',
          );
      }
    }
  }

  Future<void> _showRenameDialog(String sessionId, String currentName) =>
      renameSessionFlow(
        context,
        sessionId: sessionId,
        currentName: currentName,
        title: 'Name this session',
      );

  @override
  Widget build(BuildContext context) {
    final settings = context.watch<AppSettings>();
    // Availability changes only on calibration edges, so this select is cheap.
    final availability = context.select<DataHub, UnitAvailability>(
      (h) => h.unitAvailability,
    );
    final unit = settings.displayUnit.effective(availability);
    // Rebind on tare edges: the display maps bake offsets in at bind time.
    context.select<DataHub, int>((h) => h.tareVersion);
    // Narrow selects: the link manager notifies per RSSI poll.
    final linkState = context.select<BleLinkManager, BtLinkState>(
      (l) => l.linkState,
    );
    final streaming = linkState == BtLinkState.streaming;
    final deviceName = context.select<BleLinkManager, String>(
      (l) => l.connectedDeviceName,
    );
    final recording = context.watch<RecordingController>();
    final paused = context.select<DataHub, bool>((h) => h.paused);
    final rig = context.watch<RigState>();
    // read (not watch): LiveStats/graph subscribe to the hub themselves.
    final hub = context.read<DataHub>();
    final invalidBoardDetail = context.select<DataHub, String?>(
      (h) => switch (h.boardCalibration) {
        InvalidBoardCalibration(:final detail) => detail,
        _ => null,
      },
    );

    final healthListenable = context.read<FeedHealthTracker>().health;
    return SafeArea(
      child: Column(
        children: [
          ValueListenableBuilder<FeedHealth?>(
            valueListenable: healthListenable,
            builder: (context, health, _) => LiveStatusBar(
              linkState: linkState,
              connectedDeviceName: deviceName,
              sampleRateHz: hub.sampleRateHz,
              health: health,
              firmwareNotice: FirmwareUpdateNotice(
                onReview: () =>
                    openFirmwareUpdate(context, onDone: widget.onGoToDevices),
              ),
            ),
          ),
          if (invalidBoardDetail != null)
            BoardFaultBanner(detail: invalidBoardDetail),
          if (streaming)
            Expanded(
              child: ValueListenableBuilder<bool>(
                valueListenable: _showDerivative,
                builder: (context, showDerivative, _) => Column(
                  children: [
                    LiveStats(
                      settings: settings,
                      rig: rig,
                      hub: hub,
                      ctrl: _graphCtrl,
                      unit: unit,
                      showDerivative: showDerivative,
                    ),
                    Expanded(
                      child: _buildGraphArea(
                        hub,
                        unit,
                        settings.activeChannelIndices,
                        showDerivative,
                      ),
                    ),
                    GraphViewControls(
                      showDerivative: showDerivative,
                      onToggleDerivative: () =>
                          _showDerivative.value = !showDerivative,
                      data: hub,
                      ctrl: _graphCtrl,
                    ),
                  ],
                ),
              ),
            )
          else
            Expanded(
              child: DisconnectedPrompt(
                linkState: linkState,
                deviceName: deviceName,
                onConnect: widget.onGoToDevices,
              ),
            ),
          if (streaming)
            ActionButtons(
              isRecording: recording.sessionInProgress,
              sessionStartTime: recording.sessionStartTime,
              isPaused: paused,
              onToggleRecord: _onToggleRecord,
              onTogglePause: _onTogglePause,
              onTare: _onTare,
              onTareSettings: () => showTareSheet(
                context,
                hub: hub,
                rig: rig,
                settings: settings,
                unit: unit,
              ),
            ),
        ],
      ),
    );
  }

  Widget _buildGraphArea(
    DataHub hub,
    DisplayUnit unit,
    List<int> activeChannels,
    bool showDerivative,
  ) {
    return GraphWorkspace(
      data: hub,
      ctrl: _graphCtrl,
      unit: unit,
      activeChannels: activeChannels,
      showDerivative: showDerivative,
    );
  }
}

// ---------------------------------------------------------------------------
// LiveStatusBar
// ---------------------------------------------------------------------------

/// A pure status readout of the link state.
@visibleForTesting
class LiveStatusBar extends StatelessWidget {
  final BtLinkState linkState;
  final String connectedDeviceName;

  /// The stream's sample rate.
  final int sampleRateHz;

  /// The feed-health classification; null (not streaming) presents as normal.
  final FeedHealth? health;

  /// The firmware-update notice line shown under the connected label; null
  /// (the tests' default) hides it. Built by [LiveTab] from
  /// [FirmwareUpdateService] so this widget stays a pure readout.
  final Widget? firmwareNotice;

  const new({
    super.key,
    required this.linkState,
    required this.connectedDeviceName,
    required this.sampleRateHz,
    this.health,
    this.firmwareNotice,
  });

  void _showHealthDetails(BuildContext context, FeedHealth health) {
    final hub = context.read<DataHub>();
    showDialog<void>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(health.shortLabel!),
        content: Text(
          health.detail(
            malformedLen: hub.lastMalformedPacketLen,
            lastDataAt: hub.lastDataAt,
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(),
            child: const Text('OK'),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    if (linkState != BtLinkState.streaming) {
      return Container(
        width: double.infinity,
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
        color: scheme.surfaceContainerHighest,
        child: Row(
          children: [
            Icon(
              linkState == BtLinkState.idle
                  ? Icons.bluetooth
                  : Icons.bluetooth_searching,
              size: 18,
              color: scheme.onSurfaceVariant,
            ),
            const SizedBox(width: 8),
            Text(
              linkState == BtLinkState.idle
                  ? 'Not connected'
                  : btLinkStateLabel(linkState)!,
              style: TextStyle(
                color: scheme.onSurfaceVariant,
                fontWeight: .w500,
              ),
            ),
          ],
        ),
      );
    }
    final status = Theme.of(context).extension<StatusColors>()!;
    final report = health?.worthReporting ?? false;
    final noData = health?.noDataFlowing ?? false;
    final warning = report ? status.onConnectedWarning : null;
    final bar = GestureDetector(
      onTap: report ? () => _showHealthDetails(context, health!) : null,
      child: Container(
        width: double.infinity,
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
        color: status.stateContainer,
        child: Row(
          children: [
            Icon(
              Icons.bluetooth_connected,
              size: 18,
              color: status.onStateContainer,
            ),
            const SizedBox(width: 8),
            Expanded(
              child: Column(
                crossAxisAlignment: .start,
                mainAxisSize: .min,
                children: [
                  Text(
                    'Connected: $connectedDeviceName',
                    style: TextStyle(
                      color: status.onStateContainer,
                      fontWeight: .w500,
                    ),
                  ),
                  if (report)
                    Row(
                      children: [
                        Icon(Icons.error_outline, size: 14, color: warning),
                        const SizedBox(width: 4),
                        Flexible(
                          child: Text(
                            health!.shortLabel!,
                            style: TextStyle(color: warning, fontSize: 12),
                          ),
                        ),
                      ],
                    ),
                  ?firmwareNotice,
                ],
              ),
            ),
            const _ConnectedRssiIndicator(),
            Text(
              noData ? 'no data' : '$sampleRateHz Hz',
              style: Theme.of(context).textTheme.labelSmall?.copyWith(
                color: noData ? scheme.outline : status.onStateContainer,
              ),
            ),
          ],
        ),
      ),
    );
    if (!report) return bar;
    return Semantics(
      button: true,
      label: 'Connection health',
      hint: 'Double-tap for details',
      child: bar,
    );
  }
}

// ---------------------------------------------------------------------------
// _ConnectedRssiIndicator
// ---------------------------------------------------------------------------

/// The connected device's live signal strength; a narrow select so RSSI polls
/// rebuild only this indicator.
class _ConnectedRssiIndicator extends StatelessWidget {
  const new();

  @override
  Widget build(BuildContext context) {
    final rssi = context.select<BleLinkManager, int?>((l) => l.connectedRssi);
    if (rssi == null) return const SizedBox.shrink();
    final color = Theme.of(context).extension<StatusColors>()!.onStateContainer;
    return Padding(
      padding: const EdgeInsets.only(right: 8),
      child: DefaultTextStyle(
        // Match the sample-rate label; the ambient default style's color is
        // wrong on this tinted stateContainer surface.
        style:
            Theme.of(context).textTheme.labelSmall?.copyWith(color: color) ??
            TextStyle(color: color),
        child: RssiIndicator(rssi: rssi, color: color, size: 14),
      ),
    );
  }
}

// ---------------------------------------------------------------------------
// LiveStats
// ---------------------------------------------------------------------------

@visibleForTesting
class LiveStats extends StatefulWidget {
  final AppSettings settings;
  final RigState rig;
  final DataHub hub;

  /// The graph viewport; the Peak row reports the max over this window.
  final GraphController ctrl;

  /// The unit the instrument draws in, resolved by [LiveTab].
  final DisplayUnit unit;
  final bool showDerivative;

  /// Monotonic clock for stale deadlines. [Stopwatch.elapsed] is not driven by
  /// widget-test time, so timing tests inject their own.
  final Duration Function()? now;

  const new({
    super.key,
    required this.settings,
    required this.rig,
    required this.hub,
    required this.ctrl,
    required this.unit,
    this.showDerivative = false,
    this.now,
  });

  @override
  State<LiveStats> createState() => _LiveStatsState();
}

class _LiveStatsState extends State<LiveStats> {
  static const _staleAfter = Duration(milliseconds: 650);
  static final _clock = Stopwatch()..start();

  Timer? _staleTimer;
  ({int generation, int end})? _attemptedBlock;
  List<({double raw, double? mvV})>? _liveMeans;
  Duration? _lastValidAt;
  BoardCalibration? _board;
  bool _stale = false;

  Duration get _now => widget.now?.call() ?? _clock.elapsed;

  @override
  void initState() {
    super.initState();
    widget.hub.statsChanges.addListener(_onStatsChanged);
    widget.ctrl.addListener(_onViewChanged);
    _updateBlock();
  }

  @override
  void didUpdateWidget(LiveStats oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.hub != widget.hub) {
      oldWidget.hub.statsChanges.removeListener(_onStatsChanged);
      widget.hub.statsChanges.addListener(_onStatsChanged);
      _attemptedBlock = null;
      _liveMeans = null;
      _lastValidAt = null;
    }
    if (oldWidget.ctrl != widget.ctrl) {
      oldWidget.ctrl.removeListener(_onViewChanged);
      widget.ctrl.addListener(_onViewChanged);
    }
    _updateBlock();
  }

  @override
  void dispose() {
    widget.hub.statsChanges.removeListener(_onStatsChanged);
    widget.ctrl.removeListener(_onViewChanged);
    _staleTimer?.cancel();
    super.dispose();
  }

  void _onStatsChanged() => setState(_updateBlock);
  void _onViewChanged() => setState(() {});

  void _updateBlock() {
    final hub = widget.hub;
    final generation = hub.dataGeneration;
    if (_attemptedBlock?.generation != generation) {
      _liveMeans = null;
      _lastValidAt = null;
      _attemptedBlock = null;
    }

    final board = hub.boardCalibration;
    if (!identical(_board, board)) {
      _board = board;
      final means = _liveMeans;
      if (means != null) {
        // Bucket mV/V sums disarm on a board-map replacement. Preserve the
        // exact raw means and use the same raw-mean fallback as the graph.
        _liveMeans = [for (final mean in means) (raw: mean.raw, mvV: null)];
      }
    }

    final end = hub.latestCompletedLiveMeanBlockEnd;
    final attempted = (generation: generation, end: end);
    if (_attemptedBlock != attempted) {
      _attemptedBlock = attempted;
      final start = end - hub.liveMeanBlockSamples;
      if (hub.liveMeanBlockIsValid(start, end)) {
        _liveMeans = [
          for (int ch = 0; ch < kAdcChannelCount; ch++)
            hub.windowedAlignedMeans(ch, start, end),
        ];
        _lastValidAt = _now;
      }
    }
    _updateStaleness();
  }

  void _updateStaleness() {
    _staleTimer?.cancel();
    _staleTimer = null;
    if (widget.hub.paused) {
      _stale = true;
      return;
    }

    final validAt = _lastValidAt;
    if (validAt == null) {
      _stale = false;
      return;
    }
    final remaining = _staleAfter - (_now - validAt);
    if (remaining <= Duration.zero) {
      _stale = true;
      return;
    }

    _stale = false;
    _staleTimer = Timer(remaining, () {
      if (mounted) setState(() => _stale = true);
    });
  }

  double? _liveValue(int channel) {
    final means = _liveMeans;
    if (means == null) return null;
    final mean = means[channel];
    final converter = widget.hub.converterFor(channel);
    final rawMap = converter.netMap(widget.unit);
    if (rawMap == null) return null;

    final meanMvV = mean.mvV;
    if (meanMvV != null) {
      final meanMap = converter.netMeanMvVMap(widget.unit);
      if (meanMap != null) return meanMap(meanMvV);
    }
    return rawMap(mean.raw);
  }

  @override
  Widget build(BuildContext context) {
    final hub = widget.hub;
    final ctrl = widget.ctrl;
    final settings = widget.settings;
    final rig = widget.rig;
    final unit = widget.unit;
    // TODO: we look at latest packet. Ideally, we'd look at all packets since
    // last frame.
    final clipped = [
      for (int i = 0; i < kAdcChannelCount; i++) hub.latestBatchClipped(i),
    ];
    final (viewStart, viewEnd) = ctrl.effectiveRange(
      hub.totalSamples,
      hub.oldestSample,
      generation: hub.dataGeneration,
    );

    return Column(
      children: [
        ChannelStatsTable(
          labels: rig.channelTitles,
          activeChannels: settings.activeChannels,
          unassignedChannels: [
            for (int i = 0; i < kAdcChannelCount; i++)
              unit.isForce && hub.calibrationFor(i).loadCell == null,
          ],
          onToggleChannel: (i) =>
              settings.setChannelActive(i, !settings.activeChannels[i]),
          unit: unit,
          clipped: clipped,
          rows: [
            ChannelStatsRow(
              label: 'Live',
              values: [
                for (int i = 0; i < kAdcChannelCount; i++) _liveValue(i),
              ],
              emphasized: true,
              stale: _stale,
            ),
            ChannelStatsRow(
              label: 'Peak',
              values: [
                for (int i = 0; i < kAdcChannelCount; i++)
                  hub.peakValue(i, unit, start: viewStart, end: viewEnd),
              ],
            ),
            if (settings.showDebugLiveValues) ...[
              ChannelStatsRow(
                label: 'AC RMS (4 s)',
                // Sigma about the trailing 4-second mean, in raw space,
                // through the diff map. A real load step in the window
                // reads as noise: a wiggle meter, not a spec.
                values: [
                  for (int i = 0; i < kAdcChannelCount; i++)
                    switch (hub.windowedStdDev(
                      i,
                      hub.totalSamples - 4 * hub.sampleRateHz,
                      hub.totalSamples,
                    )) {
                      final sigma? =>
                        hub.converterFor(i).diffMap(unit)?.call(sigma),
                      null => null,
                    },
                ],
                stale: _stale,
              ),
            ],
            if (widget.showDerivative)
              ChannelStatsRow(
                label: 'dF/dt',
                values: [
                  for (int i = 0; i < kAdcChannelCount; i++)
                    hub.currentDerivative(i, unit),
                ],
                stale: _stale,
              ),
          ],
        ),
        // Say why converted units show '—', once.
        if (switch (hub.boardCalibration) {
              UnprovisionedBoardCalibration() =>
                'no board data — unit not provisioned',
              InvalidBoardCalibration() => 'board data invalid',
              _ => null,
            }
            case final notice?)
          Padding(
            padding: const EdgeInsets.only(bottom: 4),
            child: Text(
              '— $notice — raw counts only',
              style: Theme.of(context).textTheme.labelSmall
                  ?.copyWith(color: Theme.of(context).colorScheme.error),
            ),
          ),
      ],
    );
  }
}

// ---------------------------------------------------------------------------
// BoardFaultBanner
// ---------------------------------------------------------------------------

/// Banner for an unreadable board calibration; the device streams raw counts
/// underneath.
class BoardFaultBanner extends StatelessWidget {
  const new({super.key, required this.detail});

  /// The parser's reason.
  final String detail;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Container(
      width: double.infinity,
      color: scheme.errorContainer,
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
      child: Row(
        crossAxisAlignment: .start,
        children: [
          Icon(Icons.error_outline, size: 18, color: scheme.onErrorContainer),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              'Calibration data unreadable — contact support.\n$detail',
              style: TextStyle(color: scheme.onErrorContainer, fontSize: 12),
            ),
          ),
        ],
      ),
    );
  }
}

// ---------------------------------------------------------------------------
// DisconnectedPrompt
// ---------------------------------------------------------------------------

class DisconnectedPrompt extends StatelessWidget {
  const new({
    super.key,
    required this.linkState,
    required this.deviceName,
    required this.onConnect,
  }) : assert(linkState != BtLinkState.streaming);

  final BtLinkState linkState;
  final String deviceName;

  /// "Connect a device" action (idle only).
  final VoidCallback onConnect;

  @override
  Widget build(BuildContext context) {
    if (linkState != BtLinkState.idle) {
      return EmptyPlaceholder(
        icon: Icons.bluetooth_searching,
        title: linkState == BtLinkState.disconnecting
            ? 'Disconnecting from $deviceName…'
            : 'Connecting to $deviceName…',
      );
    }
    return EmptyPlaceholder(
      icon: Icons.bluetooth,
      title: 'No device connected',
      action: FilledButton(
        onPressed: onConnect,
        child: const Text('Connect a device'),
      ),
    );
  }
}

// ---------------------------------------------------------------------------
// ActionButtons
// ---------------------------------------------------------------------------

class ActionButtons extends StatelessWidget {
  static const _splitLeft = RoundedRectangleBorder(
    borderRadius: BorderRadius.horizontal(
      left: Radius.circular(20),
      right: Radius.circular(4),
    ),
  );
  static const _splitRight = RoundedRectangleBorder(
    borderRadius: BorderRadius.horizontal(
      left: Radius.circular(4),
      right: Radius.circular(20),
    ),
  );

  final bool isRecording;

  /// The recording's start instant for the elapsed caption; null renders a
  /// static 'Recording' caption (the finalization window).
  final DateTime? sessionStartTime;

  /// The monitoring pause: incoming samples are being discarded and the
  /// buffer is frozen (see [DataHub.pause]).
  final bool isPaused;

  final VoidCallback onToggleRecord;
  final VoidCallback onTogglePause;
  final VoidCallback onTare;

  /// Opens the per-channel tare sheet; disabled while recording like TARE.
  final VoidCallback onTareSettings;

  const new({
    super.key,
    required this.isRecording,
    required this.isPaused,
    required this.onToggleRecord,
    required this.onTogglePause,
    required this.onTare,
    required this.onTareSettings,
    this.sessionStartTime,
  });

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final status = Theme.of(context).extension<StatusColors>()!;
    final taring = context.select<DataHub, bool>((h) => h.taring);
    final startTime = sessionStartTime;
    // Pause and recording are mutually exclusive: either discards data a
    // session promised to keep. The disabled state (not a snackbar) is the
    // refusal — the loud mode control explains why the row is half-dead.
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
      child: Row(
        mainAxisAlignment: .spaceEvenly,
        crossAxisAlignment: .start,
        children: [
          Row(
            mainAxisSize: .min,
            crossAxisAlignment: .start,
            children: [
              _ModeControl(
                tooltip: isPaused ? 'Resume monitoring' : 'Pause monitoring',
                icon: Icon(isPaused ? Icons.play_arrow : Icons.pause),
                caption: Text(isPaused ? 'Paused' : 'Monitoring'),
                sizingCaptions: const ['Monitoring', 'Paused'],
                onPressed: isRecording ? null : onTogglePause,
                outlined: !isPaused,
                backgroundColor: isPaused ? status.warningContainer : null,
                foregroundColor: isPaused ? status.onWarningContainer : null,
              ),
              const SizedBox(width: 24),
              _ModeControl(
                tooltip: isRecording ? 'Stop recording' : 'Start recording',
                icon: Icon(
                  isRecording ? Icons.stop : Icons.fiber_manual_record,
                ),
                caption: isRecording && startTime != null
                    ? _RecordingElapsedText(startTime: startTime)
                    : Text(isRecording ? 'Recording' : 'Record'),
                sizingCaptions: const ['Record', 'Recording', '00:00:00'],
                onPressed: isPaused ? null : onToggleRecord,
                backgroundColor: isRecording ? cs.error : null,
                foregroundColor: isRecording ? cs.onError : null,
              ),
            ],
          ),
          Row(
            mainAxisSize: .min,
            children: [
              Tooltip(
                message: 'Tare all channels',
                excludeFromSemantics: true,
                child: OutlinedButton(
                  onPressed: isRecording || isPaused ? null : onTare,
                  style: OutlinedButton.styleFrom(
                    padding: const EdgeInsets.symmetric(horizontal: 16),
                    shape: _splitLeft,
                  ),
                  // Sized to 'TARING' in all states so the split button never
                  // shifts while a tare window fills.
                  child: _FixedWidthText(
                    sizingTexts: const ['TARE', 'TARING'],
                    child: Text(taring ? 'TARING' : 'TARE'),
                  ),
                ),
              ),
              const SizedBox(width: 4),
              // The tooltip carries the name for sighted users; the icon has
              // to carry it too, or assistive tech reaches an unnamed button
              // (tooltip semantics land on a node above it, with no tap).
              Tooltip(
                message: 'Tare options',
                excludeFromSemantics: true,
                child: OutlinedButton(
                  onPressed: isRecording || isPaused ? null : onTareSettings,
                  style: OutlinedButton.styleFrom(shape: _splitRight),
                  child: const Icon(Icons.tune, semanticLabel: 'Tare options'),
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }
}

/// One toggle-style mode control of the action row: the icon grants the
/// action, the caption names the current state. Mode controls (record,
/// monitor pause) use this; momentary actions (TARE) stay plain buttons.
/// Loud states (recording in flight, monitoring paused) paint filled with
/// [backgroundColor]; the mutual exclusion guarantees a loud control is
/// never the disabled one, so styled buttons need no disabled tokens.
class _ModeControl extends StatelessWidget {
  const new({
    required this.tooltip,
    required this.icon,
    required this.caption,
    required this.sizingCaptions,
    required this.onPressed,
    this.outlined = false,
    this.backgroundColor,
    this.foregroundColor,
  });

  /// The full verb+object phrase ('Pause monitoring'); also the semantics
  /// label. Tooltips show even when the button is disabled.
  final String tooltip;
  final Widget icon;
  final Widget caption;

  /// All caption strings this control can show; laid out invisibly so
  /// switching state never changes the column's width.
  final List<String> sizingCaptions;

  final VoidCallback? onPressed;

  /// Quiet presentation (monitoring running normally); loud states are
  /// filled via [backgroundColor]/[foregroundColor].
  final bool outlined;
  final Color? backgroundColor;
  final Color? foregroundColor;

  @override
  Widget build(BuildContext context) {
    final captionStyle = Theme.of(context).textTheme.labelSmall?.copyWith(
      color: Theme.of(context).colorScheme.onSurfaceVariant,
      fontFeatures: const [FontFeature.tabularFigures()],
    );
    final button = outlined
        ? IconButton.outlined(
            onPressed: onPressed,
            tooltip: tooltip,
            icon: icon,
          )
        : IconButton.filled(
            onPressed: onPressed,
            tooltip: tooltip,
            icon: icon,
            style: backgroundColor == null
                ? null
                : IconButton.styleFrom(
                    backgroundColor: backgroundColor,
                    foregroundColor: foregroundColor,
                  ),
          );
    return Column(
      mainAxisSize: .min,
      children: [
        button,
        DefaultTextStyle(
          style: captionStyle ?? const TextStyle(),
          child: _FixedWidthText(sizingTexts: sizingCaptions, child: caption),
        ),
      ],
    );
  }
}

/// Centers [child] inside a box as wide as the widest string in [sizingTexts]
/// under the ambient [DefaultTextStyle], without mounting extra [Text] widgets.
class _FixedWidthText extends StatelessWidget {
  const new({required this.sizingTexts, required this.child});

  final List<String> sizingTexts;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final style = DefaultTextStyle.of(context).style;
    final scaler = MediaQuery.textScalerOf(context);
    final direction = Directionality.of(context);
    var width = 0.0;
    for (final text in sizingTexts) {
      final painter = TextPainter(
        text: TextSpan(text: text, style: style),
        textScaler: scaler,
        textDirection: direction,
        maxLines: 1,
      )..layout();
      if (painter.width > width) width = painter.width;
      painter.dispose();
    }
    return SizedBox(
      width: width.ceilToDouble(),
      child: Center(widthFactor: 1, heightFactor: 1, child: child),
    );
  }
}

/// The recording control's live `mm:ss` caption; rebuilds only when the
/// whole second changes.
class _RecordingElapsedText extends StatefulWidget {
  const new({required this.startTime});

  final DateTime startTime;

  @override
  State<_RecordingElapsedText> createState() => _RecordingElapsedTextState();
}

class _RecordingElapsedTextState extends State<_RecordingElapsedText>
    with SingleTickerProviderStateMixin {
  late final Ticker _ticker;
  Duration _elapsed = Duration.zero;

  @override
  void initState() {
    super.initState();
    _elapsed = DateTime.now().difference(widget.startTime);
    _ticker = createTicker((_) {
      final whole = Duration(
        seconds: DateTime.now().difference(widget.startTime).inSeconds,
      );
      if (whole != _elapsed) setState(() => _elapsed = whole);
    })..start();
  }

  @override
  void didUpdateWidget(covariant _RecordingElapsedText oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.startTime != widget.startTime) {
      _elapsed = DateTime.now().difference(widget.startTime);
    }
  }

  @override
  void dispose() {
    _ticker.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => Text(formatElapsedClock(_elapsed));
}
