import '../models/hub_event.dart';
import '../models/sample_slice.dart';
import 'data_hub.dart';
import '../models/device_profile.dart';
import 'recording_data_source.dart';

/// Adapts the live hub to the reads needed by `RecordingController`.
class DataHubRecordingSource implements RecordingDataSource {
  const new(this._hub);

  final DataHub _hub;

  @override
  void addEventListener(void Function(HubEvent event) listener) =>
      _hub.addEventListener(listener);

  @override
  void removeEventListener(void Function(HubEvent event) listener) =>
      _hub.removeEventListener(listener);

  @override
  RecordingDataSnapshot startSnapshot() => (
    taring: _hub.taring,
    totalSamples: _hub.totalSamples,
    lastDataAt: _hub.lastDataAt,
    lastMalformedPacketAt: _hub.lastMalformedPacketAt,
    streamStartedAt: _hub.streamStartedAt,
    sampleRateHz: _hub.sampleRateHz,
    tares: _hub.tare,
    calibration: [
      for (int ch = 0; ch < kAdcChannelCount; ch++) _hub.calibrationFor(ch),
    ],
  );

  @override
  SampleSlice snapshotRange(int startIdx, int count) =>
      _hub.snapshotRange(startIdx, count);

  @override
  int get sourceRingCapacity => DataHub.maxDataSz;
}
