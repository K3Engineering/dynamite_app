/// Parse a typed-in finite number, tolerating one comma decimal separator
/// when there is no dot. Some locales' decimal keys insert a comma. This reads
/// "2,007" as 2.007, at the cost of reading thousands-grouped "1,000" as 1.0;
/// several commas, or both separators, fail rather than misparse.
double? parseFiniteNumberInput(String input) {
  final text = input.trim();
  final normalized =
      !text.contains('.') && text.indexOf(',') == text.lastIndexOf(',')
      ? text.replaceFirst(',', '.')
      : text;
  final value = double.tryParse(normalized);
  return value != null && value.isFinite ? value : null;
}
