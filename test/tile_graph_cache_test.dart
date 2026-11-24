import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'package:dynamite_app/widgets/graph/tile_cache_functional.dart';
import 'package:dynamite_app/widgets/graph_components.dart';

/// A [TileRenderer] that records every invocation. Bake renders and direct
/// gap draws are distinguished by canvas identity: bakes happen on the cache's
/// internal recording canvas, gap draws on the frame canvas we pass to
/// [TileGraphCache.paint].
typedef RenderCall = ({int start, int end, int texW, bool onFrameCanvas});

class _Harness {
  final cache = TileGraphCache();
  final calls = <RenderCall>[];

  /// Run one [TileGraphCache.paint] frame with test-friendly defaults:
  /// gw 400 x gh 100 at dpr 1 => 1 px/sample for a 400-sample window, so the
  /// bake target span equals kTileTargetPx samples (200). [bakeHorizon]
  /// defaults to [totalSamples] (no reserved tail), so coverage scenarios are
  /// unaffected unless a test sets an explicit bake horizon.
  bool paint({
    required double viewStart,
    required double viewSpan,
    required int totalSamples,
    int? bakeHorizon,
    double gw = 400,
    double gh = 100,
    double dpr = 1.0,
    double yMin = 0,
    double yMax = 100,
    int generation = 0,
    List<Object?> suppressKey = const ['u'],
    List<Object?> ghostKey = const ['k'],
    double hPad = kTileImagePad,
    double vPad = kTileImagePad,
  }) {
    calls.clear();
    final recorder = ui.PictureRecorder();
    final frameCanvas = Canvas(recorder);
    final result = cache.paint(frameCanvas, (
      config: (
        generation: generation,
        suppressKey: suppressKey,
        ghostKey: ghostKey,
        gw: gw,
        gh: gh,
        dpr: dpr,
        viewStart: viewStart,
        viewSpan: viewSpan,
        yMin: yMin,
        yMax: yMax,
        totalSamples: totalSamples,
        bakeHorizon: bakeHorizon ?? totalSamples,
        hPad: hPad,
        vPad: vPad,
      ),
      render: (Canvas canvas, int start, int end) {
        calls.add((
          start: start,
          end: end,
          texW: ((end - start) * gw / viewSpan).ceil(),
          onFrameCanvas: identical(canvas, frameCanvas),
        ));
      },
    ));
    recorder.endRecording().dispose();
    return result;
  }

  List<RenderCall> get bakes => calls.where((c) => !c.onFrameCanvas).toList();
  List<RenderCall> get gapDraws => calls.where((c) => c.onFrameCanvas).toList();

  void dispose() => cache.dispose();
}

// Simulation harness for the tiled graph cache: drives
// [TileGraphCache.paint] over seeded random window/config streams
// against synthetic signals (extrema entering and leaving folds), checking
// per frame:
//   1. every bake's sample range sits inside the fold window and at/below
//      the bake horizon -- the coverage invariants, checked independently
//      of the core's internal asserts;
//   2. every bake's RENDERED VALUES fit the frame's fold (the burn probe:
//      a bake covering samples the fold doesn't include raster-clips them
//      at the texture top -- the historical sawtooth bug -- and lying
//      values in a tile are the only frozen failure mode);
//   3. the sweep converges: once window and config go static, the cache
//      goes quiet within a bounded number of frames (no busy loops).
// Ops include targeted "peak exits the fold" moves (pan so a known
// extremum sits just outside an edge, then force a stale sweep) -- the
// exact burn geometry uniform random panning needs thousands of frames to
// find. A failure prints the seed and full op trace: a replay, not a
// mystery.

typedef _Call = ({int start, int end, int texW, bool gap});

class _Sim {
  new(this.seed) : rng = math.Random(seed * 7919 + 13) {
    // Deterministic spikes near tooth crests give folds that jump when the
    // window moves.
    spikes = {for (var k = 0; k < 8; k++) 100 + rng.nextInt(3900): 3.0};
    _growSignal(2000);
    // Fractional from the start (smooth-scroll lead), like production.
    viewStart = 3.0 + rng.nextDouble() * 3;
  }

  final int seed;
  final math.Random rng;
  final cache = TileGraphCache();
  late final Map<int, double> spikes;

  static const double gw = 400;

  final List<double> signal = [];
  int totalSamples = 0;
  int? bakeable;

  double viewStart = 0;
  double viewSpan = 400;
  int generation = 0;
  double gh = 100;
  String ghostKey = 'k';
  String destKey = 'u';

  final List<String> trace = [];
  final List<_Call> calls = [];

  /// Quadratic ramp cresting before an instant drop (the device demo's
  /// sawtooth shape), plus a slow sine and the seeded spikes.
  double _valueAt(int i) {
    final tooth = i % 800;
    double v = 50000 + 5000 * math.sin(i / 300);
    if (tooth < 600) {
      v += (tooth / 600) * (tooth / 600) * 200000; // crest ~250k
    }
    final spike = spikes[i];
    return spike == null ? v : v * spike;
  }

  void _growSignal(int toSamples) {
    while (totalSamples < toSamples) {
      signal.add(_valueAt(totalSamples));
      totalSamples++;
    }
  }

  int get _covStart => viewStart.floor();
  int get _covEnd => (viewStart + viewSpan).ceil();

  (int, int) _renderSpan(int start, int end) {
    final bs = blockSizeFor(viewSpan, gw);
    return ((start / bs).floor() * bs, joinBlockEnd(end, bs));
  }

  /// Extremes over the full block-aligned render span, like the painters.
  (double, double) _fold() {
    final (renderStart, renderEnd) = _renderSpan(_covStart, _covEnd);
    final from = math.max(0, renderStart);
    final to = math.min(renderEnd, totalSamples);
    double lo = double.infinity, hi = double.negativeInfinity;
    for (int i = from; i < to; i++) {
      lo = math.min(lo, signal[i]);
      hi = math.max(hi, signal[i]);
    }
    if (hi <= lo) return (0, 1);
    return (lo, hi);
  }

  double _clampStart(double v) =>
      v.clamp(0.0, math.max(0.0, totalSamples - 20)).toDouble();

  /// One random window/config op, logged to [trace]. Windows are often
  /// FRACTIONAL and occasionally tiny (the app's smooth-scroll lead makes
  /// every live frame fractional; a coverage-window off-by-one only shows
  /// as a 1-sample edge sliver, baked only when pps crosses the gap-bake
  /// threshold -- hence the tight zooms).
  void _randomOp() {
    final r = rng.nextDouble();
    if (r < 0.22) {
      viewStart = _clampStart(
        viewStart + rng.nextInt(161) - 80 + rng.nextDouble(),
      );
      trace.add('pan ${viewStart.toStringAsFixed(2)}');
    } else if (r < 0.34) {
      final f = [0.5, 0.7, 1.4, 2.0][rng.nextInt(4)];
      final center = viewStart + viewSpan / 2;
      viewSpan = (viewSpan * f).clamp(8.0, 3000.0);
      viewStart = _clampStart(center - viewSpan / 2);
      trace.add('zoom x$f -> span ${viewSpan.toStringAsFixed(2)}');
    } else if (r < 0.4) {
      // Tight zoom: pps up to 50 px/sample, past the gap-bake threshold.
      final center = viewStart + viewSpan / 2;
      viewSpan = [8.0, 12.0, 20.0][rng.nextInt(3)];
      viewStart = _clampStart(center - viewSpan / 2);
      trace.add('zoom-tight span $viewSpan');
    } else if (r < 0.55 && totalSamples > 60) {
      // Targeted straddle: push the window's own peak just outside an edge,
      // then (often) force a stale sweep so a straddling tile re-bakes.
      int peak = _covStart.clamp(0, totalSamples - 1);
      for (
        int i = math.max(0, _covStart);
        i < math.min(_covEnd, totalSamples);
        i++
      ) {
        if (signal[i] > signal[peak]) peak = i;
      }
      if (rng.nextBool()) {
        viewStart = _clampStart((peak + 1).toDouble());
        trace.add('exit-left peak@$peak');
      } else {
        viewStart = _clampStart(peak - viewSpan);
        trace.add('exit-right peak@$peak');
      }
      if (rng.nextDouble() < 0.7) {
        ghostKey = 'k${rng.nextInt(1000000)}';
        trace.add('remap bump');
      }
    } else if (r < 0.68) {
      // Smooth-scroll creep: sub-sample motion with no config churn.
      viewStart = _clampStart(viewStart + rng.nextInt(4) * 0.25);
      trace.add('dwell creep ${viewStart.toStringAsFixed(2)}');
    } else if (r < 0.76) {
      gh = 100 + rng.nextInt(40).toDouble();
      trace.add('gh ${gh.round()}');
    } else if (r < 0.84) {
      ghostKey = 'k${rng.nextInt(1000000)}';
      trace.add('remap bump');
    } else if (r < 0.88) {
      destKey = 'u${rng.nextInt(1000000)}';
      trace.add('destructive bump');
    } else if (r < 0.92) {
      bakeable = rng.nextBool()
          ? null
          : math.max(1, totalSamples - 1 - rng.nextInt(300));
      trace.add('bakeable $bakeable');
    } else if (r < 0.96 && totalSamples < 4000) {
      _growSignal(totalSamples + 500);
      trace.add('grow $totalSamples');
    } else if (r < 0.98) {
      viewStart = _clampStart(rng.nextDouble() * totalSamples);
      trace.add('jump ${viewStart.round()}');
    } else {
      generation++;
      trace.add('generation reset');
    }
  }

  static const _kEps = 1e-9;

  /// One painter-equivalent frame: fold the window, then paint. Every bake
  /// is checked against the coverage invariants and the fold bounds.
  bool frame() {
    final (foldLo, foldHi) = _fold();
    calls.clear();
    final recorder = ui.PictureRecorder();
    final frameCanvas = Canvas(recorder);
    final workRemains = cache.paint(frameCanvas, (
      config: (
        generation: generation,
        suppressKey: [destKey],
        ghostKey: [ghostKey],
        gw: gw,
        gh: gh,
        dpr: 1.0,
        viewStart: viewStart,
        viewSpan: viewSpan,
        yMin: foldLo,
        yMax: foldHi,
        totalSamples: totalSamples,
        bakeHorizon: bakeable ?? totalSamples,
        hPad: kTileImagePad,
        vPad: kTileImagePad,
      ),
      render: (Canvas canvas, int start, int end) {
        final isGap = identical(canvas, frameCanvas);
        final texW = ((end - start) * gw / viewSpan).ceil();
        calls.add((start: start, end: end, texW: texW, gap: isGap));
        if (!isGap) {
          // The value probe: extreme signal values this bake renders.
          double rLo = double.infinity, rHi = double.negativeInfinity;
          final (renderStart, renderEnd) = _renderSpan(start, end);
          for (
            int i = math.max(0, renderStart);
            i < math.min(renderEnd, totalSamples);
            i++
          ) {
            rLo = math.min(rLo, signal[i]);
            rHi = math.max(rHi, signal[i]);
          }
          expect(
            start,
            greaterThanOrEqualTo(_covStart),
            reason: 'bake [$start, $end) starts before the fold window',
          );
          expect(
            end,
            lessThanOrEqualTo(_covEnd),
            reason: 'bake [$start, $end) ends past the fold window',
          );
          expect(
            end,
            lessThanOrEqualTo(bakeable ?? totalSamples),
            reason: 'bake [$start, $end) past the bake horizon',
          );
          expect(
            rHi,
            lessThanOrEqualTo(foldHi + _kEps),
            reason:
                'bake [$start, $end) renders $rHi above the fold '
                'max $foldHi (a burned tile)',
          );
          expect(
            rLo,
            greaterThanOrEqualTo(foldLo - _kEps),
            reason:
                'bake [$start, $end) renders $rLo below the fold '
                'min $foldLo (a burned tile)',
          );
        }
      },
    ));
    recorder.endRecording().dispose();
    return workRemains;
  }

  /// Run [frames] random ops + frames. Returns a compact replay log.
  String run(int frames) {
    for (var f = 0; f < frames; f++) {
      _randomOp();
      trace.add('--- frame $f: ${frame() ? "bake" : "quiet"}');
    }
    return trace.join('\n');
  }

  /// Run no-op frames until the cache goes quiet; returns frames used, or
  /// [cap] if it never quieted.
  int settle({int cap = 60}) {
    for (var f = 0; f < cap; f++) {
      if (!frame()) {
        // Confirm the quiet frames repeat (no churn).
        if (!frame() && !frame()) return f;
      }
    }
    return cap;
  }
}

void main() {
  group('TileGraphCache', () {
    late _Harness h;

    setUp(() => h = _Harness());
    tearDown(() => h.dispose());

    group('TileGraphCache bootstrap fill', () {
      test('spends one bake per frame until the view is covered, rightmost '
          'first', () {
        // 400 uncovered samples at 1 px/sample => two 200-sample target bakes;
        // an over-wide gap bakes its RIGHT slice first (see _bakeWidestGap).
        expect(h.paint(viewStart: 0, viewSpan: 400, totalSamples: 400), isTrue);
        expect(h.bakes, [
          (start: 200, end: 400, texW: 200, onFrameCanvas: false),
        ]);
        // The still-uncovered remainder is vector-drawn on the frame canvas.
        expect(h.gapDraws, [
          (start: 0, end: 200, texW: 200, onFrameCanvas: true),
        ]);

        expect(h.paint(viewStart: 0, viewSpan: 400, totalSamples: 400), isTrue);
        expect(h.bakes, [
          (start: 0, end: 200, texW: 200, onFrameCanvas: false),
        ]);

        // Fully covered and fresh: no bake work remains, no gap draws.
        expect(
          h.paint(viewStart: 0, viewSpan: 400, totalSamples: 400),
          isFalse,
        );
        expect(h.calls, isEmpty);
      });
    });

    group('TileGraphCache live-edge sliver', () {
      test('a sub-kTileGapBakePx sliver is drawn direct every frame, never '
          'baked', () {
        // Exactly cover [0, 200); 20 trickling samples then form a 20px sliver
        // past the coverage (< 40px threshold), drawn direct from then on.
        expect(h.paint(viewStart: 0, viewSpan: 400, totalSamples: 200), isTrue);
        expect(h.bakes.single.start, 0);
        expect(h.bakes.single.end, 200);

        for (int frame = 0; frame < 3; frame++) {
          expect(
            h.paint(viewStart: 0, viewSpan: 400, totalSamples: 220),
            isFalse,
          );
          expect(h.bakes, isEmpty);
          expect(h.gapDraws, [
            (start: 200, end: 220, texW: 20, onFrameCanvas: true),
          ]);
        }
      });

      test('an outgrown sliver bake absorbs its left neighbor instead of '
          'accumulating strips', () {
        h.paint(
          viewStart: 0,
          viewSpan: 400,
          totalSamples: 200,
        ); // bakes [0,200)
        h.paint(viewStart: 0, viewSpan: 400, totalSamples: 250);
        // The narrow gaps absorb their abutting left neighbor immediately.
        expect(h.bakes.single, (
          start: 0,
          end: 250,
          texW: 250,
          onFrameCanvas: false,
        ));
        h.paint(viewStart: 0, viewSpan: 400, totalSamples: 300);
        expect(h.bakes.single, (
          start: 0,
          end: 300,
          texW: 300,
          onFrameCanvas: false,
        ));
      });

      test('a wide-gap bake swallows a sub-threshold remainder instead of '
          'orphaning it', () {
        h.paint(viewStart: 0, viewSpan: 600, gw: 600, totalSamples: 200);

        // 230 samples arrive at once: the gap's right slice would be
        // [230, 430), leaving a 30px remainder (< threshold) next to the
        // [0, 200) coverage. Narrower than the threshold it needs to ever
        // bake, it would vector-draw forever -- so the bake widens to cover
        // the whole gap (230 samples > one 200-sample target span).
        expect(
          h.paint(viewStart: 0, viewSpan: 600, gw: 600, totalSamples: 430),
          isTrue,
        );
        expect(h.bakes.single, (
          start: 200,
          end: 430,
          texW: 230,
          onFrameCanvas: false,
        ));
        expect(h.gapDraws, isEmpty);
      });
    });

    group('TileGraphCache config staleness', () {
      /// Cover the 400-sample view (two bakes) and verify steady state.
      void fill() {
        h.paint(viewStart: 0, viewSpan: 400, totalSamples: 400);
        h.paint(viewStart: 0, viewSpan: 400, totalSamples: 400);
        expect(
          h.paint(viewStart: 0, viewSpan: 400, totalSamples: 400),
          isFalse,
        );
      }

      test(
        'a suppressKey change suppresses blits and sweeps right-to-left',
        () {
          fill();
          // Frame 1: the rightmost stale tile is re-baked in place; the
          // still-stale range draws nothing -- blank-then-refill, suppressed
          // tiles never vector-redraw.
          expect(
            h.paint(
              viewStart: 0,
              viewSpan: 400,
              totalSamples: 400,
              suppressKey: const ['other'],
            ),
            isTrue,
          );
          expect(h.bakes, [
            (start: 200, end: 400, texW: 200, onFrameCanvas: false),
          ]);
          expect(h.gapDraws, isEmpty);

          // Frame 2: the sweep reaches the left tile; nothing left to draw.
          expect(
            h.paint(
              viewStart: 0,
              viewSpan: 400,
              totalSamples: 400,
              suppressKey: const ['other'],
            ),
            isTrue,
          );
          expect(h.bakes.single.start, 0);
          expect(h.gapDraws, isEmpty);

          // Converged.
          expect(
            h.paint(
              viewStart: 0,
              viewSpan: 400,
              totalSamples: 400,
              suppressKey: const ['other'],
            ),
            isFalse,
          );
          expect(h.calls, isEmpty);
        },
      );

      test('a ghostKey change keeps blitting (no gap draws) and sweeps '
          'right-to-left', () {
        fill();
        // Frame 1: same rightmost-first sweep, but stale tiles still blit
        // (ghosts/shifts), so nothing is vector-drawn.
        expect(
          h.paint(
            viewStart: 0,
            viewSpan: 400,
            totalSamples: 400,
            ghostKey: const ['other'],
          ),
          isTrue,
        );
        expect(h.bakes, [
          (start: 200, end: 400, texW: 200, onFrameCanvas: false),
        ]);
        expect(h.gapDraws, isEmpty);

        expect(
          h.paint(
            viewStart: 0,
            viewSpan: 400,
            totalSamples: 400,
            ghostKey: const ['other'],
          ),
          isTrue,
        );
        expect(h.bakes.single.start, 0);

        expect(
          h.paint(
            viewStart: 0,
            viewSpan: 400,
            totalSamples: 400,
            ghostKey: const ['other'],
          ),
          isFalse,
        );
      });

      test('a gh change is remap staleness: kept, swept, never gap-drawn', () {
        fill();
        expect(
          h.paint(viewStart: 0, viewSpan: 400, totalSamples: 400, gh: 120),
          isTrue,
        );
        expect(h.bakes.single.start, 200);
        expect(h.gapDraws, isEmpty);
        expect(
          h.paint(viewStart: 0, viewSpan: 400, totalSamples: 400, gh: 120),
          isTrue,
        );
        expect(h.bakes.single.start, 0);
        expect(
          h.paint(viewStart: 0, viewSpan: 400, totalSamples: 400, gh: 120),
          isFalse,
        );
      });

      test('a dpr change is remap staleness: kept, swept, never gap-drawn', () {
        fill();
        expect(
          h.paint(viewStart: 0, viewSpan: 400, totalSamples: 400, dpr: 2.0),
          isTrue,
        );
        expect(h.bakes.single.start, 200);
        expect(h.gapDraws, isEmpty);
        expect(
          h.paint(viewStart: 0, viewSpan: 400, totalSamples: 400, dpr: 2.0),
          isTrue,
        );
        expect(h.bakes.single.start, 0);
      });

      test('a generation change clears everything (new data stream)', () {
        fill();
        expect(
          h.paint(
            viewStart: 0,
            viewSpan: 400,
            totalSamples: 400,
            generation: 1,
          ),
          isTrue,
        );
        // Re-baking from scratch, right aligned (bootstrap fill order).
        expect(h.bakes, [
          (start: 200, end: 400, texW: 200, onFrameCanvas: false),
        ]);
        expect(h.gapDraws, [
          (start: 0, end: 200, texW: 200, onFrameCanvas: true),
        ]);
      });

      test('a config bump disposes off-view tiles (no ghost resurrection)', () {
        // Cover the origin and [400, 800) of a long buffer, then park on the
        // [400, 800) view: [0, 400) is covered but off-view.
        h.paint(viewStart: 0, viewSpan: 400, totalSamples: 4400);
        h.paint(viewStart: 0, viewSpan: 400, totalSamples: 4400);
        h.paint(viewStart: 400, viewSpan: 400, totalSamples: 4400);
        h.paint(viewStart: 400, viewSpan: 400, totalSamples: 4400);
        expect(
          h.paint(viewStart: 400, viewSpan: 400, totalSamples: 4400),
          isFalse,
        );

        // Bump the ghost key: the off-view [0, 400) tiles must be disposed
        // (the visible ones sweep right-to-left as usual).
        expect(
          h.paint(
            viewStart: 400,
            viewSpan: 400,
            totalSamples: 4400,
            ghostKey: const ['other'],
          ),
          isTrue,
        );
        expect(h.bakes.single.start, 600); // rightmost visible stale tile

        // Pan back to the origin: had the stale [0, 400) tiles survived,
        // they would blit (remap-stale) and cover the view -- no gap draws.
        // Instead the range is uncovered: it vector-draws and re-bakes.
        expect(
          h.paint(
            viewStart: 0,
            viewSpan: 400,
            totalSamples: 4400,
            ghostKey: const ['other'],
          ),
          isTrue,
        );
        expect(h.bakes.single.start, 200);
        expect(h.gapDraws, [
          (start: 0, end: 200, texW: 200, onFrameCanvas: true),
        ]);
      });

      test('a small gw change is pure x-drift: tiles are kept, no work', () {
        fill();
        // 410/400 = 2.5% scale drift, well under kMaxTileDrift (8%).
        expect(
          h.paint(viewStart: 0, viewSpan: 400, totalSamples: 400, gw: 410),
          isFalse,
        );
        expect(h.calls, isEmpty);
      });

      test('clear() forces a full re-bake', () {
        fill();
        h.cache.clear();
        expect(h.paint(viewStart: 0, viewSpan: 400, totalSamples: 400), isTrue);
        expect(h.bakes.single.start, 200); // right slice of the wide gap
      });
    });

    group('TileGraphCache rolling drift refresh', () {
      test('a y-range change past kMaxTileDrift re-bakes visible tiles '
          'one per frame', () {
        h.paint(viewStart: 0, viewSpan: 400, totalSamples: 400);
        h.paint(viewStart: 0, viewSpan: 400, totalSamples: 400);

        // yMax 100 -> 120 is a 16.7% y-scale drift (> 8%): both tiles are
        // stale, refreshed rightmost-first within the bake budget.
        expect(
          h.paint(viewStart: 0, viewSpan: 400, totalSamples: 400, yMax: 120),
          isTrue,
        );
        expect(h.bakes.single, (
          start: 200,
          end: 400,
          texW: 200,
          onFrameCanvas: false,
        ));

        expect(
          h.paint(viewStart: 0, viewSpan: 400, totalSamples: 400, yMax: 120),
          isTrue,
        );
        expect(h.bakes.single.start, 0);

        // Both refreshed under the new mapping: steady state again.
        expect(
          h.paint(viewStart: 0, viewSpan: 400, totalSamples: 400, yMax: 120),
          isFalse,
        );
      });
    });

    group('TileGraphCache vertical stretch suppression', () {
      /// Cover the 400-sample view (two bakes) and verify steady state.
      void fill() {
        h.paint(viewStart: 0, viewSpan: 400, totalSamples: 400);
        h.paint(viewStart: 0, viewSpan: 400, totalSamples: 400);
        expect(
          h.paint(viewStart: 0, viewSpan: 400, totalSamples: 400),
          isFalse,
        );
      }

      test('an extreme y-range collapse suppresses the blit; the range '
          'draws nothing until re-baked', () {
        fill();
        // yMax 100 -> 5 stretches the tiles 20x: the baked line would cover
        // 40% of the plot height (> 25% cap), so the stale tile never
        // blits and its range draws nothing (blank-then-refill). The config
        // sweep re-bakes rightmost-first (the channel switch-off scenario).
        expect(
          h.paint(
            viewStart: 0,
            viewSpan: 400,
            totalSamples: 400,
            yMax: 5,
            ghostKey: const ['other'],
          ),
          isTrue,
        );
        expect(h.bakes.single.start, 200);
        expect(h.gapDraws, isEmpty);

        // Frame 2: the sweep re-bakes the left tile; everything blits again.
        expect(
          h.paint(
            viewStart: 0,
            viewSpan: 400,
            totalSamples: 400,
            yMax: 5,
            ghostKey: const ['other'],
          ),
          isTrue,
        );
        expect(h.bakes.single.start, 0);
        expect(h.gapDraws, isEmpty);

        // Converged.
        expect(
          h.paint(
            viewStart: 0,
            viewSpan: 400,
            totalSamples: 400,
            yMax: 5,
            ghostKey: const ['other'],
          ),
          isFalse,
        );
        expect(h.calls, isEmpty);
      });

      test('suppression also applies to pure y-drift (no config change)', () {
        fill();
        // Same collapse without a key bump: the drift refresh owns the
        // re-bake (rightmost-first); the still-stretched tile's range
        // draws nothing.
        expect(
          h.paint(viewStart: 0, viewSpan: 400, totalSamples: 400, yMax: 5),
          isTrue,
        );
        expect(h.bakes.single.start, 200);
        expect(h.gapDraws, isEmpty);

        expect(
          h.paint(viewStart: 0, viewSpan: 400, totalSamples: 400, yMax: 5),
          isTrue,
        );
        expect(h.bakes.single.start, 0);
        expect(h.gapDraws, isEmpty);
      });

      test('a moderate stretch keeps blitting (no suppression)', () {
        fill();
        // yMax 100 -> 60: 1.67x stretch, the line would cover ~3% of the
        // plot. Past kMaxTileDrift so the refresh still re-bakes, but the
        // stale blit is shown meanwhile.
        expect(
          h.paint(viewStart: 0, viewSpan: 400, totalSamples: 400, yMax: 60),
          isTrue,
        );
        expect(h.gapDraws, isEmpty);
      });

      test('shrinkage never suppresses (a shrinking blit only sharpens)', () {
        fill();
        // yMax 100 -> 2000: 0.05x vertical shrink. Past the drift threshold
        // (refresh fires) but suppression is one-sided.
        expect(
          h.paint(viewStart: 0, viewSpan: 400, totalSamples: 400, yMax: 2000),
          isTrue,
        );
        expect(h.gapDraws, isEmpty);
      });

      test('a range snap-back makes suppressed tiles blittable again', () {
        fill();
        // Collapse + remap: the left range draws nothing this frame, the
        // right tile is re-baked at the collapsed range.
        h.paint(
          viewStart: 0,
          viewSpan: 400,
          totalSamples: 400,
          yMax: 5,
          ghostKey: const ['other'],
        );
        expect(h.gapDraws, isEmpty);

        // Snap back to the original mapping and keys: the kept left tile
        // blits exactly again; the re-baked right tile is config-stale but
        // blittable (a shrink ghost) while the sweep re-bakes it.
        expect(h.paint(viewStart: 0, viewSpan: 400, totalSamples: 400), isTrue);
        expect(h.bakes.single.start, 200);
        expect(h.gapDraws, isEmpty);
      });
    });

    group('TileGraphCache eviction', () {
      test('tiles far outside the view are evicted and re-bake on return', () {
        h.paint(viewStart: 0, viewSpan: 400, totalSamples: 4400);
        h.paint(viewStart: 0, viewSpan: 400, totalSamples: 4400);
        // Steady at the origin.
        expect(
          h.paint(viewStart: 0, viewSpan: 400, totalSamples: 4400),
          isFalse,
        );

        // Jump far away: margin is kTileEvictionMargin * targetSpan
        // (8 * 200 = 1600 samples), so the [0, 400) tiles are dropped.
        h.paint(viewStart: 4000, viewSpan: 400, totalSamples: 4400);
        expect(h.bakes.single.start, 4200); // right slice of the wide gap

        // Back at the origin: the old coverage is gone and must re-bake.
        expect(
          h.paint(viewStart: 0, viewSpan: 400, totalSamples: 4400),
          isTrue,
        );
        expect(h.bakes.single.start, 200);
      });
    });

    group('TileGraphCache bake horizon', () {
      test('the span past the horizon is never baked and vector-draws every '
          'frame', () {
        // 390 bakeable of 400 total: bakes cover [0, 390) right-to-left, the
        // [390, 400) tail stays a direct draw forever.
        expect(
          h.paint(
            viewStart: 0,
            viewSpan: 400,
            totalSamples: 400,
            bakeHorizon: 390,
          ),
          isTrue,
        );
        expect(h.bakes.single, (
          start: 190,
          end: 390,
          texW: 200,
          onFrameCanvas: false,
        ));
        expect(h.gapDraws, [
          (start: 0, end: 190, texW: 190, onFrameCanvas: true),
          (start: 390, end: 400, texW: 10, onFrameCanvas: true),
        ]);

        expect(
          h.paint(
            viewStart: 0,
            viewSpan: 400,
            totalSamples: 400,
            bakeHorizon: 390,
          ),
          isTrue,
        );
        expect(h.bakes.single, (
          start: 0,
          end: 190,
          texW: 190,
          onFrameCanvas: false,
        ));
        expect(h.gapDraws.single, (
          start: 390,
          end: 400,
          texW: 10,
          onFrameCanvas: true,
        ));

        // Fully covered to the horizon: no more bake work, only the tail draw.
        expect(
          h.paint(
            viewStart: 0,
            viewSpan: 400,
            totalSamples: 400,
            bakeHorizon: 390,
          ),
          isFalse,
        );
        expect(h.gapDraws.single, (
          start: 390,
          end: 400,
          texW: 10,
          onFrameCanvas: true,
        ));
      });

      test('an advancing horizon frees the tail to bake', () {
        // First two frames cover [0, 340); the [340, 400) tail direct-draws.
        h.paint(
          viewStart: 0,
          viewSpan: 400,
          totalSamples: 400,
          bakeHorizon: 340,
        );
        h.paint(
          viewStart: 0,
          viewSpan: 400,
          totalSamples: 400,
          bakeHorizon: 340,
        );

        // The 60 px gap absorbs its abutting neighbor: their combined 260 px
        // stays below the 1.5-target merge cap.
        expect(
          h.paint(
            viewStart: 0,
            viewSpan: 400,
            totalSamples: 410,
            bakeHorizon: 400,
          ),
          isTrue,
        );
        expect(h.bakes.single, (
          start: 140,
          end: 400,
          texW: 260,
          onFrameCanvas: false,
        ));
      });

      test('a refresh next to a fresh right neighbor past a receded horizon '
          'keeps the neighbor intact', () {
        // pps 12.5, target span 16 throughout. Build the pair:
        // A=[10, 16)@y100 (y-drift-stale vs the end state) abutting
        // B=[16, 32)@y130 (fresh), with B's tail past a receded horizon.
        h.paint(viewStart: 0, viewSpan: 32, totalSamples: 32, yMax: 100);
        h.paint(viewStart: 0, viewSpan: 32, totalSamples: 32, yMax: 100);
        // Window [10, 42), horizon receded to 26: the sweep clamps [16, 32)
        // to [16, 26) ...
        h.paint(
          viewStart: 10,
          viewSpan: 32,
          totalSamples: 32,
          bakeHorizon: 26,
          ghostKey: const ['k2'],
          yMax: 100,
        );
        expect(h.bakes.single, (
          start: 16,
          end: 26,
          texW: 125,
          onFrameCanvas: false,
        ));
        // ... then [0, 16) to [10, 16) -- the future stale tile A.
        h.paint(
          viewStart: 10,
          viewSpan: 32,
          totalSamples: 32,
          bakeHorizon: 26,
          ghostKey: const ['k2'],
          yMax: 100,
        );
        expect(h.bakes.single, (
          start: 10,
          end: 16,
          texW: 75,
          onFrameCanvas: false,
        ));
        // Horizon back at 32, fold now spans to 130: the [26, 32) gap bake
        // absorbs [16, 26) into B=[16, 32) FRESH under the new range.
        h.paint(
          viewStart: 10,
          viewSpan: 32,
          totalSamples: 32,
          bakeHorizon: 32,
          ghostKey: const ['k2'],
          yMax: 130,
        );
        expect(h.bakes.single, (
          start: 16,
          end: 32,
          texW: 200,
          onFrameCanvas: false,
        ));
        // Horizon receded to 26 again. B is fresh; A is y-drift-stale and
        // narrow (75 px), so it refreshes [10, 16) in place without absorbing
        // B and losing B's [26, 32) texture to vector gap draws.
        expect(
          h.paint(
            viewStart: 10,
            viewSpan: 32,
            totalSamples: 32,
            bakeHorizon: 26,
            ghostKey: const ['k2'],
            yMax: 130,
          ),
          isTrue,
        );
        expect(h.bakes.single, (
          start: 10,
          end: 16,
          texW: 75,
          onFrameCanvas: false,
        ));
        expect(h.gapDraws, isEmpty);
        expect(
          h.paint(
            viewStart: 10,
            viewSpan: 32,
            totalSamples: 32,
            bakeHorizon: 26,
            ghostKey: const ['k2'],
            yMax: 130,
          ),
          isFalse,
        );
      });

      test('a stale tile the receded horizon fully overtakes stops blitting '
          'and vector-draws instead', () {
        // Two 50-sample tiles at 4 px/sample: [0,50) and [50,100), baked under
        // yMax 100. Then the horizon recedes to 50 AND the fold widens to 140,
        // so [50,100) is y-drift-stale with no sample left at or below the
        // horizon. The sweep could only drop it, so stepCache must: leaving
        // it blits frozen pixels under the old fold forever.
        for (var i = 0; i < 3; i++) {
          h.paint(viewStart: 0, viewSpan: 100, totalSamples: 200, yMax: 100);
        }
        expect(h.cache.debugLastRaster!.blits, hasLength(2));

        h.paint(
          viewStart: 0,
          viewSpan: 100,
          totalSamples: 200,
          bakeHorizon: 50,
          yMax: 140,
        );
        // [0,50) is refreshable and wins the sweep; [50,100) is retired, and
        // its range vector-draws as a gap.
        expect(h.bakes.single.start, 0);
        expect(h.bakes.single.end, 50);
        final raster = h.cache.debugLastRaster!;
        expect(raster.blits.map((b) => b.tile.start), isNot(contains(50)));
        expect(raster.gaps.single.start, 50);
        expect(raster.gaps.single.end, 100);
      });
    });

    group('TileGraphCache fold window', () {
      // The Y-range is folded from the visible window only, so a bake covering
      // out-of-window samples raster-clips them at the texture top and freezes
      // the cut into the tile (file header invariant). These tests force each
      // bake path that historically escaped the window (re-bake of a
      // view-straddling tile, left-neighbor absorb in a gap bake) and assert
      // the bake stays inside it.
      test('a refresh of a left-straddling tile re-bakes only the in-window '
          'part, dropping the out-of-fold fringe', () {
        // Two tiles cover [0, 400); the window slides right so [0, 200)
        // straddles the left edge, then a ghostKey bump sweeps all tiles.
        h.paint(viewStart: 0, viewSpan: 400, totalSamples: 400);
        h.paint(viewStart: 0, viewSpan: 400, totalSamples: 400);
        // Frame 1: the [400, 500) exposure bakes first (gap priority).
        expect(
          h.paint(
            viewStart: 100,
            viewSpan: 400,
            totalSamples: 500,
            ghostKey: const ['other'],
          ),
          isTrue,
        );
        expect(h.bakes.single, (
          start: 400,
          end: 500,
          texW: 100,
          onFrameCanvas: false,
        ));
        // Frame 2: the sweep reaches the stale [200, 400), entirely in-window.
        expect(
          h.paint(
            viewStart: 100,
            viewSpan: 400,
            totalSamples: 500,
            ghostKey: const ['other'],
          ),
          isTrue,
        );
        expect(h.bakes.single, (
          start: 200,
          end: 400,
          texW: 200,
          onFrameCanvas: false,
        ));
        // Frame 3: the straddling [0, 200) is refreshed clamped to the window
        // -- NOT re-baked in full as [0, 200), which would clip its left half
        // above the fold. The [0, 100) fringe becomes an out-of-view gap.
        expect(
          h.paint(
            viewStart: 100,
            viewSpan: 400,
            totalSamples: 500,
            ghostKey: const ['other'],
          ),
          isTrue,
        );
        expect(h.bakes.single, (
          start: 100,
          end: 200,
          texW: 100,
          onFrameCanvas: false,
        ));
        expect(h.gapDraws, isEmpty);

        // Converged: nothing stale, no fringe work churns on.
        expect(
          h.paint(
            viewStart: 100,
            viewSpan: 400,
            totalSamples: 500,
            ghostKey: const ['other'],
          ),
          isFalse,
        );
        expect(h.calls, isEmpty);
      });

      test('a gap bake absorbing a left-straddling neighbor bakes from the '
          'window edge, not the neighbor start', () {
        h.paint(viewStart: 0, viewSpan: 400, totalSamples: 200); // tile [0,200)
        // Zoomed-out window [50, 1050): pps = 0.4, targetSpan = 500. The
        // [200, 400) gap abuts the straddling tile; absorbing it keeps the
        // merged bake within one target (160 px), so pre-fix this baked
        // [0, 400). The clamp drops the [0, 50) fringe to an out-of-view gap.
        expect(
          h.paint(viewStart: 50, viewSpan: 1000, totalSamples: 400),
          isTrue,
        );
        expect(h.bakes.single, (
          start: 50,
          end: 400,
          texW: 140,
          onFrameCanvas: false,
        ));
        // [50, 400) is fully covered; nothing vector-draws.
        expect(h.gapDraws, isEmpty);
      });

      test('a refresh of a right-straddling tile retracts its end to the '
          'window', () {
        h.paint(viewStart: 0, viewSpan: 400, totalSamples: 400);
        h.paint(viewStart: 0, viewSpan: 400, totalSamples: 400);
        // Panned window [50, 350) at pps = 4/3: [200, 400) straddles the
        // right edge. The config sweep refreshes it as [200, 350), dropping
        // the out-of-fold tail.
        expect(
          h.paint(
            viewStart: 50,
            viewSpan: 300,
            totalSamples: 400,
            ghostKey: const ['other'],
          ),
          isTrue,
        );
        expect(h.bakes.single, (
          start: 200,
          end: 350,
          texW: 200,
          onFrameCanvas: false,
        ));
        expect(h.gapDraws, isEmpty);
      });
    });

    group('TileGraphCache staleness quiescence', () {
      // These tests pin one no-progress loop shape each that the staleness
      // guards (TileGraphCache._stalePlan / ._planRefresh) exist to
      // kill: assert the cache converges, then stays converged (bake pump
      // idle).
      void expectQuiescent({
        required double viewStart,
        required double viewSpan,
        required int totalSamples,
        double gw = 400,
      }) {
        for (int i = 0; i < 2; i++) {
          expect(
            h.paint(
              viewStart: viewStart,
              viewSpan: viewSpan,
              totalSamples: totalSamples,
              gw: gw,
            ),
            isFalse,
          );
          expect(h.calls, isEmpty);
        }
      }

      test('a pass-1 swallow bake (tile born past one target) goes '
          'quiescent', () {
        h.paint(viewStart: 0, viewSpan: 600, gw: 600, totalSamples: 200);
        // The gap bake swallows its 30 px remainder: [200, 430) is born at
        // target + 30 px. A width-threshold stale predicate would re-bake
        // this range forever; the progress guards leave it alone.
        h.paint(viewStart: 0, viewSpan: 600, gw: 600, totalSamples: 430);
        expect(h.bakes.single, (
          start: 200,
          end: 430,
          texW: 230,
          onFrameCanvas: false,
        ));

        expectQuiescent(
          viewStart: 0,
          viewSpan: 600,
          totalSamples: 430,
          gw: 600,
        );
      });

      test('rounding-oversized full-target tiles never re-trigger; a narrow '
          'tile at the left edge merges with its right neighbor', () {
        // gw 650 / span 100 => pps 6.5 => targetSpan rounds to 31 samples,
        // i.e. full-target tiles are born at 201.5 px, slightly PAST the
        // nominal target. No stale predicate may fire on them.
        h.paint(viewStart: 0, viewSpan: 100, gw: 650, totalSamples: 100);
        expect(h.bakes.single, (
          start: 69,
          end: 100,
          texW: 202,
          onFrameCanvas: false,
        ));
        h.paint(viewStart: 0, viewSpan: 100, gw: 650, totalSamples: 100);
        expect(h.bakes.single, (
          start: 38,
          end: 69,
          texW: 202,
          onFrameCanvas: false,
        ));
        h.paint(viewStart: 0, viewSpan: 100, gw: 650, totalSamples: 100);
        expect(h.bakes.single, (
          start: 7,
          end: 38,
          texW: 202,
          onFrameCanvas: false,
        ));
        // The [0, 7) gap crosses the bake threshold and absorbs [7, 38) in
        // the same bake (38 samples, 247 px <= 1.5 targets).
        h.paint(viewStart: 0, viewSpan: 100, gw: 650, totalSamples: 100);
        expect(h.bakes.single, (
          start: 0,
          end: 38,
          texW: 247,
          onFrameCanvas: false,
        ));
        expect(h.gapDraws, isEmpty);

        expectQuiescent(
          viewStart: 0,
          viewSpan: 100,
          totalSamples: 100,
          gw: 650,
        );
      });

      test('a sub-0.5-target tile ending exactly at the bake horizon stays '
          'put (nothing to its right to claim)', () {
        // [0, 7) is 45.5 px wide and ends at the horizon: extending it is
        // impossible, so no amount of arrival-free frames may re-bake it.
        h.paint(viewStart: 0, viewSpan: 100, gw: 650, totalSamples: 7);
        expect(h.bakes.single, (
          start: 0,
          end: 7,
          texW: 46,
          onFrameCanvas: false,
        ));

        expectQuiescent(viewStart: 0, viewSpan: 100, totalSamples: 7, gw: 650);
      });

      test('a sub-0.5-target tile swallows its abutting left neighbor in one '
          'bake, then quiesces', () {
        h.paint(viewStart: 0, viewSpan: 600, gw: 600, totalSamples: 150);
        // The data jump leaves a 60 px sliver next to the coverage when the
        // gap fills right-aligned.
        h.paint(viewStart: 0, viewSpan: 600, gw: 600, totalSamples: 410);
        expect(h.bakes.single, (
          start: 210,
          end: 410,
          texW: 200,
          onFrameCanvas: false,
        ));
        // The 60 px gap absorbs [0, 150) immediately (210 px <= 1.5 targets).
        h.paint(viewStart: 0, viewSpan: 600, gw: 600, totalSamples: 410);
        expect(h.bakes.single, (
          start: 0,
          end: 210,
          texW: 210,
          onFrameCanvas: false,
        ));
        expect(h.gapDraws, isEmpty);

        expectQuiescent(
          viewStart: 0,
          viewSpan: 600,
          totalSamples: 410,
          gw: 600,
        );
      });

      test('a stretched sub-1.8-target tile refreshes in place: one bake '
          'each, never a gap draw', () {
        // Growing gw to 700 stretches each 50-sample tile to 350 px: drift-stale
        // but below the 360 px split threshold.
        h.paint(viewStart: 0, viewSpan: 100, totalSamples: 100);
        h.paint(viewStart: 0, viewSpan: 100, totalSamples: 100);

        h.paint(viewStart: 0, viewSpan: 100, totalSamples: 100, gw: 700);
        expect(h.bakes.single, (
          start: 50,
          end: 100,
          texW: 350,
          onFrameCanvas: false,
        ));
        expect(h.gapDraws, isEmpty);

        h.paint(viewStart: 0, viewSpan: 100, totalSamples: 100, gw: 700);
        expect(h.bakes.single, (
          start: 0,
          end: 50,
          texW: 350,
          onFrameCanvas: false,
        ));
        expect(h.gapDraws, isEmpty);

        expectQuiescent(
          viewStart: 0,
          viewSpan: 100,
          totalSamples: 100,
          gw: 700,
        );
      });

      test(
        'a past-1.8-target tile splits right-anchored: the remainder refills '
        'as gaps marching left, then merges its left-cap sliver',
        () {
          // One tile [0, 100) at 200 px (gw 200, pps 2, 100-sample target
          // span). gw 450 (pps 4.5, 44-sample target span) stretches it to
          // 450 px: the refresh bakes the RIGHTMOST target span.
          h.paint(viewStart: 0, viewSpan: 100, totalSamples: 100, gw: 200);
          expectQuiescent(
            viewStart: 0,
            viewSpan: 100,
            totalSamples: 100,
            gw: 200,
          );

          // Frame 1: split [56, 100) (44 samples, 198 px); the [0, 56)
          // remainder vector-draws.
          h.paint(viewStart: 0, viewSpan: 100, totalSamples: 100, gw: 450);
          expect(h.bakes.single, (
            start: 56,
            end: 100,
            texW: 198,
            onFrameCanvas: false,
          ));
          expect(h.gapDraws.single, (
            start: 0,
            end: 56,
            texW: 252,
            onFrameCanvas: true,
          ));

          // Frame 2: the 252 px gap refills right-aligned at one target span;
          // its 54 px left remainder exceeds the swallow threshold.
          h.paint(viewStart: 0, viewSpan: 100, totalSamples: 100, gw: 450);
          expect(h.bakes.single, (
            start: 12,
            end: 56,
            texW: 198,
            onFrameCanvas: false,
          ));
          expect(h.gapDraws.single, (
            start: 0,
            end: 12,
            texW: 54,
            onFrameCanvas: true,
          ));

          // Frame 3: the 54 px remainder crosses the gap threshold and absorbs
          // [12, 56) immediately (56 samples, 252 px <= 1.5 targets).
          h.paint(viewStart: 0, viewSpan: 100, totalSamples: 100, gw: 450);
          expect(h.bakes.single, (
            start: 0,
            end: 56,
            texW: 252,
            onFrameCanvas: false,
          ));
          expect(h.gapDraws, isEmpty);

          expectQuiescent(
            viewStart: 0,
            viewSpan: 100,
            totalSamples: 100,
            gw: 450,
          );
        },
      );
    });

    group('TileGraphCache zoom sweep consolidation', () {
      test('zoom-out: narrow-tile era collapses into 1.5-target tiles at '
          '~3 tiles per bake, rightmost-first', () {
        // 1000 samples at gw 1000 (pps 1) fill as five 200-sample tiles.
        for (int i = 0; i < 5; i++) {
          expect(
            h.paint(viewStart: 0, viewSpan: 1000, gw: 1000, totalSamples: 1000),
            isTrue,
          );
        }
        expect(
          h.paint(viewStart: 0, viewSpan: 1000, gw: 1000, totalSamples: 1000),
          isFalse,
        );

        // Zoom out to span 2500 (pps 0.4, 500-sample target span): the old
        // tiles shrink to 80 px each. The exposed range refills first (gap
        // priority, right-aligned)...
        const view = (
          viewStart: 0.0,
          viewSpan: 2500.0,
          gw: 1000.0,
          totalSamples: 2500,
        );
        h.paint(
          viewStart: view.viewStart,
          viewSpan: view.viewSpan,
          gw: view.gw,
          totalSamples: view.totalSamples,
        );
        expect(h.bakes, [
          (start: 2000, end: 2500, texW: 200, onFrameCanvas: false),
        ]);
        h.paint(
          viewStart: view.viewStart,
          viewSpan: view.viewSpan,
          gw: view.gw,
          totalSamples: view.totalSamples,
        );
        expect(h.bakes, [
          (start: 1500, end: 2000, texW: 200, onFrameCanvas: false),
        ]);
        h.paint(
          viewStart: view.viewStart,
          viewSpan: view.viewSpan,
          gw: view.gw,
          totalSamples: view.totalSamples,
        );
        expect(h.bakes, [
          (start: 1000, end: 1500, texW: 200, onFrameCanvas: false),
        ]);

        // ...then the sweep consolidates the five 80 px tiles in two bakes:
        // rightmost-first, each swallowing abutting left neighbors up to 1.5
        // targets (3 tiles / 240 px, then 2 tiles / 160 px). No tile is
        // rebaked twice; the pre-simplification overlap debris (each tile
        // extending targetSpan over its already-fresh neighbor) cannot form.
        h.paint(
          viewStart: view.viewStart,
          viewSpan: view.viewSpan,
          gw: view.gw,
          totalSamples: view.totalSamples,
        );
        expect(h.bakes, [
          (start: 400, end: 1000, texW: 240, onFrameCanvas: false),
        ]);
        h.paint(
          viewStart: view.viewStart,
          viewSpan: view.viewSpan,
          gw: view.gw,
          totalSamples: view.totalSamples,
        );
        expect(h.bakes, [
          (start: 0, end: 400, texW: 160, onFrameCanvas: false),
        ]);

        for (int i = 0; i < 2; i++) {
          expect(
            h.paint(
              viewStart: view.viewStart,
              viewSpan: view.viewSpan,
              gw: view.gw,
              totalSamples: view.totalSamples,
            ),
            isFalse,
          );
          expect(h.calls, isEmpty);
        }
      });
    });

    group('TileGraphCache dpr 2 geometry', () {
      test('the bootstrap bake/blit flow is dpr-invariant in logical px', () {
        // The identity flow from the bootstrap group at dpr 2: tile
        // bookkeeping is entirely in logical px / samples, so the same
        // bake/gap-draw sequence must result (only the rasterized textures'
        // physical size doubles, which the harness cannot see).
        expect(
          h.paint(viewStart: 0, viewSpan: 400, totalSamples: 400, dpr: 2.0),
          isTrue,
        );
        expect(h.bakes, [
          (start: 200, end: 400, texW: 200, onFrameCanvas: false),
        ]);
        expect(h.gapDraws, [
          (start: 0, end: 200, texW: 200, onFrameCanvas: true),
        ]);

        expect(
          h.paint(viewStart: 0, viewSpan: 400, totalSamples: 400, dpr: 2.0),
          isTrue,
        );
        expect(h.bakes, [
          (start: 0, end: 200, texW: 200, onFrameCanvas: false),
        ]);
        expect(h.gapDraws, isEmpty);

        expect(
          h.paint(viewStart: 0, viewSpan: 400, totalSamples: 400, dpr: 2.0),
          isFalse,
        );
        expect(h.calls, isEmpty);
      });
    });

    group('TileGraphCache blit geometry', () {
      // Blits are invisible to a render-call recorder: they are drawImageRect
      // calls, not render callbacks. debugLastRaster records the Rect operands
      // _drawBlits actually passed to the canvas, so these see the shell as well
      // as the core: a swapped dx/dy or clipL/clipR fails here.
      test('the two pads are not interchangeable: hPad widens x and the source '
          'rect, vPad widens y and the clip', () {
        // Production passes a LARGER hPad for the graphs' one-block polyline
        // join overshoot (blockPx + 2) while vPad stays at the base pad. Every
        // other test uses one constant for both, so swapping them in the blit
        // (or in the bake size) would survive all of them.
        const hPad = 40.0; // a zoomed-in block's overshoot
        const vPad = 4.0;
        for (var i = 0; i < 3; i++) {
          h.paint(
            viewStart: 0,
            viewSpan: 400,
            totalSamples: 400,
            hPad: hPad,
            vPad: vPad,
          );
        }

        final b = h.cache.debugLastRaster!.blits.first;
        // Identity mapping: content 200 px, x-scale 1.
        expect(b.dst.left, closeTo(b.tile.start - hPad, 0.001));
        expect(b.dst.width, closeTo(b.tile.contentW + 2 * hPad, 0.001));
        expect(b.src.width, closeTo(b.tile.contentW + 2 * hPad, 0.001));
        expect(b.dst.top, closeTo(-vPad, 0.001));
        expect(b.dst.height, closeTo(100 + 2 * vPad, 0.001));
        expect(b.src.height, closeTo(100 + 2 * vPad, 0.001));
        // The vertical clip band is the pad, not the horizontal one.
        expect(b.clip.top, closeTo(-vPad, 0.001));
        expect(b.clip.bottom, closeTo(100 + vPad, 0.001));
      });

      test('a fully covered view blits each tile at its window x, with the '
          'correct vertical scale and clip', () {
        // Two 200-sample tiles at 1 px/sample, gh 100, y-range 0..100 baked
        // and blitted under an identity mapping.
        for (var i = 0; i < 3; i++) {
          h.paint(viewStart: 0, viewSpan: 400, totalSamples: 400);
        }

        final raster = h.cache.debugLastRaster!;
        expect(raster.blits, hasLength(2));

        for (final b in raster.blits) {
          // Identity mapping: content width == sample span, so the x-scale is
          // 1 and the destination is the tile's own window span plus pads.
          const xs = 1.0;
          expect(b.tile.contentW, closeTo(200, 0.001));
          expect(
            b.dst.left,
            closeTo(b.tile.start * 1.0 - kTileImagePad * xs, 0.001),
          );
          expect(
            b.dst.width,
            closeTo((b.tile.contentW + 2 * kTileImagePad) * xs, 0.001),
          );
          // Identity in y too: an unbaked-value drift of zero means the
          // vertical scale is 1, so the destination height is the plot plus
          // pads, and the top content row sits at y = 0.
          expect(b.dst.height, closeTo(100 + 2 * kTileImagePad, 0.001));
          expect(b.dst.top, closeTo(-kTileImagePad, 0.001));
          // Clip is the view bounds, never outside it.
          expect(b.clip.left, greaterThanOrEqualTo(0));
          expect(b.clip.right, lessThanOrEqualTo(400));
          expect(b.clip.left, lessThan(b.clip.right));
          expect(b.clip.top, lessThan(b.clip.bottom));
          // Source rect is the CONTENT box in physical px, not the ceil'd
          // image bounds.
          expect(
            b.src.width,
            closeTo((b.tile.contentW + 2 * kTileImagePad), 0.001),
          );
          expect(b.src.height, closeTo(100 + 2 * kTileImagePad, 0.001));
          expect(b.src.left, 0);
          expect(b.src.top, 0);
        }
      });

      test('a vertical stretch scales dy/dh and leaves dx/dw alone', () {
        for (var i = 0; i < 3; i++) {
          h.paint(viewStart: 0, viewSpan: 400, totalSamples: 400);
        }
        final base = h.cache.debugLastRaster!.blits.first;

        // Halve the Y range with no re-bake: every tile is now a 2x vertical
        // stretch, so it must blit twice as tall. Its top content row (the
        // baked yMax, 100) now sits a full plot height ABOVE the view, so dy is
        // driven by that offset, not by scaling the baked dy.
        h.paint(
          viewStart: 0,
          viewSpan: 400,
          totalSamples: 400,
          yMax: 50,
          bakeHorizon: 400,
        );
        final stretched = h.cache.debugLastRaster!.blits.firstWhere(
          (b) => b.tile.start == base.tile.start,
        );
        expect(stretched.dst.height, closeTo(base.dst.height * 2, 0.01));
        expect(stretched.dst.top, closeTo(-100 - kTileImagePad * 2, 0.01));
        expect(stretched.dst.left, closeTo(base.dst.left, 0.001));
        expect(stretched.dst.width, closeTo(base.dst.width, 0.001));
      });

      test('the blit pads scale with the content, and the source rect is in '
          'physical px', () {
        const hPad = 40.0;
        const vPad = 4.0;
        const dpr = 2.0;
        // Bake at dpr 2 (texture in physical px) under an identity mapping, so
        // the dest rect is logical px and the source rect is not.
        for (var i = 0; i < 3; i++) {
          h.paint(
            viewStart: 0,
            viewSpan: 400,
            totalSamples: 400,
            hPad: hPad,
            vPad: vPad,
            dpr: dpr,
          );
        }
        final base = h.cache.debugLastRaster!.blits.first;
        final contentW = base.tile.contentW;
        // Dropping `* dpr` here would silently halve the sampled region on every
        // retina device.
        expect(base.src.width, closeTo((contentW + 2 * hPad) * dpr, 0.001));
        expect(base.src.height, closeTo((100 + 2 * vPad) * dpr, 0.001));
        expect(base.dst.width, closeTo(contentW + 2 * hPad, 0.001));
        expect(base.dst.height, closeTo(100 + 2 * vPad, 0.001));

        // Widen the x-axis only: xs = 400/410, ys = 1. Both pad offsets must
        // ride xs; a pad added unscaled would be off by hPad*(1-xs) px.
        h.paint(
          viewStart: 0,
          viewSpan: 410,
          totalSamples: 400,
          hPad: hPad,
          vPad: vPad,
          dpr: dpr,
        );
        final scaled = h.cache.debugLastRaster!.blits.firstWhere(
          (b) => b.tile.start == base.tile.start,
        );
        const xs = 400 / 410;
        expect(scaled.dst.width, closeTo((contentW + 2 * hPad) * xs, 0.01));
        expect(
          scaled.dst.left,
          closeTo(base.tile.start * xs - hPad * xs, 0.01),
        );
        expect(scaled.dst.height, closeTo(base.dst.height, 0.001));
        expect(scaled.dst.top, closeTo(base.dst.top, 0.001));
      });

      test('a suppressKey mismatch drops the tile from the blit list, not '
          'just from the render calls', () {
        h.paint(viewStart: 0, viewSpan: 400, totalSamples: 400);
        h.paint(viewStart: 0, viewSpan: 400, totalSamples: 400);
        h.paint(viewStart: 0, viewSpan: 400, totalSamples: 400);
        expect(h.cache.debugLastRaster!.blits, hasLength(2));

        // Both tiles are now destructive-stale. The sweep re-bakes the
        // rightmost; the left must not blit at all this frame.
        h.paint(
          viewStart: 0,
          viewSpan: 400,
          totalSamples: 400,
          suppressKey: const ['other'],
        );
        final raster = h.cache.debugLastRaster!;
        expect(
          raster.blits.map((b) => b.tile.start),
          isNot(contains(0)),
          reason: 'a destructive-stale tile must never be blitted',
        );
        // And nothing is vector-drawn in its place: suppressed means blank.
        expect(raster.gaps, isEmpty);
      });

      test('a suppressed tile leaves the blit list entirely', () {
        // Y-range collapse stretches the baked line past
        // kMaxBlitLineFraction, so the still-stale tiles must not blit: the
        // plot draws blank for them until the sweep re-bakes.
        h.paint(viewStart: 0, viewSpan: 400, totalSamples: 400);
        h.paint(viewStart: 0, viewSpan: 400, totalSamples: 400);
        h.paint(viewStart: 0, viewSpan: 400, totalSamples: 400);
        expect(h.cache.debugLastRaster!.blits, hasLength(2));

        // Frame 1: the sweep re-bakes the rightmost; the left is suppressed.
        h.paint(
          viewStart: 0,
          viewSpan: 400,
          totalSamples: 400,
          yMax: 5,
          ghostKey: const ['other'],
        );
        final suppressed = h.cache.debugLastRaster!;
        expect(
          suppressed.blits.map((b) => b.tile.start),
          isNot(contains(0)),
          reason: 'a 20x stretched line must not smear across the plot',
        );
        expect(suppressed.gaps, isEmpty);
      });

      test('a gap blit lands at the uncovered range, not near it', () {
        // Cover [0, 200) first; then 20 samples arrive, forming a 20 px sliver
        // past the coverage -- under the 40 px bake threshold, so it
        // vector-draws at x = 200 instead of baking.
        h.paint(viewStart: 0, viewSpan: 400, totalSamples: 200);
        h.paint(viewStart: 0, viewSpan: 400, totalSamples: 220);
        final gaps = h.cache.debugLastRaster!.gaps;
        expect(gaps, hasLength(1));
        expect(gaps.single.start, 200);
        expect(gaps.single.end, 220);
        expect(gaps.single.x, closeTo(200, 0.001));
        // The clip is exactly the visible gap, so the renderer cannot paint
        // outside its own range.
        expect(gaps.single.clip.left, closeTo(200, 0.001));
        expect(gaps.single.clip.right, closeTo(220, 0.001));
        expect(gaps.single.clip.top, closeTo(-kTileImagePad, 0.001));
        expect(gaps.single.clip.bottom, closeTo(100 + kTileImagePad, 0.001));
      });

      test('a gap straddling the left view edge is clipped, not moved', () {
        // A fractional window start puts the floored coverage start (and so the
        // gap's own x) up to one sample-pixel left of the plot. The translate
        // keeps the content mapping exact, so the CLIP is what gets clamped; a
        // clip that followed the translate would paint over the left edge.
        h.paint(
          viewStart: 205.5,
          viewSpan: 400,
          totalSamples: 420,
          bakeHorizon: 150,
        );
        final gap = h.cache.debugLastRaster!.gaps.single;
        expect(gap.start, 205);
        expect(gap.x, closeTo(-0.5, 0.001));
        expect(gap.clip.left, 0);
        // The right edge is the gap's own end (sample 420 -> x 214.5), not the
        // plot edge: the clip must not widen the range either.
        expect(gap.clip.right, closeTo(-0.5 + (gap.end - gap.start), 0.001));
        expect(gap.clip.right, lessThan(400));
      });

      test('the source rect is the content box, not the ceil-sized image', () {
        // A range whose rendered width is fractional leaves a dead column: the
        // texture is ceil(texW) px. Sampling the image bounds instead of the
        // content box bakes that scale error into every blit.
        for (var i = 0; i < 3; i++) {
          h.paint(viewStart: 0, viewSpan: 401, totalSamples: 400);
        }
        final b = h.cache.debugLastRaster!.blits.first;
        final expectedW = (b.tile.end - b.tile.start) * 400 / 401;
        expect(b.tile.contentW, closeTo(expectedW, 0.001));
        // The source is the exact fractional content box, not the ceil-sized
        // 200-column texture.
        expect(
          b.src.width,
          closeTo(b.tile.contentW + 2 * kTileImagePad, 0.0001),
        );
        expect(b.src.width, isNot(closeTo(200 + 2 * kTileImagePad, 0.01)));
      });
    });

    group('TileGraphCache texture lifecycle', () {
      // The cache's only real state is the texture map, keyed by
      // TileMeta.textureId and reconciled against the tile list each frame.
      // These pin that a texture actually reaches dispose() on every drop path; a
      // leaked ui.Image is invisible to every other test.
      test('a generation reset disposes every texture', () {
        for (var i = 0; i < 3; i++) {
          h.paint(viewStart: 0, viewSpan: 400, totalSamples: 400);
        }
        expect(h.cache.debugTextures, hasLength(2));
        final old = h.cache.debugTextures.values.toList();

        h.paint(viewStart: 0, viewSpan: 400, totalSamples: 400, generation: 1);
        for (final img in old) {
          expect(img.debugDisposed, isTrue);
        }
      });

      test('evicting a tile far outside the view disposes its texture', () {
        for (var i = 0; i < 3; i++) {
          h.paint(viewStart: 0, viewSpan: 400, totalSamples: 4000);
        }
        final evicted = h.cache.debugTextures.values.first;
        expect(h.cache.debugTextures.length, greaterThan(1));

        // Jump far past the eviction margin so nothing in view survives.
        h.paint(viewStart: 3600, viewSpan: 400, totalSamples: 4000);
        expect(evicted.debugDisposed, isTrue);
      });

      test('clear() disposes every texture and forgets the state', () {
        for (var i = 0; i < 3; i++) {
          h.paint(viewStart: 0, viewSpan: 400, totalSamples: 400);
        }
        final images = h.cache.debugTextures.values.toList();
        expect(images, isNotEmpty);

        h.cache.clear();
        for (final img in images) {
          expect(img.debugDisposed, isTrue);
        }
        expect(h.cache.debugTextures, isEmpty);
        // State is forgotten too: the next frame bootstraps from empty.
        expect(h.paint(viewStart: 0, viewSpan: 400, totalSamples: 400), isTrue);
      });
    });

    group('joinBlockEnd (envelope seam-join contract)', () {
      // The polyline overshoots a tile end into the first block past it
      // (the join block), and that block must reduce over its FULL natural
      // range so the join vertex equals the neighbor's vertex for the same
      // block. The old `end + blockSize` limit truncated the join block,
      // landing the vertex at a partial-data average -- the vertical seam
      // steps this guards against.
      test(
        'is block-aligned, covers the full join block, within two blocks',
        () {
          for (final bs in [1, 2, 7, 20, 100]) {
            for (final end in [0, 1, 63, 199, 200, 201, 4000, 12345]) {
              final j = joinBlockEnd(end, bs);
              // Block-aligned: reduces over natural block ranges.
              expect(j % bs, 0, reason: 'end=$end bs=$bs');
              // Covers the block containing `end` AND the join block past it:
              // the last covered sample index (j - 1) lies in the join block.
              expect((j - 1) ~/ bs, (end ~/ bs) + 1, reason: 'end=$end bs=$bs');
              // Never more than two block sizes past the end -- the envelope
              // layer's bake horizon (totalSamples - 2 * blockSize) must cover
              // the renderer's real need.
              expect(
                j - end,
                lessThanOrEqualTo(2 * bs),
                reason: 'end=$end bs=$bs',
              );
              // ...and it must exceed one block size, or the join block is
              // truncated (the seam-step regression).
              expect(j - end, greaterThan(bs), reason: 'end=$end bs=$bs');
            }
          }
        },
      );
    });
  });

  // Direct tests of stepCache's drop decisions (see its doc): tiles far
  // outside the view, and tiles the receded horizon has retired. Driving the
  // core instead of paint() is what lets these pin one tile the frame would
  // otherwise have no opinion about.
  //
  // The visible-retirement path also has an end-to-end test in
  // tile_graph_cache_test.dart ('a stale tile the receded horizon fully
  // overtakes stops blitting ...'); these cover the cases paint() cannot reach
  // deterministically.
  group('Tile cache retirement', () {
    const gw = 400.0;
    const gh = 100.0;

    CacheConfig config({
      double viewStart = 0,
      double viewSpan = 16,
      double yMax = 100,
      int totalSamples = 64,
      int? bakeHorizon,
      double graphHeight = gh,
      List<Object?> ghostKey = const ['k'],
    }) => (
      generation: 0,
      suppressKey: const ['u'],
      ghostKey: ghostKey,
      gw: gw,
      gh: graphHeight,
      dpr: 1,
      viewStart: viewStart,
      viewSpan: viewSpan,
      yMin: 0,
      yMax: yMax,
      totalSamples: totalSamples,
      bakeHorizon: bakeHorizon ?? totalSamples,
      hPad: 4,
      vPad: 4,
    );

    TileMeta meta(
      int start,
      int end, {
      double? contentW,
      double yMax = 100,
      double gh = 100,
      double dpr = 1,
      List<Object?> suppressKey = const ['u'],
      List<Object?> ghostKey = const ['k'],
      int textureId = 0,
    }) => TileMeta(
      textureId: textureId,
      start: start,
      end: end,
      pps: (contentW ?? 50) / (end - start),
      yMin: 0,
      yMax: yMax,
      gh: gh,
      dpr: dpr,
      generation: 0,
      suppressKey: suppressKey,
      ghostKey: ghostKey,
      hPad: 4,
      vPad: 4,
    );

    CacheState stateOf(List<TileMeta> tiles, CacheConfig c) =>
        CacheState(tiles: tiles, nextTextureId: 1000);

    // Ignore a gap bake the full frame step may add after the drop decision.
    List<(int, int)> ranges(CacheState s) => [
      for (final m in s.tiles)
        if (m.textureId < 1000) (m.start, m.end),
    ];

    test('a config-stale tile with no sample left at or below the horizon '
        'is retired', () {
      // pps 25, horizon 8, window [0,16). [10,14) starts past the horizon, so
      // nothing of it can be re-baked; under the old yMax it is also stale.
      final c = config(bakeHorizon: 8);
      final state = stateOf([meta(10, 14)], c);
      final next = stepCache(state, c).state;
      expect(ranges(next), isEmpty);
    });

    test('the same tile is kept when it is fresh: a receded horizon alone '
        'does not retire a tile', () {
      // Not stale, so its pixels are still right and it keeps blitting; only a
      // re-bake is impossible. contentW is the identity width for pps 25 over 4
      // samples.
      final c = config(bakeHorizon: 8);
      final fresh = stateOf([meta(10, 14, contentW: 4 * 25)], c);
      expect(ranges(stepCache(fresh, c).state), [(10, 14)]);
      // Same range, wrong content width: now drift-stale, so it goes.
      final stale = stateOf([meta(10, 14)], c);
      expect(ranges(stepCache(stale, c).state), isEmpty);
    });

    test('a fresh narrow tile is kept with an empty refresh range', () {
      // [10,12) is fresh and entirely past the horizon. Narrowness alone is
      // not content staleness and must not turn its texture into vector work.
      final c = config(bakeHorizon: 8);
      final state = stateOf([meta(10, 12, contentW: 2 * 25)], c);
      expect(ranges(stepCache(state, c).state), [(10, 12)]);
    });

    test('a fresh wide tile with nothing left to bake plans no bake', () {
      // Window [50,66), horizon 40, tile [40,60) is fresh but wider than the
      // split threshold (20 samples * 25 px). Its horizon-clamped range is
      // [50,40), so the planner must return null instead of an empty plan.
      final c = config(viewStart: 50, bakeHorizon: 40, totalSamples: 200);
      final state = stateOf([meta(40, 60, contentW: 20 * 25)], c);
      final step = stepCache(state, c);
      expect(ranges(step.state), [(40, 60)]);
      expect(step.frame.bake, isNull);
    });

    test('a content-stale tile with nothing to bake is retired', () {
      // Same geometry, but the tile is also content-stale. Its pixels are wrong
      // and no sample of it inside the window is at or below the horizon, so
      // stepCache drops it and its range vector-draws -- rather than keeping
      // wrong pixels the sweep could never replace.
      final c = config(viewStart: 50, bakeHorizon: 40, totalSamples: 200);
      final state = stateOf([
        meta(40, 60, contentW: 20 * 25, suppressKey: const ['other']),
      ], c);
      final step = stepCache(state, c);
      expect(ranges(step.state), isEmpty);
      expect(step.frame.bake, isNull);
    });

    test('an off-view stale tile is kept so it can blit when panned back '
        'to', () {
      // [30,40) is outside the window and the horizon, but inside the eviction
      // margin (8 * target span). Retirement is about what the frame draws; an
      // off-view ghost costs nothing, and its pixels are right for its own
      // fold, so it must survive to blit when panned back to. contentW is half
      // the identity width, so it IS drift-stale -- otherwise this would pass
      // without the visibility guard.
      final c = config(bakeHorizon: 4);
      final state = stateOf([meta(30, 40, contentW: 5 * 25)], c);
      expect(ranges(stepCache(state, c).state), [(30, 40)]);
    });

    test('a tile straddling the left view edge is kept: it still has '
        'in-window samples to re-bake', () {
      // Window [16,32), tile [8,20): the horizon-clamped refresh range is
      // [16,20), so even though it is drift-stale it is not retired.
      final c = config(viewStart: 16, bakeHorizon: 20);
      final state = stateOf([meta(8, 20, contentW: 12 * 25)], c);
      expect(ranges(stepCache(state, c).state), [(8, 20)]);
    });

    test(
      'a tile that leaves the view after a config bump cannot resurrect',
      () {
        final initial = config(viewSpan: 8);
        final old = [
          meta(0, 2, contentW: 50, textureId: 0),
          meta(2, 4, contentW: 50, textureId: 1),
          meta(4, 6, contentW: 50, textureId: 2),
          meta(6, 8, contentW: 50, textureId: 3),
        ];
        final changed = config(viewSpan: 8, ghostKey: const ['new']);
        // The bump refreshes only the rightmost tile; all four were in view.
        final bumped = stepCache(stateOf(old, initial), changed).state;
        // Panning [0,2) off-view must drop its old-key texture immediately.
        final panned = stepCache(
          bumped,
          config(viewStart: 2, viewSpan: 8, ghostKey: const ['new']),
        ).state;
        expect(panned.tiles.any((s) => s.start == 0), isFalse);
      },
    );

    test('gh staleness compares each tile with the current config', () {
      final state = stateOf([
        meta(0, 8, contentW: 8 * 25, gh: 100.08),
      ], config(totalSamples: 8));
      final step = stepCache(
        state,
        config(totalSamples: 8, graphHeight: 99.95),
      );
      expect(step.frame.bake, isNotNull, reason: '0.13 drift exceeds 0.1');
    });

    test('a quiet frame hands back the same tile list, which is how the '
        'shell knows no texture was orphaned', () {
      final c = config(totalSamples: 8);
      final state = stateOf([meta(0, 8, contentW: 8 * 25)], c);
      expect(identical(stepCache(state, c).state.tiles, state.tiles), isTrue);
      // A frame that drops something must produce a new list.
      final dropping = stateOf([
        meta(0, 8, contentW: 8 * 25),
        meta(10, 14, contentW: 4 * 25, suppressKey: const ['other']),
      ], c);
      final horizon = config(bakeHorizon: 8);
      final dropped = stepCache(dropping, horizon).state;
      expect(ranges(dropped), [(0, 8)]);
      expect(
        identical(dropped.tiles, dropping.tiles),
        isFalse,
        reason: 'a frame that drops a tile must not reuse the list',
      );
    });

    test(
      'refreshing a narrow stale tile leaves a horizon-straddling fresh right '
      'neighbor intact',
      () {
        // Window [0, 100), gw 400 => pps 4. [0, 20) is 80 px (< target/2) and
        // ghost-stale; [20, 60) is fresh and extends past receded horizon 45.
        // Absorbing [20, 60) and clamping to 45 would destroy [45, 60).
        final c = config(
          viewStart: 0,
          viewSpan: 100,
          totalSamples: 100,
          bakeHorizon: 45,
          ghostKey: const ['new'],
        );
        final state = stateOf([
          meta(0, 20, contentW: 20 * 4, ghostKey: const ['old'], textureId: 1),
          meta(20, 60, contentW: 40 * 4, ghostKey: const ['new'], textureId: 2),
        ], c);
        final step = stepCache(state, c);
        expect(step.frame.bake, (
          from: 0,
          to: 0,
          start: 0,
          end: 20,
          gap: false,
        ));
        expect(
          [for (final t in step.state.tiles) (t.start, t.end)],
          [(0, 20), (20, 60)],
        );
      },
    );

    test(
      'negative viewStart clamps coverage at sample 0 without negative bakes',
      () {
        // Young live view [-19800, 200) at gw 400 => pps 0.02; [0, 100) is 2 px
        // (< 40 px threshold), so nothing is baked.
        final young = config(
          viewStart: -19800,
          viewSpan: 20000,
          totalSamples: 200,
          bakeHorizon: 100,
        );
        final quiet = stepCache(const CacheState(), young);
        expect(quiet.frame.bake, isNull);
        expect(quiet.frame.gaps.single.start, 0);
        expect(quiet.frame.gaps.single.end, 200);

        // Once [0, 4900) exceeds the 40 px threshold (98 px), the bake starts at 0.
        final grown = config(
          viewStart: -15000,
          viewSpan: 20000,
          totalSamples: 5000,
          bakeHorizon: 4900,
        );
        final baked = stepCache(const CacheState(), grown);
        expect(baked.frame.bake, (
          from: 0,
          to: -1,
          start: 0,
          end: 4900,
          gap: true,
        ));
      },
    );
  });

  group('Tile cache simulation', () {
    group('graph cache simulation', () {
      test('randomized streams keep bakes inside the fold window and fold '
          'bounds, then quiesce', () {
        for (var seed = 0; seed < 16; seed++) {
          final sim = _Sim(seed);
          try {
            sim.run(220);
            // Tail: with everything static the sweep must finish and stay
            // finished -- any busy loop trips here.
            expect(
              sim.settle(),
              lessThan(60),
              reason: 'seed $seed never quiesced after static frames',
            );
          } catch (_) {
            debugPrint(
              'FAILING SEED $seed; op trace:\n${sim.trace.join('\n')}',
            );
            rethrow;
          }
        }
      });

      test('deterministic replay: same seed, same bake/gap trace', () {
        // Not a cache property: it is what makes the "FAILING SEED n" log a
        // replay, so a sim failure is reproducible from its printed trace.
        String traceOf(_Sim sim) {
          final out = StringBuffer();
          for (var f = 0; f < 150; f++) {
            sim._randomOp();
            sim.frame();
            for (final c in sim.calls) {
              out.write('${c.start}-${c.end}-${c.texW}-${c.gap};');
            }
            out.write('|');
          }
          return out.toString();
        }

        expect(traceOf(_Sim(7)), traceOf(_Sim(7)));
      });

      test('config churn converges to quiescence once static', () {
        final sim = _Sim(3)
          ..viewStart = 800
          ..viewSpan = 400;
        for (var f = 0; f < 40; f++) {
          sim.gh = 100 + f.toDouble(); // remap staleness every frame
          sim.frame();
        }
        // gh is now static: the sweep finishes the remaining stale tiles
        // (3 screenfuls of tiles at most here) and then does nothing.
        expect(sim.settle(), lessThan(10));
      });

      test('slow zoom drift converges to quiescence once static', () {
        final sim = _Sim(4)
          ..viewStart = 800
          ..viewSpan = 400;
        for (var f = 0; f < 50; f++) {
          // 0.5%/frame x-drift: tiles cross the 8% threshold staggered, one
          // bake per ~16 frames each -- converging work, not a loop.
          sim.viewSpan += 2;
          sim.frame();
        }
        expect(sim.settle(), lessThan(10));
      });
    });
  });
}
