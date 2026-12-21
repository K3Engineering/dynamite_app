import 'dart:typed_data';

/// Raw-count tare offsets and the optional window collecting their replacement.
class TareController {
  new({required int channelCount})
    : offsets = List<double?>.filled(channelCount, null);

  /// One offset per channel; null means raw readings are not offset.
  final List<double?> offsets;

  /// Cache invalidation for consumers rendering tare-adjusted values.
  int get version => _version;
  int _version = 0;

  _TareWindow? _window;

  bool get inProgress => _window != null;

  void clear() {
    _window = null;
    offsets.fillRange(0, offsets.length, null);
    _version++;
  }

  /// Replace any in-flight request with a one-second window at [sampleRateHz].
  void request({
    required int sampleRateHz,
    required DateTime requestedAt,
    int? channel,
  }) {
    _checkChannel(channel);
    assert(sampleRateHz > 0);
    _window = _TareWindow(
      channelCount: offsets.length,
      length: sampleRateHz,
      channel: channel,
      deadline: requestedAt.add(_timeout),
    );
  }

  void reset({int? channel}) {
    _checkChannel(channel);
    _window = null;
    for (int ch = 0; ch < offsets.length; ch++) {
      if (channel == null || channel == ch) offsets[ch] = null;
    }
    _version++;
  }

  void setOffset(int channel, double rawValue) {
    _checkChannel(channel);
    assert(rawValue.isFinite);
    _window = null;
    offsets[channel] = rawValue;
    _version++;
  }

  /// Accumulate one real sample frame. Returns whether offsets were committed.
  bool addSampleFrame(Int32List values) {
    final window = _window;
    if (window == null || !window.addSampleFrame(values)) return false;

    _window = null;
    for (int ch = 0; ch < offsets.length; ch++) {
      if (window.channel == null || window.channel == ch) {
        offsets[ch] = window.sums[ch] / window.length;
      }
    }
    _version++;
    return true;
  }

  /// Abandon a window that stopped filling; the previous offsets stay active.
  void expire(DateTime now) {
    if (_window != null && now.isAfter(_window!.deadline)) _window = null;
  }

  void _checkChannel(int? channel) {
    assert(
      channel == null || (channel >= 0 && channel < offsets.length),
      'channel $channel out of range [0, ${offsets.length})',
    );
  }

  static const _timeout = Duration(seconds: 5);
}

/// The samples being averaged; gap-held values never reach this object.
class _TareWindow {
  new({
    required int channelCount,
    required this.length,
    required this.channel,
    required this.deadline,
  }) : assert(length > 0),
       remaining = length,
       sums = Float64List(channelCount);

  final int length;
  final int? channel;
  final DateTime deadline;
  final Float64List sums;
  int remaining;

  bool addSampleFrame(Int32List values) {
    assert(values.length >= sums.length);
    for (int ch = 0; ch < sums.length; ch++) {
      sums[ch] += values[ch];
    }
    return --remaining == 0;
  }
}
