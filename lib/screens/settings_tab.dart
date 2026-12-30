import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:material_ui/material_ui.dart';
import 'package:provider/provider.dart';
import 'package:url_launcher/url_launcher.dart';

import '../models/app_meta.dart';
import '../models/derived_channel.dart';
import '../services/app_settings.dart';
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
