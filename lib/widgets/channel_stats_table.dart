import 'package:material_ui/material_ui.dart';

import '../models/channel_readout.dart';
import '../models/load_cell.dart';
import '../services/app_settings.dart';
import 'channel_palette.dart';

/// Channel signal statistics shared by live monitoring and session inspection.
/// Values and mode come from [ReadoutSnapshot]; this widget owns presentation
/// only. [LiveReadoutLayout] changes the arrangement, not the displayed data.
class ChannelStatsTable extends StatelessWidget {
  new({
    super.key,
    required this.labels,
    required this.activeChannels,
    required this.onToggleChannel,
    required this.snapshot,
    required this.layout,
    required this.confidenceDimming,
    this.stale = false,
    required this.showNoise,
    required this.onToggleNoise,
    this.clipped,
  }) : assert(
         labels.length == activeChannels.length &&
             snapshot.channels.length == labels.length &&
             (clipped == null || clipped.length == labels.length),
         'channel lists must agree in length',
       );

  final List<String> labels;
  final List<bool> activeChannels;
  final ValueChanged<int> onToggleChannel;
  final ReadoutSnapshot snapshot;
  final LiveReadoutLayout layout;
  final bool confidenceDimming;
  final bool stale;
  final bool showNoise;
  final ValueChanged<NoiseMetric> onToggleNoise;
  final List<bool>? clipped;

  bool get _stale => stale;

  double? _primary(int ch) => snapshot.primaryFor(ch);

  Widget _reading(
    BuildContext context, {
    required double? value,
    required bool active,
    required bool stale,
    required double? sigma,
    required bool emphasized,
  }) {
    final theme = Theme.of(context);
    final muted = theme.colorScheme.outline.withValues(alpha: active ? 1 : .4);
    final style =
        (emphasized ? theme.textTheme.titleMedium : theme.textTheme.bodySmall)
            ?.copyWith(
              fontWeight: emphasized ? .bold : null,
              fontFeatures: const [FontFeature.tabularFigures()],
            );
    if (!active || value == null) {
      return FittedBox(
        fit: .scaleDown,
        alignment: .centerRight,
        child: Text.rich(
          TextSpan(text: active ? '—' : '--'),
          textAlign: .right,
          style: style?.copyWith(color: muted),
        ),
      );
    }
    final reading = snapshot.unit.reading(
      value,
      sigma: sigma,
      dimConfidence: confidenceDimming,
    );
    final color = stale ? muted : null;
    final split = reading.text.length - reading.uncertainDigits;
    // A dimmed digit shares the reading's full semantics: its shape is extra
    // precision context, not a different value for assistive technology.
    final text = Text.rich(
      TextSpan(
        text: reading.text.substring(0, split),
        children: [
          TextSpan(
            text: reading.text.substring(split),
            style: style?.copyWith(color: theme.colorScheme.onSurfaceVariant),
          ),
        ],
      ),
      textAlign: .right,
      maxLines: 1,
      style: style?.copyWith(color: color),
    );
    // Columns gain a digit or two on a phone only by reducing their font;
    // never use ellipsis, which would misrepresent a measurement.
    return FittedBox(fit: .scaleDown, alignment: .centerRight, child: text);
  }

  Widget _noise(BuildContext context, int ch) {
    final stat = snapshot.channels[ch];
    final active = activeChannels[ch];
    final value = active ? stat?.noise : null;
    final rung = snapshot.noiseRung;
    return Text(
      value == null
          ? (active ? '—' : '--')
          : snapshot.unit.formatNoiseValue(value, rung),
      textAlign: .right,
      maxLines: 1,
      style: Theme.of(context).textTheme.bodySmall?.copyWith(
        fontFeatures: const [FontFeature.tabularFigures()],
        color: !active || _stale ? Theme.of(context).colorScheme.outline : null,
      ),
    );
  }

  Widget _derivativeValue(BuildContext context, int ch) {
    final value = activeChannels[ch] ? snapshot.channels[ch]?.derivative : null;
    return Text(
      value == null
          ? (activeChannels[ch] ? '—' : '--')
          : snapshot.unit.formatNoiseValue(value, snapshot.derivativeRung),
      textAlign: .right,
      maxLines: 1,
      style: Theme.of(context).textTheme.bodySmall?.copyWith(
        fontFeatures: const [FontFeature.tabularFigures()],
        color: !activeChannels[ch] || _stale
            ? Theme.of(context).colorScheme.outline
            : null,
      ),
    );
  }

  Widget _noiseToggle(BuildContext context) {
    return Semantics(
      button: true,
      label: showNoise
          ? 'Noise statistic. Switch between RMS and peak-to-peak'
          : 'Noise statistic hidden',
      enabled: showNoise,
      child: InkWell(
        onTap: showNoise
            ? () => onToggleNoise(switch (snapshot.noiseMetric) {
                .rms => .peakToPeak,
                .peakToPeak => .rms,
              })
            : null,
        borderRadius: BorderRadius.circular(4),
        child: Tooltip(
          message: 'Tap to switch noise statistic',
          child: Row(
            mainAxisSize: .min,
            children: [
              Flexible(
                child: Text(
                  '${snapshot.noiseMetric.shortLabel} (${snapshot.noiseRung.symbol})',
                  textAlign: .right,
                  style: _metricLabelStyle(context),
                ),
              ),
              const SizedBox(width: 2),
              Icon(
                Icons.swap_vert,
                size: 14,
                color: Theme.of(context).colorScheme.onSurfaceVariant,
              ),
            ],
          ),
        ),
      ),
    );
  }

  TextStyle? _metricLabelStyle(BuildContext context) =>
      Theme.of(context).textTheme.labelSmall
          ?.copyWith(color: Theme.of(context).colorScheme.onSurfaceVariant);

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.fromLTRB(16, 6, 16, 6),
    child: switch (layout) {
      .columns => _columns(context),
      .strips => _strips(context),
      .badges => _badges(context),
    },
  );

  Widget _unitLine(BuildContext context) {
    final tared = [
      for (int ch = 0; ch < labels.length; ch++)
        if (activeChannels[ch] && snapshot.channels[ch]?.tared == true) ch,
    ];
    return Row(
      children: [
        Text(
          'In ${snapshot.unit.symbol}'
          '${tared.isEmpty ? '' : '  ·  NET ${tared.length}/${activeChannels.where((v) => v).length}'}',
          style: _metricLabelStyle(context),
        ),
      ],
    );
  }

  Widget _channelHeader(BuildContext context, int ch) {
    final active = activeChannels[ch];
    final color = active
        ? getChannelColor(ch)
        : Theme.of(context).colorScheme.outline;
    return _channelTap(
      ch,
      child: Column(
        mainAxisSize: .min,
        children: [
          Row(
            mainAxisAlignment: .end,
            children: [
              SizedBox(
                width: 18,
                child: active && clipped != null
                    ? _ClipStatusIcon(clipped: clipped![ch], channel: ch)
                    : null,
              ),
              Flexible(
                child: Text(
                  labels[ch],
                  textAlign: .right,
                  overflow: .ellipsis,
                  maxLines: 1,
                  style: Theme.of(context).textTheme.labelSmall
                      ?.copyWith(color: color, fontWeight: .bold),
                ),
              ),
            ],
          ),
          Padding(
            padding: const EdgeInsets.only(top: 1),
            child: ColoredBox(
              color: active ? color : color.withValues(alpha: .3),
              child: const SizedBox(height: 3, width: double.infinity),
            ),
          ),
        ],
      ),
    );
  }

  Widget _channelTap(int ch, {required Widget child}) {
    final active = activeChannels[ch];
    final primary = _primary(ch);
    final primaryText = primary == null
        ? 'unavailable'
        : '${snapshot.unit.reading(primary).text} ${snapshot.unit.symbol}';
    final action = active ? 'disable' : 'enable';
    return Semantics(
      button: true,
      toggled: active,
      label: active
          ? '${rigSlotTitle(ch)}. ${snapshot.primaryLabel}: $primaryText. Tap to $action'
          : '${rigSlotTitle(ch)}. Disabled. Tap to $action',
      child: Tooltip(
        message: 'Tap to $action ${labels[ch]}',
        child: GestureDetector(
          behavior: .opaque,
          onTap: () => onToggleChannel(ch),
          child: MouseRegion(cursor: SystemMouseCursors.click, child: child),
        ),
      ),
    );
  }

  Widget _columns(BuildContext context) {
    return Column(
      children: [
        _unitLine(context),
        Table(
          columnWidths: {
            0: const IntrinsicColumnWidth(),
            for (int ch = 0; ch < labels.length; ch++)
              ch + 1: const FlexColumnWidth(),
          },
          defaultVerticalAlignment: .middle,
          children: [
            TableRow(
              children: [
                const SizedBox.shrink(),
                for (int ch = 0; ch < labels.length; ch++)
                  Padding(
                    padding: const EdgeInsets.only(bottom: 3),
                    child: _channelHeader(context, ch),
                  ),
              ],
            ),
            for (final metric in [
              snapshot.primaryLabel,
              'Peak',
              if (showNoise) 'Noise',
              if (snapshot.hasDerivative) snapshot.derivativeLabel,
            ])
              TableRow(
                children: [
                  Padding(
                    padding: const EdgeInsets.only(right: 3),
                    child: metric == 'Noise'
                        ? _noiseToggle(context)
                        : Text(metric, style: _metricLabelStyle(context)),
                  ),
                  for (int ch = 0; ch < labels.length; ch++)
                    _channelTap(
                      ch,
                      child: switch (metric) {
                        _ when metric == snapshot.primaryLabel => _reading(
                          context,
                          value: snapshot.channels[ch]?.primary,
                          active: activeChannels[ch],
                          stale: _stale,
                          sigma: snapshot.channels[ch]?.primarySigma,
                          emphasized: true,
                        ),
                        'Peak' => _peakValue(context, ch),
                        'Noise' => _noise(context, ch),
                        _ => _derivativeValue(context, ch),
                      },
                    ),
                ],
              ),
          ],
        ),
      ],
    );
  }

  Widget _strips(BuildContext context) => Column(
    children: [
      _unitLine(context),
      _metricCaptions(context, strips: true),
      for (int ch = 0; ch < labels.length; ch++)
        Padding(
          padding: const EdgeInsets.symmetric(vertical: 1),
          child: _channelTap(
            ch,
            child: Container(
              decoration: BoxDecoration(
                color: Theme.of(context).colorScheme.surface,
                borderRadius: BorderRadius.circular(5),
                border: Border(
                  left: BorderSide(
                    color: activeChannels[ch]
                        ? getChannelColor(ch)
                        : Theme.of(context).colorScheme.outline
                              .withValues(alpha: .3),
                    width: 3,
                  ),
                ),
              ),
              padding: const EdgeInsets.fromLTRB(6, 4, 4, 3),
              child: Column(
                mainAxisSize: .min,
                children: [
                  Row(
                    crossAxisAlignment: .center,
                    children: [
                      SizedBox(width: 78, child: _stripName(context, ch)),
                      Expanded(
                        child: _reading(
                          context,
                          value: snapshot.channels[ch]?.primary,
                          active: activeChannels[ch],
                          stale: _stale,
                          sigma: snapshot.channels[ch]?.primarySigma,
                          emphasized: true,
                        ),
                      ),
                      SizedBox(width: 64, child: _peakValue(context, ch)),
                      if (showNoise)
                        SizedBox(width: 54, child: _noise(context, ch)),
                    ],
                  ),
                  if (snapshot.hasDerivative)
                    Row(
                      children: [
                        Expanded(
                          child: Text(
                            snapshot.derivativeLabel,
                            style: _metricLabelStyle(context),
                          ),
                        ),
                        _derivativeValue(context, ch),
                      ],
                    ),
                ],
              ),
            ),
          ),
        ),
    ],
  );

  Widget _stripName(BuildContext context, int ch) {
    final active = activeChannels[ch];
    return Column(
      crossAxisAlignment: .start,
      children: [
        Row(
          children: [
            SizedBox(
              width: clipped == null ? 0 : 16,
              child: active
                  ? _ClipStatusIcon(clipped: clipped?[ch] ?? false, channel: ch)
                  : null,
            ),
            Expanded(
              child: Text(
                labels[ch],
                maxLines: 1,
                overflow: .ellipsis,
                style: Theme.of(context).textTheme.labelSmall?.copyWith(
                  color: active
                      ? getChannelColor(ch)
                      : Theme.of(context).colorScheme.outline,
                  fontWeight: .bold,
                ),
              ),
            ),
            if (snapshot.channels[ch]?.tared == true)
              Text('NET', style: _metricLabelStyle(context)),
          ],
        ),
        _CapacityMeter(readout: snapshot.channels[ch], channel: ch),
      ],
    );
  }

  Widget _metricCaptions(BuildContext context, {required bool strips}) {
    final style = _metricLabelStyle(context);
    return Row(
      children: [
        if (strips) const SizedBox(width: 81),
        if (strips)
          Expanded(
            child: Text(snapshot.primaryLabel, textAlign: .right, style: style),
          ),
        if (strips)
          SizedBox(
            width: 64,
            child: Text('Peak', textAlign: .right, style: style),
          ),
        if (showNoise && strips)
          SizedBox(
            width: 54,
            child: FittedBox(
              fit: .scaleDown,
              alignment: .centerRight,
              child: _noiseToggle(context),
            ),
          ),
        if (!strips) ...[
          Text(snapshot.primaryLabel, style: style),
          const Spacer(),
          Text('Peak', style: style),
          if (showNoise) ...[const SizedBox(width: 10), _noiseToggle(context)],
        ],
      ],
    );
  }

  Widget _badges(BuildContext context) => Column(
    children: [
      _unitLine(context),
      _metricCaptions(context, strips: false),
      LayoutBuilder(
        builder: (context, constraints) {
          final width = (constraints.maxWidth - 6) / 2;
          return Column(
            children: [
              for (int row = 0; row < (labels.length + 1) ~/ 2; row++)
                Padding(
                  padding: const EdgeInsets.only(bottom: 4),
                  child: Row(
                    children: [
                      for (int col = 0; col < 2; col++)
                        Padding(
                          padding: EdgeInsets.only(right: col == 0 ? 6 : 0),
                          child: SizedBox(
                            width: width,
                            child: labels.length > row * 2 + col
                                ? _badge(context, row * 2 + col)
                                : const SizedBox.shrink(),
                          ),
                        ),
                    ],
                  ),
                ),
            ],
          );
        },
      ),
    ],
  );

  Widget _badge(BuildContext context, int ch) {
    final theme = Theme.of(context);
    final active = activeChannels[ch];
    final color = active ? getChannelColor(ch) : theme.colorScheme.outline;
    return _channelTap(
      ch,
      child: Container(
        decoration: BoxDecoration(
          color: theme.colorScheme.surface,
          border: Border(
            top: BorderSide(
              color: active ? color : color.withValues(alpha: .3),
              width: 3,
            ),
          ),
          borderRadius: BorderRadius.circular(5),
        ),
        padding: const EdgeInsets.fromLTRB(8, 3, 8, 4),
        child: Column(
          children: [
            Row(
              children: [
                Expanded(
                  child: Text(
                    labels[ch],
                    maxLines: 1,
                    overflow: .ellipsis,
                    style: theme.textTheme.labelSmall?.copyWith(
                      color: color,
                      fontWeight: .bold,
                    ),
                  ),
                ),
                SizedBox(
                  width: clipped == null ? 0 : 16,
                  child: active
                      ? _ClipStatusIcon(
                          clipped: clipped?[ch] ?? false,
                          channel: ch,
                        )
                      : null,
                ),
                if (snapshot.channels[ch]?.tared == true)
                  Text('NET', style: _metricLabelStyle(context)),
              ],
            ),
            Align(
              alignment: .centerRight,
              child: FittedBox(
                fit: .scaleDown,
                alignment: .centerRight,
                child: _reading(
                  context,
                  value: snapshot.channels[ch]?.primary,
                  active: active,
                  stale: _stale,
                  sigma: snapshot.channels[ch]?.primarySigma,
                  emphasized: true,
                ),
              ),
            ),
            Row(
              children: [
                Expanded(
                  child: Text(
                    'pk ${active ? _peakText(ch) : '--'}',
                    style: _metricLabelStyle(context),
                  ),
                ),
                if (showNoise) _noise(context, ch),
              ],
            ),
            if (snapshot.hasDerivative)
              Row(
                children: [
                  Expanded(
                    child: Text('dF/dt', style: _metricLabelStyle(context)),
                  ),
                  _derivativeValue(context, ch),
                  Text(
                    ' ${snapshot.derivativeRung.symbol}/s',
                    style: _metricLabelStyle(context),
                  ),
                ],
              ),
            Align(
              alignment: .centerLeft,
              child: _CapacityMeter(
                readout: snapshot.channels[ch],
                channel: ch,
              ),
            ),
          ],
        ),
      ),
    );
  }

  String _peakText(int ch) {
    final peak = snapshot.channels[ch]?.peak;
    return peak == null ? '—' : snapshot.unit.reading(peak).text;
  }

  Widget _peakValue(BuildContext context, int ch) => FittedBox(
    fit: .scaleDown,
    alignment: .centerRight,
    child: Text(
      activeChannels[ch] ? _peakText(ch) : '--',
      textAlign: .right,
      style: Theme.of(context).textTheme.bodySmall?.copyWith(
        fontFeatures: const [FontFeature.tabularFigures()],
        color: !activeChannels[ch] || _stale
            ? Theme.of(context).colorScheme.outline
            : null,
      ),
      maxLines: 1,
      softWrap: false,
    ),
  );
}

/// Fixture tare plus the primary reading against the gross ADC range. The
/// vertical mark is rated cell capacity; all three persist at every graph
/// zoom, where the corresponding in-plot limit zones may be off-screen.
class _CapacityMeter extends StatelessWidget {
  const new({required this.readout, required this.channel});
  final ChannelReadout? readout;
  final int channel;

  @override
  Widget build(BuildContext context) {
    final readout = this.readout;
    final tare = readout?.tareUse;
    final signal = readout?.signalUse;
    final capacity = readout?.capacityUse;
    if (tare == null || signal == null) return const SizedBox(height: 6);
    final gross = (tare + signal).abs();
    final description =
        'Tare at ${(tare * 100).round()}% of ADC range; '
        'current gross at ${(gross * 100).round()}%'
        '${capacity == null ? '' : '; cell rated limit at ${(capacity * 100).round()}%'}';
    return Semantics(
      label: description,
      child: Tooltip(
        message: description,
        child: Padding(
          padding: const EdgeInsets.only(top: 3, right: 3),
          child: SizedBox(
            height: 3,
            width: 50,
            child: Stack(
              clipBehavior: .none,
              children: [
                ColoredBox(
                  color: Theme.of(context).colorScheme.outlineVariant,
                  child: const SizedBox.expand(),
                ),
                FractionallySizedBox(
                  alignment: .centerLeft,
                  widthFactor: tare.clamp(0.0, 1.0),
                  child: ColoredBox(
                    color: Theme.of(context).colorScheme.outline,
                    child: const SizedBox.expand(),
                  ),
                ),
                FractionallySizedBox(
                  alignment: .centerLeft,
                  widthFactor: gross.clamp(0.0, 1.0),
                  child: ColoredBox(
                    color: gross >= 1
                        ? Theme.of(context).colorScheme.error
                        : getChannelColor(channel),
                    child: const SizedBox.expand(),
                  ),
                ),
                if (capacity != null)
                  Positioned(
                    top: -1,
                    bottom: -1,
                    left: 47 * capacity.clamp(0.0, 1.0),
                    child: Container(
                      width: 3,
                      color: Theme.of(context).colorScheme.onSurfaceVariant,
                    ),
                  ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// Snaps on at the rail and fades once clear, so samples that straddle the
/// rail read as a steady warning rather than a flashing icon. The transparent
/// subtree unmounts at the end so it cannot retain invisible hit targets.
class _ClipStatusIcon extends StatefulWidget {
  const new({required this.clipped, required this.channel});
  final bool clipped;
  final int channel;

  @override
  State<_ClipStatusIcon> createState() => _ClipStatusIconState();
}

class _ClipStatusIconState extends State<_ClipStatusIcon> {
  bool _gone = true;

  @override
  void initState() {
    super.initState();
    _gone = !widget.clipped;
  }

  @override
  void didUpdateWidget(_ClipStatusIcon oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.clipped) _gone = false;
  }

  @override
  Widget build(BuildContext context) {
    if (!widget.clipped && _gone) return const SizedBox.shrink();
    return AnimatedOpacity(
      opacity: widget.clipped ? 1 : 0,
      duration: widget.clipped ? .zero : const Duration(milliseconds: 800),
      onEnd: () {
        if (!widget.clipped) setState(() => _gone = true);
      },
      child: Tooltip(
        message:
            '${rigSlotTitle(widget.channel)} is at the ADC rail. The reading is clipping.',
        triggerMode: .tap,
        child: Icon(
          Icons.warning_rounded,
          size: 14,
          color: Theme.of(context).colorScheme.error,
        ),
      ),
    );
  }
}
