import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:material_ui/material_ui.dart';

import '../../models/bucket_series.dart';
import 'block_reduction_cache.dart';

/// Convert a window's sample scale to an absolute-grid reduction block size.
int blockSizeFor(double viewSamples, double graphW) {
  assert(graphW > 0, 'graphW must be positive, got $graphW');
  final size = math.max(1, (viewSamples / graphW).floor());
  if (size < 2 * kBucketSize) return size;
  // Big blocks are bucket multiples, making complete reductions immutable.
  return ((size + kBucketSize - 1) ~/ kBucketSize) * kBucketSize;
}

const int joinBlockSlackBlocks = 2;

/// End of the full join block following [end] on the absolute block grid.
int joinBlockEnd(int end, int blockSize) =>
    (end ~/ blockSize + joinBlockSlackBlocks) * blockSize;

/// Full sample span a render can reduce, including edge and join blocks.
(int, int) foldBlockSpan(double viewStart, double viewEnd, int blockSize) => (
  (viewStart.floor() / blockSize).floor() * blockSize,
  joinBlockEnd(viewEnd.ceil(), blockSize),
);

/// Render one channel's absolute-grid min/average/max envelope.
void drawChannelEnvelope(
  Canvas canvas, {
  required Color color,
  required double graphW,
  required int viewStart,
  required double viewSamples,
  required int blockSize,
  required int renderEnd,
  required int firstUsableSample,
  required int channelIndex,
  required BlockReductionCache reductionCache,
  required EnvelopeSeries series,
  required double Function(double value) valueToY,
  required int clipEnvelopeSamples,
  double avgStrokeWidth = 1.5,
  int avgAlpha = 255,
  int envAlpha = 60,
}) {
  final buckets = series.buckets;
  final useBuckets = blockSize >= 2 * buckets.bucketSize;
  final startBlock = (math.max(viewStart, firstUsableSample) / blockSize)
      .floor();
  final endBlock = (renderEnd / blockSize).ceil();
  final blockCount = math.max(0, endBlock - startBlock);
  final meanPositions = Float32List(blockCount * 2);
  final bandPositions = Float32List(blockCount * 8);
  var meanLength = 0;
  var bandLength = 0;
  final pen = Paint();
  final avgColor = color.withAlpha(avgAlpha);
  final envColor = color.withAlpha(envAlpha);

  void flushMean() {
    if (meanLength > 2) {
      pen
        ..color = avgColor
        ..style = PaintingStyle.stroke
        ..strokeWidth = avgStrokeWidth;
      canvas.drawRawPoints(
        ui.PointMode.polygon,
        Float32List.sublistView(meanPositions, 0, meanLength),
        pen,
      );
    }
    meanLength = 0;
  }

  void flushBand() {
    if (bandLength > 4) {
      final vertices = ui.Vertices.raw(
        ui.VertexMode.triangleStrip,
        Float32List.sublistView(bandPositions, 0, bandLength),
      );
      pen
        ..color = envColor
        ..style = PaintingStyle.fill;
      canvas.drawVertices(vertices, ui.BlendMode.srcOver, pen);
      vertices.dispose();
    }
    bandLength = 0;
  }

  for (int k = startBlock; k < endBlock; k++) {
    final sStart = k * blockSize;
    final sEnd = math.min(sStart + blockSize, renderEnd);
    final drawStart = math.max(sStart, firstUsableSample);
    if (drawStart >= sEnd) continue;
    final complete = drawStart == sStart && sEnd - sStart == blockSize;
    final r = reductionCache.resolve(
      channel: channelIndex,
      blockIndex: k,
      complete: complete,
      reduce: () => useBuckets
          ? reduceBlockBuckets(series, drawStart, sEnd)
          : reduceBlockExact(series.sampleAt, drawStart, sEnd),
    );
    if (r.count == 0) {
      flushBand();
      flushMean();
      continue;
    }

    final avgY = valueToY(r.sum / r.count);
    final minY = valueToY(r.min);
    final maxY = valueToY(r.max);
    final xPos = (sStart - viewStart) * graphW / viewSamples;
    final nextXPos = (sEnd - viewStart) * graphW / viewSamples;
    meanPositions[meanLength++] = xPos;
    meanPositions[meanLength++] = avgY;

    // One-sample blocks have coincident extrema: zero-area fill is useless.
    if (blockSize > 1 && sStart < clipEnvelopeSamples) {
      bandPositions[bandLength++] = xPos;
      bandPositions[bandLength++] = maxY;
      bandPositions[bandLength++] = xPos;
      bandPositions[bandLength++] = minY;
      bandPositions[bandLength++] = nextXPos;
      bandPositions[bandLength++] = maxY;
      bandPositions[bandLength++] = nextXPos;
      bandPositions[bandLength++] = minY;
    }
  }
  flushBand();
  flushMean();
}
