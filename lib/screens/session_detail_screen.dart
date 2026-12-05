import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meta/meta.dart';
import 'package:provider/provider.dart';

import '../models/app_meta.dart';
import '../models/session_catalog.dart';
import '../services/app_settings.dart';
import '../models/channel_readout.dart';
import '../models/display_unit.dart';
import '../models/session_summary.dart';
import '../services/csv_export.dart';
import '../services/export_delivery.dart';
import '../services/session_data.dart';
import '../services/session_store.dart';
import '../utils/format.dart';
import '../widgets/channel_stats_table.dart';
import '../widgets/dialogs.dart';
import '../widgets/session_flows.dart';
import '../widgets/empty_placeholder.dart';
import '../widgets/graph_components.dart';
import '../widgets/graph_view_controls.dart';
import '../widgets/snackbars.dart';

class SessionDetailScreen extends StatefulWidget {
  const new({super.key, required this.session});

  final SessionSummary session;

  @override
  State<SessionDetailScreen> createState() => _SessionDetailScreenState();
}

class _SessionDetailScreenState extends State<SessionDetailScreen> {
  /// Load state of the session's sample data (see [_LoadState]).
  _LoadState _loadState = const _Loading();

  final GraphController _graphCtrl = GraphController(isLiveSource: false);

  /// dF/dt pane visibility for the replay graph.
  bool _showDerivative = false;

  late final ValueListenable<SessionCatalogState> _catalog;

  @override
  void initState() {
    super.initState();
    _catalog = SessionStore.instance.catalog;
    unawaited(SessionStore.instance.ensureCatalogLoaded().catchError((_) {}));
    unawaited(_loadData());
  }

  Future<void> _loadData() async {
    try {
      final data = await SessionStore.instance.loadSession(widget.session.id);
      if (!mounted) return;
      setState(() => _loadState = _Ready(data));
    } catch (e) {
      if (!mounted) return;
      setState(() => _loadState = _Failed(e));
    }
  }

  @override
  void dispose() {
    _graphCtrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final settings = context.watch<AppSettings>();

    return ValueListenableBuilder<SessionCatalogState>(
      valueListenable: _catalog,
      builder: (context, state, _) {
        return switch (state) {
          SessionCatalogLoading() => _buildSession(settings, widget.session),
          SessionCatalogFailed(:final error) => Scaffold(
            appBar: AppBar(title: const Text('Error loading sessions')),
            body: EmptyPlaceholder(
              icon: Icons.error_outline,
              title: 'Error loading sessions',
              hint: '$error',
              color: Theme.of(context).colorScheme.error,
            ),
          ),
          SessionCatalogReady(:final catalog) => switch (catalog.session(
            widget.session.id,
          )) {
            final session? => _buildSession(settings, session),
            null => Scaffold(
              appBar: AppBar(title: const Text('Session unavailable')),
              body: const EmptyPlaceholder(
                icon: Icons.folder_off,
                title: 'Session unavailable',
                hint: 'The session was deleted or is damaged',
              ),
            ),
          },
        };
      },
    );
  }

  Widget _buildSession(
    AppSettings settings,
    SessionSummary session,
  ) => Scaffold(
    appBar: AppBar(
      title: Text(session.name.isEmpty ? untitledSessionName : session.name),
      actions: [
        PopupMenuButton<String>(
          onSelected: (action) => unawaited(_onMenuAction(action, session)),
          itemBuilder: (_) => [
            const PopupMenuItem(value: 'rename', child: Text('Rename')),
            const PopupMenuItem(value: 'notes', child: Text('Edit notes')),
            PopupMenuItem(
              value: 'download_csv',
              enabled: _loadState is _Ready,
              child: const Text('Download CSV'),
            ),
            PopupMenuItem(
              value: 'share_csv',
              enabled: _loadState is _Ready && fileShareSupportedHere,
              child: Text(
                'Share CSV'
                '${fileShareSupportedHere ? '' : ' (not supported here)'}',
              ),
            ),
            PopupMenuItem(
              value: 'delete',
              child: Text(
                'Delete',
                style: TextStyle(color: Theme.of(context).colorScheme.error),
              ),
            ),
          ],
        ),
      ],
    ),
    body: switch (_loadState) {
      _Loading() => const Center(child: CircularProgressIndicator()),
      _Failed(:final error) => EmptyPlaceholder(
        icon: Icons.error_outline,
        title: 'Error loading session',
        hint: '$error',
        color: Theme.of(context).colorScheme.error,
      ),
      _Ready(:final data) => _buildContent(settings, session, data),
    },
  );

  Widget _buildContent(
    AppSettings settings,
    SessionSummary session,
    SessionData data,
  ) {
    final visibleChannels = session.visibleChannels;
    final channelLabels = session.channelLabels;
    final unit = settings.displayUnit.effective(data.unitAvailability);

    return SingleChildScrollView(
      child: Column(
        crossAxisAlignment: .stretch,
        children: [
          if (session.interrupted) const _InterruptedBanner(),
          // Replay shares live's statistical window and presentation: pan or
          // zoom the plot and all three readouts summarize exactly that slice.
          ListenableBuilder(
            listenable: _graphCtrl,
            builder: (context, _) {
              final (start, end) = _graphCtrl.effectiveRange(
                data.totalSamples,
                data.oldestSample,
                generation: data.dataGeneration,
              );
              final snapshot = computeReadout(
                data,
                start: start,
                end: end,
                followingLiveEdge: false,
                unit: unit,
                activeChannels: visibleChannels,
                noiseMetric: settings.livePeakToPeak ? .peakToPeak : .rms,
                includeDerivative: _showDerivative,
              );
              return Column(
                children: [
                  ChannelStatsTable(
                    labels: channelLabels,
                    activeChannels: visibleChannels,
                    onToggleChannel: (index) => unawaited(
                      SessionStore.instance
                          .toggleVisibleChannel(session.id, index)
                          .catchError(_showActionError),
                    ),
                    snapshot: snapshot,
                    layout: settings.liveReadoutLayout,
                    confidenceDimming: settings.liveConfidenceDimming,
                    stale: false,
                    showNoise: true,
                    onToggleNoise: (metric) =>
                        settings.setLivePeakToPeak(metric == .peakToPeak),
                  ),
                  SizedBox(
                    height: 332,
                    child: Padding(
                      padding: const EdgeInsets.all(8.0),
                      child: GraphWorkspace(
                        data: data,
                        ctrl: _graphCtrl,
                        unit: unit,
                        activeChannels: [
                          for (int i = 0; i < visibleChannels.length; i++)
                            if (visibleChannels[i]) i,
                        ],
                        showDerivative: _showDerivative,
                      ),
                    ),
                  ),
                ],
              );
            },
          ),

          GraphViewControls(
            showDerivative: _showDerivative,
            onToggleDerivative: () =>
                setState(() => _showDerivative = !_showDerivative),
            data: data,
            ctrl: _graphCtrl,
          ),

          const Divider(height: 24),

          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16),
            child: Column(
              crossAxisAlignment: .start,
              children: [
                Text(
                  'Statistics',
                  style: Theme.of(context).textTheme.titleMedium,
                ),
                const SizedBox(height: 8),
                _StatRow(
                  label: 'Duration',
                  value: formatDuration(
                    Duration(milliseconds: session.durationMs),
                  ),
                ),
                _StatRow(
                  label: 'Sample Rate',
                  value: '${session.sampleRate} Hz',
                ),
                _StatRow(label: 'Samples', value: '${data.sampleCount}'),
                _StatRow(
                  label: 'Tare offset',
                  value: [
                    for (int ch = 0; ch < data.channels.length; ch++)
                      '${channelLabels[ch]}: ${_formatTare(data, ch, unit)}',
                  ].join('\n'),
                ),
              ],
            ),
          ),

          if (session.notes.isNotEmpty) ...[
            const Divider(height: 24),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16),
              child: Column(
                crossAxisAlignment: .start,
                children: [
                  Text('Notes', style: Theme.of(context).textTheme.titleMedium),
                  const SizedBox(height: 8),
                  Text(session.notes),
                ],
              ),
            ),
          ],

          const SizedBox(height: 24),

          // Export buttons: download (save-as dialog / browser download) on
          // every platform, share sheet wherever the OS has one.
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16),
            child: Row(
              children: [
                Expanded(
                  child: OutlinedButton.icon(
                    onPressed: () => _downloadCsv(session, data),
                    icon: const Icon(Icons.download),
                    label: const Text('Download CSV'),
                  ),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: OutlinedButton.icon(
                    onPressed: fileShareSupportedHere
                        ? () => _shareCsv(session, data)
                        : null,
                    icon: const Icon(Icons.share),
                    label: const Text('Share CSV'),
                  ),
                ),
              ],
            ),
          ),

          const SizedBox(height: 32),
        ],
      ),
    );
  }

  Future<void> _onMenuAction(String action, SessionSummary session) async {
    try {
      switch (action) {
        case 'rename':
          await _showRenameDialog(session);
        case 'notes':
          await _showNotesDialog(session);
        case 'download_csv':
          final state = _loadState;
          if (state is _Ready) {
            await _downloadCsv(session, state.data);
          }
        case 'share_csv':
          final state = _loadState;
          if (state is _Ready) {
            await _shareCsv(session, state.data);
          }
        case 'delete':
          await _deleteAndPop(session);
      }
    } catch (error) {
      _showActionError(error);
    }
  }

  void _showActionError(Object error) {
    if (mounted) {
      showErrorSnackBar(
        ScaffoldMessenger.of(context),
        'Session action failed: $error',
      );
    }
  }

  Future<void> _showRenameDialog(SessionSummary session) => renameSessionFlow(
    context,
    sessionId: session.id,
    currentName: session.name,
  );

  Future<void> _showNotesDialog(SessionSummary session) async {
    final newNotes = await showTextPrompt(
      context,
      title: 'Edit notes',
      label: 'Notes',
      initial: session.notes,
      maxLines: 5,
    );
    if (newNotes != null) {
      await SessionStore.instance.setSessionNotes(session.id, newNotes);
    }
  }

  Future<void> _deleteAndPop(SessionSummary session) async {
    final deleted = await deleteSessionFlow(
      context,
      sessionId: session.id,
      name: session.name,
    );
    if (mounted && deleted) Navigator.of(context).pop();
  }

  /// The CSV export flow: pick the converted unit, build the artifact, hand
  /// it to [deliver] (download or share). A cancelled unit pick returns null,
  /// which keeps the snackbar silent.
  Future<void> _exportCsv(
    SessionSummary session,
    SessionData data,
    ExportDelivery deliver,
  ) => runExportAction(context, () async {
    final generator = context.read<AppMeta>().generator;
    final unit = await _pickExportUnit(session.displayUnit);
    if (unit == null || !context.mounted) return null;
    return deliver(
      buildSessionCsvArtifact(
        sessionName: session.name,
        recordedAtIso: session.recordedAt,
        deviceInfo: session.deviceInfo,
        data: data,
        unit: unit,
        generator: generator,
        interrupted: session.interrupted,
      ),
    );
  }, errorTitle: 'CSV export');

  Future<void> _downloadCsv(SessionSummary session, SessionData data) =>
      _exportCsv(session, data, downloadDelivery('Download session CSV'));

  Future<void> _shareCsv(SessionSummary session, SessionData data) =>
      _exportCsv(session, data, shareDelivery('Share CSV', context));

  /// Ask the user for the export's converted unit (one file, one unit,
  /// chosen by the user), preselected to [initial].
  /// Returns null when cancelled — the caller stays silent then.
  @useResult
  Future<DisplayUnit?> _pickExportUnit(DisplayUnit initial) {
    return showDialog<DisplayUnit>(
      context: context,
      builder: (ctx) {
        var selected = initial;
        return StatefulBuilder(
          builder: (ctx, setState) => AlertDialog(
            title: const Text('Export CSV'),
            content: SingleChildScrollView(
              child: RadioGroup<DisplayUnit>(
                groupValue: selected,
                onChanged: (unit) {
                  if (unit != null) setState(() => selected = unit);
                },
                child: Column(
                  mainAxisSize: .min,
                  children: [
                    for (final u in DisplayUnit.values)
                      RadioListTile<DisplayUnit>(
                        value: u,
                        title: Text(u.symbol),
                        subtitle: Text(u.label),
                      ),
                  ],
                ),
              ),
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.of(ctx).pop(),
                child: const Text('Cancel'),
              ),
              FilledButton(
                onPressed: () => Navigator.of(ctx).pop(selected),
                child: const Text('Export'),
              ),
            ],
          ),
        );
      },
    );
  }
}

/// Disclosure strip for a session whose recording never completed (crash,
/// dead tab, failed finalize): the tail may be missing.
class _InterruptedBanner extends StatelessWidget {
  const new();

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    return Container(
      color: colors.errorContainer,
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
      child: Row(
        children: [
          Icon(Icons.warning_amber, size: 18, color: colors.onErrorContainer),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              'Recording was interrupted and did not stop cleanly — '
              'data may be truncated',
              style: TextStyle(color: colors.onErrorContainer),
            ),
          ),
        ],
      ),
    );
  }
}

String _formatTare(SessionData data, int ch, DisplayUnit unit) {
  final offset = data.converterFor(ch).tareOffset(unit);
  return offset == null ? '—' : unit.format(offset);
}

// -- Load state --

/// Load state for the session's sample data: still loading, failed, or ready.
sealed class _LoadState {
  const new();
}

final class _Loading extends _LoadState {
  const new();
}

final class _Failed extends _LoadState {
  const new(this.error);

  final Object error;
}

final class _Ready extends _LoadState {
  const new(this.data);

  final SessionData data;
}

// -- Stat row widget --

class _StatRow extends StatelessWidget {
  const new({required this.label, required this.value});

  final String label;
  final String value;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 4),
      child: Row(
        mainAxisAlignment: .spaceBetween,
        children: [
          Text(label, style: Theme.of(context).textTheme.bodyMedium),
          Expanded(
            child: Text(
              value,
              textAlign: .right,
              style: const TextStyle(fontWeight: .w500),
            ),
          ),
        ],
      ),
    );
  }
}
