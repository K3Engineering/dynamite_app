import '../models/channel_calibration.dart';
import '../models/hub_event.dart';
import '../models/sample_slice.dart';

/// The live-stream values frozen into a session when recording starts.
typedef RecordingDataSnapshot = ({
  bool taring,
  int totalSamples,
  DateTime? lastDataAt,
  DateTime? lastMalformedPacketAt,
  DateTime? streamStartedAt,
  int sampleRateHz,
  List<double?> tares,
  List<ChannelCalibration> calibration,
});

/// The event, snapshot and sample reads used by `RecordingController`.
abstract interface class RecordingDataSource {
  void addEventListener(void Function(HubEvent event) listener);

  void removeEventListener(void Function(HubEvent event) listener);

  RecordingDataSnapshot startSnapshot();

  SampleSlice snapshotRange(int startIdx, int count);

  int get sourceRingCapacity;
}
