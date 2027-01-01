import 'package:material_ui/material_ui.dart';

import '../models/channel_limits.dart';
import '../models/display_unit.dart';
import '../models/load_cell.dart';
import '../models/stats_table_options.dart';
import '../status_colors.dart';
import 'channel_palette.dart';
import 'wide_layout.dart';

@immutable
class ChannelStatsRow {
  const new({
    required this.label,
    required this.values,
    this.emphasized = false,
    this.stale = false,
    this.limits,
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

  /// One value status per channel. Null carries no status (for example a
  /// seconds-long noise window, not a popped instantaneous reading).
  ///
  /// [LimitStatus] is evaluated against the actual samples behind EACH row:
  /// Live and loading-rate rows share their block limits; Max owns the status
  /// of its extremum. A zero-sized window can therefore override their styles
  /// per row without any table knowledge of which label means what.
  final List<LimitStatus>? limits;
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
    required this.layout,
    required this.surfaceStyle,
    this.unassignedLimits,
  }) : assert(
         _oneValuePerChannel(
           labels,
           activeChannels,
           unassignedChannels,
           rows,
           unassignedLimits,
         ),
         'labels, channel flags and row limits must agree in length',
       );

  static bool _oneValuePerChannel(
    List<String> labels,
    List<bool> activeChannels,
    List<bool> unassignedChannels,
    List<ChannelStatsRow> rows,
    List<LimitStatus>? unassignedLimits,
  ) =>
      activeChannels.length == labels.length &&
      unassignedChannels.length == labels.length &&
      rows.every(
        (r) =>
            r.values.length == labels.length &&
            (r.limits == null || r.limits!.length == labels.length),
      ) &&
      (unassignedLimits == null || unassignedLimits.length == labels.length);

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

  /// Stat rows below the channel header (or beside each channel in the row
  /// layout).
  final List<ChannelStatsRow> rows;

  /// Status of the Live band for active-but-unassigned channels. That row is
  /// occupied by unassigned-channel text instead of ordinary cells, so its
  /// rail status travels separately. Capacity status cannot exist there:
  /// without cell specifications there is no rated full scale. Null enables
  /// no panel highlighting (recorded sessions).
  final List<LimitStatus>? unassignedLimits;

  final StatsTableLayout layout;
  final StatsSurfaceStyle surfaceStyle;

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

  Color _channelBarColor(BuildContext context, int channel) =>
      activeChannels[channel]
      ? getChannelColor(channel)
      : Theme.of(context).colorScheme.outline.withValues(alpha: 0.3);

  Color _channelPanelColor(BuildContext context, int channel) {
    final surface = Theme.of(context).colorScheme.surface;
    final tinted =
        activeChannels[channel] &&
        (surfaceStyle == StatsSurfaceStyle.tinted ||
            surfaceStyle == StatsSurfaceStyle.tintedOutline);
    if (!tinted) return surface;
    return Color.alphaBlend(
      getChannelColor(channel).withValues(alpha: 0.08),
      surface,
    );
  }

  BoxDecoration _channelPanelDecoration(
    BuildContext context,
    int channel, {
    bool withSideStripe = false,
  }) {
    final scheme = Theme.of(context).colorScheme;
    final active = activeChannels[channel];
    final channelColor = getChannelColor(channel);
    final outlined =
        surfaceStyle == StatsSurfaceStyle.outlined ||
        surfaceStyle == StatsSurfaceStyle.tintedOutline;
    final outlineColor = active
        ? channelColor.withValues(alpha: 0.45)
        : scheme.outlineVariant;
    final edge = outlined ? BorderSide(color: outlineColor) : BorderSide.none;
    return BoxDecoration(
      color: _channelPanelColor(context, channel),
      border: Border(
        left: withSideStripe
            ? BorderSide(
                color: outlined
                    ? outlineColor
                    : _channelBarColor(context, channel),
                width: 3,
              )
            : edge,
        top: edge,
        right: edge,
        bottom: edge,
      ),
      borderRadius: BorderRadius.circular(5),
    );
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

  Widget _tableCell(
    int channel,
    int rowIndex,
    TextStyle? textStyle, {
    bool transposed = false,
  }) {
    final row = rows[rowIndex];
    return _TableCellValue(
      key: rowIndex == 0 ? ValueKey('channel-live-value-$channel') : null,
      channel: channel,
      value: row.values[channel],
      unit: unit,
      isActive: activeChannels[channel],
      isStale: row.stale,
      status: row.limits?[channel],
      textStyle: textStyle,
      tappable: !transposed,
      onTap: () => onToggleChannel(channel),
    );
  }

  Widget _channelsAsColumns(
    BuildContext context,
    TextStyle? headerStyle,
    TextStyle? monoStyle,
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
          for (int i = 0; i < labels.length; i++)
            Expanded(
              child: Stack(
                children: [
                  Positioned.fill(
                    left: 1,
                    right: 1,
                    child: DecoratedBox(
                      key: ValueKey('channel-stats-panel-$i'),
                      decoration: _channelPanelDecoration(context, i),
                    ),
                  ),
                  Column(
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
                                clipped:
                                    unassignedLimits?[i] == LimitStatus.clipped,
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
                            row.emphasized ? emphasizedStyle : monoStyle,
                          ),
                    ],
                  ),
                ],
              ),
            ),
        ],
      ),
    );
  }

  Widget _rowChannelHeader(BuildContext context, int channel) {
    final scheme = Theme.of(context).colorScheme;
    final active = activeChannels[channel];
    return Row(
      children: [
        SizedBox(
          width: 20,
          height: 16,
          child: Icon(
            active ? Icons.visibility_outlined : Icons.visibility_off_outlined,
            size: 14,
            color: scheme.onSurfaceVariant,
          ),
        ),
        const SizedBox(width: 4),
        Expanded(
          child: Text(
            labels[channel],
            maxLines: 1,
            overflow: .ellipsis,
            style: Theme.of(context).textTheme.titleMedium?.copyWith(
              color: active
                  ? scheme.onSurface
                  : scheme.outline.withValues(alpha: 0.7),
              fontWeight: .w600,
            ),
          ),
        ),
      ],
    );
  }

  List<Widget> _rowValues(
    BuildContext context,
    int channel,
    TextStyle? monoStyle,
    TextStyle? emphasizedStyle,
  ) {
    final scheme = Theme.of(context).colorScheme;
    if (activeChannels[channel] && unassignedChannels[channel]) {
      final isClipped = unassignedLimits?[channel] == LimitStatus.clipped;
      final cell = DecoratedBox(
        key: isClipped ? ValueKey('channel-unassigned-clip-$channel') : null,
        decoration: BoxDecoration(
          color: isClipped ? scheme.error : null,
          borderRadius: BorderRadius.circular(4),
        ),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 1),
          child: Align(
            alignment: .centerRight,
            child: FittedBox(
              fit: .scaleDown,
              alignment: .centerRight,
              child: Text(
                'No cell specs',
                maxLines: 1,
                style: monoStyle?.copyWith(color: scheme.outline),
              ),
            ),
          ),
        ),
      );
      return [
        Expanded(
          child: isClipped
              ? Tooltip(message: _clipMessage(channel), child: cell)
              : cell,
        ),
      ];
    }
    return [
      for (final (index, row) in rows.indexed)
        Expanded(
          child: FittedBox(
            fit: .scaleDown,
            alignment: .centerRight,
            child: _tableCell(
              channel,
              index,
              row.emphasized ? emphasizedStyle : monoStyle,
              transposed: true,
            ),
          ),
        ),
    ];
  }

  Widget _rowPanel(
    BuildContext context,
    int channel,
    double height,
    TextStyle? monoStyle,
    TextStyle? emphasizedStyle,
  ) {
    return Tooltip(
      message:
          '${activeChannels[channel] ? 'Hide' : 'Show'} ${rigSlotTitle(channel)}',
      child: _TappableChannelCell(
        key: ValueKey('channel-stats-header-$channel'),
        channel: channel,
        active: activeChannels[channel],
        onTap: () => onToggleChannel(channel),
        child: Container(
          key: ValueKey('channel-stats-panel-$channel'),
          height: height,
          padding: const EdgeInsets.fromLTRB(6, 0, 4, 0),
          decoration: _channelPanelDecoration(
            context,
            channel,
            withSideStripe: true,
          ),
          child: Row(
            children: [
              Expanded(flex: 2, child: _rowChannelHeader(context, channel)),
              ..._rowValues(context, channel, monoStyle, emphasizedStyle),
            ],
          ),
        ),
      ),
    );
  }

  Widget _channelsAsRows(
    BuildContext context,
    TextStyle? headerStyle,
    TextStyle? monoStyle,
    TextStyle? emphasizedStyle,
    double normalRowHeight,
    double emphasizedRowHeight,
  ) {
    final rowHeight = normalRowHeight > emphasizedRowHeight
        ? normalRowHeight
        : emphasizedRowHeight;
    final rowHeaderStyle = headerStyle?.copyWith(
      color: Theme.of(context).colorScheme.onSurfaceVariant,
      fontWeight: .w600,
    );
    return Column(
      children: [
        Padding(
          padding: const EdgeInsets.only(left: 9, right: 4, bottom: 2),
          child: SizedBox(
            height: 20,
            child: Row(
              children: [
                Expanded(
                  flex: 2,
                  child: Text(
                    'Channel · ${unit.symbol}',
                    style: rowHeaderStyle,
                  ),
                ),
                for (final row in rows)
                  Expanded(
                    child: Text(
                      row.label,
                      textAlign: .right,
                      style: rowHeaderStyle,
                      maxLines: 1,
                      overflow: .ellipsis,
                    ),
                  ),
              ],
            ),
          ),
        ),
        for (int i = 0; i < labels.length; i++)
          _rowPanel(context, i, rowHeight, monoStyle, emphasizedStyle),
      ],
    );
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

    return Align(
      heightFactor: 1,
      child: ConstrainedBox(
        key: const ValueKey('channel-stats-table-content'),
        constraints: const BoxConstraints(maxWidth: kContentMaxWidth),
        child: switch (layout) {
          StatsTableLayout.channelsAsColumns => _channelsAsColumns(
            context,
            headerStyle,
            monoStyle,
            emphasizedStyle,
            normalRowHeight,
            emphasizedRowHeight,
          ),
          StatsTableLayout.channelsAsRows => _channelsAsRows(
            context,
            headerStyle,
            monoStyle,
            emphasizedStyle,
            normalRowHeight,
            emphasizedRowHeight,
          ),
        },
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

/// The stats substitute for an active channel with no load cell. "No cell
/// specs" names the missing configuration (capacity / sensitivity) rather than
/// claiming nothing is wired in — the device cannot detect whether a cell is
/// plugged in.
class _UnassignedChannelPanel extends StatelessWidget {
  const new({
    required this.clipped,
    required this.channel,
    required this.clipHeight,
  });

  final bool clipped;
  final int channel;

  /// Height of the normal Live value cell; keeps the rail band aligned.
  final double clipHeight;

  @override
  Widget build(BuildContext context) {
    return Stack(
      children: [
        if (clipped)
          Positioned(
            top: 0,
            left: 0,
            right: 0,
            height: clipHeight,
            child: Tooltip(
              message: _clipMessage(channel),
              child: DecoratedBox(
                key: ValueKey('channel-unassigned-clip-$channel'),
                decoration: BoxDecoration(
                  color: Theme.of(context).colorScheme.error,
                  borderRadius: BorderRadius.circular(4),
                ),
              ),
            ),
          ),
        Center(
          child: Text(
            // Two lines: the longest word fits a narrow phone column, and the
            // extra height fits inside even a two-row session stats table.
            'No cell\nspecs',
            textAlign: .center,
            style: Theme.of(context).textTheme.labelSmall?.copyWith(
              height: 1.2,
              color: Theme.of(context).colorScheme.outline,
            ),
          ),
        ),
      ],
    );
  }
}

String _clipMessage(int channel) =>
    '${rigSlotTitle(channel)} hit the ADC rail. This reading is clipped.';

String _capacityMessage(int channel) =>
    '${rigSlotTitle(channel)} exceeded the cell\'s rated capacity (FS).';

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
    required this.status,
    required this.textStyle,
    required this.tappable,
    required this.onTap,
  });

  final int channel;

  /// The value in [unit] units; null when unavailable (rendered '—').
  final double? value;
  final DisplayUnit unit;
  final bool isActive;
  final bool isStale;

  /// Status of the samples that produced THIS cell, never a channel-wide flag.
  final LimitStatus? status;
  final TextStyle? textStyle;
  final bool tappable;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final statusColors = Theme.of(context).extension<StatusColors>()!;
    final staleColor = scheme.outline;
    final value = this.value;
    // Hidden channels retain no warning: hiding an unused input is how the
    // user silences an open channel that floats to a rail. Stale but VISIBLE
    // readings keep their warning -- hiding it would break the promise that
    // an uncolored number can be trusted.
    final status = isActive ? this.status : LimitStatus.ok;
    final color = switch (status) {
      LimitStatus.clipped => scheme.onError,
      LimitStatus.overFullScale => statusColors.onOverFullScaleContainer,
      _ =>
        !isActive
            ? staleColor.withValues(alpha: 0.4)
            : ((isStale || value == null) ? staleColor : null),
    };
    final background = status == LimitStatus.overFullScale
        ? statusColors.overFullScaleContainer
        : status == LimitStatus.clipped
        ? scheme.error
        : null;

    final String displayText = !isActive
        ? '--'
        : (value == null ? '—' : unit.formatValueOnly(value));

    final cell = DecoratedBox(
      decoration: BoxDecoration(
        color: background,
        borderRadius: BorderRadius.circular(4),
      ),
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
    final statusCell = status == LimitStatus.clipped
        ? Tooltip(message: _clipMessage(channel), child: cell)
        : status == LimitStatus.overFullScale
        ? Tooltip(message: _capacityMessage(channel), child: cell)
        : cell;
    if (!tappable) return statusCell;
    return _TappableChannelCell(
      channel: channel,
      active: isActive,
      onTap: onTap,
      child: statusCell,
    );
  }
}
