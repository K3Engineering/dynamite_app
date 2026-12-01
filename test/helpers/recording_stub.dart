import 'package:flutter/foundation.dart';

import 'package:dynamite_app/services/app_events.dart';
import 'package:dynamite_app/services/data_hub.dart';
import 'package:dynamite_app/services/recording_controller.dart';

/// Provider-compatible recording state for widget tests that only toggle
/// recording-aware controls; no session storage or feed is involved.
class RecordingStub extends RecordingController {
  new([bool recording = false])
    : _recording = recording,
      super(
        dataHub: DataHub(),
        streamingChanges: ValueNotifier<bool>(false),
        streamingNow: () => false,
        deviceMetadataSnapshot: () => const {},
        deviceKvsSnapshot: () => null,
        onSessionBoundary: () {},
        events: AppEvents(),
      );

  bool _recording;

  @override
  bool get sessionInProgress => _recording;

  set sessionInProgress(bool value) {
    _recording = value;
    notifyListeners();
  }
}
