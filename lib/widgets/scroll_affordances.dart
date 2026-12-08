import 'dart:async';

import 'package:material_ui/material_ui.dart';

/// A transient scrollbar when content first overflows a visible view.
///
/// [Scrollable._buildChrome] routes its own metrics notifications through the
/// scrollbar. That includes notifications emitted for layout changes, not just
/// user scrolling, so the effect also covers BLE rows arriving late.
class ScrollAffordanceBehavior extends MaterialScrollBehavior {
  const new();

  @override
  Widget buildScrollbar(
    BuildContext context,
    Widget child,
    ScrollableDetails details,
  ) {
    if (details.direction != AxisDirection.down) {
      return super.buildScrollbar(context, child, details);
    }
    return _FlashOnAppearanceScrollbar(
      controller: details.controller,
      child: child,
    );
  }
}

/// Flutter's mobile default is no scrollbar. [Scrollbar] still contains its
/// own show/hide animation when [Scrollbar.thumbVisibility] is true; this
/// wrapper only supplies that temporary override.
class _FlashOnAppearanceScrollbar extends StatefulWidget {
  const new({required this.controller, required this.child});

  final ScrollController? controller;
  final Widget child;

  @override
  State<_FlashOnAppearanceScrollbar> createState() =>
      _FlashOnAppearanceScrollbarState();
}

class _FlashOnAppearanceScrollbarState
    extends State<_FlashOnAppearanceScrollbar> {
  static const _visibleDuration = Duration(milliseconds: 1100);

  // IndexedStack only paints the selected tab, but every tab is mounted and
  // laid out at startup. Its Visibility dependency tells us when a mounted
  // tab actually appears (and when a covered route becomes visible again).
  bool _isVisible = false;
  bool _canScroll = false;
  bool _forceThumbVisible = false;
  Timer? _hideTimer;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final visible = Visibility.of(context);
    if (_isVisible && !visible) {
      _hideTimer?.cancel();
      _forceThumbVisible = false;
    }
    if (visible && !_isVisible && _canScroll) _flash();
    _isVisible = visible;
  }

  bool _onMetrics(ScrollMetricsNotification notification) {
    if (notification.depth != 0) return false;
    final canScroll = notification.metrics.maxScrollExtent > 0;
    if (_isVisible && canScroll && !_canScroll) _flash();
    _canScroll = canScroll;
    return false;
  }

  void _flash() {
    _hideTimer?.cancel();
    if (!_forceThumbVisible) setState(() => _forceThumbVisible = true);
    _hideTimer = Timer(_visibleDuration, () {
      if (mounted) setState(() => _forceThumbVisible = false);
    });
  }

  @override
  void dispose() {
    _hideTimer?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return NotificationListener<ScrollMetricsNotification>(
      onNotification: _onMetrics,
      child: Scrollbar(
        controller: widget.controller,
        // Null hands control back to Scrollbar's ordinary scroll-gesture
        // animation; false would hide a thumb the user is currently dragging.
        thumbVisibility: _forceThumbVisible ? true : null,
        child: widget.child,
      ),
    );
  }
}
