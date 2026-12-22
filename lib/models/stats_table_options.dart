/// Experimental presentations for the live/session channel statistics.
/// [storageName] values are persisted settings; do not reuse one for another
/// variant while trying these designs.
enum StatsTableLayout {
  channelsAsColumns('columns'),
  twoDeckHeader('twoDeck'),
  channelsAsRows('rows');

  new(this.storageName);
  final String storageName;

  static StatsTableLayout fromName(String? name) => values.firstWhere(
    (value) => value.storageName == name,
    orElse: () => channelsAsColumns,
  );
}

enum ChannelHeaderStyle {
  eyeIcons('eyes'),
  pills('pills');

  new(this.storageName);
  final String storageName;

  static ChannelHeaderStyle fromName(String? name) => values.firstWhere(
    (value) => value.storageName == name,
    orElse: () => eyeIcons,
  );
}

enum ClipIndicatorStyle {
  headerIcon('header'),
  liveCell('liveCell');

  new(this.storageName);
  final String storageName;

  static ClipIndicatorStyle fromName(String? name) => values.firstWhere(
    (value) => value.storageName == name,
    orElse: () => headerIcon,
  );
}
