import 'package:material_ui/material_ui.dart';

import '../models/channel_limits.dart';
import '../models/display_unit.dart';
import '../models/load_cell.dart';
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

  /// Row label shown in the leading column.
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

  /// Stat rows below the channel header.
  final List<ChannelStatsRow> rows;

  /// Status of the Live band for active-but-unassigned channels. That row is
  /// occupied by [_UnassignedChannelPanel] instead of ordinary cells, so its
  /// rail status travels separately. Capacity status cannot exist there:
  /// without cell specifications there is no rated full scale. Null enables
  /// no panel highlighting (recorded sessions).
  final List<LimitStatus>? unassignedLimits;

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

    return Align(
      heightFactor: 1,
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: kContentMaxWidth),
        child: IntrinsicHeight(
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
                                clipped:
                                    unassignedLimits?[i] == LimitStatus.clipped,
                                channel: i,
                                clipHeight: emphasizedRowHeight,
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
                            status: row.limits?[i],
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

/// The stats substitute for an active channel with no load cell. Bare text on
/// the scaffold background: a 1-cell rig in force units leaves three columns
/// in this state permanently, so any fill/border here reads louder than the
/// live numbers beside it. "No cell specs" names the missing configuration
/// (capacity / sensitivity) rather than claiming nothing is wired in — the
/// device cannot detect whether a cell is plugged in.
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
    required this.channel,
    required this.value,
    required this.unit,
    required this.isActive,
    required this.isStale,
    required this.status,
    required this.textStyle,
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
      LimitStatus.overFullScale => statusColors.onWarningContainer,
      _ =>
        !isActive
            ? staleColor.withValues(alpha: 0.4)
            : ((isStale || value == null) ? staleColor : null),
    };
    final background = status == LimitStatus.overFullScale
        ? Color.alphaBlend(
            statusColors.warningContainer.withValues(alpha: 0.25),
            scheme.surface,
          )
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

    return _TappableChannelCell(
      channel: channel,
      active: isActive,
      onTap: onTap,
      child: status == LimitStatus.clipped
          ? Tooltip(message: _clipMessage(channel), child: cell)
          : status == LimitStatus.overFullScale
          ? Tooltip(message: _capacityMessage(channel), child: cell)
          : cell,
    );
  }
}
