import 'package:flutter_test/flutter_test.dart';

import 'package:dynamite_app/utils/number_input.dart';

void main() {
  test(
    'finite numeric input accepts trimming and either decimal separator',
    () {
      expect(parseFiniteNumberInput(' 2.007 '), 2.007);
      expect(parseFiniteNumberInput('2,007'), 2.007);
      expect(parseFiniteNumberInput('-75'), -75);
    },
  );

  test('finite numeric input rejects ambiguous and non-finite forms', () {
    for (final input in ['', '1,2,3', '1,234.5', 'NaN', 'Infinity']) {
      expect(parseFiniteNumberInput(input), isNull, reason: input);
    }
  });
}
