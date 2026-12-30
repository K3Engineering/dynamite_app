import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';

import 'histogram_cache.dart';

/// Draw one horizontal distribution against the plot's right edge. Wider bins
/// contain more samples; each channel independently fills the available width.
void drawChannelHistogram(
  Canvas canvas, {
  required Color color,
  required Size graphSize,
  required HistogramBinning binning,
  required ChannelHistogram histogram,
  required double Function(double value) valueToY,
}) {
  if (histogram.sampleCount == 0 || graphSize.width <= 0) return;
  final maxWidth = math.min(72.0, graphSize.width * 0.15);
  final binHeight = (binning.yMax - binning.yMin) / binning.binCount;
  final path = Path()..moveTo(graphSize.width, graphSize.height);
  for (var i = 0; i < histogram.bins.length; i++) {
    final x =
        graphSize.width - histogram.bins[i] * maxWidth / histogram.peakBinCount;
    final yBottom = valueToY(binning.yMin + i * binHeight);
    final yTop = valueToY(binning.yMin + (i + 1) * binHeight);
    path
      ..lineTo(x, yBottom)
      ..lineTo(x, yTop);
  }
  path
    ..lineTo(graphSize.width, 0)
    ..close();

  canvas.drawPath(path, Paint()..color = color.withAlpha(24));
  canvas.drawPath(
    path,
    Paint()
      ..color = color.withAlpha(110)
      ..style = PaintingStyle.stroke
      ..strokeWidth = 0.75,
  );
}
