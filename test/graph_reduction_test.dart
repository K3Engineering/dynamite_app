import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';

import 'package:dynamite_app/models/bucket_series.dart';
import 'package:dynamite_app/models/channel_calibration.dart';
import 'package:dynamite_app/models/device_profile.dart';
import 'package:dynamite_app/models/gap_list.dart';
import 'package:dynamite_app/services/data_hub.dart';
import 'package:dynamite_app/services/session_data.dart';
import 'package:dynamite_app/widgets/graph/block_reduction_cache.dart';
import 'package:dynamite_app/widgets/graph/histogram_cache.dart';
import 'package:dynamite_app/widgets/graph_components.dart';

import 'helpers/session_data_fixture.dart';

/// Round-trip channel storage through data.raw so this tests the same fused
/// preparation path used when the application opens a recording.
SessionData replaySession({
  required List<Int32List> channels,
  required GapList gaps,
  required int sampleRate,
}) => sessionDataFixture(
  channels: channels,
  sampleRate: sampleRate,
  calibrations: List.filled(
    channels.length,
    const ChannelCalibration(board: null),
  ),
  tares: List.filled(channels.length, 0.0),
  gaps: gaps,
);

void main() {
  /// Locks the documented invariants of the two block-reduction paths used by
  /// drawChannelEnvelope:
  ///  * bucket-aligned, gap-free blocks reduce identically on both paths
  ///    (including the newest, partially filled bucket);
  ///  * misaligned blocks are conservative for min/max and exact in count;
  ///  * ring-wrapped (aliased) bucket slots are never read.
  group('Envelope reduction', () {
    const int bs = 10;
    const int numBuckets = 8; // ring capacity: 80 samples

    /// Builds a bucketed series over [all] with an affine display map
    /// `(raw - tare) * k`, ingesting every sample through a BucketAccumulator.
    EnvelopeSeries buildSeries(List<int> all, {double tare = 0, double k = 1}) {
      final acc = BucketAccumulator(bucketSize: bs, numBuckets: numBuckets);
      for (int i = 0; i < all.length; i++) {
        acc.add(i, all[i]);
      }
      return EnvelopeSeries.bucketed(
        sampleAt: (j) => (all[j] - tare) * k,
        buckets: acc.series,
        rawToDisplay: (raw) => (raw - tare) * k,
      );
    }

    List<int> randomData(int n, int seed) {
      final rng = math.Random(seed);
      return List<int>.generate(n, (_) => rng.nextInt(2001) - 1000);
    }

    void expectSameReduction(BlockReduction a, BlockReduction b) {
      expect(a.count, b.count);
      if (a.count == 0) return;
      expect(a.min, closeTo(b.min, 1e-9));
      expect(a.max, closeTo(b.max, 1e-9));
      expect(a.sum, closeTo(b.sum, 1e-6));
    }

    group('reduceBlockExact', () {
      test('excludes NaN (gap) samples', () {
        final values = <double>[1, 2, double.nan, 4];
        final r = reduceBlockExact((j) => values[j], 0, 4);
        expect(r.count, 3);
        expect(r.min, 1);
        expect(r.max, 4);
        expect(r.sum, 7);
      });

      test('reports count 0 for an all-gap block', () {
        final r = reduceBlockExact((_) => double.nan, 0, 10);
        expect(r.count, 0);
      });
    });

    group('reduceBlockBuckets vs reduceBlockExact', () {
      test('bucket-aligned full blocks agree exactly', () {
        final all = randomData(130, 1);
        final series = buildSeries(all, tare: 12.5, k: 0.25);
        // Valid range after wrap: samples [50, 130); buckets 5..12 live.
        for (int from = 60; from + 20 <= 130; from += 20) {
          expectSameReduction(
            reduceBlockBuckets(series, from, from + 20),
            reduceBlockExact(series.sampleAt, from, from + 20),
          );
        }
      });

      test('newest partially filled bucket is weighted exactly', () {
        final all = randomData(134, 2); // bucket 13 holds only 4 samples
        final series = buildSeries(all, tare: -3, k: 2);
        expectSameReduction(
          reduceBlockBuckets(series, 120, 134),
          reduceBlockExact(series.sampleAt, 120, 134),
        );
      });

      test('negative display multiplier keeps min <= max and exact avg', () {
        final all = randomData(130, 3);
        final series = buildSeries(all, tare: 5, k: -0.5);
        final b = reduceBlockBuckets(series, 60, 100);
        final e = reduceBlockExact(series.sampleAt, 60, 100);
        expectSameReduction(b, e);
        expect(b.min, lessThanOrEqualTo(b.max));
      });

      test('misaligned blocks: conservative min/max, exact count', () {
        final all = randomData(130, 4);
        final series = buildSeries(all);
        for (final (from, to) in [(63, 97), (61, 89), (66, 130)]) {
          final b = reduceBlockBuckets(series, from, to);
          final e = reduceBlockExact(series.sampleAt, from, to);
          expect(b.count, e.count);
          expect(b.min, lessThanOrEqualTo(e.min), reason: 'min conservative');
          expect(
            b.max,
            greaterThanOrEqualTo(e.max),
            reason: 'max conservative',
          );
          // The boundary-approximated average stays inside the envelope.
          final avg = b.sum / b.count;
          expect(avg, greaterThanOrEqualTo(b.min));
          expect(avg, lessThanOrEqualTo(b.max));
        }
      });

      test(
        'aliased head bucket is reduced exactly, never from the stale slot',
        () {
          // Deterministic poison: old data is a constant 10; the wrapped live
          // edge writes huge values into the slot the oldest visible bucket
          // would hash to. Reading the stale slot would drag max to ~10133.
          const int n = 134;
          final all = List<int>.generate(n, (i) => i < 80 ? 10 : 10000 + i);
          final series = buildSeries(all);
          // bNow = 13, firstValidBucket = 6; oldest retained sample = 54.
          // Block [55, 70): samples 55..69 are all 10; bucket 5's slot (5 % 8)
          // now holds bucket 13's data (10130..10133).
          final b = reduceBlockBuckets(series, 55, 70);
          final e = reduceBlockExact(series.sampleAt, 55, 70);
          expectSameReduction(b, e);
          expect(b.max, 10); // would be 10133 if the stale slot were read
        },
      );
    });

    group('mV/V bucket sums (exact converted-unit mean)', () {
      // Piecewise board map with a kink at raw == 1000 (slope 0.5 below, 2
      // above). A block straddling the kink makes the raw-mean approximation
      // (map of the raw mean) diverge from the true mean of mapped values --
      // exactly the error the mV/V sums path removes.
      double kinkBoard(double raw) =>
          raw <= 1000 ? raw * 0.5 : 500 + (raw - 1000) * 2.0;

      /// A bucketed series over [all] with net map `(kinkBoard - tareMv) * k`;
      /// [armed] toggles the mV/V sums + exact mean wiring on/off.
      EnvelopeSeries buildKinked(
        List<int> all, {
        bool armed = true,
        double tare = 900,
        double k = 3,
      }) {
        final tareMv = kinkBoard(tare);
        final acc = BucketAccumulator(
          bucketSize: bs,
          numBuckets: numBuckets,
          mvVOf: armed ? (raw) => kinkBoard(raw.toDouble()) : null,
        );
        for (int i = 0; i < all.length; i++) {
          acc.add(i, all[i]);
        }
        return EnvelopeSeries.bucketed(
          sampleAt: (j) => (kinkBoard(all[j].toDouble()) - tareMv) * k,
          buckets: acc.series,
          rawToDisplay: (raw) => (kinkBoard(raw) - tareMv) * k,
          meanFromMvV: armed ? (meanMv) => (meanMv - tareMv) * k : null,
        );
      }

      test(
        'kink-straddling block: mV path matches the exact mean; raw path errs',
        () {
          // One bucket, values 950..1040 straddling the 1000 kink.
          final all = List<int>.generate(bs, (i) => 950 + i * 10);
          final armed = buildKinked(all);
          final disarmed = buildKinked(all, armed: false);

          final exact = reduceBlockExact(armed.sampleAt, 0, bs);
          final bArmed = reduceBlockBuckets(armed, 0, bs);
          final bDisarmed = reduceBlockBuckets(disarmed, 0, bs);

          // min/max are map-exact on both paths (monotone map).
          expect(bArmed.min, exact.min);
          expect(bArmed.max, exact.max);
          expect(bArmed.count, exact.count);
          // The mean is exact for the mV/V sums...
          expect(bArmed.sum, closeTo(exact.sum, 1e-6));
          // ...and measurably off for the raw-mean approximation (convex kink:
          // mean of mapped > mapped of mean), proving the wire-up is exercised.
          expect((bDisarmed.sum - exact.sum).abs(), greaterThan(1.0));
        },
      );

      test('disarmed accumulator serves no mV/V sums and hits the fallback', () {
        // Board map vanishes on the third sample (raw == 2); the re-ingest
        // below feeds other values, so the map stays valid after reset.
        final acc = BucketAccumulator(
          bucketSize: bs,
          numBuckets: numBuckets,
          mvVOf: (raw) => raw == 2 ? null : raw.toDouble(),
        );
        for (int i = 0; i < 2 * bs; i++) {
          acc.add(i, i);
        }
        expect(acc.series.sumMvV, isNull, reason: 'one-way disarm latch');

        final series = EnvelopeSeries.bucketed(
          sampleAt: (j) => j.toDouble(),
          buckets: acc.series,
          rawToDisplay: (raw) => raw,
          meanFromMvV: (meanMv) => meanMv,
        );
        // Identical map/id here, so the check is that the fallback formula was
        // used (same result); the kinked test above proves they CAN differ.
        final b = reduceBlockBuckets(series, 0, 2 * bs);
        expect(
          b.sum,
          closeTo(reduceBlockExact(series.sampleAt, 0, 2 * bs).sum, 1e-9),
        );

        // reset re-arms with a fresh map (a new stream).
        acc.reset();
        expect(acc.series.sumMvV, isNotNull);
        for (int i = 0; i < bs; i++) {
          acc.add(i, 10 + i);
        }
        expect(acc.series.sumMvV![0], (10 + 19) * bs / 2.0);
      });

      test('armed accumulator sums mV/V per bucket', () {
        final acc = BucketAccumulator(
          bucketSize: bs,
          numBuckets: numBuckets,
          mvVOf: (raw) => raw * 0.5,
        );
        for (int i = 0; i < 2 * bs; i++) {
          acc.add(i, i);
        }
        final sums = acc.series.sumMvV!;
        final expected = [for (int j = 0; j < bs; j++) j * 0.5]
            .fold<double>(0, (a, b) => a + b);
        expect(sums[0], closeTo(expected, 1e-9));
        expect(
          sums[1],
          closeTo(
            [for (int j = bs; j < 2 * bs; j++) j * 0.5]
                .fold<double>(0, (a, b) => a + b),
            1e-9,
          ),
        );
      });
    });

    group('foldBucketRange', () {
      void bruteAndFold(List<int> all, int start, int end) {
        final acc = BucketAccumulator(bucketSize: bs, numBuckets: numBuckets);
        for (int i = 0; i < all.length; i++) {
          acc.add(i, all[i]);
        }

        int foldedMin = 1 << 40;
        int foldedMax = -(1 << 40);
        int scanned = 0;
        void fold(int v) {
          if (v < foldedMin) foldedMin = v;
          if (v > foldedMax) foldedMax = v;
        }

        foldBucketRange(
          acc.series,
          start,
          end,
          foldBucket: (bMin, bMax, _, _) {
            fold(bMin);
            fold(bMax);
          },
          scanExact: (from, to) {
            for (int i = from; i < to; i++) {
              fold(all[i]);
              scanned++;
            }
          },
        );

        final window = all.sublist(start, end);
        expect(
          foldedMin,
          window.reduce(math.min),
          reason: '[$start, $end) min',
        );
        expect(
          foldedMax,
          window.reduce(math.max),
          reason: '[$start, $end) max',
        );
        // The whole point: at most one partial bucket scanned per edge.
        expect(scanned, lessThanOrEqualTo(math.min(end - start, 2 * bs)));
      }

      test('matches brute-force min/max over random windows', () {
        final all = randomData(134, 5);
        // Windows constrained to the retained range [54, 134).
        final rng = math.Random(6);
        for (int i = 0; i < 200; i++) {
          final start = 54 + rng.nextInt(70);
          final end = start + 1 + rng.nextInt(134 - start - 1) + 1;
          bruteAndFold(all, start, math.min(end, 134));
        }
      });

      test('small windows fall back to a single exact scan', () {
        final all = randomData(134, 7);
        bruteAndFold(all, 100, 100 + 2 * bs - 1); // just under the threshold
        bruteAndFold(all, 130, 134);
      });
    });

    group('production-scale buckets (kBucketSize = 100)', () {
      // The groups above pin the invariants at a toy bucket size of 10; this
      // group runs the SAME differential checks at the production grid
      // (kBucketSize = 100, a small 8-bucket ring) over the full signed 24-bit
      // ADC range, alternating rails, silent sections and held-value gaps.
      const int bs = kBucketSize;
      const int numBuckets = 8;

      EnvelopeSeries buildSeries100(
        List<int> all, {
        double tare = 0,
        double k = 1,
      }) {
        final acc = BucketAccumulator(bucketSize: bs, numBuckets: numBuckets);
        for (int i = 0; i < all.length; i++) {
          acc.add(i, all[i]);
        }
        return EnvelopeSeries.bucketed(
          sampleAt: (j) => (all[j] - tare) * k,
          buckets: acc.series,
          rawToDisplay: (raw) => (raw - tare) * k,
        );
      }

      List<int> fullRangeRandom(int n, int seed) {
        final rng = math.Random(seed);
        // Exhaust the full signed 24-bit ADC range.
        return List<int>.generate(n, (_) => rng.nextInt(1 << 24) - (1 << 23));
      }

      /// Alternating rails with long silent (zero) sections mixed in.
      List<int> railsAndSilence(int n) {
        const int railHi = 0x7FFFFF;
        const int railLo = -0x800000;
        return List<int>.generate(n, (i) {
          // Switch regime every 40 samples: rails, then silence, then rails
          // with flipped polarity, then silence again.
          final flip = (i ~/ 80).isEven;
          if ((i ~/ 40).isEven) {
            return (i.isEven == flip) ? railHi : railLo;
          }
          return 0;
        });
      }

      /// Random values with explicit dropouts: inside a gap the value-side
      /// ingest holds the previous sample (see DataHub.addDroppedFrames), so
      /// the test series does the same.
      List<int> heldGapsData(int n, int seed) {
        final rng = math.Random(seed);
        final all = List<int>.filled(n, 0);
        int i = 0;
        while (i < n) {
          if (i > 0 && rng.nextInt(4) == 0) {
            final hold = 15 + rng.nextInt(40);
            for (int j = 0; j < hold && i < n; i++, j++) {
              all[i] = all[i - 1];
            }
          } else {
            all[i] = rng.nextInt(1 << 24) - (1 << 23);
            i++;
          }
        }
        return all;
      }

      // Bounded-but-dense sweep of ingest lengths; each length fans out into
      // every (from, to) window containing at least one full bucket.
      const lengths = [100, 128, 160, 200, 260];

      void checkAllWindows(
        List<int> all, {
        double tare = 0,
        double k = 1,
        required String label,
      }) {
        for (final n in lengths) {
          assert(n <= all.length);
          final data = all.sublist(0, n);
          final series = buildSeries100(data, tare: tare, k: k);
          for (int from = 0; from + bs <= n; from++) {
            for (int to = from + bs; to <= n; to++) {
              final b = reduceBlockBuckets(series, from, to);
              final e = reduceBlockExact(series.sampleAt, from, to);
              final reason = '$label [$from, $to) (n=$n)';
              // The count never approximates: portions sum to the window's
              // population, exact or not.
              expect(b.count, e.count, reason: '$reason count');
              if (from % bs == 0 && to % bs == 0) {
                // Bucket-aligned windows must reduce EXACTLY (min/max come
                // from whole buckets covering exactly the window).
                expect(b.min, closeTo(e.min, 1e-9), reason: '$reason min');
                expect(b.max, closeTo(e.max, 1e-9), reason: '$reason max');
              } else {
                // Misaligned edges may only widen the envelope -- an extreme
                // is never dropped.
                expect(
                  b.min,
                  lessThanOrEqualTo(e.min + 1e-9),
                  reason: '$reason min conservative',
                );
                expect(
                  b.max,
                  greaterThanOrEqualTo(e.max - 1e-9),
                  reason: '$reason max conservative',
                );
              }
            }
          }
        }
      }

      test('bounded-exhaustive windows over extreme data regimes', () {
        checkAllWindows(fullRangeRandom(260, 21), label: 'fullRange');
        checkAllWindows(railsAndSilence(260), label: 'rails');
        checkAllWindows(
          heldGapsData(260, 23),
          tare: 37.5,
          k: 0.75,
          label: 'heldGaps affine',
        );
      });

      test('ring-wrapped (aliased) head never leaks a stale slot', () {
        // 8.5 buckets through an 8-bucket ring: bucket 0's slot was overwritten
        // by bucket 8 (huge values). The trustworthy window begins at sample
        // 100, and anything before it must go through the exact path.
        final all = List<int>.generate(850, (i) => i < 100 ? 10 : 8000000 + i);
        final series = buildSeries100(all);

        for (int from = 0; from < 100; from += 17) {
          for (final to in [100, 137, 250, 850]) {
            if (to <= from) continue;
            final b = reduceBlockBuckets(series, from, to);
            final e = reduceBlockExact(series.sampleAt, from, to);
            expect(b.count, e.count, reason: '[$from, $to) count');
            expect(
              b.min,
              lessThanOrEqualTo(e.min),
              reason: '[$from, $to) min conservative',
            );
            expect(
              b.max,
              greaterThanOrEqualTo(e.max),
              reason: '[$from, $to) max conservative',
            );
            if (from % bs == 0 && to % bs == 0) {
              expectSameReduction(b, e);
            }
          }
        }

        // The poison pin: a misread bucket-0 slot would drag the max to
        // ~8000849; the exact head keeps the window at its true extreme 10.
        final b = reduceBlockBuckets(series, 0, 100);
        expect(b.max, 10);
        expect(b.min, 10);

        // foldBucketRange over a window wholly inside the aliased region is
        // narrower than 2 buckets, so it must take the exact scan path (and
        // can therefore never touch the stale slot).
        int scanned = 0;
        int folds = 0;
        int foldedMin = 1 << 40, foldedMax = -(1 << 40);
        foldBucketRange(
          series.buckets,
          0,
          100,
          foldBucket: (bMin, bMax, _, _) {
            folds++;
            foldedMin = math.min(foldedMin, bMin);
            foldedMax = math.max(foldedMax, bMax);
          },
          scanExact: (from, to) {
            for (int i = from; i < to; i++) {
              scanned++;
              foldedMin = math.min(foldedMin, all[i]);
              foldedMax = math.max(foldedMax, all[i]);
            }
          },
        );
        expect(folds, 0, reason: 'never folds a bucket in the aliased head');
        expect(scanned, 100);
        expect(foldedMin, 10);
        expect(foldedMax, 10);
      });

      test(
        'a complete aligned block reduces identically mid-fill and after fill',
        () {
          // The bug the block-alignment fix (commit d035564) killed: a block
          // reduced while the NEWEST bucket was still filling could cache a
          // min/max that differed from the same reduction after more ingest.
          // Drive a live accumulator, reduce each bucket-aligned block when
          // the newest bucket is half-full, then again when full, then again
          // after several more buckets -- every result must equal the exact
          // reduction for that block.
          const int n = 550; // stays inside the 800-sample ring
          final all = fullRangeRandom(n, 99);
          final acc = BucketAccumulator(bucketSize: bs, numBuckets: numBuckets);
          EnvelopeSeries series() => EnvelopeSeries.bucketed(
            sampleAt: (j) => all[j].toDouble(),
            buckets: acc.series,
            rawToDisplay: (raw) => raw,
          );

          void ingestTo(int count) {
            for (int i = acc.samples; i < count; i++) {
              acc.add(i, all[i]);
            }
          }

          const blocks = [(0, 100), (100, 200), (0, 200), (300, 500), (0, 500)];
          final snapshots = <List<BlockReduction>>[];
          for (final fillPoint in [250, 300, 550]) {
            ingestTo(fillPoint); // 250: newest bucket half-full, 300: just full
            final round = [
              for (final (f, t) in blocks)
                if (t <= fillPoint) reduceBlockBuckets(series(), f, t),
            ];
            for (int i = 0; i < round.length; i++) {
              expectSameReduction(
                round[i],
                reduceBlockExact(series().sampleAt, blocks[i].$1, blocks[i].$2),
              );
              if (snapshots.isNotEmpty && i < snapshots.first.length) {
                // Same block, different fill history: identical result.
                expectSameReduction(round[i], snapshots.first[i]);
              }
            }
            snapshots.add(round);
          }
        },
      );
    });

    group('windowedExtremes', () {
      BucketAccumulator ingest(List<int> all) {
        final acc = BucketAccumulator(bucketSize: bs, numBuckets: numBuckets);
        for (int i = 0; i < all.length; i++) {
          acc.add(i, all[i]);
        }
        return acc;
      }

      test('matches brute-force min/max over random windows', () {
        final all = randomData(134, 11);
        final acc = ingest(all);
        final rng = math.Random(12);
        for (int i = 0; i < 200; i++) {
          final start = 54 + rng.nextInt(70);
          final end = math.min(start + 1 + rng.nextInt(134 - start), 134);
          final ext = windowedExtremes(
            acc.series,
            start,
            end,
            (j) => all[j].toDouble(),
          );
          final window = all.sublist(start, end);
          expect(ext, isNotNull);
          expect(
            ext!.$1,
            window.reduce(math.min).toDouble(),
            reason: '[$start, $end) min',
          );
          expect(
            ext.$2,
            window.reduce(math.max).toDouble(),
            reason: '[$start, $end) max',
          );
        }
      });

      test('NaN samples are skipped on the scanned portions', () {
        final all = randomData(40, 13);
        final acc = ingest(all);
        // Small window (exact-scan fallback) with one NaN injected.
        final ext = windowedExtremes(
          acc.series,
          5,
          12,
          (j) => j == 7 ? double.nan : all[j].toDouble(),
        );
        final expected = [
          for (int j = 5; j < 12; j++)
            if (j != 7) all[j],
        ];
        expect(ext, isNotNull);
        expect(ext!.$1, expected.reduce(math.min).toDouble());
        expect(ext.$2, expected.reduce(math.max).toDouble());
      });

      test('returns null when no sample in the window yields a value', () {
        final acc = ingest(randomData(30, 14));
        expect(windowedExtremes(acc.series, 5, 8, (_) => double.nan), isNull);
      });
    });

    group('windowedDiffExtremes (gap-aware derivative axis)', () {
      /// Ingest `all` plus a gap list exactly as the live/session pipeline does:
      /// the diff accumulator takes [ingestDiff]'s synthetic-zero rule, and the
      /// exact evaluator suppresses the same samples with NaN.
      ({BucketSeries buckets, GapList gaps, double Function(int) sampleAt})
      wire(List<int> all, List<(int, int)> gapRanges) {
        final acc = BucketAccumulator(bucketSize: bs, numBuckets: all.length);
        final gaps = GapList();
        for (final (s, e) in gapRanges) {
          gaps.append(s, e); // inputs must already be sorted/disjoint
        }
        for (int i = 0; i < all.length; i++) {
          acc.add(
            i,
            ingestDiff(
              sampleIndex: i,
              value: all[i],
              prevValue: i == 0 ? all[i] : all[i - 1],
              gaps: gaps,
            ),
          );
        }
        double sampleAt(int j) =>
            j >= 1 && !gaps.contains(j) && !gaps.contains(j - 1)
            ? (all[j] - all[j - 1]).toDouble()
            : double.nan;
        return (
          buckets: acc.series,
          gaps: gaps,
          // The painter's evaluator with an absolute index (it clamps j >= 1
          // upstream) and GraphDataSource.diffDefinedAt's rule.
          sampleAt: sampleAt,
        );
      }

      EnvelopeSeries envelopeSeries(
        ({BucketSeries buckets, GapList gaps, double Function(int) sampleAt}) w,
      ) => EnvelopeSeries.bucketed(
        sampleAt: w.sampleAt,
        buckets: w.buckets,
        rawToDisplay: (diff) => diff,
        diffGaps: w.gaps,
      );

      List<int> randomData(int n, int seed) {
        final rng = math.Random(seed);
        return List<int>.generate(n, (_) => rng.nextInt(2001) - 1000);
      }

      void expectExact(
        ({BucketSeries buckets, GapList gaps, double Function(int) sampleAt}) w,
        int start,
        int end, {
        required String label,
      }) {
        final ext = windowedDiffExtremes(
          w.buckets,
          start,
          end,
          w.sampleAt,
          w.gaps,
        );
        final expected = [
          for (int j = start; j < end; j++)
            if (w.sampleAt(j).isNaN) null else w.sampleAt(j),
        ].nonNulls.toList();
        if (expected.isEmpty) {
          expect(ext, isNull, reason: label);
          return;
        }
        expect(ext, isNotNull, reason: label);
        expect(ext!.$1, expected.reduce(math.min), reason: '$label min');
        expect(ext.$2, expected.reduce(math.max), reason: '$label max');
      }

      test('matches brute force with no gaps at all', () {
        final all = randomData(300, 31);
        final w = wire(all, const []);
        for (final (s, e) in [(0, 300), (0, 120), (50, 300), (120, 250)]) {
          expectExact(w, s, e, label: 'no gaps [$s, $e)');
        }
      });

      test('synthetic gap-edge zeros never widen the range', () {
        // Gap at 60: the diff at 60 and 61 is a synthetic zero, while the real
        // data is a slow ramp far from zero.
        final all = [for (int i = 0; i < 200; i++) 1000 + i * 7];
        final w = wire(all, const [(60, 61)]);
        final ext = windowedDiffExtremes(w.buckets, 0, 200, w.sampleAt, w.gaps);
        expect(ext, isNotNull);
        expect(ext!.$1, 7, reason: 'the flat synthetic zero must not appear');
        expect(ext.$2, 7);
        expectExact(w, 0, 200, label: 'single gap');
      });

      test('bucket envelope excludes synthetic zeros like the exact path', () {
        // A constant nonzero real difference makes any synthetic 0 visible in
        // both the extrema and the average; 120..124 is a multi-sample gap.
        final all = [for (int i = 0; i < 200; i++) 1000 + i * 7];
        final w = wire(all, const [(60, 61), (120, 125)]);
        final series = envelopeSeries(w);
        for (final (from, to) in [(0, 200), (40, 80), (100, 140), (60, 61)]) {
          expectSameReduction(
            reduceBlockBuckets(series, from, to),
            reduceBlockExact(w.sampleAt, from, to),
          );
        }
      });

      test('gap-heavy windows stay exact', () {
        // 25 runs over 1000 samples: the forward cursor must scan each dirty
        // bucket and fold the clean ones, without losing a run.
        final all = randomData(1000, 32);
        final w = wire(all, [for (int s = 40; s < 1000; s += 40) (s, s + 1)]);
        for (final (s, e) in [(0, 1000), (0, 500), (37, 863), (900, 1000)]) {
          expectExact(w, s, e, label: 'dense [$s, $e)');
        }
      });

      test('short gaps merge into runs without changing the result', () {
        // GapList merges adjacent appends, so these arrive as two ranges and
        // the synthetic expansion overlaps the next one.
        final all = randomData(120, 33);
        final w = wire(all, const [(10, 11), (11, 12), (12, 13), (60, 61)]);
        for (final (s, e) in [(0, 120), (0, 30), (5, 70)]) {
          expectExact(w, s, e, label: 'merged [$s, $e)');
        }
        expect(w.gaps.rangesIn(0, 120).toList(), [(10, 13), (60, 61)]);
      });

      test('the merged-run cursor never skips a later run', () {
        // Bucket-aligned runs: a cursor that advanced too far would fold a
        // later run's bucket instead of scanning it.
        final all = randomData(400, 34);
        final w = wire(all, [for (int s = 100; s < 400; s += 100) (s, s + 2)]);
        expectExact(w, 0, 400, label: 'cursor');
        expectExact(w, 380, 400, label: 'cursor tail');
      });

      test('a window wholly inside one gap has no drawn sample', () {
        final all = randomData(100, 35);
        final w = wire(all, const [(20, 60)]);
        expect(
          windowedDiffExtremes(w.buckets, 25, 55, w.sampleAt, w.gaps),
          isNull,
        );
      });

      test('a sparse gap scans only the buckets it touches, not the window', () {
        // The cost contract: clean buckets fold from their aggregates. One gap
        // in a 5000-sample window must not drive an O(window) scan.
        final all = randomData(5000, 36);
        final w = wire(all, const [(2400, 2401)]);
        var calls = 0;
        double counted(int j) {
          calls++;
          return w.sampleAt(j);
        }

        final ext = windowedDiffExtremes(w.buckets, 0, 5000, counted, w.gaps);
        expect(ext, isNotNull);
        // The window is 50 buckets; only the gap's bucket (plus the two partial
        // edge buckets of foldBucketRange) is scanned per sample.
        expect(calls, lessThan(4 * bs));

        // And the answer still equals the brute-force fold.
        final expected = [
          for (int j = 0; j < 5000; j++)
            if (!w.sampleAt(j).isNaN) w.sampleAt(j),
        ];
        expect(ext!.$1, expected.reduce(math.min));
        expect(ext.$2, expected.reduce(math.max));
      });

      test('a run of gaps clustered at the window start does not force a '
          'full-window scan', () {
        // Eight early gaps in a 50-bucket window leave ~84% of buckets clean.
        final all = randomData(5000, 37);
        final w = wire(all, [for (int s = 100; s <= 800; s += 100) (s, s + 1)]);
        var calls = 0;
        windowedDiffExtremes(w.buckets, 0, 5000, (j) {
          calls++;
          return w.sampleAt(j);
        }, w.gaps);
        // Eight dirty buckets at most, well under the whole window.
        expect(calls, lessThan(10 * bs));
      });
    });
  });

  /// Locks the live/session ingest mirror: DataHub's streaming ingest and
  /// SessionData's load-time pass must produce byte-identical value and diff
  /// buckets for the same sample stream (including gaps), because the
  /// renderers treat the two sources interchangeably.
  group('Bucket ingest', () {
    group('ingestDiff', () {
      final gaps = GapList()..append(10, 20);

      test('is 0 for the very first sample', () {
        expect(
          ingestDiff(sampleIndex: 0, value: 123, prevValue: 999, gaps: gaps),
          0,
        );
      });

      test('is the first difference for ordinary samples', () {
        expect(
          ingestDiff(sampleIndex: 5, value: 123, prevValue: 100, gaps: gaps),
          23,
        );
      });

      test('is 0 at the gap-exit sample (jump spans the gap)', () {
        // Sample 20 is the first real sample after the gap [10, 20).
        expect(
          ingestDiff(sampleIndex: 20, value: 5000, prevValue: 100, gaps: gaps),
          0,
        );
      });

      test('is 0 inside a gap by construction (held - held)', () {
        // Inside the gap the caller feeds the held value as both value and
        // prevValue, so the rule and the arithmetic agree.
        expect(
          ingestDiff(sampleIndex: 15, value: 100, prevValue: 100, gaps: gaps),
          0,
        );
      });
    });

    group('BucketAccumulator', () {
      test('reset-or-fold matches a brute-force reference', () {
        final rng = math.Random(7);
        const bs = 10;
        const numBuckets = 8;
        final acc = BucketAccumulator(bucketSize: bs, numBuckets: numBuckets);
        const n = 134; // wraps the 80-sample ring, ends mid-bucket
        final all = List<int>.generate(n, (_) => rng.nextInt(2001) - 1000);
        for (int i = 0; i < n; i++) {
          acc.add(i, all[i]);
        }

        final s = acc.series;
        expect(s.samples, n);

        // Every bucket index whose slot has not been overwritten must hold the
        // exact aggregates of its samples.
        const int bNow = (n - 1) ~/ bs;
        for (int b = math.max(0, bNow - numBuckets + 1); b <= bNow; b++) {
          final from = b * bs;
          final to = math.min((b + 1) * bs, n);
          final expected = all.sublist(from, to);
          final li = b % numBuckets;
          expect(
            s.mins[li],
            expected.reduce(math.min),
            reason: 'bucket $b min',
          );
          expect(
            s.maxs[li],
            expected.reduce(math.max),
            reason: 'bucket $b max',
          );
          expect(
            s.sums[li],
            expected.reduce((a, x) => a + x),
            reason: 'bucket $b sum',
          );
        }
      });

      test('reset restarts ingest from sample 0', () {
        final acc = BucketAccumulator(bucketSize: 10, numBuckets: 4);
        acc.add(0, 5);
        acc.add(1, 7);
        acc.reset();
        expect(acc.series.samples, 0);
        acc.add(0, -3); // would assert if ingest were not restarted
        expect(acc.series.samples, 1);
        expect(acc.series.mins[0], -3);
      });

      test('reset restarts the cursor mid-bucket and after wrapping', () {
        for (final resetAfter in [2, 3, 6, 7]) {
          final acc = BucketAccumulator(bucketSize: 3, numBuckets: 2);
          for (int i = 0; i < resetAfter; i++) {
            acc.add(i, 100 + i);
          }
          acc.reset();
          final values = [4, -2, 9, 9, 1];
          for (int i = 0; i < values.length; i++) {
            acc.add(i, values[i]);
          }

          final series = acc.series;
          expect(
            series.samples,
            values.length,
            reason: 'reset after $resetAfter',
          );
          expect(series.mins[0], -2, reason: 'reset after $resetAfter');
          expect(series.maxs[0], 9, reason: 'reset after $resetAfter');
          expect(series.sums[0], 11, reason: 'reset after $resetAfter');
          expect(series.mins[1], 1, reason: 'reset after $resetAfter');
          expect(series.maxs[1], 9, reason: 'reset after $resetAfter');
          expect(series.sums[1], 10, reason: 'reset after $resetAfter');
        }
      });
    });

    group('BucketAccumulator int32 headroom', () {
      // 24-bit ADC rail-to-rail span: the largest |first difference| any
      // signal can produce (alternating rails), and the per-sample magnitude
      // bounding every bucket sum.
      const railSpan = (1 << 24) - 1; // 16777215

      test('bucketSize is bounded so diff sums can never wrap int32', () {
        // Anti-loud-failure guard: a constant bump past the int32 ceiling must
        // fail at construction, not wrap silently in production. (Asserts are
        // on under flutter test.)
        expect(
          () => BucketAccumulator(bucketSize: 0, numBuckets: 2),
          throwsA(isA<AssertionError>()),
        );
        expect(
          () => BucketAccumulator(bucketSize: 129, numBuckets: 2),
          throwsA(isA<AssertionError>()),
        );
        // The production constant and the legal ceiling both construct fine.
        expect(
          BucketAccumulator(bucketSize: kBucketSize, numBuckets: 2).bucketSize,
          kBucketSize,
        );
        expect(
          BucketAccumulator(bucketSize: 128, numBuckets: 2).bucketSize,
          128,
        );
      });

      test('the kBucketSize adversarial diff sum stays well under 2^31', () {
        // Adversarial upper bound on any bucket sum: railSpan of headroom per
        // sample, same sign — 100 * 16777215 computed by hand. Any int32 wrap
        // would poison this exact value.
        const expected = kBucketSize * railSpan; // 1677721500
        expect(expected, lessThan(1 << 31)); // 2147483648
        final acc = BucketAccumulator(bucketSize: kBucketSize, numBuckets: 2);
        for (int i = 0; i < kBucketSize; i++) {
          acc.add(i, railSpan);
        }
        expect(acc.sums[0], expected);
      });

      test('a full bucket at the legal ceiling (128) sums exactly', () {
        final acc = BucketAccumulator(bucketSize: 128, numBuckets: 2);
        // Alternating rails as VALUES: 64 samples of railSpan and 64 of 0,
        // so the value-bucket sum is 64 * 16777215 = 2^30 - 64 = 1073741760
        // by hand.
        for (int i = 0; i < 128; i++) {
          acc.add(i, i.isOdd ? railSpan : 0);
        }
        expect(acc.sums[0], 1073741760);
        expect(acc.mins[0], 0);
        expect(acc.maxs[0], railSpan);
        // Plus the same-sign worst case: 128 * 16777215 = 2147483520 by hand,
        // strictly below 2^31 - 1 = 2147483647. A wrap would store
        // -2147483776 instead.
        final worst = BucketAccumulator(bucketSize: 128, numBuckets: 2);
        for (int i = 0; i < 128; i++) {
          worst.add(i, railSpan);
        }
        expect(worst.sums[0], 2147483520);
      });
    });

    group('BucketAccumulator repeated values', () {
      test('matches sequential adds across edges and ring wraps', () {
        const bucketSize = 10;
        const numBuckets = 8;
        BucketAccumulator make() => BucketAccumulator(
          bucketSize: bucketSize,
          numBuckets: numBuckets,
          mvVOf: (raw) => raw * 0.37 + 11,
        );

        final repeated = make();
        final sequential = make();
        for (int i = 0; i < 17; i++) {
          repeated.add(i, i * 13 - 80);
          sequential.add(i, i * 13 - 80);
        }
        int next = 17;
        for (final (value, count) in [(-12, 37), (900, 91), (0, 1)]) {
          repeated.addRepeated(next, count, value);
          for (int i = 0; i < count; i++) {
            sequential.add(next + i, value);
          }
          next += count;
        }

        for (int slot = 0; slot < numBuckets; slot++) {
          expect(
            repeated.mins[slot],
            sequential.mins[slot],
            reason: 'min $slot',
          );
          expect(
            repeated.maxs[slot],
            sequential.maxs[slot],
            reason: 'max $slot',
          );
          expect(
            repeated.sums[slot],
            sequential.sums[slot],
            reason: 'sum $slot',
          );
          expect(
            repeated.series.sumMvV![slot],
            closeTo(sequential.series.sumMvV![slot], 1e-9),
            reason: 'mV/V sum $slot',
          );
        }
        expect(repeated.samples, sequential.samples);
        // Subsequent real samples must continue in the same slot and offset.
        repeated.add(next, 42);
        sequential.add(next, 42);
        final slot = (next ~/ bucketSize) % numBuckets;
        expect(repeated.mins[slot], sequential.mins[slot]);
        expect(repeated.maxs[slot], sequential.maxs[slot]);
        expect(repeated.sums[slot], sequential.sums[slot]);
      });
    });

    group('ChannelIngest extremes', () {
      test('track the ingested values and null out on reset', () {
        final ingest = ChannelIngest(
          valueBuckets: BucketAccumulator(bucketSize: 10, numBuckets: 4),
          diffBuckets: BucketAccumulator(bucketSize: 10, numBuckets: 4),
          gaps: GapList(),
        );
        expect(ingest.extremes, isNull);

        ingest.add(0, -40, 0);
        ingest.add(1, 10, -40);
        ingest.add(2, -7, 10);
        expect(ingest.extremes, (-40, 10));

        ingest.reset();
        expect(ingest.extremes, isNull);
        ingest.add(0, 3, 0);
        expect(ingest.extremes, (3, 3));
      });
    });

    group('DataHub vs SessionData bucket mirror', () {
      test('same stream (with gaps) produces identical buckets', () {
        const int n = 12345;
        const int channels = kAdcChannelCount;
        final rng = math.Random(42);

        final hub = DataHub();
        final recorded = List.generate(channels, (_) => Int32List(n));
        final lastVal = List<int>.filled(channels, 0);
        final frame = Int32List(channels);

        while (hub.totalSamples < n) {
          final t = hub.totalSamples;
          // A few dropped ranges at fixed points in the stream.
          if (t == 500 || t == 5000 || t == 9999) {
            final count = 30 + rng.nextInt(200);
            hub.addDroppedFrames(count);
            for (int d = 0; d < count && t + d < n; d++) {
              for (int ch = 0; ch < channels; ch++) {
                recorded[ch][t + d] = lastVal[ch]; // held value
              }
            }
            continue;
          }
          for (int ch = 0; ch < channels; ch++) {
            final v = (ch + 1) * 1000 + rng.nextInt(20001) - 10000;
            frame[ch] = v;
            lastVal[ch] = v;
            recorded[ch][t] = v;
          }
          hub.addSampleFrame(frame);
        }
        expect(hub.totalSamples, n);

        final sess = replaySession(
          channels: recorded,
          gaps: hub.gaps,
          sampleRate: hub.sampleRateHz,
        );

        final int sessBuckets =
            ((n - 1) ~/ sess.valueBucketsFor(0).bucketSize) + 1;
        for (int ch = 0; ch < channels; ch++) {
          final hubVal = hub.valueBucketsFor(ch);
          final hubDiff = hub.diffBucketsFor(ch);
          final sessVal = sess.valueBucketsFor(ch);
          final sessDiff = sess.diffBucketsFor(ch);

          expect(hubVal.samples, n);
          expect(sessVal.samples, n);
          expect(hubVal.bucketSize, sessVal.bucketSize);

          // n << hub capacity, so hub slot index == absolute bucket index.
          // Whole-range extremes mirror too: both sides derive them from the
          // same ChannelIngest tracker, so they can't drift.
          expect(
            hub.channelExtremes(ch),
            sess.channelExtremes(ch),
            reason: 'ch $ch',
          );

          for (int b = 0; b < sessBuckets; b++) {
            expect(
              hubVal.mins[b],
              sessVal.mins[b],
              reason: 'ch $ch val min $b',
            );
            expect(
              hubVal.maxs[b],
              sessVal.maxs[b],
              reason: 'ch $ch val max $b',
            );
            expect(
              hubVal.sums[b],
              sessVal.sums[b],
              reason: 'ch $ch val sum $b',
            );
            expect(
              hubDiff.mins[b],
              sessDiff.mins[b],
              reason: 'ch $ch dif min $b',
            );
            expect(
              hubDiff.maxs[b],
              sessDiff.maxs[b],
              reason: 'ch $ch dif max $b',
            );
            expect(
              hubDiff.sums[b],
              sessDiff.sums[b],
              reason: 'ch $ch dif sum $b',
            );
          }
        }
      });

      test('gap-exit jump is suppressed in the diff buckets on both sides', () {
        const int channels = kAdcChannelCount;
        final hub = DataHub();
        final frame = Int32List(channels);

        void feed(int value, int count) {
          for (int i = 0; i < count; i++) {
            frame.fillRange(0, channels, value);
            hub.addSampleFrame(frame);
          }
        }

        feed(100, 150); // constant before the gap
        hub.addDroppedFrames(50); // held at 100
        feed(5000, 150); // constant after: only the gap-exit sample jumps
        final int n = hub.totalSamples;

        final recorded = List.generate(channels, (_) {
          final line = Int32List(n);
          line.fillRange(0, 200, 100); // 150 real + 50 held
          line.fillRange(200, n, 5000);
          return line;
        });
        final sess = replaySession(
          channels: recorded,
          gaps: hub.gaps,
          sampleRate: hub.sampleRateHz,
        );

        // Constant segments + suppressed gap-exit diff => every diff bucket is
        // exactly zero everywhere, despite the 100 -> 5000 jump.
        final int buckets = ((n - 1) ~/ 100) + 1;
        for (final s in [hub.diffBucketsFor(0), sess.diffBucketsFor(0)]) {
          for (int b = 0; b < buckets; b++) {
            expect(s.mins[b], 0, reason: 'diff min bucket $b');
            expect(s.maxs[b], 0, reason: 'diff max bucket $b');
            expect(s.sums[b], 0, reason: 'diff sum bucket $b');
          }
        }
      });
    });
  });

  /// Locks the completed-block memo contract behind the sliver optimization:
  /// a complete block reduces once per identity epoch and is then served from
  /// the map; incomplete blocks (live edge, retention-edge clip) reduce every
  /// call and are never stored; identity changes flush everything; the memo
  /// stays bounded around the visible window.
  group('BlockReductionCache', () {
    const r1 = (min: 1.0, max: 2.0, sum: 30.0, count: 10);
    const r2 = (min: 3.0, max: 9.0, sum: 60.0, count: 10);

    var reduces = 0;
    BlockReduction Function() runs(BlockReduction r) => () {
      reduces++;
      return r;
    };

    setUp(() => reduces = 0);

    BlockReductionCache prepared({
      int generation = 1,
      List<Object?> key = const ['u', 7],
      int blockSize = 64,
    }) {
      final cache = BlockReductionCache();
      cache.prepare(
        generation: generation,
        suppressKey: key,
        blockSize: blockSize,
      );
      return cache;
    }

    test(
      'complete blocks reduce once; blocks and channels key independently',
      () {
        final cache = prepared();
        expect(
          cache.resolve(
            channel: 0,
            blockIndex: 5,
            complete: true,
            reduce: runs(r1),
          ),
          r1,
        );
        expect(
          cache.resolve(
            channel: 0,
            blockIndex: 5,
            complete: true,
            reduce: runs(r1),
          ),
          r1,
        );
        expect(reduces, 1, reason: 'second resolve must be a map hit');

        cache.resolve(
          channel: 0,
          blockIndex: 6,
          complete: true,
          reduce: runs(r2),
        );
        expect(
          cache.resolve(
            channel: 0,
            blockIndex: 6,
            complete: true,
            reduce: runs(r2),
          ),
          r2,
        );
        expect(reduces, 2);

        cache.resolve(
          channel: 1,
          blockIndex: 5,
          complete: true,
          reduce: runs(r2),
        );
        expect(reduces, 3, reason: 'channels do not share entries');
      },
    );

    test('incomplete blocks never cache', () {
      final cache = prepared();
      for (int i = 0; i < 3; i++) {
        cache.resolve(
          channel: 0,
          blockIndex: 5,
          complete: false,
          reduce: runs(r1),
        );
      }
      expect(reduces, 3);
    });

    test('identity changes flush: generation, suppress key, block size', () {
      final cache = prepared();
      cache.resolve(
        channel: 0,
        blockIndex: 5,
        complete: true,
        reduce: runs(r1),
      );
      expect(reduces, 1);

      void prepareWith({
        int generation = 1,
        List<Object?> key = const ['u', 7],
        int blockSize = 64,
      }) => cache.prepare(
        generation: generation,
        suppressKey: key,
        blockSize: blockSize,
      );

      prepareWith(); // identical identity: no flush
      cache.resolve(
        channel: 0,
        blockIndex: 5,
        complete: true,
        reduce: runs(r1),
      );
      expect(reduces, 1, reason: 'same identity keeps entries');

      prepareWith(generation: 2);
      cache.resolve(
        channel: 0,
        blockIndex: 5,
        complete: true,
        reduce: runs(r1),
      );
      expect(reduces, 2, reason: 'generation change flushes');

      // A content-equal key in a NEW list instance does not flush.
      prepareWith(generation: 2, key: ['u', 7]);
      cache.resolve(
        channel: 0,
        blockIndex: 5,
        complete: true,
        reduce: runs(r1),
      );
      expect(reduces, 2, reason: 'key comparison is by content');

      prepareWith(generation: 2, key: ['u', 8]);
      cache.resolve(
        channel: 0,
        blockIndex: 5,
        complete: true,
        reduce: runs(r1),
      );
      expect(reduces, 3, reason: 'key content change flushes');

      prepareWith(generation: 2, key: ['u', 8], blockSize: 32);
      cache.resolve(
        channel: 0,
        blockIndex: 5,
        complete: true,
        reduce: runs(r1),
      );
      expect(reduces, 4, reason: 'block grid change flushes');
    });

    test('direct-mapped collisions replace entries without an eviction pass', () {
      final cache = prepared();
      cache.resolve(
        channel: 0,
        blockIndex: 100,
        complete: true,
        reduce: runs(r1),
      );
      cache.resolve(
        channel: 0,
        blockIndex: 100 + 8192,
        complete: true,
        reduce: runs(r2),
      );
      expect(reduces, 2);

      cache.resolve(
        channel: 0,
        blockIndex: 100,
        complete: true,
        reduce: runs(r1),
      );
      expect(reduces, 3, reason: 'the colliding entry was replaced');
      cache.resolve(
        channel: 0,
        blockIndex: 100 + 8192,
        complete: true,
        reduce: runs(r2),
      );
      expect(reduces, 4, reason: 'replacement works in both directions');

      // Unrelated identity upkeep does not scan or flush the table.
      cache.resolve(
        channel: 0,
        blockIndex: 100 + 8192,
        complete: true,
        reduce: runs(r2),
      );
      expect(reduces, 4);

      // Explicit clear flushes even if the next prepare passes identical keys.
      cache.clear();
      cache.prepare(generation: 1, suppressKey: const ['u', 7], blockSize: 64);
      cache.resolve(
        channel: 0,
        blockIndex: 100 + 8192,
        complete: true,
        reduce: runs(r2),
      );
      expect(reduces, 5);
    });
  });

  group('ChannelHistogramCache', () {
    const binning = (yMin: 0.0, yMax: 10.0, binCount: 10);

    ChannelHistogramCache prepared({
      int generation = 1,
      List<Object?> key = const ['unit', 7],
      HistogramBinning bins = binning,
    }) {
      final cache = ChannelHistogramCache();
      cache.prepare(generation: generation, suppressKey: key, binning: bins);
      return cache;
    }

    test('counts clamped edge values and excludes NaN samples', () {
      final cache = prepared();
      final values = [-1.0, 0.0, 0.999, 1.0, 9.999, 10.0, 11.0, double.nan];
      final histogram = cache.resolve(
        channel: 0,
        start: 0,
        end: values.length,
        sampleAt: (j) => values[j],
      );

      expect(histogram.bins, [3, 1, 0, 0, 0, 0, 0, 0, 0, 3]);
      expect(histogram.sampleCount, 7);
      expect(histogram.peakBinCount, 3);
    });

    test(
      'completed blocks are reused; only incomplete edges are rescanned',
      () {
        final cache = prepared();
        var calls = 0;
        double sampleAt(int j) {
          calls++;
          return j.toDouble();
        }

        cache.resolve(channel: 0, start: 0, end: 2500, sampleAt: sampleAt);
        expect(calls, 2500);

        // The two completed blocks are cached, so the identical request scans
        // only its partial 500-sample tail.
        cache.resolve(channel: 0, start: 0, end: 2500, sampleAt: sampleAt);
        expect(calls, 3000);

        // The shift reuses block [1000, 2000): 900 samples at the leading edge
        // and 600 at the trailing edge are partial and must be evaluated.
        cache.resolve(channel: 0, start: 100, end: 2600, sampleAt: sampleAt);
        expect(calls, 4500);
      },
    );

    test('generation, mapping, and binning changes flush complete blocks', () {
      final cache = prepared();
      var calls = 0;
      double sampleAt(int j) {
        calls++;
        return 1;
      }

      cache.resolve(channel: 0, start: 0, end: 1000, sampleAt: sampleAt);
      expect(calls, 1000);
      cache.prepare(
        generation: 1,
        suppressKey: const ['unit', 7],
        binning: binning,
      );
      cache.resolve(channel: 0, start: 0, end: 1000, sampleAt: sampleAt);
      expect(calls, 1000, reason: 'content-equal identity keeps the block');

      void resolveAfterPrepare({
        int generation = 1,
        List<Object?> key = const ['unit', 7],
        HistogramBinning bins = binning,
      }) {
        cache.prepare(generation: generation, suppressKey: key, binning: bins);
        cache.resolve(channel: 0, start: 0, end: 1000, sampleAt: sampleAt);
      }

      resolveAfterPrepare(generation: 2);
      expect(calls, 2000, reason: 'new stream recomputes');
      resolveAfterPrepare(generation: 2, key: const ['unit', 8]);
      expect(calls, 3000, reason: 'new display mapping recomputes');
      resolveAfterPrepare(
        generation: 2,
        key: const ['unit', 8],
        bins: (yMin: 0.0, yMax: 20.0, binCount: 10),
      );
      expect(calls, 4000, reason: 'new value bins recompute');
    });

    test('direct-mapped collisions replace blocks without wrong counts', () {
      final cache = prepared();
      var firstReads = 0;
      var laterReads = 0;
      const laterStart = 1024 * ChannelHistogramCache.blockSamples;

      ChannelHistogram first() => cache.resolve(
        channel: 0,
        start: 0,
        end: ChannelHistogramCache.blockSamples,
        sampleAt: (_) {
          firstReads++;
          return 1;
        },
      );
      ChannelHistogram later() => cache.resolve(
        channel: 0,
        start: laterStart,
        end: laterStart + ChannelHistogramCache.blockSamples,
        sampleAt: (_) {
          laterReads++;
          return 9;
        },
      );

      expect(first().bins[1], 1000);
      expect(later().bins[9], 1000);
      expect(first().bins[1], 1000);
      expect(later().bins[9], 1000);
      expect(
        [firstReads, laterReads],
        [2000, 2000],
        reason: 'each pan back recomputes the collided block',
      );
    });
  });

  /// Pins [blockSizeFor]'s two contracts: the horizontal resolution tracks
  /// samples-per-pixel, and — above two buckets per block, where the bucket
  /// reduction path engages — blocks align to the absolute bucket grid.
  /// Alignment is what makes a COMPLETE block's reduction independent of how
  /// full the newest bucket was when it was first reduced (see
  /// [BlockReductionCache]'s immutability contract).
  group('blockSizeFor', () {
    const graphW = 800.0;

    test(
      'below the bucket path a block is exactly the samples-per-pixel floor',
      () {
        for (final view in [
          1.0,
          100.0,
          800.0,
          100.0 * graphW,
          199.0 * graphW,
        ]) {
          final floor = (view / graphW).floor();
          expect(
            blockSizeFor(view, graphW),
            floor < 1 ? 1 : floor,
            reason: '$view',
          );
        }
      },
    );

    test('a sub-pixel view still yields one sample per block', () {
      expect(blockSizeFor(1, graphW), 1);
      expect(blockSizeFor(graphW / 2, graphW), 1);
    });

    test('blocks that engage the bucket path are whole bucket multiples and '
        'never finer than one block per pixel', () {
      // From two buckets up, `_drawChannelEnvelope` switches to the bucket
      // reduction, which needs a block ending on a bucket boundary to equal the
      // exact reduction. Rounding UP keeps `blocks <= width` (the aligned size
      // is never below view/width, which `floor` alone does not guarantee).
      for (final view in [
        2.5 * kBucketSize * graphW, // 250 -> 300
        3.01 * kBucketSize * graphW, // 301 -> 400
        6e5,
        1.2e6,
      ]) {
        final blockSize = blockSizeFor(view, graphW);
        expect(
          blockSize,
          greaterThanOrEqualTo(2 * kBucketSize),
          reason: 'view $view',
        );
        expect(blockSize % kBucketSize, 0, reason: 'view $view: $blockSize');
        expect(
          (view / blockSize).ceil(),
          lessThanOrEqualTo(graphW.ceil()),
          reason: 'view $view: blockSize $blockSize',
        );
      }
    });

    test('a block just under two buckets is left at its floor', () {
      // 199 samples/px: the bucket path is not engaged, so no rounding.
      expect(blockSizeFor(199.0 * graphW, graphW), 199);
    });

    test('rounding up buys alignment at the cost of resolution, never the '
        'reverse', () {
      // 201 samples/px rounds to 300 rather than 200: one vertex per pixel
      // still holds, at a quarter coarser horizontal sampling in that band.
      const view = 201.0 * graphW;
      expect(blockSizeFor(view, graphW), 300);
      expect((view / 300).ceil(), lessThanOrEqualTo(graphW.ceil()));
    });

    test('a zero-width plot fails loudly (a caller bug, not data)', () {
      expect(() => blockSizeFor(1000, 0), throwsA(isA<AssertionError>()));
    });
  });
}
