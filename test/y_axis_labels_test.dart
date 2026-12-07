import 'package:flutter_test/flutter_test.dart';

import 'package:dynamite_app/models/display_unit.dart';
import 'package:dynamite_app/widgets/graph/axis_math.dart';

void main() {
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
          'kgf',
        ]);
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
        expect(
          range.ticks.last.label,
          bounds == (0.0, 0.1) ? 'gf' : 'kgf',
          reason: '$bounds',
        );
      }
    });

    test('a snapped lower bound at zero disables offset mode', () {
      final range = computeYAxisRange(95, 104, DisplayUnit.kgf, 4);

      expectValues(range.ticks.map((t) => t.value), [0, 100, 200]);
      expect(range.ticks.map((t) => t.label), ['0', '100', 'kgf']);
    });

    test('the activation threshold is inclusive at ten visible spans', () {
      final range = computeYAxisRange(100, 110, DisplayUnit.kgf, 300);
      expect(range.ticks.last.label, 'Δkgf');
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
        'Δgf',
      ]);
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
        'Δgf',
      ]);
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
        'Δgf/s',
      ]);
    });

    test('an exact one-kgf deviation selects kgf without cancellation', () {
      final range = computeYAxisRange(30.65, 32.35, DisplayUnit.kgf, 300);

      expect(range.ticks.first.label, '-0.8');
      expect(range.ticks.last.label, 'Δkgf');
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
        'Δgf',
      ]);
    });

    test('ties inside the band resolve toward the data midpoint', () {
      final range = computeYAxisRange(149.1, 150.1, DisplayUnit.kgf, 300);

      expect(range.ticks[3].value, closeTo(149.6, 1e-12));
      expect(range.ticks[3].label, '149.6 kgf');
      expect(range.ticks.last.label, 'Δgf');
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
      expect(before.ticks.map((t) => t.label), after.ticks.map((t) => t.label));
    });

    test('the offset reference is an interior tick, never the unit slot', () {
      final range = computeYAxisRange(149.9, 150.1, DisplayUnit.kgf, 20);

      expect(range.ticks.map((t) => t.label), ['-500', '150 kgf', 'Δgf']);
      expect(range.ticks[1].major, isTrue);
      expect(range.ticks[1].bold, isTrue);
    });
  });

  group('short Y panes', () {
    test('a two-tick axis keeps both absolute bounds', () {
      final range = computeYAxisRange(10, 20, DisplayUnit.kgf, 30);

      expectValues(range.ticks.map((t) => t.value), [0, 20]);
      expect(range.ticks.map((t) => t.label), ['0', '20 kgf']);
      expect(range.ticks.last.bold, isTrue);
    });

    test('a high-DC two-tick axis degrades to exact absolute bounds', () {
      final range = computeYAxisRange(149.501, 150, DisplayUnit.kgf, 79);

      expectValues(range.ticks.map((t) => t.value), [149.5, 150]);
      expect(range.ticks.map((t) => t.label), ['149.5', '150.0 kgf']);
    });

    test('a tiny pane cannot round a reference to an inaccurate label', () {
      final range = computeYAxisRange(149.525, 149.575, DisplayUnit.kgf, 20);

      expect(range.ticks.map((t) => t.label), ['149.5', '149.6 kgf']);
    });
  });
}

void expectValues(Iterable<double> actual, List<double> expected) {
  expect(actual, hasLength(expected.length));
  var index = 0;
  for (final value in actual) {
    expect(value, closeTo(expected[index], 1e-12));
    index++;
  }
}
