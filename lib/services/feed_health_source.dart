import 'package:flutter/foundation.dart';

import '../models/hub_event.dart';

/// The notifications and live-stream reads used by `FeedHealthTracker`.
/// [Listenable] fires on pause edges.
abstract interface class FeedHealthDataSource implements Listenable {
  bool get paused;

  int get totalSamples;

  DateTime? get lastDataAt;

  DateTime? get lastMalformedPacketAt;

  DateTime? get streamStartedAt;

  void addEventListener(void Function(HubEvent event) listener);

  void removeEventListener(void Function(HubEvent event) listener);
}
