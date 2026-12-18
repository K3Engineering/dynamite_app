import 'dart:math' as math;

import 'package:flutter/foundation.dart';

/// One data-source snapshot against which viewport state is validated.
/// Samples are retained in `[oldestSample, totalSamples)`; [generation]
/// identifies the data stream.
typedef GraphBounds = ({int totalSamples, int oldestSample, int generation});

@immutable
sealed class GraphViewport {
  const new(this.generation);

  /// Data-stream identity; a change restores the initial viewport.
  final int generation;
}

/// Follow the live edge. Null [span] auto-expands with retained data.
final class GraphLive extends GraphViewport {
  const new([this.span, int generation = 0])
    : assert(span == null || span > 0),
      super(generation);

  final int? span;
}

/// Parked across the full retained range `[oldestSample, totalSamples)`.
final class GraphFull extends GraphViewport {
  const new([super.generation = 0]);
}

/// A fixed absolute sample window over its data-stream generation.
final class GraphWindow extends GraphViewport {
  const new(this.start, this.end, int generation)
    : assert(start < end),
      super(generation);

  final int start;
  final int end;
}

/// The viewport and integer range derived from one [GraphBounds] snapshot.
typedef GraphResolution = ({
  GraphViewport viewport,
  (int start, int end) range,
});

class GraphController extends ChangeNotifier {
  final int minLiveSpan;

  /// Whether right-edge windows follow arriving data. Static sources use
  /// parked windows even at the right edge, so zoom anchoring stays centered.
  final bool isLiveSource;

  new({this.minLiveSpan = 0, this.isLiveSource = true})
    : assert(minLiveSpan >= 0),
      assert(isLiveSource || minLiveSpan == 0),
      _viewport = _initialViewport(
        minLiveSpan,
        isLiveSource: isLiveSource,
        generation: 0,
      );

  GraphViewport _viewport;

  static GraphViewport _initialViewport(
    int minLiveSpan, {
    required bool isLiveSource,
    required int generation,
  }) {
    if (!isLiveSource) return GraphFull(generation);
    return minLiveSpan > 0
        ? GraphLive(minLiveSpan, generation)
        : GraphLive(null, generation);
  }

  GraphViewport get viewport => _viewport;
  bool get isLive => _viewport is GraphLive;

  void reset() {
    _viewport = _initialViewport(
      minLiveSpan,
      isLiveSource: isLiveSource,
      generation: _viewport.generation,
    );
    notifyListeners();
  }

  int defaultLiveSpan(GraphBounds bounds) =>
      math.max(bounds.totalSamples - bounds.oldestSample, minLiveSpan);

  static int _minWindowStart(GraphBounds bounds, int span) =>
      math.min(bounds.oldestSample, bounds.totalSamples - span);

  void goLive({required int span, required GraphBounds bounds}) {
    if (!isLiveSource) {
      throw StateError('a static graph cannot follow a live edge');
    }
    final defaultSpan = defaultLiveSpan(bounds);
    final int? lockedSpan;
    if (span > 0 && span < defaultSpan) {
      lockedSpan = span;
    } else if (minLiveSpan > 0 && span <= minLiveSpan) {
      lockedSpan = minLiveSpan;
    } else {
      lockedSpan = null;
    }
    _viewport = GraphLive(lockedSpan, bounds.generation);
    notifyListeners();
  }

  /// Resolve the current window and reconcile it with the stream identity.
  /// A source notification is already driving this read, so resetting a stale
  /// generation here need not emit a nested controller notification.
  GraphResolution resolve(GraphBounds bounds) {
    if (_viewport.generation != bounds.generation) {
      _viewport = _initialViewport(
        minLiveSpan,
        isLiveSource: isLiveSource,
        generation: bounds.generation,
      );
    }
    final viewport = _viewport;
    switch (viewport) {
      case GraphLive(:final span):
        final s = span ?? defaultLiveSpan(bounds);
        return (
          viewport: viewport,
          range: (bounds.totalSamples - s, bounds.totalSamples),
        );
      case GraphFull():
        if (bounds.oldestSample > bounds.totalSamples) {
          throw StateError(
            'invalid data bounds [${bounds.oldestSample}, ${bounds.totalSamples})',
          );
        }
        return (
          viewport: viewport,
          range: (bounds.oldestSample, bounds.totalSamples),
        );
      case GraphWindow(:final start, :final end):
        if (start >= end || end > bounds.totalSamples) {
          throw StateError(
            'window [$start, $end) out of bounds for ${bounds.totalSamples} samples',
          );
        }
        return (viewport: viewport, range: (start, end));
    }
  }

  /// Apply a window, clamped to available data. Live sources snap to follow
  /// mode at the right edge; static sources remain parked there.
  void applyWindow(int newStart, int span, GraphBounds bounds) {
    if (!isLiveSource &&
        (bounds.totalSamples <= bounds.oldestSample || span <= 0)) {
      _viewport = GraphFull(bounds.generation);
      notifyListeners();
      return;
    }
    final effectiveSpan = isLiveSource
        ? span
        : math.min(span, bounds.totalSamples - bounds.oldestSample);
    final minStart = _minWindowStart(bounds, effectiveSpan);
    final maxStart = bounds.totalSamples - effectiveSpan;
    final start = math.min(math.max(newStart, minStart), maxStart);
    if (isLiveSource && start + effectiveSpan >= bounds.totalSamples) {
      goLive(span: effectiveSpan, bounds: bounds);
      return;
    }
    if (effectiveSpan <= 0) {
      throw ArgumentError.value(span, 'span', 'must be positive');
    }
    _viewport = GraphWindow(start, start + effectiveSpan, bounds.generation);
    notifyListeners();
  }

  void zoomTo(
    int newSpan,
    double focalFraction, {
    required int baseStart,
    required int baseSpan,
    required bool anchorLiveEdge,
    required GraphBounds bounds,
  }) {
    final maxSpan = defaultLiveSpan(bounds);
    final minSpan = math.min(50, maxSpan);
    final span = newSpan.clamp(minSpan, maxSpan);
    final focal = anchorLiveEdge && focalFraction > 0.8 ? 1.0 : focalFraction;
    final start =
        baseStart + (focal * baseSpan).round() - (focal * span).round();
    applyWindow(start, span, bounds);
  }

  void pan(int deltaSamples, GraphBounds bounds) {
    final (s, e) = resolve(bounds).range;
    applyWindow(s + deltaSamples, e - s, bounds);
  }

  void centerOn(int centerSample, GraphBounds bounds) {
    final (s, e) = resolve(bounds).range;
    applyWindow(centerSample - (e - s) ~/ 2, e - s, bounds);
  }

  void zoom(double factor, double focalFraction, GraphBounds bounds) {
    final resolution = resolve(bounds);
    final (s, e) = resolution.range;
    zoomTo(
      ((e - s) / factor).round(),
      focalFraction,
      baseStart: s,
      baseSpan: e - s,
      anchorLiveEdge: resolution.viewport is GraphLive,
      bounds: bounds,
    );
  }
}
