import 'package:flutter_test/flutter_test.dart';

import 'package:dynamite_app/models/display_unit.dart';
import 'package:dynamite_app/utils/nice_step.dart';
import 'package:dynamite_app/widgets/graph/axis_math.dart';

void main() {
  group('absolute Y labels', () {
    test(
      'a broad range keeps ordinary absolute values and one common unit',
      () {
        final range = computeYAxisRange(20, 80, DisplayUnit.kgf, 300);

        expect(range.reference, isNull);
        expect(formatYAxisUnitLabel(range), 'kgf');
        expect(formatYAxisUnitLabel(range, perSecond: true), 'kgf/s');
        expect(formatYAxisTickLabel(20, range), '20');
        expect(formatYAxisTickLabel(50, range), '50');
        expect(formatYAxisTickLabel(80, range), '80');
      },
    );

    test('zero-crossing and below-threshold ranges do not get a reference', () {
      for (final bounds in [(90.0, 100.0), (-100.0, 100.0), (0.0, 0.1)]) {
        final range = computeYAxisRange(
          bounds.$1,
          bounds.$2,
          DisplayUnit.kgf,
          300,
        );
        expect(range.reference, isNull, reason: '$bounds');
      }
    });

    test('the activation threshold is inclusive at ten visible spans', () {
      final range = computeYAxisRange(100, 110, DisplayUnit.kgf, 300);
      expect(range.reference, isNotNull);
    });
  });

  group('offset Y labels', () {
    test('150 kgf plus or minus 100 gf becomes deviations from 150 kgf', () {
      final range = computeYAxisRange(149.9, 150.1, DisplayUnit.kgf, 300);

      expect(range.tickDelta, closeTo(0.05, 1e-12));
      expect(range.reference!.value, closeTo(150, 1e-12));
      expect(range.rung.symbol, 'gf');
      expect(formatYAxisUnitLabel(range), 'Δgf');
      expect(formatYAxisTickLabel(-0.1, range), '-100');
      expect(formatYAxisTickLabel(-0.05, range), '-50');
      expect(formatYAxisTickLabel(0, range), '150 kgf');
      expect(formatYAxisTickLabel(0.05, range), '+50');
      expect(formatYAxisTickLabel(0.1, range), '+100');
    });

    test('negative absolute ranges use the same notation', () {
      final range = computeYAxisRange(-150.1, -149.9, DisplayUnit.kgf, 300);

      expect(range.reference!.value, closeTo(-150, 1e-12));
      expect(formatYAxisTickLabel(-0.05, range), '-50');
      expect(formatYAxisTickLabel(0, range), '-150 kgf');
      expect(formatYAxisTickLabel(0.05, range), '+50');
    });

    test('derivative headings, deviations, and references all retain /s', () {
      final range = computeYAxisRange(149.9, 150.1, DisplayUnit.kgf, 300);

      expect(formatYAxisUnitLabel(range, perSecond: true), 'Δgf/s');
      expect(formatYAxisTickLabel(0.05, range, perSecond: true), '+50');
      expect(formatYAxisTickLabel(0, range, perSecond: true), '150 kgf/s');
    });

    test('a nearby coarser round reference replaces the exact midpoint', () {
      final range = computeYAxisRange(149.52, 149.72, DisplayUnit.kgf, 300);

      // Midpoint is 149.62; the nearby 0.2-kgf grid gives 149.6.
      expect(range.reference!.value, closeTo(149.6, 1e-12));
      expect(formatYAxisTickLabel(0, range), '149.6 kgf');
    });

    test('a distant coarse value falls back to a tick-aligned midpoint', () {
      final range = computeYAxisRange(149.1, 150.1, DisplayUnit.kgf, 300);

      // Midpoint is 149.6. The coarse 1-kgf candidate 150 is outside the
      // central two-thirds, so the reference stays at 149.6.
      expect(range.reference!.value, closeTo(149.6, 1e-12));
      expect(formatYAxisTickLabel(0, range), '149.6 kgf');
    });

    test('the shifted tick grid contains its reference at zero', () {
      final range = computeYAxisRange(149.9, 150.1, DisplayUnit.kgf, 300);
      final origin = range.reference!.value;
      final ticks = axisTicks(
        range.yMin - origin,
        range.yMax - origin,
        step: range.tickDelta,
        stepCeil: niceStepCeil,
        enumSlack: 0,
        posOf: identity,
      ).toList();

      expect(ticks.map((t) => t.value), [-0.1, -0.05, 0.0, 0.05, 0.1]);
      expect(ticks.singleWhere((t) => t.value == 0).major, isTrue);
    });
  });
}

double identity(double value) => value;
