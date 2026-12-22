import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:material_ui/material_ui.dart';
import 'package:provider/provider.dart';
import 'package:url_launcher/url_launcher.dart';

import '../models/app_meta.dart';
import '../models/display_unit.dart';
import '../models/stats_table_options.dart';
import '../services/app_settings.dart';
import '../services/data_hub.dart';
import '../widgets/middle_click_autoscroll.dart';
import '../widgets/section_header.dart';
import '../widgets/wide_layout.dart';

class SettingsTab extends StatefulWidget {
  const new({super.key});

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
    const bool dart2wasm = bool.fromEnvironment('dart.tool.dart2wasm');
    context.select<DataHub, int>((h) => h.calibrationVersion);
    final availability = context.read<DataHub>().unitAvailability;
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
              const SizedBox(height: 16),

              Text(
                'Stats table experiments',
                style: Theme.of(context).textTheme.titleSmall,
              ),
              const SizedBox(height: 8),
              _StatsChoice<StatsTableLayout>(
                name: 'layout',
                label: 'Channel arrangement',
                value: settings.statsTableLayout,
                options: const [
                  (StatsTableLayout.channelsAsColumns, 'Columns'),
                  (StatsTableLayout.twoDeckHeader, 'Two-deck'),
                  (StatsTableLayout.channelsAsRows, 'Rows'),
                ],
                onChanged: (value) =>
                    unawaited(settings.setStatsTableLayout(value)),
              ),
              _StatsChoice<ChannelHeaderStyle>(
                name: 'header',
                label: 'Visibility control',
                value: settings.channelHeaderStyle,
                options: const [
                  (ChannelHeaderStyle.eyeIcons, 'Eye icons'),
                  (ChannelHeaderStyle.pills, 'Pills'),
                ],
                onChanged: (value) =>
                    unawaited(settings.setChannelHeaderStyle(value)),
              ),
              _StatsChoice<ClipIndicatorStyle>(
                name: 'clip',
                label: 'ADC rail warning',
                value: settings.clipIndicatorStyle,
                options: const [
                  (ClipIndicatorStyle.headerIcon, 'Header'),
                  (ClipIndicatorStyle.liveCell, 'Live value'),
                ],
                onChanged: (value) =>
                    unawaited(settings.setClipIndicatorStyle(value)),
              ),
              const SizedBox(height: 24),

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
              TextButton.icon(
                onPressed: () {
                  unawaited(
                    launchUrl(
                      Uri.https(
                        'github.com',
                        '/K3Engineering/dynamite_app/blob/main/PRIVACY_POLICY.md',
                      ),
                      mode: LaunchMode.externalApplication,
                    ),
                  );
                },
                icon: const Icon(Icons.open_in_new),
                label: const Text('Privacy policy'),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _StatsChoice<T extends Enum> extends StatelessWidget {
  const new({
    required this.name,
    required this.label,
    required this.value,
    required this.options,
    required this.onChanged,
  });

  final String name;
  final String label;
  final T value;
  final List<(T, String)> options;
  final ValueChanged<T> onChanged;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: Column(
        crossAxisAlignment: .start,
        children: [
          Text(label, style: Theme.of(context).textTheme.bodyMedium),
          const SizedBox(height: 4),
          SegmentedButton<T>(
            segments: [
              for (final (option, text) in options)
                ButtonSegment(
                  value: option,
                  label: Text(
                    text,
                    key: ValueKey('stats-choice-$name-${option.name}'),
                  ),
                ),
            ],
            selected: {value},
            showSelectedIcon: false,
            onSelectionChanged: (selection) => onChanged(selection.single),
          ),
        ],
      ),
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
