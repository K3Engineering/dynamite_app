import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meta/meta.dart';
import 'package:provider/provider.dart';

import '../models/analysis_pane.dart';
import '../models/app_meta.dart';
import '../analysis/result_overlays.dart';
import '../analysis/test_catalog.dart';
import '../analysis/test_family.dart';
import '../analysis/test_result.dart';
import '../models/channel_limits.dart';
import '../models/derived_channel.dart';
import '../models/graph_overlays.dart';
import '../models/session_catalog.dart';
import '../models/display_unit.dart';
import '../models/session_summary.dart';
import '../services/app_settings.dart';
import '../services/csv_export.dart';
import '../services/export_delivery.dart';
import '../services/session_data.dart';
import '../services/session_store.dart';
import '../utils/format.dart';
import '../widgets/channel_stats_table.dart';
import '../widgets/metrics_table.dart';
import '../widgets/session_flows.dart';
import '../widgets/empty_placeholder.dart';
import '../widgets/graph_components.dart';
import '../widgets/graph_view_controls.dart';
import '../widgets/share_delivery.dart';
import '../widgets/snackbars.dart';

enum _SessionAction { rename, notes, downloadCsv, shareCsv, delete }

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

  /// The analysis pane slot's selection (see [GraphWorkspace.analysis]).
  final ValueNotifier<AnalysisPaneSelection> _analysisPane = ValueNotifier(
    const AnalysisPaneSelection(),
  );

  /// Viewing preference local to this open recording, initialized to the
  /// unit used when recording started. Unit changes never rewrite the
  /// recording or Live's app-wide default.
  late DisplayUnit _unit = widget.session.displayUnit;

  /// Derived channels hidden in this screen's graph, by index within
  /// [SessionData.derivedChannels]. Sessions persist only hardware-channel
  /// visibility (recordings are raw-only), so derived visibility is
  /// screen-local.
  final Set<int> _hiddenDerived = {};

  late final SessionStore _store = context.read<SessionStore>();
  late final ValueListenable<SessionCatalogState> _catalog = _store.catalog;

  @override
  void initState() {
    super.initState();
    unawaited(_store.ensureCatalogLoaded().catchError((_) {}));
    unawaited(_loadData());
  }

  @override
  void dispose() {
    _analysisPane.dispose();
    _graphCtrl.dispose();
    super.dispose();
  }

  Future<void> _loadData() async {
    try {
      final data = await _store.loadSession(widget.session.id);
      if (!mounted) return;
      setState(() => _loadState = _Ready(data));
    } catch (e) {
      if (!mounted) return;
      setState(() => _loadState = _Failed(e));
    }
  }

  void _setDisplayUnit(DisplayUnit unit) => setState(() => _unit = unit);

  void _onAnalysisPaneChanged(SessionData data, AnalysisPaneSelection next) {
    if (next.kind == AnalysisPaneKind.compare &&
        _analysisPane.value.kind != AnalysisPaneKind.compare) {
      _graphCtrl.goLive(
        span: _graphCtrl.defaultLiveSpan(data.graphBounds),
        bounds: data.graphBounds,
      );
    }
    _analysisPane.value = next;
  }

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<SessionCatalogState>(
      valueListenable: _catalog,
      builder: (context, state, _) {
        return switch (state) {
          SessionCatalogLoading() => _buildSession(widget.session),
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
            final session? => _buildSession(session),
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

  Widget _buildSession(SessionSummary session) => Scaffold(
    appBar: AppBar(
      title: Text(session.name.isEmpty ? untitledSessionName : session.name),
      actions: [
        PopupMenuButton<_SessionAction>(
          onSelected: (action) => unawaited(_onMenuAction(action, session)),
          itemBuilder: (_) => [
            const PopupMenuItem(value: .rename, child: Text('Rename')),
            const PopupMenuItem(value: .notes, child: Text('Edit notes')),
            PopupMenuItem(
              value: .downloadCsv,
              enabled: _loadState is _Ready,
              child: const Text('Download CSV'),
            ),
            PopupMenuItem(
              value: .shareCsv,
              enabled: _loadState is _Ready && fileShareSupportedHere,
              child: Text(
                'Share CSV'
                '${fileShareSupportedHere ? '' : ' (not supported here)'}',
              ),
            ),
            PopupMenuItem(
              value: .delete,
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
      _Ready(:final data) => _buildContent(session, data),
    },
  );

  /// The per-test section for this session, if it has a test result: its
  /// graph overlays plus the header/table block. The test definition comes
  /// from the catalog (one source of truth for ids); unknown ids (written by
  /// a newer build) get a count-only note rather than a crash.
  ({GraphOverlays? overlays, Widget? section}) _testResultSection(
    TestResult? result,
    SessionData data,
  ) {
    final r = result;
    if (r == null) return (overlays: null, section: null);

    Widget section(String title, int repCount, Widget? table) => Padding(
      padding: const EdgeInsets.symmetric(horizontal: 16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(title, style: Theme.of(context).textTheme.titleMedium),
          const SizedBox(height: 4),
          Text(
            '$repCount valid rep${repCount == 1 ? '' : 's'} · body weight '
            '${r.bodyWeightKgf.toStringAsFixed(1)} kgf',
            style: Theme.of(context).textTheme.bodySmall,
          ),
          if (table != null) ...[const SizedBox(height: 8), table],
        ],
      ),
    );

    final def = findTestDef(r.testId);
    if (def == null) {
      return (
        overlays: null,
        section: section('Test: ${r.testId}', r.reps.length, null),
      );
    }

    final List<EvaluatedRep> reps;
    try {
      reps = evaluateTestResult(r, data, def);
    } on TestResultUnreadable catch (e) {
      // Loud, not degraded: a table covering fewer reps than the header
      // claims would hide the loss. The session's graphs and CSV export stay
      // available.
      return (
        overlays: null,
        section: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16),
          child: EmptyPlaceholder(
            icon: Icons.warning_amber_outlined,
            title: 'Test analysis unavailable',
            hint:
                '${e.message} The recording itself is intact — export the '
                'CSV to read the raw data.',
            color: Theme.of(context).colorScheme.error,
          ),
        ),
      );
    }
    if (reps.isEmpty) return (overlays: null, section: null);
    return (
      overlays: mergeOverlays([for (final rep in reps) rep.overlays]),
      section: section(
        'Test: ${def.name}',
        reps.length,
        MetricsTable(spec: opsFor(def.family).table(reps)),
      ),
    );
  }

  Widget _buildContent(SessionSummary session, SessionData data) {
    final settings = context.watch<AppSettings>();
    final visibleChannels = session.visibleChannels;
    final hwCount = visibleChannels.length;
    final channelLabels = [
      ...session.channelLabels,
      for (final d in data.derivedChannels) d.label,
    ];
    final activeChannels = [
      ...visibleChannels,
      for (int i = 0; i < data.derivedChannels.length; i++)
        !_hiddenDerived.contains(i),
    ];
    final unit = _unit;
    final (overlays: testOverlays, section: testSection) = _testResultSection(
      session.testResult,
      data,
    );

    // The app-wide on-screen family (see [AppSettings.channelFamily]):
    // [tableIds] for the header (inactive included, greyed), the filtered
    // actives for the graphs.
    final tableIds = [
      for (int i = 0; i < channelLabels.length; i++)
        if (settings.channelFamily.includes(i)) i,
    ];
    final maxReadings = [
      for (final ch in tableIds)
        switch (data.channelExtremes(ch)) {
          final ext? when ch < hwCount =>
            data
                .converterFor(ch)
                .maxReading(unit, minRaw: ext.$1, maxRaw: ext.$2),
          final ext? => switch (data.seriesConverterFor(ch).netMap(unit)) {
            final net? => (value: net(ext.$2), status: LimitStatus.ok),
            null => null,
          },
          null => null,
        },
    ];
    // Math family selected but the session's own profile had no math
    // channels — a dead end, explain rather than show an empty graph.
    final showMathNote =
        settings.channelFamily == ChannelFamily.math &&
        data.derivedChannels.isEmpty;

    return SingleChildScrollView(
      child: Column(
        crossAxisAlignment: .stretch,
        children: [
          if (session.interrupted) const _InterruptedBanner(),
          ValueListenableBuilder<AnalysisPaneSelection>(
            valueListenable: _analysisPane,
            builder: (context, analysis, _) => SizedBox(
              // The analysis pane shares space with the force graph; an
              // active pane needs the taller block.
              height: analysis.kind == null ? 332 : 520,
              child: Column(
                children: [
                  Expanded(
                    child: Padding(
                      padding: const EdgeInsets.all(8.0),
                      child: showMathNote
                          ? const EmptyPlaceholder(
                              icon: Icons.calculate_outlined,
                              title: 'No math channels in this session',
                              hint:
                                  'Set up the rig\'s math channels in Settings '
                                  'before recording to use the Math view',
                            )
                          : GraphWorkspace(
                              data: data,
                              ctrl: _graphCtrl,
                              unit: unit,
                              activeChannels: [
                                for (final i in tableIds)
                                  if (activeChannels[i]) i,
                              ],
                              analysis: analysis,
                              onUnitChanged: _setDisplayUnit,
                              overlays: testOverlays,
                            ),
                    ),
                  ),
                  GraphViewControls(
                    selection: analysis,
                    onPaneChanged: (s) => _onAnalysisPaneChanged(data, s),
                    mathProfile: data.mathProfile,
                    data: data,
                    ctrl: _graphCtrl,
                    unit: unit,
                    onUnitChanged: _setDisplayUnit,
                  ),
                ],
              ),
            ),
          ),

          // Channel header (same tappable table as the live view; hardware
          // toggles persist per session, derived toggles are screen-local).
          ChannelStatsTable(
            labels: [for (final i in tableIds) channelLabels[i]],
            activeChannels: [for (final i in tableIds) activeChannels[i]],
            unassignedChannels: [
              for (final i in tableIds)
                data.hasBoardNominals &&
                    i < hwCount &&
                    unit.isForce &&
                    data.calibrations[i].loadCell == null,
            ],
            onToggleChannel: (pos) {
              final index = tableIds[pos];
              if (index < hwCount) {
                unawaited(
                  _store
                      .toggleVisibleChannel(session.id, index)
                      .catchError(_showActionError),
                );
              } else {
                final i = index - hwCount;
                setState(
                  () => _hiddenDerived.contains(i)
                      ? _hiddenDerived.remove(i)
                      : _hiddenDerived.add(i),
                );
              }
            },
            unit: unit,
            rows: [
              ChannelStatsRow(
                label: 'Max',
                emphasized: true,
                values: [for (final reading in maxReadings) reading?.value],
                limits: [
                  for (final reading in maxReadings) reading?.status ?? .ok,
                ],
              ),
              // The amount the session's frozen tare zeroed out (gross at
              // the tare point; 0 for a channel recorded without a tare).
              // A hardware-channel concept: derived channels show '—'.
              ChannelStatsRow(
                label: 'Tare offset',
                values: [
                  for (final i in tableIds)
                    i < hwCount ? data.converterFor(i).tareOffset(unit) : null,
                ],
              ),
            ],
          ),

          if (testSection case final section?) ...[
            const Divider(height: 24),
            section,
          ],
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

  Future<void> _onMenuAction(
    _SessionAction action,
    SessionSummary session,
  ) async {
    switch (action) {
      case .rename:
        await renameSessionFlow(
          context,
          sessionId: session.id,
          currentName: session.name,
        );
      case .notes:
        await notesSessionFlow(
          context,
          sessionId: session.id,
          currentNotes: session.notes,
        );
      case .downloadCsv:
        final state = _loadState;
        if (state is _Ready) {
          await _downloadCsv(session, state.data);
        }
      case .shareCsv:
        final state = _loadState;
        if (state is _Ready) {
          await _shareCsv(session, state.data);
        }
      case .delete:
        await _deleteAndPop(session);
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
    final unit = await _pickExportUnit(_unit, data);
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
  /// chosen by the user), preselected to the unit currently being viewed.
  /// Returns null when cancelled — the caller stays silent then.
  @useResult
  Future<DisplayUnit?> _pickExportUnit(DisplayUnit initial, SessionData data) {
    return showDialog<DisplayUnit>(
      context: context,
      builder: (ctx) {
        var selected = initial;
        // A blank column is valid CSV output, not a failed export, but it
        // should never be a surprise after choosing the unit.
        String? warningFor(DisplayUnit unit) {
          final convertible = [
            for (int channel = 0; channel < data.channels.length; channel++)
              data.converterFor(channel).netMap(unit) != null,
          ];
          if (convertible.every((value) => !value)) {
            return 'No channels can convert to ${unit.symbol}; converted '
                'columns will be blank.';
          }
          if (convertible.any((value) => !value)) {
            return 'Channels without load cell specs will have blank columns.';
          }
          return null;
        }

        return StatefulBuilder(
          builder: (ctx, setState) => AlertDialog(
            title: const Text('Export CSV'),
            content: RadioGroup<DisplayUnit>(
              groupValue: selected,
              onChanged: (unit) {
                if (unit != null) setState(() => selected = unit);
              },
              child: SingleChildScrollView(
                child: Column(
                  mainAxisSize: .min,
                  children: [
                    for (final unit in DisplayUnit.values)
                      RadioListTile<DisplayUnit>(
                        value: unit,
                        title: Text(unit.symbol),
                        subtitle: Text(unit.label),
                      ),
                    if (warningFor(selected) case final warning?)
                      Padding(
                        padding: const EdgeInsets.fromLTRB(16, 4, 16, 8),
                        child: Text(
                          warning,
                          style: Theme.of(context).textTheme.bodySmall
                              ?.copyWith(
                                color: Theme.of(context).colorScheme.error,
                              ),
                        ),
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
          Text(value, style: const TextStyle(fontWeight: FontWeight.w500)),
        ],
      ),
    );
  }
}
