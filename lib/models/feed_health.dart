/// Measured health of the ADC feed: whether bytes are actually arriving and
/// decodable, derived live by [deriveFeedHealth]. Nothing is stored or latched.
library;

enum FeedHealth {
  /// The stream just started; its first packet is still due (within the
  /// freshness window of the stream's start stamp).
  starting,

  /// Decodable packets are flowing and nothing malformed arrived recently.
  flowing,

  /// Decodable packets are flowing, but malformed packets arrived recently
  /// too.
  degraded,

  /// Packets flowed earlier in this stream, then went silent.
  stopped,

  /// No decodable packet ever, but malformed packets are arriving.
  blocked,

  /// No decodable packet ever, and nothing at all is arriving.
  silent;

  /// Nothing decodable is arriving; the status readout grays out and recording
  /// refuses to start.
  bool get noDataFlowing =>
      this == FeedHealth.stopped ||
      this == FeedHealth.blocked ||
      this == FeedHealth.silent;
}

/// Classify the feed from stream measurements (passed rather than the hub to
/// keep this pure). Null when [streaming] is false — and when [paused]: a
/// monitoring pause discards incoming samples on purpose, so the stalled
/// feed is expected silence, not a problem to report. [staleAfter] is the
/// freshness window: at 50 Hz, 2 s without a packet is never a scheduling
/// hiccup.
FeedHealth? deriveFeedHealth({
  required bool streaming,
  required int totalSamples,
  DateTime? lastDataAt,
  DateTime? lastMalformedPacketAt,
  DateTime? streamStartedAt,
  DateTime? now,
  Duration staleAfter = const Duration(seconds: 2),
  bool paused = false,
}) {
  if (!streaming || paused) return null;
  final t = now ?? DateTime.now();
  bool fresh(DateTime? at) => at != null && t.difference(at) < staleAfter;

  if (fresh(lastDataAt)) {
    return fresh(lastMalformedPacketAt)
        ? FeedHealth.degraded
        : FeedHealth.flowing;
  }
  if (totalSamples > 0) return FeedHealth.stopped;
  if (fresh(lastMalformedPacketAt)) return FeedHealth.blocked;
  return fresh(streamStartedAt) ? FeedHealth.starting : FeedHealth.silent;
}
