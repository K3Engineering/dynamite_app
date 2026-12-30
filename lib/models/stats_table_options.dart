/// Experimental presentations for the live/session channel statistics.
/// [storageName] values are persisted settings; do not reuse one for another
/// variant while trying these designs.
enum StatsTableLayout {
  channelsAsColumns('columns'),
  channelsAsRows('rows');

  new(this.storageName);
  final String storageName;

  static StatsTableLayout fromName(String? name) => values.firstWhere(
    (value) => value.storageName == name,
    orElse: () => channelsAsColumns,
  );
}

enum StatsSurfaceStyle {
  neutral('neutral'),
  outlined('outlined'),
  tinted('tinted'),
  tintedOutline('tintedOutline');

  new(this.storageName);
  final String storageName;

  static StatsSurfaceStyle fromName(String? name) => values.firstWhere(
    (value) => value.storageName == name,
    orElse: () => neutral,
  );
}
