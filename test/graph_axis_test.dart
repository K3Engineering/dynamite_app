import 'dart:math' as math;

import 'package:flutter_test/flutter_test.dart';

import 'package:dynamite_app/models/display_unit.dart';
import 'package:dynamite_app/utils/nice_step.dart';
import 'package:dynamite_app/widgets/graph_components.dart';

void expectValues(Iterable<double> actual, List<double> expected) {
  expect(actual, hasLength(expected.length));
  var index = 0;
  for (final value in actual) {
    expect(value, closeTo(expected[index], 1e-12));
    index++;
  }
}

/// Golden table for the X-axis clock-step ladder (timeStepCeil /
/// majorPeriod / axisTicks), plus regressions for commit d035564's two
/// graph fixes: the label-cache pass-eviction semantics and the edge-tick
/// inclusion epsilon.
///
/// Seams used (both rename/extract-only; see graph_components.dart):
///  * [timeStepCeil] / [majorPeriod] / [formatAxisTick]: private helpers made
///    public with @visibleForTesting;
///  * [axisTicks]: the pure tick grid the painters' labels and majors come
///    from, extracted from _enumAxisLines so it needs no paragraph cache;
///  * [AxisLabelCache]: the renamed _LabelCache.
/// Grid positions are irrelevant to these tests: the tick grid is checked in
/// VALUE space, so the pixel mapping is the identity.
double identity(double value) => value;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('Y-axis range & offset notation', () {
    group('absolute Y labels', () {
      test(
        'a broad range keeps ordinary absolute values and one common unit',
        () {
          final range = computeYAxisRange(20, 80, DisplayUnit.kgf, 300);

          expectValues(range.ticks.map((t) => t.value), [
            20,
            30,
            40,
            50,
            60,
            70,
            80,
          ]);
          expect(range.ticks.map((t) => t.label), [
            '20',
            '30',
            '40',
            '50',
            '60',
            '70',
            '80',
          ]);
          expect(range.unitLabel, 'kgf');
          expect(range.isOffset, isFalse);
          expectValues(range.minorValues, [25, 35, 45, 55, 65, 75]);
        },
      );

      test('zero-crossing and below-threshold ranges stay absolute', () {
        for (final bounds in [(90.0, 100.0), (-100.0, 100.0), (0.0, 0.1)]) {
          final range = computeYAxisRange(
            bounds.$1,
            bounds.$2,
            DisplayUnit.kgf,
            300,
          );
          expect(range.unitLabel, bounds == (0.0, 0.1) ? 'gf' : 'kgf');
          expect(range.ticks.last.label, isNot(range.unitLabel));
        }
      });

      test('a snapped lower bound at zero disables offset mode', () {
        final range = computeYAxisRange(95, 104, DisplayUnit.kgf, 4);

        expectValues(range.ticks.map((t) => t.value), [0, 100, 200]);
        expect(range.ticks.map((t) => t.label), ['0', '100', '200']);
        expect(range.unitLabel, 'kgf');
      });

      test('the activation threshold is inclusive at ten visible spans', () {
        final range = computeYAxisRange(100, 110, DisplayUnit.kgf, 300);
        expect(range.ticks.last.label, '+6');
        expect(range.unitLabel, 'kgf');
      });
    });

    group('offset Y labels', () {
      test('150 kgf plus or minus 100 gf becomes deviations from 150 kgf', () {
        final range = computeYAxisRange(149.9, 150.1, DisplayUnit.kgf, 300);

        expectValues(range.ticks.map((t) => t.value), [
          149.9,
          149.95,
          150,
          150.05,
          150.1,
        ]);
        expect(range.ticks.map((t) => t.label), [
          '-100',
          '-50',
          '150 kgf',
          '+50',
          '+100',
        ]);
        expect(range.unitLabel, 'gf');
        expect(range.isOffset, isTrue);
        expect(range.ticks[2].bold, isTrue);
        expect(range.ticks[2].major, isTrue);
        expectValues(range.minorValues, [149.925, 149.975, 150.025, 150.075]);
      });

      test('negative absolute ranges use the same notation', () {
        final range = computeYAxisRange(-150.1, -149.9, DisplayUnit.kgf, 300);

        expect(range.ticks.map((t) => t.label), [
          '-100',
          '-50',
          '-150 kgf',
          '+50',
          '+100',
        ]);
        expect(range.unitLabel, 'gf');
      });

      test('derivative headings, deviations, and references all retain /s', () {
        final range = computeYAxisRange(
          149.9,
          150.1,
          DisplayUnit.kgf,
          300,
          perSecond: true,
        );

        expect(range.ticks.map((t) => t.label), [
          '-100',
          '-50',
          '150 kgf/s',
          '+50',
          '+100',
        ]);
        expect(range.unitLabel, 'gf/s');
      });

      test('an exact one-kgf deviation selects kgf without cancellation', () {
        final range = computeYAxisRange(30.65, 32.35, DisplayUnit.kgf, 300);

        expect(range.ticks.first.label, '-0.8');
        expect(range.ticks.last.label, '+1.0');
        expect(range.unitLabel, 'kgf');
      });

      test('the central-band preference picks a low-digit reference', () {
        final range = computeYAxisRange(149.52, 149.72, DisplayUnit.kgf, 300);

        expectValues(range.ticks.map((t) => t.value), [
          149.5,
          149.55,
          149.6,
          149.65,
          149.7,
          149.75,
        ]);
        expect(range.ticks[2].label, '149.6 kgf');
        expect(range.ticks.map((t) => t.major), [
          false,
          false,
          true,
          false,
          false,
          false,
        ]);
        expect(range.ticks.map((t) => t.label), [
          '-100',
          '-50',
          '149.6 kgf',
          '+50',
          '+100',
          '+150',
        ]);
      });

      test('ties inside the band resolve toward the data midpoint', () {
        final range = computeYAxisRange(149.1, 150.1, DisplayUnit.kgf, 300);

        expect(range.ticks[3].value, closeTo(149.6, 1e-12));
        expect(range.ticks[3].label, '149.6 kgf');
        expect(range.ticks.last.label, '+600');
        expect(range.unitLabel, 'gf');
      });

      test('major lines align with round deviations on both sides', () {
        final range = computeYAxisRange(149.3, 150.7, DisplayUnit.kgf, 1500);

        expectValues(
          [
            for (final tick in range.ticks)
              if (tick.major) tick.value,
          ],
          [149.5, 150, 150.5],
        );
      });

      test('major lines count outward from the reference tick', () {
        final range = computeYAxisRange(149.47, 149.61, DisplayUnit.kgf, 100);

        expect(range.ticks[2].label, '149.55 kgf');
        expect(range.ticks.map((t) => t.major), [
          false,
          false,
          true,
          false,
          false,
        ]);
      });

      test('raw jitter within one snapped range leaves labels unchanged', () {
        final before = computeYAxisRange(149.57, 149.681, DisplayUnit.kgf, 300);
        final after = computeYAxisRange(149.579, 149.69, DisplayUnit.kgf, 300);

        expect(before.yMin, after.yMin);
        expect(before.yMax, after.yMax);
        expect(
          before.ticks.map((t) => t.label),
          after.ticks.map((t) => t.label),
        );
      });

      test('the offset reference is an interior tick', () {
        final range = computeYAxisRange(149.9, 150.1, DisplayUnit.kgf, 20);

        expect(range.ticks.map((t) => t.label), ['-500', '150 kgf', '+500']);
        expect(range.ticks[1].major, isTrue);
        expect(range.ticks[1].bold, isTrue);
      });
    });

    group('short Y panes', () {
      test('a two-tick axis keeps both absolute bounds', () {
        final range = computeYAxisRange(10, 20, DisplayUnit.kgf, 30);

        expectValues(range.ticks.map((t) => t.value), [0, 20]);
        expect(range.ticks.map((t) => t.label), ['0', '20']);
        expect(range.unitLabel, 'kgf');
        expect(range.ticks.last.bold, isTrue);
      });

      test('a high-DC two-tick axis degrades to exact absolute bounds', () {
        final range = computeYAxisRange(149.501, 150, DisplayUnit.kgf, 79);

        expectValues(range.ticks.map((t) => t.value), [149.5, 150]);
        expect(range.ticks.map((t) => t.label), ['149.5', '150.0']);
        expect(range.unitLabel, 'kgf');
      });

      test('a tiny pane cannot round a reference to an inaccurate label', () {
        final range = computeYAxisRange(149.525, 149.575, DisplayUnit.kgf, 20);

        expect(range.ticks.map((t) => t.label), ['149.5', '149.6']);
      });
    });
  });

  group('X-axis ticks & label cache', () {
    group('axis tick golden table', () {
      // Mirrored from graph_components.dart: the 48 px minimum X tick spacing
      // (_kMinXTickPx, private) and the clock rungs (_kClockRungs, private).
      // Mirroring the CONSTANT (rename-only seam for the functions) keeps the
      // test honest: a changed constant changes step choices, and that SHOULD
      // be caught here rather than papered over by reading the private value.
      const kMinXTickPx = 48.0;
      const clockRungs = <int>[1, 2, 5, 10, 20, 30, 60];

      const sampleRates = <double>[50, 400];
      const spansSec = <double>[0.02, 0.5, 1, 2, 7.3, 30, 90, 480, 3600];
      const extentsPx = <double>[300, 800, 1400];

      /// Membership in the ladder timeStepCeil draws from: 1/2/5 decades below
      /// one second (the niceStepCeil ladder), then clock rungs of seconds,
      /// minutes, hours, ...
      bool onLadder(double step) {
        if (step < 1) {
          final exp = (math.log(step * (1 + 1e-12)) / math.ln10).floor();
          final r = step / math.pow(10, exp).toDouble();
          return [1.0, 2.0, 5.0].any((m) => (r - m).abs() < 1e-9);
        }
        for (double scale = 1; scale <= step * (1 + 1e-9); scale *= 60) {
          for (final c in clockRungs) {
            if ((step / scale - c).abs() < 1e-9) return true;
          }
        }
        return false;
      }

      /// Every ladder rung in [1e-4, 1e8] s (spans here never exceed 3600 s).
      Iterable<double> ladderRungs() sync* {
        for (int e = -4; e <= 0; e++) {
          final base = math.pow(10, e).toDouble();
          for (final m in [1.0, 2.0, 5.0]) {
            yield m * base;
          }
        }
        for (double scale = 1; scale <= 1e5; scale *= 60) {
          for (final c in clockRungs) {
            yield c * scale;
          }
        }
      }

      test('the smallest ladder rung covering the minimum spacing is used', () {
        for (final rate in sampleRates) {
          for (final span in spansSec) {
            for (final extent in extentsPx) {
              if (span * rate < 1) continue; // degenerate window
              final reason = 'span=${span}s extent=${extent}px rate=$rate';
              final target = span * kMinXTickPx / extent;
              final step = timeStepCeil(target);
              expect(step, greaterThanOrEqualTo(target), reason: reason);
              expect(onLadder(step), isTrue, reason: '$reason step=$step');
              // No smaller rung covers the target either: the choice is the
              // LADDER MINIMUM, not just any rung above it.
              for (final r in ladderRungs()) {
                if (r >= target * (1 - 1e-9)) {
                  expect(
                    r,
                    greaterThanOrEqualTo(step * (1 - 1e-9)),
                    reason:
                        '$reason: rung $r covers the target '
                        '(>= $target) but is smaller than step $step',
                  );
                }
              }
            }
          }
        }
      });

      test(
        'majors land exactly at k % majorPeriod == 0 on the absolute grid',
        () {
          for (final span in spansSec) {
            for (final extent in extentsPx) {
              final reason = 'span=${span}s extent=${extent}px';
              final step = timeStepCeil(span * kMinXTickPx / extent);
              final period = majorPeriod(step, timeStepCeil);
              // Doc contract: 5..10 steps per major, an exact ladder multiple.
              expect(period, inInclusiveRange(5, 10), reason: reason);
              final superStep = timeStepCeil(5 * step);
              expect(
                (period * step - superStep).abs(),
                lessThan(step * 1e-6),
                reason: '$reason: period * step must equal stepCeil(5 * step)',
              );

              final ticks = axisTicks(
                0,
                span,
                step: step,
                stepCeil: timeStepCeil,
                enumSlack: 0,
                posOf: identity,
              );
              expect(ticks, isNotEmpty, reason: reason);
              for (final t in ticks) {
                final k = (t.value / step).round();
                expect(k * step, closeTo(t.value, step * 1e-9), reason: reason);
                expect(t.major, k % period == 0, reason: '$reason k=$k');
              }
            }
          }
        },
      );

      test('consecutive tick labels never repeat for spans >= 1 s', () {
        // Mirror of _timeDecimals (private): enough fractional digits to
        // resolve the step, capped at 3 (ms).
        int decimals(double step) =>
            step >= 1 ? 0 : (-(math.log(step) / math.ln10).floor()).clamp(1, 3);
        for (final span in spansSec.where((s) => s >= 1)) {
          for (final extent in extentsPx) {
            final reason = 'span=${span}s extent=${extent}px';
            final step = timeStepCeil(span * kMinXTickPx / extent);
            final dec = decimals(step);
            final ticks = axisTicks(
              0,
              span,
              step: step,
              stepCeil: timeStepCeil,
              enumSlack: 0,
              posOf: identity,
            );
            final labels = [
              for (final t in ticks) formatAxisTick(t.value, dec),
            ];
            for (int i = 1; i < labels.length; i++) {
              expect(
                labels[i],
                isNot(labels[i - 1]),
                reason:
                    '$reason: labels ${labels[i - 1]} / ${labels[i]} '
                    '(step $step, $dec decimals)',
              );
            }
          }
        }
      });
    });

    group('edge-tick inclusion (d035564 epsilon)', () {
      test('a yMin snapped exactly onto a tick boundary keeps that tick', () {
        // The pre-fix drop, reached for real through _computeYRange-style
        // snapping (dataMin 0.7, plotHeight 100): tickDelta is 0.1 and
        // yMin = (0.7 / 0.1).floor() * 0.1 == 6 * 0.1, but
        // (yMin / step) == 6.000000000000001 in doubles, so .ceil() on it
        // starts the grid one tick high and drops the boundary tick. The
        // -1e-9 nudge keeps it.
        final ticks = axisTicks(
          6 * 0.1,
          9 * 0.1,
          step: 0.1,
          stepCeil: niceStepCeil,
          enumSlack: 0,
          posOf: identity,
        );
        expect(ticks, isNotEmpty);
        expect(ticks.first.value, closeTo(6 * 0.1, 1e-12));
      });

      test('inclusion holds at both boundaries for fractional steps', () {
        // Same fp shape at a 0.2 step: yMin = 6 * 0.1 is not on the 0.2 grid
        // in doubles ((6*0.1)/0.2 == 3.0000000000000004), yMax = 6 * 0.2 is.
        final ticks = axisTicks(
          6 * 0.1,
          6 * 0.2,
          step: 0.2,
          stepCeil: niceStepCeil,
          enumSlack: 0,
          posOf: identity,
        );
        expect(ticks.first.value, closeTo(6 * 0.1, 1e-12));
        expect(ticks.last.value, closeTo(6 * 0.2, 1e-12));
      });
    });

    group('AxisLabelCache pass eviction (d035564)', () {
      test(
        'overflow evicts only entries untouched in the current pass, and the '
        'disposal waits for the next pass',
        () {
          final cache = AxisLabelCache();
          addTearDown(cache.dispose);
          const limit = 512; // the cache's internal _limit

          cache.beginPass();
          final early = cache.prepare('tick-0');
          Object? lastOfPass;
          for (int i = 1; i < limit + 88; i++) {
            final p = cache.prepare('tick-$i');
            lastOfPass = p;
            // Past the overflow point, metrics of THIS pass's paragraphs must
            // stay readable (pre-fix a whole-cache clear disposed paragraphs
            // the tick enumeration was still using -> "native peer has been
            // collected").
            expect(p.longestLine, greaterThan(0));
            expect(early.longestLine, greaterThan(0));
          }
          // Everything prepared in this pass is off-limits for eviction:
          // re-preparing returns the identical paragraph objects, and the whole
          // pass outgrew the limit without dropping any of them.
          expect(identical(cache.prepare('tick-0'), early), isTrue);
          expect(
            identical(cache.prepare('tick-${limit + 87}'), lastOfPass),
            isTrue,
          );
          expect(early.debugDisposed, isFalse);

          // Next pass: nothing of the old labels is touched, so the first new
          // prepare trips the limit and evicts the entire stale set. The
          // evicted paragraphs stay readable until the pass after that.
          cache.beginPass();
          cache.prepare('fresh-0');
          expect(early.debugDisposed, isFalse);
          // The stale entries really are gone: re-preparing an old key
          // produces a NEW paragraph instead of the kept instance.
          final rePrepped = cache.prepare('tick-0');
          expect(identical(rePrepped, early), isFalse);

          // The next pass is where the evicted batch is disposed.
          cache.beginPass();
          expect(early.debugDisposed, isTrue);
          expect(rePrepped.debugDisposed, isFalse);
          expect(cache.prepare('tick-0').longestLine, greaterThan(0));
        },
      );

      test('two interleaved painters never evict each other\'s live pass', () {
        // The bug the per-painter split fixes: with ONE shared cache, painter A
        // prepares its labels, then B's pass begins (clearing `_touched`) and
        // overflows, evicting A's paragraphs while A is still measuring them.
        // Two caches make the passes independent by construction; this pins
        // that, plus the disposal timing within each cache.
        final force = AxisLabelCache();
        final deriv = AxisLabelCache();
        addTearDown(force.dispose);
        addTearDown(deriv.dispose);
        const limit = 512;

        force.beginPass();
        final forceEarly = force.prepare('force-0');
        deriv.beginPass();
        for (int i = 0; i < limit + 10; i++) {
          deriv.prepare('deriv-$i');
        }

        // A's paragraph is untouched by B's overflow: B has its own key space.
        expect(forceEarly.debugDisposed, isFalse);
        expect(forceEarly.longestLine, greaterThan(0));
        expect(identical(force.prepare('force-0'), forceEarly), isTrue);

        // A second pass on B (nothing touched) evicts B's stale set only, and
        // disposal of that batch also waits for B's following pass.
        deriv.beginPass();
        deriv.prepare('deriv-fresh');
        expect(forceEarly.debugDisposed, isFalse);
        deriv.beginPass();
        expect(forceEarly.longestLine, greaterThan(0));
      });
    });
  });

  group('niceStep', () {
    test('ceil selects the smallest 1/2/5 rung at or above the target', () {
      for (final (target, expected) in [
        (0.9, 1.0),
        (1.0, 1.0),
        (1.1, 2.0),
        (2.0, 2.0),
        (3.0, 5.0),
        (6.0, 10.0),
        (0.012, 0.02),
        (0.0011, 0.002),
        (0.003, 0.005),
      ]) {
        expect(niceStepCeil(target), closeTo(expected, expected * 1e-12));
      }
    });

    test('ceil rejects targets with no meaningful rung', () {
      for (final target in [0.0, -5.0, double.nan, double.infinity]) {
        expect(() => niceStepCeil(target), throwsArgumentError);
      }
    });

    test('decimals print each rung without trailing zeros', () {
      for (final (step, decimals) in [
        (100.0, 0),
        (10.0, 0),
        (5.0, 0),
        (2.0, 0),
        (1.0, 0),
        (0.5, 1),
        (0.2, 1),
        (0.05, 2),
        (0.02, 2),
        (0.005, 3),
        (0.002, 3),
      ]) {
        expect(niceStepDecimals(step), decimals, reason: '$step');
        final text = step.toStringAsFixed(niceStepDecimals(step));
        if (text.contains('.')) expect(text.endsWith('0'), isFalse);
        expect(double.parse(text), closeTo(step, step * 1e-9));
      }
    });
  });

  group('DisplayUnit availability and axis scaling', () {
    test('missing board constants fall back to raw; nominal boards do not', () {
      for (final unit in DisplayUnit.values) {
        expect(
          unit.effective(boardHasNominals: false),
          DisplayUnit.raw,
          reason: unit.symbol,
        );
        // Load-cell specs constrain conversion on individual channels, never
        // which units can be selected or saved in settings.
        expect(unit.effective(boardHasNominals: true), unit);
        expect(unit.isAvailable(boardHasNominals: true), isTrue);
      }
      expect(DisplayUnit.pickerValues, [
        DisplayUnit.n,
        DisplayUnit.kgf,
        DisplayUnit.lbf,
        DisplayUnit.mVv,
        DisplayUnit.mV,
        DisplayUnit.raw,
      ]);
    });

    test('axisRung picks the coarsest scale with magnitude at least one', () {
      String symbol(DisplayUnit unit, double magnitude) =>
          unit.axisRung(magnitude).symbol;

      for (final (unit, magnitude, expected) in [
        (DisplayUnit.mV, 2.0, 'mV'),
        (DisplayUnit.mV, 0.4, 'µV'),
        (DisplayUnit.mV, 4e-4, 'nV'),
        (DisplayUnit.mVv, 0.02, 'µV/V'),
        (DisplayUnit.mVv, 2e-5, 'nV/V'),
        (DisplayUnit.kgf, 2500.0, 'tf'),
        (DisplayUnit.kgf, 999.0, 'kgf'),
        (DisplayUnit.kgf, 0.5, 'gf'),
        (DisplayUnit.n, 15000.0, 'kN'),
        (DisplayUnit.n, 5.0, 'N'),
        (DisplayUnit.n, 0.05, 'mN'),
        (DisplayUnit.kN, 0.002, 'N'),
        (DisplayUnit.kN, 5e-4, 'mN'),
        (DisplayUnit.mV, 0.0, 'nV'),
        (DisplayUnit.kN, 4e-7, 'mN'),
        (DisplayUnit.lbf, 0.031, 'lbf'),
        (DisplayUnit.raw, 8388608.0, 'Raw'),
      ]) {
        expect(symbol(unit, magnitude), expected, reason: '$unit $magnitude');
      }

      expect(symbol(DisplayUnit.mV, 1), 'mV');
      expect(symbol(DisplayUnit.mV, 1e-3), 'µV');
      expect(symbol(DisplayUnit.kgf, 1000), 'tf');
      expect(symbol(DisplayUnit.kgf, 1e-3), 'gf');
    });

    test('axisDecimalsFor resolves the 1/2/5 ladder exactly', () {
      for (final (step, decimals) in [
        (1000.0, 0),
        (5.0, 0),
        (2.0, 0),
        (0.5, 1),
        (0.2, 1),
        (0.05, 2),
        (0.02, 2),
        (0.001, 3),
        (5e-4, 4),
        (1e-7, 7),
        (1e-4 / 1e-6, 0),
        (1e-6 / 1e-3, 3),
      ]) {
        expect(DisplayUnit.axisDecimalsFor(step), decimals, reason: '$step');
      }
      for (final step in [0.0, -1.0, double.nan, double.infinity, 1e-30]) {
        expect(() => DisplayUnit.axisDecimalsFor(step), throwsArgumentError);
      }
    });
  });

  group('formatWindowSpan rounding boundaries', () {
    test('rolls into the next unit only after rounding reaches it', () {
      expect(formatWindowSpan(0.9997), '1 s');
      expect(formatWindowSpan(0.9994), '999 ms');
      expect(formatWindowSpan(59.97), '1:00');
      expect(formatWindowSpan(59.9), '59.9 s');
    });

    test('fractional seconds and hours keep enough context', () {
      expect(formatWindowSpan(12.471), '12.5 s');
      expect(formatWindowSpan(125.7), '2:06');
      expect(formatWindowSpan(36067), '10:01:07');
    });
  });
}
