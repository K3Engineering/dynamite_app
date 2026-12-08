import 'package:material_ui/material_ui.dart';

import '../models/display_unit.dart';
import '../models/load_cell.dart';
import 'channel_palette.dart';

@immutable
class ChannelStatsRow {
  const new({
    required this.label,
    required this.values,
    this.emphasized = false,
    this.stale = false,
  });

  /// Row label shown in the leading column.
  final String label;

  /// One value per channel, in [ChannelStatsTable.unit] units; null means the
  /// unit is unavailable (renders '—').
  final List<double?> values;

  /// Primary-reading styling (larger, bold).
  final bool emphasized;

  /// Dim the values (a stale reading).
  final bool stale;
}

/// Per-channel header and stats. Tapping any channel cell toggles its owner-
/// defined visibility; an unassigned channel has no separate action.
class ChannelStatsTable extends StatelessWidget {
  new({
    super.key,
    required this.labels,
    required this.activeChannels,
    required this.unassignedChannels,
    required this.onToggleChannel,
    required this.unit,
    required this.rows,
    this.clipped,
    this.showLoadCellSettingsHint = false,
    this.hatchUnassignedChannels = false,
  }) : assert(
         _oneValuePerChannel(
           labels,
           activeChannels,
           unassignedChannels,
           rows,
           clipped,
         ),
         'labels, channel flags, rows and clipped must agree in length',
       );

  static bool _oneValuePerChannel(
    List<String> labels,
    List<bool> activeChannels,
    List<bool> unassignedChannels,
    List<ChannelStatsRow> rows,
    List<bool>? clipped,
  ) =>
      activeChannels.length == labels.length &&
      unassignedChannels.length == labels.length &&
      rows.every((r) => r.values.length == labels.length) &&
      (clipped == null || clipped.length == labels.length);

  final List<String> labels;

  /// Whether each channel is enabled; inactive ones show '--' and are dimmed.
  final List<bool> activeChannels;

  /// Whether each channel's conversion is unavailable because it has no load
  /// cell. Explicit rather than inferred from null values: an empty graph
  /// window also produces nulls, including in recorded sessions.
  final List<bool> unassignedChannels;

  /// Called with the channel index when any of its cells is tapped.
  final ValueChanged<int> onToggleChannel;

  /// Unit the row [ChannelStatsRow.values] are expressed in.
  final DisplayUnit unit;

  /// Stat rows below the channel header.
  final List<ChannelStatsRow> rows;

  /// Per-channel ADC-rail flag; null = no status display.
  final List<bool>? clipped;

  /// Include the route to the fix under "No cell". Live stats only; a recorded
  /// session describes an old rig, for which the route is not an instruction.
  final bool showLoadCellSettingsHint;

  /// Draw diagonal hatching inside each active unassigned channel's panel.
  final bool hatchUnassignedChannels;

  // The icon/text row is 16, followed by 4 padding, a 3-high bar and 8 padding.
  // The label gutter reserves this height so its first stat aligns with Live.
  static const double _channelHeaderHeight = 31;

  /// Height of a value plus [_TableCellValue]'s 1-pixel vertical padding.
  static double _valueRowHeight(BuildContext context, TextStyle? style) {
    final painter = TextPainter(
      text: TextSpan(text: '0', style: style),
      textDirection: Directionality.of(context),
      textScaler: MediaQuery.textScalerOf(context),
    )..layout();
    final height = painter.height + 2;
    painter.dispose();
    return height;
  }

  static Widget? _statusIcon({
    required bool clipped,
    required bool active,
    required int channel,
  }) {
    if (!active) return null;
    return _ClipStatusIcon(clipped: clipped, channel: channel);
  }

  Widget _channelHeader(BuildContext context, int i) {
    final staleColor = Theme.of(context).colorScheme.outline;
    final active = activeChannels[i];
    final unassigned = active && unassignedChannels[i];
    final color = active
        ? getChannelColor(i)
        : staleColor.withValues(alpha: 0.3);
    return Tooltip(
      message: '${active ? 'Hide' : 'Show'} ${rigSlotTitle(i)}',
      child: _TappableChannelCell(
        key: ValueKey('channel-stats-header-$i'),
        channel: i,
        active: active,
        onTap: () => onToggleChannel(i),
        child: SizedBox(
          height: _channelHeaderHeight,
          child: Column(
            children: [
              Padding(
                padding: const EdgeInsets.only(bottom: 4, left: 4, right: 4),
                child: SizedBox(
                  height: 16,
                  child: Row(
                    mainAxisAlignment: .end,
                    children: [
                      SizedBox(
                        width: 20,
                        height: 16,
                        child: Icon(
                          active
                              ? Icons.visibility_outlined
                              : Icons.visibility_off_outlined,
                          size: 14,
                          color: Theme.of(context).colorScheme.onSurfaceVariant,
                        ),
                      ),
                      // Fixed-width slot so the label never reflows.
                      SizedBox(
                        width: 20,
                        height: 16,
                        child: _statusIcon(
                          clipped: clipped?[i] ?? false,
                          active: active,
                          channel: i,
                        ),
                      ),
                      Flexible(
                        child: Text(
                          labels[i],
                          textAlign: .right,
                          style: Theme.of(context).textTheme.labelSmall
                              ?.copyWith(
                                color: active
                                    ? getChannelColor(i)
                                    : staleColor.withValues(alpha: 0.5),
                              ),
                          maxLines: 1,
                          overflow: .ellipsis,
                        ),
                      ),
                    ],
                  ),
                ),
              ),
              Padding(
                padding: const EdgeInsets.only(bottom: 8, left: 2, right: 2),
                child: _ChannelBar(color: color, dashed: unassigned),
              ),
            ],
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final channelCount = labels.length;
    final headerStyle = Theme.of(context).textTheme.labelSmall
        ?.copyWith(fontWeight: FontWeight.bold);
    const tabularFigures = [FontFeature.tabularFigures()];
    final monoStyle = Theme.of(context).textTheme.bodySmall
        ?.copyWith(fontFeatures: tabularFigures);
    final emphasizedStyle = Theme.of(context).textTheme.titleMedium
        ?.copyWith(fontWeight: .bold, fontFeatures: tabularFigures);
    final normalRowHeight = _valueRowHeight(context, monoStyle);
    final emphasizedRowHeight = _valueRowHeight(context, emphasizedStyle);

    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
      child: Stack(
        children: [
          IntrinsicHeight(
            child: Row(
              crossAxisAlignment: .stretch,
              children: [
                Column(
                  mainAxisSize: .min,
                  crossAxisAlignment: .start,
                  children: [
                    const SizedBox(height: _channelHeaderHeight),
                    for (final row in rows)
                      SizedBox(
                        height: row.emphasized
                            ? emphasizedRowHeight
                            : normalRowHeight,
                        child: Align(
                          alignment: .centerLeft,
                          child: Text(row.label, style: headerStyle),
                        ),
                      ),
                  ],
                ),
                for (int i = 0; i < channelCount; i++)
                  Expanded(
                    child: Column(
                      mainAxisSize: .min,
                      crossAxisAlignment: .stretch,
                      children: [
                        _channelHeader(context, i),
                        if (activeChannels[i] && unassignedChannels[i])
                          Expanded(
                            child: _TappableChannelCell(
                              channel: i,
                              active: true,
                              onTap: () => onToggleChannel(i),
                              child: Padding(
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 2,
                                ),
                                child: _UnassignedChannelPanel(
                                  showSettingsHint: showLoadCellSettingsHint,
                                  hatched: hatchUnassignedChannels,
                                ),
                              ),
                            ),
                          )
                        else
                          for (final row in rows)
                            _TableCellValue(
                              channel: i,
                              value: row.values[i],
                              unit: unit,
                              isActive: activeChannels[i],
                              isStale: row.stale,
                              textStyle: row.emphasized
                                  ? emphasizedStyle
                                  : monoStyle,
                              onTap: () => onToggleChannel(i),
                            ),
                      ],
                    ),
                  ),
              ],
            ),
          ),
          Positioned(
            top: 13,
            left: 0,
            child: Text('In ${unit.symbol}', style: headerStyle),
          ),
        ],
      ),
    );
  }
}

/// A channel's colored identity bar. Dashes mark an active channel whose
/// force conversion cannot produce a trace in the selected unit.
class _ChannelBar extends StatelessWidget {
  const new({required this.color, required this.dashed});

  final Color color;
  final bool dashed;

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      width: double.infinity,
      height: 3,
      child: dashed
          ? CustomPaint(painter: _DashedBarPainter(color))
          : ColoredBox(color: color),
    );
  }
}

class _DashedBarPainter extends CustomPainter {
  const new(this.color);

  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    final paint = Paint()..color = color;
    const dashWidth = 5.0;
    const dashGap = 3.0;
    for (var x = 0.0; x < size.width; x += dashWidth + dashGap) {
      final end = x + dashWidth;
      canvas.drawRect(
        Rect.fromLTWH(
          x,
          0,
          end < size.width ? dashWidth : size.width - x,
          size.height,
        ),
        paint,
      );
    }
  }

  @override
  bool shouldRepaint(_DashedBarPainter oldDelegate) =>
      oldDelegate.color != color;
}

/// The stats substitute for an active channel with no load cell. It extends
/// through the whole value area while preserving the normal row heights.
class _UnassignedChannelPanel extends StatelessWidget {
  const new({required this.showSettingsHint, required this.hatched});

  final bool showSettingsHint;
  final bool hatched;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final textStyle = Theme.of(context).textTheme.labelSmall
        ?.copyWith(height: 1.2, color: scheme.onSurfaceVariant);
    const radius = BorderRadius.all(Radius.circular(4));
    return ClipRRect(
      borderRadius: radius,
      child: DecoratedBox(
        decoration: BoxDecoration(
          color: scheme.surfaceContainerHighest,
          border: Border.all(color: scheme.outlineVariant),
          borderRadius: radius,
        ),
        child: CustomPaint(
          // Behind the labels, over the tonal fill.
          painter: hatched
              ? _HatchPainter(scheme.outline.withValues(alpha: 0.10))
              : null,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 2, vertical: 3),
            child: Center(
              child: Column(
                mainAxisSize: .min,
                children: [
                  Text(
                    'No cell',
                    textAlign: .center,
                    style: textStyle?.copyWith(fontWeight: .w600),
                  ),
                  if (showSettingsHint) ...[
                    // Fixed lines keep the chevron attached to Settings when
                    // a narrow column is combined with larger system text.
                    Text(
                      'Settings ›',
                      textAlign: .center,
                      style: textStyle?.copyWith(color: scheme.outline),
                    ),
                    Text(
                      'Load cells',
                      textAlign: .center,
                      style: textStyle?.copyWith(color: scheme.outline),
                    ),
                  ],
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _HatchPainter extends CustomPainter {
  const new(this.color);

  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    final paint = Paint()
      ..color = color
      ..strokeWidth = 1;
    for (var x = -size.height; x < size.width; x += 6) {
      canvas.drawLine(
        Offset(x, size.height),
        Offset(x + size.height, 0),
        paint,
      );
    }
  }

  @override
  bool shouldRepaint(_HatchPainter oldDelegate) => oldDelegate.color != color;
}

/// ADC-rail warning icon: snaps on at the first clipped sample and fades out
/// once clear, so a hovering rail reads as steady. The subtree unmounts when
/// faded (an opacity-zero tooltip trigger would still answer pointer hits).
class _ClipStatusIcon extends StatefulWidget {
  const new({required this.clipped, required this.channel});

  /// Instantaneous rail flag.
  final bool clipped;
  final int channel;

  static const Duration _fadeOut = Duration(milliseconds: 800);

  @override
  State<_ClipStatusIcon> createState() => _ClipStatusIconState();
}

class _ClipStatusIconState extends State<_ClipStatusIcon> {
  /// Whether the icon is fully faded and unmounted. A never-clipped channel
  /// mounts nothing, and the initial zero-opacity build never animates, so
  /// [AnimatedOpacity.onEnd] alone can't be relied on.
  bool _gone = true;

  @override
  void initState() {
    super.initState();
    _gone = !widget.clipped;
  }

  @override
  void didUpdateWidget(_ClipStatusIcon oldWidget) {
    super.didUpdateWidget(oldWidget);
    // The zero-duration fade-in makes the reappearance instant in this
    // build; no setState needed since a build follows didUpdateWidget.
    if (widget.clipped) _gone = false;
  }

  void _onFadeEnd() {
    if (!widget.clipped) setState(() => _gone = true);
  }

  @override
  Widget build(BuildContext context) {
    if (!widget.clipped && _gone) return const SizedBox.shrink();
    return AnimatedOpacity(
      opacity: widget.clipped ? 1.0 : 0.0,
      duration: widget.clipped ? Duration.zero : _ClipStatusIcon._fadeOut,
      onEnd: _onFadeEnd,
      child: Tooltip(
        message:
            '${rigSlotTitle(widget.channel)} is at the ADC rail. The reading is clipping.',
        child: Icon(
          Icons.warning_rounded,
          size: 14,
          color: Theme.of(context).colorScheme.error,
        ),
      ),
    );
  }
}

/// Tap-target wrapper for a channel cell: pointer cursor, opaque hit testing,
/// the toggle callback, and screen-reader semantics.
class _TappableChannelCell extends StatelessWidget {
  const new({
    super.key,
    required this.channel,
    required this.active,
    required this.onTap,
    required this.child,
  });

  final int channel;
  final bool active;
  final VoidCallback onTap;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    return MouseRegion(
      cursor: SystemMouseCursors.click,
      child: Semantics(
        button: true,
        toggled: active,
        label: rigSlotTitle(channel),
        child: GestureDetector(behavior: .opaque, onTap: onTap, child: child),
      ),
    );
  }
}

class _TableCellValue extends StatelessWidget {
  const new({
    required this.channel,
    required this.value,
    required this.unit,
    required this.isActive,
    required this.isStale,
    required this.textStyle,
    required this.onTap,
  });

  final int channel;

  /// The value in [unit] units; null when unavailable (rendered '—').
  final double? value;
  final DisplayUnit unit;
  final bool isActive;
  final bool isStale;
  final TextStyle? textStyle;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final staleColor = Theme.of(context).colorScheme.outline;
    final value = this.value;

    final String displayText = !isActive
        ? '--'
        : (value == null ? '—' : unit.formatValueOnly(value));
    final color = !isActive
        ? staleColor.withValues(alpha: 0.4)
        : ((isStale || value == null) ? staleColor : null);

    return _TappableChannelCell(
      channel: channel,
      active: isActive,
      onTap: onTap,
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 1, horizontal: 1),
        child: Text(
          displayText,
          textAlign: .right,
          style: textStyle?.copyWith(color: color),
          maxLines: 1,
          overflow: .visible,
        ),
      ),
    );
  }
}
