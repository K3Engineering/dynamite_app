import 'package:flutter/foundation.dart';

import '../models/hub_event.dart';
import 'data_hub.dart';
import 'feed_health_source.dart';

/// Adapts the live hub to the reads needed by `FeedHealthTracker`.
class DataHubFeedHealthSource implements FeedHealthDataSource {
  const new(this._hub);

  final DataHub _hub;

  @override
  Listenable get pauseChanges => _hub;

  @override
  void addEventListener(void Function(HubEvent event) listener) =>
      _hub.addEventListener(listener);

  @override
  void removeEventListener(void Function(HubEvent event) listener) =>
      _hub.removeEventListener(listener);

  @override
  FeedHealthSnapshot snapshot() => (
    paused: _hub.paused,
    totalSamples: _hub.totalSamples,
    lastDataAt: _hub.lastDataAt,
    lastMalformedPacketAt: _hub.lastMalformedPacketAt,
    streamStartedAt: _hub.streamStartedAt,
  );
}
