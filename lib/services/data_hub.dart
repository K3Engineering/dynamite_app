/// @docImport 'rig_state.dart';
/// @docImport 'stream_reset_coordinator.dart';
library;

import 'dart:math' as math;

import 'package:flutter/foundation.dart';

import '../models/device_profile.dart';
import '../models/bucket_series.dart';
import '../models/board_calibration.dart';
import '../models/channel_calibration.dart';
import '../models/channel_converter.dart';
import '../models/channel_limits.dart';
import '../models/hub_event.dart';
import '../models/load_cell.dart';
import '../models/display_unit.dart';
import '../models/gap_list.dart';
import '../models/graph_data_source.dart';
import '../models/sample_slice.dart';
import 'adc_sink.dart';
import 'device_clock.dart';

/// A completed Live block mean. [mvV] is null when the board sums are unarmed
/// or were invalidated by a calibration change; callers fall back to [raw].
typedef LiveMean = ({double raw, double? mvV});

/// Storage and derived statistics for the live ADC stream.
///
/// Dropped samples are tracked out-of-band in [gaps]; the ring buffer holds
/// the previous sample's value across a gap, so every stored value is a real
/// ADC reading and downstream consumers need no magic-value checks.
///
/// Channel count is [kAdcChannelCount]; channel index == storage index ==
/// display index.
class DataHub extends ChangeNotifier implements GraphDataSource, AdcSink {
  /// Ring capacity in samples (~10 min at 1 kHz). A fixed capacity, not derived
  /// from the device rate.
  static const int maxDataSz = 600 * 1000;
  static const int bucketSize = kBucketSize;
  static const int numBuckets = maxDataSz ~/ bucketSize;

  /// The active stream's sample rate (Hz), pushed by the link layer before
  /// streaming. 1000 before any link, a display default; trusted downstream
  /// only after the config readback.
  @override
  int get sampleRateHz => _sampleRateHz;
  int _sampleRateHz = 1000;

  /// Push the sample rate parsed from the device config readback (once per
  /// link, after the feed subscription succeeds and before streaming).
  void setSampleRate(int hz) {
    if (hz < 5) {
      throw ArgumentError.value(
        hz,
        'hz',
        'sample rate must give a nonempty 200 ms Live block',
      );
    }
    _sampleRateHz = hz;
  }

  /// Stats widgets listen here instead of the per-packet hub notifier. Fires on
  /// a newly completed Live block, on stream/configuration changes, and on
  /// pause transitions. Several blocks completed by one burst coalesce.
  Listenable get statsChanges => _statsChanges;
  final ChangeNotifier _statsChanges = ChangeNotifier();
  bool _statsDirty = false;

  void _notifyStats() => _statsChanges.notifyListeners();

  /// Samples in the non-overlapping, absolute-sample-grid Live averaging block.
  int get liveMeanBlockSamples => sampleRateHz ~/ 5;

  final Float64List _blockSum = Float64List(kAdcChannelCount);
  final Float64List _blockSumMvV = Float64List(kAdcChannelCount);
  int _blockMvVValidMask = 0;
  bool _blockHasGap = false;
  List<LiveMean>? _liveMeans;
  Duration? _lastValidBlockAt;

  /// Latest completed gap-free block. Gapped blocks never overwrite it.
  List<LiveMean>? get liveMeans => _liveMeans;

  /// Age on the constructor's monotonic clock; null before the first good
  /// block. Kept in the hub so a widget remount cannot renew freshness.
  Duration? get liveMeanAge {
    final validAt = _lastValidBlockAt;
    return validAt == null ? null : _now() - validAt;
  }

  /// Per-channel tare offset in raw counts; null = no offset. Null is
  /// first-class, not zero counts (the board's physical zero is its dead-short
  /// reading).
  final List<double?> tare = List<double?>.filled(kAdcChannelCount, null);

  /// Latest raw value per channel.
  final Int32List _currentRaw = Int32List(kAdcChannelCount);

  /// ADC rails seen while appending the current batch, and in the latest
  /// committed batch. Separate masks keep uncommitted samples private.
  int _pendingClipMask = 0;
  int _latestBatchClipMask = 0;

  /// Per-channel raw storage, ring-addressed; read through [rawAt].
  final List<Int32List> _rawData = List.generate(
    kAdcChannelCount,
    (_) => Int32List(maxDataSz),
    growable: false,
  );

  /// Per-channel bucket aggregates of the raw values; see [valueBucketsFor].
  /// Value buckets also sum in mV/V (armed accumulator, see
  /// [BucketSeries.sumMvV]) so bucketed block means are exact for converted
  /// units. The closure reads the CURRENT board map; it is valid because
  /// calibration is read before the streaming reset, and a mid-stream
  /// replace disarms (see [updateBoardCalibration]). `late final` so the
  /// closure can reach [calibrationFor].
  late final List<BucketAccumulator> _valueBuckets = List.generate(
    kAdcChannelCount,
    (i) => BucketAccumulator(
      bucketSize: bucketSize,
      numBuckets: numBuckets,
      mvVOf: (raw) => calibrationFor(i).board?.mvVFromRaw(raw.toDouble()),
    ),
    growable: false,
  );

  /// Per-channel bucket aggregates of the first differences; see
  /// [diffBucketsFor] and [ingestDiff].
  final List<BucketAccumulator> _diffBuckets = List.generate(
    kAdcChannelCount,
    (_) => BucketAccumulator(bucketSize: bucketSize, numBuckets: numBuckets),
    growable: false,
  );

  /// The shared per-sample ingester (see [ChannelIngest]).
  late final List<ChannelIngest> _ingest = List.generate(
    kAdcChannelCount,
    (i) => ChannelIngest(
      valueBuckets: _valueBuckets[i],
      diffBuckets: _diffBuckets[i],
      gaps: gaps,
    ),
    growable: false,
  );

  /// The in-progress tare window: how many real samples its average spans and
  /// which channel (null = all). Nothing accumulates while it fills; completion
  /// scans the window back out of the ring.
  _PendingTare? _pendingTare;

  @override
  int totalSamples = 0;

  /// Factory board calibration read at connect time; null until the first
  /// successful read — never a nominal default, which would let the UI present
  /// numbers no hardware produced. Identity-free: it describes the samples the
  /// hub holds, not the attached device. Cleared when the link drops.
  BoardCalibration? get boardCalibration => _boardCalibration;
  BoardCalibration? _boardCalibration;

  /// Load cell per channel (null = unassigned). Owned by `RigState`, pushed via
  /// [updateLoadCells].
  List<LoadCellProfile?> _loadCells = List.filled(kAdcChannelCount, null);

  /// Bumped whenever the calibration set changes (board data or load-cell
  /// assignments); renderers mix it into their tile-cache keys.
  int _calibrationVersion = 0;

  /// Bumped whenever a tare offset changes (window commit, reset, manual
  /// set, stream reset). See `GraphDataSource.tareVersion`.
  int _tareVersion = 0;

  /// Time and byte length of the most recent malformed packet the decoder
  /// dropped; reset by [clear].
  DateTime? lastMalformedPacketAt;
  int? lastMalformedPacketLen;

  /// When the current stream began accumulating (set by [clear]).
  DateTime? streamStartedAt;

  /// Time of the last completed packet batch ([commitBatch]); null before the
  /// first. Reset by [clear].
  @override
  DateTime? lastDataAt;

  /// The 16-bit running sample counter of the most recently decoded packet's
  /// first sample, paired with the hub index of that sample, to anchor the
  /// counter to the hub timeline (unwrapped past 0xFFFF). Read once to latch a
  /// session's `ssn_origin`.
  ({int counter, int hubIndex})? packetAnchor;

  /// Note the wire packet counter for the packet whose first sample sits at the
  /// current [totalSamples] (raw 16-bit).
  @override
  void notePacketCounter(int counter) {
    packetAnchor = (counter: counter, hubIndex: totalSamples);
  }

  /// Monotonic counter bumped by [clear], distinguishing "same stream, more
  /// data" from "a new stream reset the hub".
  int _generation = 0;
  int get generation => _generation;

  /// Sample ranges lost to dropped BLE packets; the ring holds the previous
  /// value across them.
  @override
  final GapList gaps = GapList();

  /// Observers of the hub's event stream (see `hub_event.dart`). [ObserverList]
  /// keeps removal-during-dispatch safe.
  final ObserverList<void Function(HubEvent)> _eventListeners =
      ObserverList<void Function(HubEvent)>();

  @override
  void addEventListener(void Function(HubEvent) listener) =>
      _eventListeners.add(listener);

  void removeEventListener(void Function(HubEvent) listener) =>
      _eventListeners.remove(listener);

  void _emit(HubEvent event) {
    for (final listener in _eventListeners) {
      listener(event);
    }
  }

  static final Stopwatch _clock = Stopwatch()..start();
  final Duration Function() _now;

  new({Duration Function()? now})
    : _now = now ?? (() => _clock.elapsed),
      _deviceClock = DeviceClock(now: now) {
    clear();
  }

  /// Reset every per-stream accumulation (ring, peaks, tare, gaps, buckets).
  /// Runs from the constructor and on each new device stream, so two
  /// connections never splice into one trace. Does NOT touch
  /// [boardCalibration] (read before the streaming reset; the disconnect side
  /// is cleared by [StreamResetCoordinator] through [RigState.onLinkDropped]).
  void clear() {
    _paused = false;
    _pendingTare = null;
    totalSamples = 0;
    totalLostSamples = 0;
    _generation++;
    lastMalformedPacketAt = null;
    lastMalformedPacketLen = null;
    streamStartedAt = DateTime.now();
    lastDataAt = null;
    packetAnchor = null;
    _statsDirty = false;
    _blockMvVValidMask = 0;
    _blockHasGap = false;
    _liveMeans = null;
    _lastValidBlockAt = null;
    _deviceClock.clear();
    gaps.clear();
    for (int i = 0; i < kAdcChannelCount; ++i) {
      tare[i] = null;
      _currentRaw[i] = 0;
      _ingest[i].reset();
    }
    _pendingClipMask = 0;
    _latestBatchClipMask = 0;
    _tareVersion++;
    _emit(const HubCleared());
    _notifyStats();
    notifyListeners();
  }

  /// Note a malformed packet the decoder dropped. Does NOT notify: these can
  /// arrive per packet and the feed-health display re-derives on its own tick.
  @override
  void noteMalformedPacket(int length) {
    lastMalformedPacketAt = DateTime.now();
    lastMalformedPacketLen = length;
  }

  /// Running total of samples lost on the link (decoder-detected packet
  /// gaps), for the settings readout. Reset by [clear].
  int totalLostSamples = 0;

  /// Count RF loss into [totalLostSamples]; see [AdcSink.noteLostSamples]
  /// for why this is a separate entry point from [addDroppedFrames]. Does
  /// NOT notify, same reason as [noteMalformedPacket].
  @override
  void noteLostSamples(int count) => totalLostSamples += count;

  /// Delivery-fed sync of the PC clock to the device's sample oscillator
  /// (see [DeviceClock]). Fed by [commitBatch] — the monitoring pause never
  /// commits, so a paused span simply isn't observed, and the clock's own
  /// gap handling re-anchors after it.
  final DeviceClock _deviceClock;

  /// [DeviceClock]'s estimate of the sample index the device is generating
  /// right now; null before the stream's first batch and while paused. The
  /// shared chart geometry floats on this (`graph_components`
  /// `_computeGeometry`).
  @override
  double? projectedEndAt() =>
      _paused ? null : _deviceClock.projectedEndAt(sampleRateHz);

  /// The user-initiated monitoring pause. The decoder discards packets while
  /// true, so the retained buffer freezes and the projected live edge pins to
  /// [totalSamples]. The link itself stays active.
  bool get paused => _paused;
  bool _paused = false;

  /// Freeze the buffer where it is. The freeze point gets a one-sample gap:
  /// without it the renderer would join the pre-pause and post-resume traces
  /// with a straight line across the discarded span. One held sample breaks
  /// the polyline and makes the stats table's live row stale. No data arrived
  /// yet means there is no freeze point to mark.
  void pause() {
    if (_paused) return;
    _paused = true;
    _deviceClock.clear();
    if (totalSamples > 0) addDroppedFrames(1);
    _notifyStats();
    notifyListeners();
  }

  /// Let packets through again; new data appends after the pause marker.
  void resume() {
    if (!_paused) return;
    _paused = false;
    _notifyStats();
    notifyListeners();
  }

  bool get taring => _pendingTare != null;

  /// Wall-clock deadline for an in-progress tare, so a silent device can't
  /// leave the hub "taring" forever. 5x the 1 s window (see [requestTare]);
  /// checked in [commitBatch].
  static const Duration _tareTimeout = Duration(seconds: 5);

  /// Request a tare (zeros readings using the next second of real samples) for
  /// one [channel] or all. One second at any rate: the downsampler flattens
  /// higher-rate noise to the same floor. A new request replaces an
  /// in-progress one; previous offsets stay in effect while the window fills.
  void requestTare({int? channel}) {
    _checkChannel(channel);
    _pendingTare = _PendingTare(
      _sampleRateHz,
      channel,
      DateTime.now().add(_tareTimeout),
    );
    // Notify so [taring] observers flip on the tap, not the next batch.
    notifyListeners();
  }

  /// Abort an in-progress tare without committing.
  void _cancelPendingTare() => _pendingTare = null;

  /// Drop tare offsets (back to gross) for one [channel] or all.
  void resetTare({int? channel}) {
    _checkChannel(channel);
    _cancelPendingTare();
    for (int i = 0; i < kAdcChannelCount; ++i) {
      if (channel == null || channel == i) tare[i] = null;
    }
    _tareVersion++;
    _notifyStats();
    notifyListeners();
  }

  /// Write one channel's tare offset directly, in counts; absolute.
  void setTareOffset(int channel, double rawValue) {
    _checkChannel(channel);
    assert(rawValue.isFinite);
    _cancelPendingTare();
    tare[channel] = rawValue;
    _tareVersion++;
    _notifyStats();
    notifyListeners();
  }

  /// Range check for the per-channel entry points; null means "all channels".
  static void _checkChannel(int? channel) {
    assert(
      channel == null || (channel >= 0 && channel < kAdcChannelCount),
      'channel $channel out of range [0, $kAdcChannelCount)',
    );
  }

  /// A window's worth of real samples has arrived: their mean becomes the
  /// offset, scanned back out of the ring and skipping gap (held) samples.
  void _commitTare(_PendingTare window) {
    final sums = Float64List(kAdcChannelCount);
    int found = 0;
    for (
      int i = totalSamples - 1;
      found < window.length; // ends at the request index at the latest
      i--
    ) {
      if (gaps.contains(i)) continue; // held value: not a reading
      for (int ch = 0; ch < kAdcChannelCount; ++ch) {
        sums[ch] += rawAt(ch, i);
      }
      found++;
    }
    for (int ch = 0; ch < kAdcChannelCount; ++ch) {
      if (window.channel == null || window.channel == ch) {
        tare[ch] = sums[ch] / window.length;
      }
    }
    _pendingTare = null;
    _tareVersion++;
    _statsDirty = true;
  }

  /// Append one decoded sample (one value per channel); [totalSamples] always
  /// advances, even while a tare window fills.
  @override
  void addSampleFrame(Int32List values) {
    assert(
      values.length >= kAdcChannelCount,
      'frame has ${values.length} values, expected $kAdcChannelCount',
    );
    final blockOffset = totalSamples % liveMeanBlockSamples;
    if (blockOffset == 0) {
      _blockMvVValidMask = (1 << kAdcChannelCount) - 1;
    }
    for (int i = 0; i < kAdcChannelCount; ++i) {
      final int val = values[i];
      _currentRaw[i] = val;
      if (ChannelLimits.isClipped(val)) {
        _pendingClipMask |= 1 << i;
      }
      final mvV = _addData(val, i);
      if (!_blockHasGap) {
        final channelBit = 1 << i;
        if (blockOffset == 0) {
          _blockSum[i] = val.toDouble();
          _blockSumMvV[i] = mvV ?? 0.0;
        } else {
          _blockSum[i] += val;
          if ((_blockMvVValidMask & channelBit) != 0 && mvV != null) {
            _blockSumMvV[i] += mvV;
          }
        }
        if (mvV == null) _blockMvVValidMask &= ~channelBit;
      }
    }
    totalSamples++;
    if (totalSamples % liveMeanBlockSamples == 0) _completeLiveMeanBlock();

    final pending = _pendingTare;
    if (pending != null && --pending.remaining == 0) {
      _commitTare(pending);
    }
  }

  void _completeLiveMeanBlock() {
    if (!_blockHasGap) {
      final count = liveMeanBlockSamples;
      _liveMeans = [
        for (int ch = 0; ch < kAdcChannelCount; ch++)
          (
            raw: _blockSum[ch] / count,
            mvV: (_blockMvVValidMask & (1 << ch)) != 0
                ? _blockSumMvV[ch] / count
                : null,
          ),
      ];
      _lastValidBlockAt = _now();
    }
    _statsDirty = true;
    _blockHasGap = false;
  }

  /// Record [count] dropped samples (the decoder detected a gap in the packet
  /// counter): append the range to [gaps] and hold each channel's last value
  /// ([_currentRaw]) in the ring buffer so the stored data stays magic-free.
  /// Injection is capped at `maxDataSz - reserve` so a long silent link can't
  /// turn one callback into an unbounded operation or push a packet batch (gap +
  /// [reserve] real samples) past the ring capacity; a longer loss therefore
  /// shortens the timeline by the excess. Held samples are real ring-buffer
  /// time (they advance [totalSamples]) but are NOT real readings, so they are
  /// never accumulated into an in-progress tare average. Repeated-value bucket
  /// appends make the aggregate work proportional to bucket count, not loss
  /// duration; the ring itself needs at most two contiguous writes per channel.
  @override
  void addDroppedFrames(int count, {int reserve = 0}) {
    final int toInject = math.max(0, math.min(count, maxDataSz - reserve));
    if (toInject == 0) return;
    final start = totalSamples;
    final end = start + toInject;
    gaps.append(start, end);
    for (int ch = 0; ch < kAdcChannelCount; ++ch) {
      final value = _currentRaw[ch];
      final data = _rawData[ch];
      final first = start % maxDataSz;
      final firstCount = math.min(toInject, maxDataSz - first);
      data.fillRange(first, first + firstCount, value);
      if (firstCount < toInject) {
        data.fillRange(0, toInject - firstCount, value);
      }
      _ingest[ch].addRepeatedGap(start, toInject, value);
    }
    totalSamples = end;
    if (end ~/ liveMeanBlockSamples != start ~/ liveMeanBlockSamples) {
      _statsDirty = true;
    }
    // A gap ending on a boundary leaves no partial block to invalidate. Any
    // other end position makes the partial block ineligible for publication.
    _blockHasGap = end % liveMeanBlockSamples != 0;
  }

  /// Copy the [count] samples at [startIdx] out of the ring with the span's gap
  /// ranges and packet-counter anchor ([SampleSlice]). Throws when no anchor
  /// was noted (a recording only latches on a flowing feed) or when the span
  /// falls outside the retained ring.
  SampleSlice snapshotRange(int startIdx, int count) {
    final anchor = packetAnchor;
    if (anchor == null) {
      throw StateError(
        'snapshotRange without a packet anchor — no decodable data flowed '
        '(the StartSessionNoData guard was bypassed)',
      );
    }
    if (count < 0 ||
        startIdx < oldestSample ||
        startIdx + count > totalSamples) {
      throw RangeError(
        'snapshotRange [$startIdx, ${startIdx + count}) outside retained ring '
        '[$oldestSample, $totalSamples)',
      );
    }
    return SampleSlice(
      startIndex: startIdx,
      channels: [
        for (int ch = 0; ch < kAdcChannelCount; ++ch)
          Int32List.fromList([
            for (int s = 0; s < count; ++s) rawAt(ch, startIdx + s),
          ]),
      ],
      gapRanges: gaps.rangesIn(startIdx, startIdx + count).toList(),
      anchor: anchor,
    );
  }

  /// Close out a decoded packet: emit [HubBatchAppended] for the slice since
  /// [startIdx] and notify once. The [lastDataAt] stamp moves BEFORE the
  /// emit so batch listeners (the feed-health re-derivation after a
  /// monitoring-pause resume) read this batch's freshness, not the previous
  /// one's.
  @override
  void commitBatch(int startIdx) {
    lastDataAt = DateTime.now();
    // Feed the device clock the confirmed end of the stream timeline and
    // this instant on the PC clock — the sync's only observable.
    _deviceClock.observe(totalSamples);
    _latestBatchClipMask = _pendingClipMask;
    _pendingClipMask = 0;
    final int count = totalSamples - startIdx;
    if (count > 0) {
      _emit(HubBatchAppended(startIdx, count));
    }
    // Abandon a tare whose window stopped filling; the pre-tare offsets are
    // still in effect and the user can retry.
    final pending = _pendingTare;
    if (pending != null && DateTime.now().isAfter(pending.deadline)) {
      _pendingTare = null;
    }
    gaps.pruneBefore(totalSamples - maxDataSz); // ring-wrap hygiene
    if (_statsDirty) {
      _statsDirty = false;
      _notifyStats();
    }
    notifyListeners();
  }

  /// Replace the board calibration, or pass null to forget it on link drop
  /// (conversions fall back to raw). Content-equal updates are a no-op so
  /// slot-only `RigState` notifications don't invalidate graph caches. Safe
  /// while a session finalizes: the writer captured its calibration at start.
  void updateBoardCalibration(BoardCalibration? calibration) {
    final prev = _boardCalibration;
    if (prev == calibration ||
        (prev != null &&
            calibration != null &&
            _sameBoardCalibration(prev, calibration))) {
      return;
    }
    _boardCalibration = calibration;
    // Any change away from an old map makes its converted history stale. The
    // buckets re-arm only on an ingest reset (a new stream).
    if (prev != null) {
      for (final acc in _valueBuckets) {
        acc.disarmMvV();
      }
      _blockMvVValidMask = 0;
      final means = _liveMeans;
      if (means != null) {
        _liveMeans = [for (final mean in means) (raw: mean.raw, mvV: null)];
      }
    }
    _calibrationVersion++;
    _notifyStats();
    notifyListeners();
  }

  /// Content equality for cache invalidation: conversion inputs only
  /// (cal metadata and the raw KVS provenance are display-only).
  static bool _sameBoardCalibration(BoardCalibration a, BoardCalibration b) =>
      switch ((a, b)) {
        (UnprovisionedBoardCalibration(), UnprovisionedBoardCalibration()) =>
          true,
        (final InvalidBoardCalibration a, final InvalidBoardCalibration b) =>
          a.detail == b.detail,
        (
          final ProvisionedBoardCalibration pa,
          final ProvisionedBoardCalibration pb,
        ) =>
          _sameChannels(pa.channels, pb.channels),
        _ => false,
      };

  static bool _sameChannels(
    List<ChannelBoardCalibration> a,
    List<ChannelBoardCalibration> b,
  ) {
    for (int i = 0; i < a.length; ++i) {
      final x = a[i];
      final y = b[i];
      if (x case final CalibratedChannelBoard xd) {
        if (y is! CalibratedChannelBoard) return false;
        if (!listEquals(xd.resistors, y.resistors)) return false;
        if (!listEquals(xd.readings, y.readings)) return false;
      } else if (y is CalibratedChannelBoard) {
        return false;
      }
      if (!_sameNominals(x.nominals, y.nominals)) return false;
    }
    return true;
  }

  static bool _sameNominals(ChannelNominals a, ChannelNominals b) {
    if (identical(a, b)) return true;
    return a.adcFsrV == b.adcFsrV &&
        a.afeGain == b.afeGain &&
        a.pgaGain == b.pgaGain &&
        a.excitationV == b.excitationV;
  }

  /// Replace the load-cell assignments. Content-equal updates are a no-op.
  void updateLoadCells(List<LoadCellProfile?> cells) {
    assert(cells.length == kAdcChannelCount);
    if (listEquals(_loadCells, cells)) return;
    _loadCells = List.of(cells);
    _calibrationVersion++;
    _notifyStats();
    notifyListeners();
  }

  // -- GraphDataSource --------------------------------------------------------

  @override
  int get oldestSample =>
      totalSamples > maxDataSz ? totalSamples - maxDataSz : 0;

  @override
  int get maxViewableSamples => maxDataSz;

  @override
  int get sampleRate => sampleRateHz;

  @override
  int rawAt(int channelIndex, int index) =>
      _rawData[channelIndex][index % maxDataSz];

  @override
  ChannelConverter converterFor(int channelIndex) =>
      ChannelConverter(calibrationFor(channelIndex), tare[channelIndex]);

  @override
  ChannelCalibration calibrationFor(int channelIndex) => ChannelCalibration(
    // Missing document and unprovisioned board alike leave no board map: only
    // raw counts convert.
    board: switch (_boardCalibration) {
      final ProvisionedBoardCalibration b => b.channels[channelIndex],
      _ => null,
    },
    loadCell: _loadCells[channelIndex],
  );

  @override
  UnitAvailability get unitAvailability => resolveUnitAvailability([
    for (int ch = 0; ch < kAdcChannelCount; ch++) calibrationFor(ch),
  ]);

  @override
  int get calibrationVersion => _calibrationVersion;

  @override
  int get tareVersion => _tareVersion;

  @override
  Listenable get repaint => this;

  /// Stream identity for the graph caches; bumped by [clear].
  @override
  int get dataGeneration => _generation;

  @override
  BucketSeries valueBucketsFor(int channelIndex) =>
      _valueBuckets[channelIndex].series;

  @override
  BucketSeries diffBucketsFor(int channelIndex) =>
      _diffBuckets[channelIndex].series;

  @override
  (double, double)? channelExtremes(int channelIndex) {
    final ext = _ingest[channelIndex].extremes;
    return ext == null ? null : (ext.$1.toDouble(), ext.$2.toDouble());
  }

  /// Whether the newest sample is a held (dropped) value.
  bool get liveEdgeIsGap => gaps.contains(totalSamples - 1);

  /// Whether any real sample in the latest committed batch reached an ADC rail.
  bool latestBatchClipped(int adcChannel) {
    _checkChannel(adcChannel);
    return (_latestBatchClipMask & (1 << adcChannel)) != 0;
  }

  /// Current value of [adcChannel] in [unit]; a held value during a gap (see
  /// [liveEdgeIsGap]). Null when the unit is unavailable.
  double? currentValue(int adcChannel, DisplayUnit unit) {
    _checkChannel(adcChannel);
    return converterFor(adcChannel)
        .net(unit, _currentRaw[adcChannel].toDouble());
  }

  /// The tare amount being zeroed out, in [unit]. Null when unavailable.
  double? tareOffset(int adcChannel, DisplayUnit unit) {
    _checkChannel(adcChannel);
    return converterFor(adcChannel).tareOffset(unit);
  }

  /// Peak of [adcChannel] in [unit] over [start, end), clamped to retention and
  /// bucket-accelerated. Null when the unit is unavailable or the window holds
  /// no sample.
  double? peakValue(
    int adcChannel,
    DisplayUnit unit, {
    required int start,
    required int end,
  }) {
    _checkChannel(adcChannel);
    // Resolve availability first: the LiveStats row asks for units the
    // channel can't convert (a force unit with no cell), and a window fold
    // per such channel per packet is pure waste.
    final conv = converterFor(adcChannel).netMap(unit);
    if (conv == null) return null;
    final ext = windowedRawExtremes(adcChannel, start, end);
    return ext == null ? null : conv(ext.$2);
  }

  /// Instantaneous derivative (first difference) of [adcChannel] in unit/s;
  /// null when the unit is unavailable.
  double? currentDerivative(int adcChannel, DisplayUnit unit) {
    _checkChannel(adcChannel);
    if (totalSamples < 2) return 0;

    // A held value on either side would fabricate a flat or spiking
    // derivative; report 0 across gap edges instead.
    if (!diffDefinedAt(totalSamples - 1)) return 0;

    final conv = converterFor(adcChannel).netMap(unit);
    if (conv == null) return null;

    // Difference the converter output (not the raw diff): exact under the
    // piecewise map, and tare cancels. Scaled to units/second.
    return (conv(rawAt(adcChannel, totalSamples - 1).toDouble()) -
            conv(rawAt(adcChannel, totalSamples - 2).toDouble())) *
        sampleRateHz;
  }

  double? _addData(int val, int idx) {
    // The previous-value read is safe for totalSamples == 0 (Dart % is
    // non-negative) and ignored by the ingest diff rule there.
    final int prev = rawAt(idx, totalSamples - 1);
    _rawData[idx][totalSamples % maxDataSz] = val;
    return _ingest[idx].add(totalSamples, val, prev);
  }

  @override
  void dispose() {
    _statsChanges.dispose();
    super.dispose();
  }
}

/// The in-progress tare window: [remaining] counts real frames down to the
/// commit; [length] is the window size, captured at request time. [deadline]
/// abandons the window if it stops filling (see [DataHub.commitBatch]).
class _PendingTare {
  new(this.length, this.channel, this.deadline) : remaining = length;

  final int length;
  final int? channel;
  final DateTime deadline;
  int remaining;
}
