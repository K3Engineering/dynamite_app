import 'package:material_ui/material_ui.dart';

import '../models/display_unit.dart';
import '../models/load_cell.dart';
import '../models/stats_table_options.dart';
import 'channel_palette.dart';

@immutable
class ChannelStatsRow {
  const new({
    required this.label,
    required this.values,
    this.emphasized = false,
    this.stale = false,
  });

  /// Row label shown in the leading column (or heading in the row layout).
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
/// defined visibility. [clipped] is live-only raw ADC status: the first stat
/// row receives the warning in [ClipIndicatorStyle.liveCell] mode.
class ChannelStatsTable extends StatelessWidget {
  new({
    super.key,
    required this.labels,
    required this.activeChannels,
    required this.unassignedChannels,
    required this.onToggleChannel,
    required this.unit,
    required this.rows,
    required this.layout,
    required this.channelHeaderStyle,
    required this.clipIndicatorStyle,
    this.clipped,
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

  final DisplayUnit unit;
  final List<ChannelStatsRow> rows;

  /// Per-channel ADC-rail flag; null = no live status (recorded sessions).
  final List<bool>? clipped;

  final StatsTableLayout layout;
  final ChannelHeaderStyle channelHeaderStyle;
  final ClipIndicatorStyle clipIndicatorStyle;

  double get _columnHeaderHeight =>
      layout == StatsTableLayout.twoDeckHeader ? 45 : 31;

  bool _isClipped(int channel) => clipped?[channel] ?? false;

  bool _showHeaderClip(int channel) =>
      clipIndicatorStyle == ClipIndicatorStyle.headerIcon &&
      activeChannels[channel] &&
      _isClipped(channel);

  bool _highlightLiveCell(int channel) =>
      clipIndicatorStyle == ClipIndicatorStyle.liveCell && _isClipped(channel);

  Color _channelBarColor(BuildContext context, int channel) =>
      activeChannels[channel]
      ? getChannelColor(channel)
      : Theme.of(context).colorScheme.outline.withValues(alpha: 0.3);

  TextStyle _channelLabelStyle(BuildContext context, int channel) {
    final scheme = Theme.of(context).colorScheme;
    final color = channelHeaderStyle == ChannelHeaderStyle.pills
        ? (activeChannels[channel]
              ? scheme.onSurface
              : scheme.outline.withValues(alpha: 0.7))
        : (activeChannels[channel]
              ? getChannelColor(channel)
              : scheme.outline.withValues(alpha: 0.5));
    return Theme.of(context).textTheme.labelSmall!.copyWith(color: color);
  }

  Widget _plainChannelLabel(BuildContext context, int channel) => Text(
    labels[channel],
    textAlign: .right,
    style: _channelLabelStyle(context, channel),
    maxLines: 1,
    overflow: .ellipsis,
  );

  Widget _pillChannelLabel(BuildContext context, int channel) {
    final scheme = Theme.of(context).colorScheme;
    final active = activeChannels[channel];
    final channelColor = getChannelColor(channel);
    return ClipRRect(
      borderRadius: BorderRadius.circular(6),
      child: DecoratedBox(
        decoration: BoxDecoration(
          color: active ? channelColor.withValues(alpha: 0.08) : scheme.surface,
          border: Border.all(
            color: active
                ? channelColor.withValues(alpha: 0.55)
                : scheme.outlineVariant,
          ),
          borderRadius: BorderRadius.circular(6),
        ),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 4),
          child: Column(
            children: [
              Expanded(
                child: Align(
                  alignment: .centerRight,
                  child: _plainChannelLabel(context, channel),
                ),
              ),
              _ChannelBar(
                color: _channelBarColor(context, channel),
                dashed: active && unassignedChannels[channel],
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _eyeIcon(BuildContext context, int channel) => SizedBox(
    width: 20,
    height: 16,
    child: Icon(
      activeChannels[channel]
          ? Icons.visibility_outlined
          : Icons.visibility_off_outlined,
      size: 14,
      color: Theme.of(context).colorScheme.onSurfaceVariant,
    ),
  );

  Widget _headerClipIcon(BuildContext context, int channel) => Tooltip(
    key: ValueKey('channel-header-clip-$channel'),
    message:
        '${rigSlotTitle(channel)} is at the ADC rail. The reading is clipping.',
    child: Icon(
      Icons.warning_rounded,
      size: 14,
      color: Theme.of(context).colorScheme.error,
    ),
  );

  Widget _twoDeckUtilityStatus(BuildContext context, int channel) {
    final scheme = Theme.of(context).colorScheme;
    final showClip = _showHeaderClip(channel);
    return Stack(
      children: [
        Text(
          rigSlotTitle(channel),
          style: TextStyle(
            fontSize: 9.5,
            color: showClip ? Colors.transparent : scheme.outline,
          ),
        ),
        if (activeChannels[channel])
          IgnorePointer(
            ignoring: !showClip,
            child: AnimatedOpacity(
              opacity: showClip ? 1 : 0,
              duration: showClip
                  ? Duration.zero
                  : const Duration(milliseconds: 800),
              child: Row(
                mainAxisSize: .min,
                children: [
                  _headerClipIcon(context, channel),
                  const SizedBox(width: 2),
                  Text(
                    'CLIP',
                    style: TextStyle(
                      fontSize: 9.5,
                      fontWeight: .bold,
                      color: scheme.error,
                    ),
                  ),
                ],
              ),
            ),
          ),
      ],
    );
  }

  Widget _columnHeaderContents(BuildContext context, int channel) {
    if (layout == StatsTableLayout.twoDeckHeader) {
      return Column(
        children: [
          SizedBox(
            height: 15,
            child: FittedBox(
              fit: .scaleDown,
              alignment: .centerLeft,
              child: Row(
                mainAxisSize: .min,
                children: [
                  _twoDeckUtilityStatus(context, channel),
                  if (channelHeaderStyle == ChannelHeaderStyle.eyeIcons) ...[
                    const SizedBox(width: 4),
                    _eyeIcon(context, channel),
                  ],
                ],
              ),
            ),
          ),
          if (channelHeaderStyle == ChannelHeaderStyle.pills)
            SizedBox(height: 22, child: _pillChannelLabel(context, channel))
          else ...[
            Padding(
              padding: const EdgeInsets.only(left: 2, right: 2, bottom: 4),
              child: SizedBox(
                height: 15,
                child: _plainChannelLabel(context, channel),
              ),
            ),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 2),
              child: _ChannelBar(
                color: _channelBarColor(context, channel),
                dashed: activeChannels[channel] && unassignedChannels[channel],
              ),
            ),
          ],
          const SizedBox(height: 8),
        ],
      );
    }

    if (channelHeaderStyle == ChannelHeaderStyle.pills) {
      return Column(
        children: [
          SizedBox(height: 23, child: _pillChannelLabel(context, channel)),
          const SizedBox(height: 8),
        ],
      );
    }

    return Column(
      children: [
        Padding(
          padding: const EdgeInsets.only(bottom: 4, left: 4, right: 4),
          child: SizedBox(
            height: 16,
            child: Row(
              mainAxisAlignment: .end,
              children: [
                Flexible(child: _eyeIcon(context, channel)),
                if (clipIndicatorStyle == ClipIndicatorStyle.headerIcon)
                  Flexible(
                    child: SizedBox(
                      width: 20,
                      height: 16,
                      child: activeChannels[channel]
                          ? _ClipStatusIcon(
                              clipped: _isClipped(channel),
                              channel: channel,
                            )
                          : null,
                    ),
                  ),
                Flexible(child: _plainChannelLabel(context, channel)),
              ],
            ),
          ),
        ),
        Padding(
          padding: const EdgeInsets.only(bottom: 8, left: 2, right: 2),
          child: _ChannelBar(
            color: _channelBarColor(context, channel),
            dashed: activeChannels[channel] && unassignedChannels[channel],
          ),
        ),
      ],
    );
  }

  Widget _columnHeader(BuildContext context, int channel) => Tooltip(
    message:
        '${activeChannels[channel] ? 'Hide' : 'Show'} ${rigSlotTitle(channel)}',
    child: _TappableChannelCell(
      key: ValueKey('channel-stats-header-$channel'),
      channel: channel,
      active: activeChannels[channel],
      onTap: () => onToggleChannel(channel),
      child: SizedBox(
        height: _columnHeaderHeight,
        child: _columnHeaderContents(context, channel),
      ),
    ),
  );

  Widget _tableCell(
    int channel,
    int rowIndex,
    TextStyle? textStyle, {
    bool transposed = false,
  }) {
    final row = rows[rowIndex];
    final unassigned = activeChannels[channel] && unassignedChannels[channel];
    return _TableCellValue(
      key: rowIndex == 0 ? ValueKey('channel-live-value-$channel') : null,
      channel: channel,
      value: transposed && unassigned ? null : row.values[channel],
      unit: unit,
      isActive: activeChannels[channel],
      isStale: row.stale || (transposed && unassigned),
      textStyle: textStyle,
      railIndicator:
          rowIndex == 0 &&
          clipped != null &&
          clipIndicatorStyle == ClipIndicatorStyle.liveCell,
      clipped: rowIndex == 0 && _highlightLiveCell(channel),
      tappable: !transposed,
      onTap: () => onToggleChannel(channel),
    );
  }

  Widget _channelsAsColumns(
    BuildContext context,
    TextStyle? headerStyle,
    TextStyle? normalStyle,
    TextStyle? emphasizedStyle,
    double normalRowHeight,
    double emphasizedRowHeight,
  ) {
    return IntrinsicHeight(
      child: Row(
        crossAxisAlignment: .stretch,
        children: [
          Column(
            mainAxisSize: .min,
            crossAxisAlignment: .start,
            children: [
              SizedBox(
                height: _columnHeaderHeight,
                child: Padding(
                  padding: const EdgeInsets.only(top: 13),
                  child: Text(
                    'In ${unit.symbol}',
                    key: const ValueKey('channel-stats-unit'),
                    style: headerStyle,
                  ),
                ),
              ),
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
          for (int i = 0; i < labels.length; i++)
            Expanded(
              child: Column(
                mainAxisSize: .min,
                crossAxisAlignment: .stretch,
                children: [
                  _columnHeader(context, i),
                  if (activeChannels[i] && unassignedChannels[i])
                    Expanded(
                      child: _TappableChannelCell(
                        channel: i,
                        active: true,
                        onTap: () => onToggleChannel(i),
                        child: Padding(
                          padding: const EdgeInsets.symmetric(horizontal: 2),
                          child: _UnassignedChannelPanel(
                            railIndicator:
                                clipped != null &&
                                clipIndicatorStyle ==
                                    ClipIndicatorStyle.liveCell,
                            clipped: _highlightLiveCell(i),
                            channel: i,
                            clipHeight: emphasizedRowHeight,
                          ),
                        ),
                      ),
                    )
                  else
                    for (final (index, row) in rows.indexed)
                      _tableCell(
                        i,
                        index,
                        row.emphasized ? emphasizedStyle : normalStyle,
                      ),
                ],
              ),
            ),
        ],
      ),
    );
  }

  Widget _transposedChannelHeader(BuildContext context, int channel) {
    if (channelHeaderStyle == ChannelHeaderStyle.pills) {
      return Padding(
        padding: const EdgeInsets.only(right: 4),
        child: _pillChannelLabel(context, channel),
      );
    }
    return Row(
      children: [
        SizedBox(width: 14, child: _eyeIcon(context, channel)),
        const SizedBox(width: 4),
        Container(
          width: 3,
          height: 14,
          color: _channelBarColor(context, channel),
        ),
        const SizedBox(width: 4),
        Expanded(
          child: Text(
            activeChannels[channel] && unassignedChannels[channel]
                ? '${labels[channel]} · No cell specs'
                : labels[channel],
            style: _channelLabelStyle(context, channel),
            maxLines: 1,
            overflow: .ellipsis,
          ),
        ),
        if (_showHeaderClip(channel)) _headerClipIcon(context, channel),
      ],
    );
  }

  Widget _channelsAsRows(
    BuildContext context,
    TextStyle? headerStyle,
    TextStyle? normalStyle,
    TextStyle? emphasizedStyle,
    double normalRowHeight,
    double emphasizedRowHeight,
  ) {
    final rowHeight = normalRowHeight > emphasizedRowHeight
        ? normalRowHeight
        : emphasizedRowHeight;
    return Column(
      children: [
        SizedBox(
          height: 20,
          child: Row(
            children: [
              Expanded(
                flex: 2,
                child: Text('Channel (${unit.symbol})', style: headerStyle),
              ),
              for (final row in rows)
                Expanded(
                  child: Text(
                    row.label,
                    textAlign: .right,
                    style: headerStyle,
                    maxLines: 1,
                    overflow: .ellipsis,
                  ),
                ),
            ],
          ),
        ),
        for (int i = 0; i < labels.length; i++)
          Tooltip(
            message:
                '${activeChannels[i] ? 'Hide' : 'Show'} ${rigSlotTitle(i)}',
            child: _TappableChannelCell(
              key: ValueKey('channel-stats-header-$i'),
              channel: i,
              active: activeChannels[i],
              onTap: () => onToggleChannel(i),
              child: Container(
                height: rowHeight + 4,
                decoration: BoxDecoration(
                  border: Border(
                    bottom: BorderSide(
                      color: Theme.of(context).colorScheme.outlineVariant
                          .withValues(alpha: 0.45),
                    ),
                  ),
                ),
                child: Row(
                  children: [
                    Expanded(
                      flex: 2,
                      child: Padding(
                        padding: const EdgeInsets.symmetric(vertical: 2),
                        child: _transposedChannelHeader(context, i),
                      ),
                    ),
                    for (final (index, row) in rows.indexed)
                      Expanded(
                        child: FittedBox(
                          fit: .scaleDown,
                          alignment: .centerRight,
                          child: _tableCell(
                            i,
                            index,
                            row.emphasized ? emphasizedStyle : normalStyle,
                            transposed: true,
                          ),
                        ),
                      ),
                  ],
                ),
              ),
            ),
          ),
      ],
    );
  }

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

  @override
  Widget build(BuildContext context) {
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
      child: switch (layout) {
        StatsTableLayout.channelsAsRows => _channelsAsRows(
          context,
          headerStyle,
          monoStyle,
          emphasizedStyle,
          normalRowHeight,
          emphasizedRowHeight,
        ),
        StatsTableLayout.channelsAsColumns ||
        StatsTableLayout.twoDeckHeader => _channelsAsColumns(
          context,
          headerStyle,
          monoStyle,
          emphasizedStyle,
          normalRowHeight,
          emphasizedRowHeight,
        ),
      },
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

/// The rail layer over an unassigned channel. Only its Live-height header
/// turns red: the rest keeps naming the missing conversion configuration.
class _UnassignedChannelPanel extends StatelessWidget {
  const new({
    required this.railIndicator,
    required this.clipped,
    required this.channel,
    required this.clipHeight,
  });

  final bool railIndicator;
  final bool clipped;
  final int channel;
  final double clipHeight;

  @override
  Widget build(BuildContext context) {
    return Column(
      children: [
        if (railIndicator)
          _ClipHighlight(
            key: clipped ? ValueKey('channel-live-clip-$channel') : null,
            channel: channel,
            clipped: clipped,
            height: clipHeight,
            child: const SizedBox.expand(),
          )
        else
          SizedBox(height: clipHeight),
        Expanded(
          child: Center(
            child: Text(
              'No cell\nspecs',
              textAlign: .center,
              style: Theme.of(context).textTheme.labelSmall?.copyWith(
                height: 1.2,
                color: Theme.of(context).colorScheme.outline,
              ),
            ),
          ),
        ),
      ],
    );
  }
}

/// ADC-rail warning icon: snaps on at the first clipped sample and fades out
/// once clear, so a hovering rail reads as steady. The subtree unmounts when
/// faded (an opacity-zero tooltip trigger would still answer pointer hits).
class _ClipStatusIcon extends StatefulWidget {
  const new({required this.clipped, required this.channel});

  final bool clipped;
  final int channel;

  static const Duration _fadeOut = Duration(milliseconds: 800);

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
        key: ValueKey('channel-header-clip-${widget.channel}'),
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

/// Fixed geometry around a Live cell; only its background animates, so a
/// railing channel never changes the table's width or the value's position.
class _ClipHighlight extends StatelessWidget {
  const new({
    super.key,
    required this.channel,
    required this.clipped,
    required this.child,
    this.height,
  });

  final int channel;
  final bool clipped;
  final Widget child;
  final double? height;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return AnimatedContainer(
      height: height,
      duration: clipped ? Duration.zero : const Duration(milliseconds: 800),
      decoration: BoxDecoration(
        color: clipped ? scheme.error : scheme.error.withValues(alpha: 0),
        borderRadius: BorderRadius.circular(4),
      ),
      child: clipped
          ? Tooltip(
              message:
                  '${rigSlotTitle(channel)} is at the ADC rail. The raw input is clipping.',
              child: child,
            )
          : child,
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
    super.key,
    required this.channel,
    required this.value,
    required this.unit,
    required this.isActive,
    required this.isStale,
    required this.textStyle,
    required this.railIndicator,
    required this.clipped,
    required this.tappable,
    required this.onTap,
  });

  final int channel;

  /// The value in [unit] units; null when unavailable (rendered '—').
  final double? value;
  final DisplayUnit unit;
  final bool isActive;
  final bool isStale;
  final TextStyle? textStyle;
  final bool railIndicator;
  final bool clipped;
  final bool tappable;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final staleColor = scheme.outline;
    final value = this.value;

    final String displayText = !isActive
        ? '--'
        : (value == null ? '—' : unit.formatValueOnly(value));
    final color = clipped
        ? scheme.onError
        : !isActive
        ? staleColor.withValues(alpha: 0.4)
        : ((isStale || value == null) ? staleColor : null);

    final text = Padding(
      padding: const EdgeInsets.symmetric(vertical: 1, horizontal: 1),
      child: Text(
        displayText,
        textAlign: .right,
        style: textStyle?.copyWith(color: color),
        maxLines: 1,
        overflow: .visible,
      ),
    );

    final cell = railIndicator
        ? _ClipHighlight(
            key: clipped ? ValueKey('channel-live-clip-$channel') : null,
            channel: channel,
            clipped: clipped,
            child: text,
          )
        : text;
    if (!tappable) return cell;
    return _TappableChannelCell(
      channel: channel,
      active: isActive,
      onTap: onTap,
      child: cell,
    );
  }
}
