import 'package:flutter/foundation.dart';

import '../models/hub_event.dart';

/// The live-stream values used to classify feed health.
typedef FeedHealthSnapshot = ({
  bool paused,
  int totalSamples,
  DateTime? lastDataAt,
  DateTime? lastMalformedPacketAt,
  DateTime? streamStartedAt,
});

/// The notifications and reads used by `FeedHealthTracker`.
abstract interface class FeedHealthDataSource {
  Listenable get pauseChanges;

  void addEventListener(void Function(HubEvent event) listener);

  void removeEventListener(void Function(HubEvent event) listener);

  FeedHealthSnapshot snapshot();
}
