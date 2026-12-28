import 'dart:math' as math;

import 'package:flutter/foundation.dart';

/// Uniform display-value bins spanning the graph's current Y range.
typedef HistogramBinning = ({double yMin, double yMax, int binCount});

/// One channel's population over [HistogramBinning]. [sampleCount] excludes
/// NaN samples; [peakBinCount] scales the widest bin to the histogram's width.
typedef ChannelHistogram = ({
  Int32List bins,
  int sampleCount,
  int peakBinCount,
});

/// Per-surface cache of channel histograms on an absolute sample-block grid.
///
/// Complete blocks are immutable, so panning and live updates reuse them.
/// Only the incomplete blocks at the requested window's edges are scanned.
/// Caching blocks rather than subtracting a sliding window also works after
/// ring-buffer eviction: no already-overwritten sample has to be read again.
/// A new display-unit/tare identity or Y binning clears the blocks because
/// their bin assignments are baked into the cached counts.
class ChannelHistogramCache {
  /// One second at the device's usual 1 kHz rate, independent of sample rate.
  static const int blockSamples = 1000;

  static const int _slotCount = 1024;
  static const int _slotMask = _slotCount - 1;

  final Map<int, _ChannelBlocks> _byChannel = {};
  int _generation = -1;
  List<Object?> _suppressKey = const [];
  HistogramBinning? _binning;

  void clear() {
    _byChannel.clear();
    _generation = -1;
    _suppressKey = const [];
    _binning = null;
  }

  void prepare({
    required int generation,
    required List<Object?> suppressKey,
    required HistogramBinning binning,
  }) {
    assert(binning.binCount > 0);
    assert(binning.yMax > binning.yMin);
    if (generation == _generation &&
        binning == _binning &&
        listEquals(suppressKey, _suppressKey)) {
      return;
    }
    clear();
    _generation = generation;
    _suppressKey = List.of(suppressKey);
    _binning = binning;
  }

  ChannelHistogram resolve({
    required int channel,
    required int start,
    required int end,
    required double Function(int sampleIndex) sampleAt,
  }) {
    final binning = _binning;
    if (binning == null) throw StateError('prepare must precede resolve');
    if (start < 0 || start > end) {
      throw RangeError('invalid histogram window [$start, $end)');
    }

    final bins = Int32List(binning.binCount);
    var sampleCount = 0;

    int binOf(double value) =>
        ((value - binning.yMin) *
                binning.binCount /
                (binning.yMax - binning.yMin))
            .floor()
            .clamp(0, binning.binCount - 1);

    void addSample(int index) {
      final value = sampleAt(index);
      if (value.isNaN) return;
      bins[binOf(value)]++;
      sampleCount++;
    }

    if (start < end) {
      final blocks = _byChannel.putIfAbsent(channel, _ChannelBlocks.new);
      final firstBlock = start ~/ blockSamples;
      final lastBlock = (end - 1) ~/ blockSamples;
      for (var block = firstBlock; block <= lastBlock; block++) {
        final blockStart = block * blockSamples;
        final from = math.max(start, blockStart);
        final to = math.min(end, blockStart + blockSamples);
        if (from == blockStart && to == blockStart + blockSamples) {
          final cached = blocks.resolve(block, () {
            final result = Int32List(binning.binCount);
            for (var j = from; j < to; j++) {
              final value = sampleAt(j);
              if (value.isNaN) continue;
              result[binOf(value)]++;
            }
            return result;
          });
          for (var i = 0; i < bins.length; i++) {
            bins[i] += cached[i];
            sampleCount += cached[i];
          }
        } else {
          for (var j = from; j < to; j++) {
            addSample(j);
          }
        }
      }
    }

    var peak = 0;
    for (final count in bins) {
      if (count > peak) peak = count;
    }
    return (bins: bins, sampleCount: sampleCount, peakBinCount: peak);
  }
}

class _ChannelBlocks {
  final List<int> tags = List<int>.filled(ChannelHistogramCache._slotCount, -1);
  final List<Int32List?> values = List<Int32List?>.filled(
    ChannelHistogramCache._slotCount,
    null,
  );

  Int32List resolve(int block, Int32List Function() compute) {
    final slot = block & ChannelHistogramCache._slotMask;
    if (tags[slot] != block) {
      tags[slot] = block;
      values[slot] = compute();
    }
    return values[slot]!;
  }
}
