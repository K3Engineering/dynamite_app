import '../models/channel_calibration.dart';
import '../models/derived_channel.dart';
import '../models/hub_event.dart';
import '../models/sample_slice.dart';

/// The event, snapshot and sample reads used by `RecordingController`.
abstract interface class RecordingDataSource {
  bool get taring;

  int get totalSamples;

  DateTime? get lastDataAt;

  DateTime? get lastMalformedPacketAt;

  DateTime? get streamStartedAt;

  int get sampleRateHz;

  List<double?> get tare;

  ChannelCalibration calibrationFor(int channel);

  MathProfile get mathProfile;

  SampleSlice snapshotRange(int startIdx, int count);

  int get sourceRingCapacity;

  void addEventListener(void Function(HubEvent event) listener);

  void removeEventListener(void Function(HubEvent event) listener);
}
