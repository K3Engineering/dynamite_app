import 'package:flutter/foundation.dart';

import '../utils/edge_watcher.dart';
import 'data_hub.dart';

/// Owns the hub resets tied to connection transitions, so recording doesn't
/// have to: a freshly started stream clears the previous stream's live
/// state, and a dropped link forgets the dead device's board calibration.
/// Constructed once in main; listens through the same narrow stream-liveness
/// port shape [FeedHealthTracker] uses (a notify source plus a poll
/// closure), so it never depends on the link layer's concrete type.
class StreamResetCoordinator {
  new({
    required DataHub hub,

    /// Notifies when either watched liveness may have changed. main wires the
    /// link manager in.
    required Listenable changes,

    /// Polled on [changes] to detect stream-liveness edges for the hub reset.
    required bool Function() streamingNow,

    /// Polled on [changes] for the calibration-clearing edge. Separate from
    /// [streamingNow] because the connect-time calibration read lands while
    /// the link is still setting up: when a later setup step fails, isLinkUp
    /// is false but isStreaming was never true, so a calibration-clear watcher
    /// on streaming alone misses it and would keep showing a dead device's
    /// board. Defaults to [streamingNow] for test harnesses without setup.
    bool Function()? linkUpNow,
  }) : _watcher = EdgeWatcher<bool>(
         sources: [changes],
         now: streamingNow,
         // Seeded "not streaming": a coordinator built mid-stream resets the
         // hub on the first notification, like an explicit constructor clear.
         seed: false,
         effect: (streaming) {
           if (streaming) {
             // New device stream. Clear the previous stream's ring buffer,
             // peaks, tare and gaps so two connections never splice into one
             // trace; the decoder restarts continuity itself off the clear
             // (see AdcPacketDecoder's constructor). Runs on stream entry
             // (not on disconnect) so a recording being finalized after an
             // unexpected drop can still flush the data it already snapshotted.
             hub.clear();
           }
         },
       ),
       _linkWatcher = EdgeWatcher<bool>(
         sources: [changes],
         now: linkUpNow ?? streamingNow,
         seed: false,
         effect: (up) {
           // A dropped (or failed) link forgets the board calibration;
           // samples keep converting raw until the next connect's read.
           if (!up) hub.clearBoardCalibration();
         },
       );

  final EdgeWatcher<bool> _watcher;
  final EdgeWatcher<bool> _linkWatcher;

  void dispose() {
    _watcher.dispose();
    _linkWatcher.dispose();
  }
}
