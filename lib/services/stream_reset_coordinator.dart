import 'package:flutter/foundation.dart';

import '../utils/edge_watcher.dart';
import 'data_hub.dart';

/// Owns the per-link resets: a new stream clears the previous stream's live
/// hub state, and a dropped link discards the rig document and unsaved edits.
/// Constructed once in main; observes the link through the same narrow
/// notify-plus-poll port shape [FeedHealthTracker] uses.
class StreamResetCoordinator {
  new({
    required DataHub hub,

    /// Notifies when stream liveness or link liveness may have changed. main
    /// wires the link manager in.
    required Listenable linkChanges,

    /// Polled on [linkChanges] to detect stream-entry edges.
    /// Must imply [linkUpNow].
    required bool Function() streamingNow,

    /// Polled on [linkChanges] to detect link-loss edges. Unlike
    /// [streamingNow], this also covers connected setup states.
    required bool Function() linkUpNow,

    /// Discards link-owned rig state after a failed setup or dropped link.
    required void Function() onLinkDropped,
  }) : _watcher = EdgeWatcher<({bool isStreaming, bool isLinkUp})>(
         sources: [linkChanges],
         now: () {
           final state = (isStreaming: streamingNow(), isLinkUp: linkUpNow());
           assert(
             !state.isStreaming || state.isLinkUp,
             'A streaming link must be link-up',
           );
           return state;
         },
         // Seeding both down preserves construction-time behavior: no immediate
         // effect, while a coordinator built mid-stream clears on its first poll.
         seed: (isStreaming: false, isLinkUp: false),
         effect: (state) {
           // Only changes reach this effect: streaming means stream entry, and
           // not-link-up means link loss. (false, true) needs no reset.
           if (state.isStreaming) {
             // Clear the previous stream's ring buffer, peaks, tare and gaps so
             // two connections never splice into one trace; the decoder restarts
             // continuity itself off the clear. This does not run on disconnect,
             // so a recording can still flush its pre-drop snapshot.
             hub.clear();
           }
           if (!state.isLinkUp) {
             onLinkDropped();
           }
         },
       );

  final EdgeWatcher<({bool isStreaming, bool isLinkUp})> _watcher;

  void dispose() => _watcher.dispose();
}
