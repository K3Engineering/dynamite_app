import 'package:flutter_test/flutter_test.dart';

import 'package:dynamite_app/models/board_calibration.dart';
import 'package:dynamite_app/models/channel_calibration.dart';
import 'package:dynamite_app/models/channel_converter.dart';
import 'package:dynamite_app/models/device_flash.dart';
import 'package:dynamite_app/models/device_profile.dart';
import 'package:dynamite_app/models/display_unit.dart';
import 'package:dynamite_app/models/load_cell.dart';

import 'helpers/flash_docs.dart';

/// Pro-like test chain, reproducing the app's former compiled constants
/// (101x AFE, PGA 1x, 4.53 V excitation, 1.2 V reference).
const testNominals = ChannelNominals(
  adcFsrV: 1.2,
  afeGain: 101,
  pgaGain: 1,
  excitationV: 4.53,
);

/// The nominal ladder values — an input to [ladderSetpointsMvV] for the
/// symmetric-datasheet case (the model no longer substitutes these for
/// missing hardware characterization).
const nominalLadder = <double>[10000, 10, 10, 10, 10, 10000];

/// The board-constant keys every parse below needs (the ladder keys are
/// ignored until the constants resolve).
const testConstantKeys =
    'adc_fsr=1.2,nominal\nexc=4.53,nominal\nafe_gain=101,nominal\n';
const testGains = <double>[1, 1, 1, 1];

void main() {
  group('BoardCalibration', () {
    test('the demo fixture parses (the demo device is the happy path)', () {
      expect(
        () => DeviceFlash.fromKvs(demoKvs, pgaGains: testGains),
        returnsNormally,
      );
    });

    group('ladderSetpointsMvV', () {
      test('nominal ladder produces symmetric datasheet setpoints', () {
        final sp = ladderSetpointsMvV(nominalLadder);
        expect(sp.length, kCalPointCount);
        expect(sp[0], closeTo(40000 / 20040, 1e-12));
        expect(sp[1], closeTo(20000 / 20040, 1e-12));
        expect(sp[2], 0.0); // dead short: exact, resistor-independent
        expect(sp[3], closeTo(-sp[1], 1e-15));
        expect(sp[4], closeTo(-sp[0], 1e-12));
      });

      test('custom resistors shift the setpoints', () {
        const r = <double>[10001, 10.001, 9.999, 10.002, 9.998, 9999.5];
        final sp = ladderSetpointsMvV(r);
        const total = 20040.5;
        expect(
          sp[0],
          closeTo(1000 * (10.001 + 9.999 + 10.002 + 9.998) / total, 1e-12),
        );
        expect(sp[1], closeTo(1000 * (9.999 + 10.002) / total, 1e-12));
        expect(sp[2], 0.0);
      });
    });

    group('CalibratedChannelBoard (factory data)', () {
      const alpha = 412.7;
      const beta = 3198500.0;
      final sp = ladderSetpointsMvV(nominalLadder);
      // A perfect affine device: raw = alpha + beta * setpoint.
      final affineReadings = [for (final d in sp) alpha + beta * d];

      CalibratedChannelBoard affineChannel() => CalibratedChannelBoard(
        resistors: nominalLadder,
        readings: affineReadings,
        nominals: testNominals,
      );

      test('piecewise map anchors exactly at every cal point', () {
        final cal = affineChannel();
        for (int k = 0; k < kCalPointCount; ++k) {
          expect(cal.mvVFromRaw(affineReadings[k]), closeTo(sp[k], 1e-12));
        }
      });

      test('interpolates linearly between points', () {
        final cal = affineChannel();
        final midRaw = (affineReadings[0] + affineReadings[1]) / 2;
        expect(cal.mvVFromRaw(midRaw), closeTo((sp[0] + sp[1]) / 2, 1e-12));
      });

      test('extrapolates along the outer segments', () {
        final cal = affineChannel();
        final above = cal.mvVFromRaw(affineReadings[0] + 10000);
        expect(
          above,
          closeTo(
            sp[0] +
                10000 *
                    (sp[0] - sp[1]) /
                    (affineReadings[0] - affineReadings[1]),
            1e-9,
          ),
        );
        final below = cal.mvVFromRaw(affineReadings[4] - 10000);
        expect(
          below,
          closeTo(
            sp[4] -
                10000 *
                    (sp[3] - sp[4]) /
                    (affineReadings[3] - affineReadings[4]),
            1e-9,
          ),
        );
      });

      test(
        'offset is the dead-short reading, sensitivity the end-point slope',
        () {
          final cal = affineChannel();
          expect(cal.offsetCounts, closeTo(alpha, 1e-9));
          expect(cal.sensitivityCountsPerMvV, closeTo(beta, 1e-6));
          // Zero offset is measured ÷ measured: no nominal chain involved.
          expect(cal.zeroOffsetUvV, closeTo(alpha / beta * 1000, 1e-9));
          expect(
            cal.sensitivityVsNominal,
            closeTo(beta / testNominals.countsPerMvV, 1e-12),
          );
        },
      );

      test(
        'end-point deviations vanish for an affine device, report a bow',
        () {
          final cal = affineChannel();
          for (final d in cal.deviationsUvV) {
            expect(d, closeTo(0, 1e-9));
          }
          final bowed = List<double>.of(affineReadings);
          bowed[1] += 100; // +mid reads 100 counts high
          final bowedCal = CalibratedChannelBoard(
            resistors: nominalLadder,
            readings: bowed,
            nominals: testNominals,
          );
          final deviations = bowedCal.deviationsUvV;
          // The end-point chord is untouched by an interior bump, so only the
          // bowed point deviates: 100 counts expressed via the measured
          // sensitivity. The ±FS anchors are 0 by construction.
          final s = bowedCal.sensitivityCountsPerMvV;
          const expectedCounts = [0.0, 100.0, 0.0, 0.0, 0.0];
          for (int k = 0; k < kCalPointCount; ++k) {
            expect(
              deviations[k],
              closeTo(expectedCounts[k] / s * 1000, 1e-9),
              reason: 'deviation $k',
            );
          }
        },
      );

      test('measured errors reference the nominal chain, nothing pinned', () {
        final cal = affineChannel();
        final errors = cal.measuredErrorsUvV;
        for (int k = 0; k < kCalPointCount; ++k) {
          expect(
            errors[k],
            closeTo(
              (affineReadings[k] / testNominals.countsPerMvV - sp[k]) * 1000,
              1e-9,
            ),
            reason: 'error $k',
          );
        }
        // Unlike the end-point nonlinearity, no point is zero by
        // construction: the zero point carries the offset (alpha ≠ 0), the
        // ±FS points the gain error.
        expect(errors[kCalIdxZero], isNot(closeTo(0, 1e-9)));
      });

      test('piecewise map anchors bowed points; deviations report the bow', () {
        final bowed = List<double>.of(affineReadings);
        bowed[1] += 100; // +mid reads 100 counts high
        final cal = CalibratedChannelBoard(
          resistors: nominalLadder,
          readings: bowed,
          nominals: testNominals,
        );
        // The piecewise map still anchors every measured point exactly...
        for (int k = 0; k < kCalPointCount; ++k) {
          expect(cal.mvVFromRaw(bowed[k]), closeTo(sp[k], 1e-12));
        }
        // ...and the deviation at +mid is the bow via the measured
        // sensitivity; the other interior points sit on the chord.
        final s = cal.sensitivityCountsPerMvV;
        expect(cal.deviationsUvV[1], closeTo(100 / s * 1000, 1e-9));
        expect(cal.deviationsUvV[2], closeTo(0, 1e-9));
        expect(cal.deviationsUvV[3], closeTo(0, 1e-9));
      });
    });

    group('NominalChannelBoard (nominal fallback)', () {
      test('follows the nominal chain with zero offset', () {
        const cal = NominalChannelBoard(testNominals);
        expect(cal.isCalibrated, isFalse);
        expect(
          cal.mvVFromRaw(1000),
          closeTo(1000 / testNominals.countsPerMvV, 1e-18),
        );
        expect(cal.mvVFromRaw(0), 0.0);
        expect(cal.sensitivityCountsPerMvV, testNominals.countsPerMvV);
        // No factory data: the correction diagnostics exist only on the
        // measured variant (the nominal chain isn't a measurement, so there's
        // nothing to report against it).
        expect(cal, isNot(isA<CalibratedChannelBoard>()));
      });
    });

    group('ChannelBoardCalibration session snapshots', () {
      test('nominals survive the session-snapshot round trip', () {
        const cal = NominalChannelBoard(testNominals);
        final loaded = ChannelBoardCalibration.fromJson(cal.toJson());
        expect(loaded, isA<NominalChannelBoard>());
        expect(
          loaded.nominals.countsPerMvV,
          closeTo(testNominals.countsPerMvV, 1e-12),
        );
      });

      test('a snapshot without nominals is damage (board-less channels store '
          'a NULL board)', () {
        // A session recorded on an unprovisioned board stores no board object
        // at all (ChannelCalibration.board is null); a snapshot claiming
        // channel maps without a nominal chain can only be damaged.
        expect(
          () => ChannelBoardCalibration.fromJson(const {}),
          throwsFormatException,
        );
      });

      test('snapshot readings without nominals are rejected as damaged', () {
        // A pre-invariant snapshot could hold readings with no resolved
        // nominal chain; the strict parser refuses it rather than replaying
        // a partial instrument (the session boundary flags the damage).
        expect(
          () => ChannelBoardCalibration.fromJson(const {
            'r': nominalLadder,
            'raw': [1.0e6, 5.0e5, 0.0, -5.0e5, -1.0e6],
          }),
          throwsFormatException,
        );
        // So is a snapshot with one malformed half.
        expect(
          () => ChannelBoardCalibration.fromJson({
            'r': 'junk',
            'raw': const [1.0e6, 5.0e5, 0.0, -5.0e5, -1.0e6],
            'n': testNominals.toJson(),
          }),
          throwsFormatException,
        );
        // And one with readings that could never have come from hardware.
        expect(
          () => ChannelBoardCalibration.fromJson({
            'r': nominalLadder,
            'raw': const [1.0e9, 5.0e5, 0.0, -5.0e5, -1.0e6],
            'n': testNominals.toJson(),
          }),
          throwsFormatException,
        );
        // Or with inverted polarity / out-of-order readings.
        expect(
          () => ChannelBoardCalibration.fromJson({
            'r': nominalLadder,
            'raw': const [-6.4e6, -3.2e6, 0.0, 3.2e6, 6.4e6],
            'n': testNominals.toJson(),
          }),
          throwsFormatException,
        );
      });

      test('a valid snapshot round-trips the full correction', () {
        final cal = CalibratedChannelBoard(
          resistors: nominalLadder,
          readings: const [6.4e6, 3.2e6, 845.2, -3.2e6, -6.4e6],
          nominals: testNominals,
        );
        final loaded = ChannelBoardCalibration.fromJson(cal.toJson());
        expect(loaded, isA<CalibratedChannelBoard>());
        final restored = loaded as CalibratedChannelBoard;
        expect(restored.readings, cal.readings);
        expect(restored.resistors, cal.resistors);
      });
    });

    group('resolveBoardConstants', () {
      const kv = {'adc_fsr': '1.2', 'exc': '4.53', 'afe_gain': '101'};

      test('all keys plus gains resolve, with per-channel chains', () {
        final n = resolveBoardConstants(kv, pgaGains: testGains)!;
        expect(n.forChannel(2).countsPerMvV, testNominals.countsPerMvV);
      });

      test('provenance tags are stripped from values and kept', () {
        final n = resolveBoardConstants({
          'adc_fsr': '1.2,nominal',
          'exc': '4.53,dummycal',
          'afe_gain': '101',
        }, pgaGains: testGains)!;
        expect(n.excitationV, 4.53);
        expect(n.provenance['exc'], 'dummycal');
        expect(n.provenance.containsKey('afe_gain'), isFalse);
      });

      test('no keys at all is unprovisioned (null, not an error)', () {
        expect(resolveBoardConstants(const {}, pgaGains: testGains), isNull);
      });

      test('a missing or bad key throws, naming the culprit', () {
        expect(
          () => resolveBoardConstants({
            'adc_fsr': '1.2',
            'exc': '4.53',
          }, pgaGains: testGains),
          throwsA(
            isA<FormatException>().having(
              (e) => e.message,
              'message',
              contains('afe_gain'),
            ),
          ),
        );
        expect(
          () => resolveBoardConstants({
            'adc_fsr': '1.2',
            'exc': 'soon',
            'afe_gain': '101',
          }, pgaGains: testGains),
          throwsA(
            isA<FormatException>().having(
              (e) => e.message,
              'message',
              contains('exc'),
            ),
          ),
        );
      });
    });

    group('BoardCalibration.parse', () {
      const doc =
          '''
  K3CAL1
  cal.date=2026-07-20
  $testConstantKeys${''}ch0.r=10000.8,10.0012,9.9991,10.0008,10.0003,9999.4
  ch0.raw=6399057.3,3200621.9,845.2,-3199374.1,-6397331.0
  ch1.r=9999.2,9.9994,10.0006,10.0001,9.9997,10000.6
  ch1.raw=6395113.8,3197911.4,-231.5,-3199688.2,-6399884.7
  ch2.r=10000.1,10.0002,10.0004,9.9998,9.9996,9999.9
  ch2.raw=6401205.6,3201448.2,1502.8,-3196441.9,-6394203.4
  ch3.r=10000.4,10.0009,9.9996,10.0005,10.0002,10000.2
  ch3.raw=6397822.1,3199541.0,64.9,-3198066.4,-6397555.7
  END
  ''';

      test('full document parses every channel plus metadata', () {
        final board = boardFromDoc(
          doc,
          pgaGains: testGains,
        ) as ProvisionedBoardCalibration;
        expect(board.calGroup!.date, '2026-07-20');
        expect(board.isCalibrated, isTrue);
        final ch0 = board.channels[0] as CalibratedChannelBoard;
        expect(ch0.resistors[0], closeTo(10000.8, 1e-9));
        expect(ch0.readings[2], closeTo(845.2, 1e-9));
        expect(
          (board.channels[3] as CalibratedChannelBoard).readings[0],
          closeTo(6397822.1, 1e-9),
        );
        // Custom resistors flow into setpoints: ch0's +FS point follows its
        // own resistor values, not the nominal ladder.
        final sp0 = ch0.setpoints[0];
        const r0 = <double>[10000.8, 10.0012, 9.9991, 10.0008, 10.0003, 9999.4];
        final expected =
            1000 *
            (r0[1] + r0[2] + r0[3] + r0[4]) /
            r0.fold<double>(0, (a, b) => a + b);
        expect(sp0, closeTo(expected, 1e-12));
      });

      test('board constants resolve into per-channel nominals', () {
        final board = boardFromDoc(
          'adc_fsr=1.2,nominal\nexc=2.8,nominal\nafe_gain=1,nominal\n',
          pgaGains: const [32, 32, 32, 32],
        ) as ProvisionedBoardCalibration;
        final n = board.channels[0].nominals;
        expect(n.adcFsrV, 1.2);
        expect(n.afeGain, 1);
        expect(n.pgaGain, 32);
        expect(n.excitationV, 2.8);
        expect(board.nominals.provenance['exc'], 'nominal');
      });

      test('no owned board keys is an unprovisioned board — a legal state', () {
        for (final text in [
          '',
          'not a calibration document',
          '===',
          'x=y',
          'charging=enabled',
          'ch0.temp=24.1',
          'cal.future=unknown',
        ]) {
          final board = boardFromDoc(text, pgaGains: testGains);
          expect(board, isA<UnprovisionedBoardCalibration>(), reason: text);
        }
      });

      test('a provisioned board without cal data adopts the nominal chain', () {
        final board = boardFromDoc(
          testConstantKeys,
          pgaGains: testGains,
        ) as ProvisionedBoardCalibration;
        expect(board.isCalibrated, isFalse);
      });
    });

    group('User-namespace recalibration', () {
      /// The factory fixture routed to Factory, plus [extra] routed to User.
      KvsSnapshot withUser(Map<String, String> extra) {
        final base = kvsFromDoc(demoBoardCalibrationDoc);
        return KvsSnapshot(
          factory: base.factory,
          user: {...base.user, ...extra},
        );
      }

      /// A complete User group whose readings are shifted from the factory
      /// fixture's, so which one converts is visible.
      Map<String, String> userGroup({String date = '2026-09-01'}) => {
        'cal.date': date,
        'cal.origin': 'user',
        'cal.tool': 'board_calibration 2.1',
        for (int i = 0; i < kAdcChannelCount; ++i) ...{
          'ch$i.r': '10000,10,10,10,10,10000',
          'ch$i.raw': '6000000,3000000,0,-3000000,-6000000',
        },
      };

      test('a User group overrides the Factory group', () {
        final flash = DeviceFlash.fromKvs(
          withUser(userGroup()),
          pgaGains: testGains,
        );
        final board = flash.board as ProvisionedBoardCalibration;
        expect(board.calGroup!.namespace, CalNamespace.user);
        expect(board.calGroup!.date, '2026-09-01');
        final ch0 = board.channels[0] as CalibratedChannelBoard;
        expect(ch0.readings[0], 6000000);
      });

      test('without a User group the Factory group applies', () {
        final flash = DeviceFlash.fromKvs(
          kvsFromDoc(demoBoardCalibrationDoc),
          pgaGains: testGains,
        );
        final board = flash.board as ProvisionedBoardCalibration;
        expect(board.calGroup!.namespace, CalNamespace.factory);
        expect(board.calGroup!.date, '2026-07-20');
      });

      test('a torn User group is unreadable, never a silent fallback', () {
        final torn = userGroup();
        torn.remove('cal.date');
        final flash = DeviceFlash.fromKvs(withUser(torn), pgaGains: testGains);
        expect(flash.board, isA<InvalidBoardCalibration>());
      });

      test('a torn Factory group is ignored while a User group is valid', () {
        final base = kvsFromDoc(demoBoardCalibrationDoc);
        final tornFactory = Map<String, String>.of(base.factory)
          ..remove('cal.date');
        final flash = DeviceFlash.fromKvs(
          KvsSnapshot(
            factory: tornFactory,
            user: {...base.user, ...userGroup()},
          ),
          pgaGains: testGains,
        );
        final board = flash.board as ProvisionedBoardCalibration;
        expect(board.calGroup!.namespace, CalNamespace.user);
      });

      test('the revert key set covers every group key the schema writes', () {
        // cal.r.prov is written by the factory tool but read by no UI: a key
        // missing here would survive a revert.
        expect(calGroupKeys, containsAll(['cal.date', 'cal.r.prov']));
        expect(calGroupKeys, hasLength(8 + 3 * kAdcChannelCount));
      });
    });

    group('BoardCalibration.parse (present-but-invalid throws)', () {
      /// ch0 + ch3 fully valid; the others carry one defect each.
      const validCh0 =
          'ch0.r=10000.8,10.0012,9.9991,10.0008,10.0003,9999.4\n'
          'ch0.raw=6399057.3,3200621.9,845.2,-3199374.1,-6397331.0\n';
      const validCh3 =
          'ch3.r=10000.4,10.0009,9.9996,10.0005,10.0002,10000.2\n'
          'ch3.raw=6397822.1,3199541.0,64.9,-3198066.4,-6397555.7\n';

      void expectInvalid(String doc, String reason) {
        // A document the app can't fully make sense of is not a degraded
        // instrument: it throws, and the connect-time caller fails the
        // connection.
        expect(
          () => boardFromDoc(doc, pgaGains: testGains),
          throwsFormatException,
          reason: reason,
        );
      }

      test('a malformed channel entry invalidates the whole board', () {
        // ch1: resistor list too short. ch2: readings too short.
        expectInvalid(
          '$testConstantKeys$validCh0$validCh3'
              'ch1.r=9999.2,9.9994,10.0006,10.0001,9.9997\n'
              'ch1.raw=6395113.8,3197911.4,-231.5,-3199688.2,-6399884.7\n'
              'ch2.raw=6401205.6,3201448.2,1502.8,-3196441.9\n'
              'ch2.r=10000.1,10.0002,10.0004,9.9998,9.9996,9999.9\n',
          'malformed lists',
        );
      });

      test('unusable readings invalidate the whole board', () {
        // ch1: beyond the ADC's 24-bit bipolar range. ch2: a sub-thousand-count
        // gap — interpolation would divide by ~zero (a real ladder spread is
        // millions of counts).
        expectInvalid(
          '$testConstantKeys$validCh0$validCh3'
              'ch1.r=9999.2,9.9994,10.0006,10.0001,9.9997,10000.6\n'
              'ch1.raw=9000000,3197911.4,-231.5,-3199688.2,-6399884.7\n'
              'ch2.r=10000.1,10.0002,10.0004,9.9998,9.9996,9999.9\n'
              'ch2.raw=6399057.3,6399057.4,1502.8,-3196441.9,-6394203.4\n',
          'unusable readings',
        );
      });

      test('duplicate or inverted readings are rejected', () {
        expectInvalid(
          '$testConstantKeys'
              'cal.date=2026-07-20\n'
              'ch0.raw=100,100,100,100,100\n'
              'ch0.r=10000.8,10.0012,9.9991,10.0008,10.0003,9999.4\n'
              '$validCh3'
              'ch1.r=9999.2,9.9994,10.0006,10.0001,9.9997,10000.6\n'
              'ch1.raw=6395113.8,3197911.4,-231.5,-3199688.2,-6399884.7\n'
              'ch2.r=10000.1,10.0002,10.0004,9.9998,9.9996,9999.9\n'
              'ch2.raw=6401205.6,3201448.2,1502.8,-3196441.9,-6394203.4\n',
          'duplicate readings',
        );
        expectInvalid(
          '$testConstantKeys'
              'cal.date=2026-07-20\n'
              'ch0.raw=-6397331.0,-3199374.1,845.2,3200621.9,6399057.3\n'
              'ch0.r=10000.8,10.0012,9.9991,10.0008,10.0003,9999.4\n'
              '$validCh3'
              'ch1.r=9999.2,9.9994,10.0006,10.0001,9.9997,10000.6\n'
              'ch1.raw=6395113.8,3197911.4,-231.5,-3199688.2,-6399884.7\n'
              'ch2.r=10000.1,10.0002,10.0004,9.9998,9.9996,9999.9\n'
              'ch2.raw=6401205.6,3201448.2,1502.8,-3196441.9,-6394203.4\n',
          'inverted polarity',
        );
      });

      test('non-positive resistors invalidate the whole board', () {
        expectInvalid(
          '$testConstantKeys'
              'ch0.r=10000,10,10,0,10,10000\n'
              'ch0.raw=6399057.3,3200621.9,845.2,-3199374.1,-6397331.0\n',
          'non-positive resistors',
        );
      });

      test('a partially-written calibration is invalid flash, not a mix', () {
        // Only ch0 calibrated: the factory calibrates all channels in one
        // document, so a missing channel can only be failed flash.
        expectInvalid('$testConstantKeys$validCh0', 'partial provisioning');
      });

      test('calibration keys without the constant chain are orphaned data', () {
        // No constants: the readings would convert nothing — a fragment of a
        // bad provisioning, not an unprovisioned board (which is EMPTY). The
        // date marker is a calibration key too.
        expectInvalid(validCh0, 'calibration without constants');
        expectInvalid('cal.date=2026-08-08', 'marker without constants');
      });

      test('channel data without the cal.date marker is orphaned data', () {
        // The Factory folder can have no write in flight, so data keys with no
        // marker are corrupt flash, not residue.
        expectInvalid('$testConstantKeys$validCh0', 'no marker');
        expectInvalid(
          '$testConstantKeys${'cal.tool=board_calibration 1.0\n'}',
          'metadata without marker',
        );
      });
    });

    group('BoardCalibration cal metadata', () {
      // All four channels must carry valid data wherever the cal.date marker
      // is present (a group is whole or invalid).
      const channelData =
          'ch0.r=10000,10,10,10,10,10000\n'
          'ch0.raw=6000000,3000000,0,-3000000,-6000000\n'
          'ch1.r=10000,10,10,10,10,10000\n'
          'ch1.raw=6000000,3000000,0,-3000000,-6000000\n'
          'ch2.r=10000,10,10,10,10,10000\n'
          'ch2.raw=6000000,3000000,0,-3000000,-6000000\n'
          'ch3.r=10000,10,10,10,10,10000\n'
          'ch3.raw=6000000,3000000,0,-3000000,-6000000\n';
      const doc =
          '''
  K3CAL1
  adc_fsr=1.2,nominal
  exc=4.53,nominal
  afe_gain=101,nominal
  cal.date=2026-08-08T01:35:40+00:00
  cal.board=calboard-fw 1.2.1
  cal.tool=board_calibration 1.0
  cal.origin=factory
  cal.temp=29.1,28.4
  cal.adc=1,1,1,1
  $channelData${''}END
  ''';

      ProvisionedBoardCalibration parse(String text) =>
          boardFromDoc(text, pgaGains: testGains)
              as ProvisionedBoardCalibration;

      test('present keys parse; absent keys are null', () {
        final board = parse(doc);
        final group = board.calGroup!;
        expect(group.boardId, 'calboard-fw 1.2.1');
        expect(group.tool, 'board_calibration 1.0');
        expect(group.origin, 'factory');
        expect(group.tempsC!.dut, closeTo(29.1, 1e-12));
        expect(group.tempsC!.calBoard, closeTo(28.4, 1e-12));
        expect(group.adcGains, [1.0, 1.0, 1.0, 1.0]);

        // A document from before these keys existed parses them as absent.
        final older = parse(testConstantKeys);
        expect(older.calGroup, isNull);
      });

      test('malformed numeric metadata is invalid, not absent', () {
        // Marker and channel data present, so the only defect is the metadata
        // itself.
        expect(
          () => parse(
            '$testConstantKeys${'cal.date=2026-01-01\n'}$channelData'
            '${'cal.temp=hot\ncal.adc=1,1\n'}',
          ),
          throwsFormatException,
        );
      });

      test(
        'adcConfigDrifted compares cal-time gains to the runtime readback',
        () {
          ProvisionedBoardCalibration gains(String text, List<double> pga) =>
              boardFromDoc(text, pgaGains: pga) as ProvisionedBoardCalibration;
          expect(gains(doc, const [1, 1, 1, 1]).adcConfigDrifted, isFalse);
          expect(gains(doc, const [32, 1, 1, 1]).adcConfigDrifted, isTrue);
          // No cal.adc key: unknown, never a verdict.
          expect(
            gains(testConstantKeys, const [1, 1, 1, 1]).adcConfigDrifted,
            isNull,
          );
        },
      );
    });

    group('LoadCellProfile', () {
      test('kgf per mV/V is capacity over the exact sensitivity', () {
        const cell = LoadCellProfile(capacityKg: 200, sensitivityMvV: 2);
        expect(cell.kgfPerMvV, closeTo(100, 1e-12));
        const cert = LoadCellProfile(capacityKg: 200, sensitivityMvV: 2.02);
        expect(cert.kgfPerMvV, closeTo(200 / 2.02, 1e-12));
      });

      test('json round-trips; unknown keys are ignored', () {
        const cell = LoadCellProfile(
          name: 'Golden cell',
          capacityKg: 100,
          sensitivityMvV: 2.0123,
        );
        expect(LoadCellProfile.fromJson(cell.toJson()), cell);

        final withExtras = Map<String, dynamic>.from(cell.toJson())
          ..['serial'] = 'SN 1234';
        expect(LoadCellProfile.fromJson(withExtras), cell);
      });

      test('generic title renders from values, named title wins', () {
        const generic = LoadCellProfile(capacityKg: 200, sensitivityMvV: 2);
        expect(generic.title, '200 kg · 2 mV/V');
        final named = generic.copyWith(name: 'Reference cell');
        expect(named.title, 'Reference cell');
      });

      test('values line lists the exact mV/V', () {
        const plain = LoadCellProfile(capacityKg: 200, sensitivityMvV: 2);
        expect(plain.valuesLine, '200 kg · 2 mV/V');
        const cert = LoadCellProfile(capacityKg: 200, sensitivityMvV: 2.007);
        expect(cert.valuesLine, '200 kg · 2.007 mV/V');
      });
    });
  });

  /// Tests for [ChannelConverter]: the calibration-bound conversion the whole
  /// app converts through. The load-bearing invariants: the tare point maps
  /// to exactly zero in every unit, availability agrees across the method
  /// family, and the gross inverse round-trips (manual tare entry).
  group('ChannelConverter', () {
    // An affine "device": raw = 412.7 + 3198500 * setpoint.
    const alpha = 412.7;
    const beta = 3198500.0;
    // Pro-like test chain, reproducing the app's former compiled constants.
    const testNominals = ChannelNominals(
      adcFsrV: 1.2,
      afeGain: 101,
      pgaGain: 1,
      excitationV: 4.53,
    );
    const nominalLadder = <double>[10000, 10, 10, 10, 10, 10000];
    final sp = ladderSetpointsMvV(nominalLadder);
    final board = CalibratedChannelBoard(
      resistors: nominalLadder,
      readings: [for (final d in sp) alpha + beta * d],
      nominals: testNominals,
    );
    const nominalBoard = NominalChannelBoard(testNominals);
    const cell = LoadCellProfile(capacityKg: 200, sensitivityMvV: 2);
    final assigned = ChannelConverter(
      ChannelCalibration(board: board, loadCell: cell),
      alpha,
    );
    final bare = ChannelConverter(ChannelCalibration(board: board), alpha);

    group('availability', () {
      test('electrical units convert without a cell; force units do not', () {
        for (final u in [DisplayUnit.mVv, DisplayUnit.mV, DisplayUnit.raw]) {
          expect(bare.netMap(u), isNotNull, reason: u.symbol);
          expect(bare.grossMap(u), isNotNull, reason: u.symbol);
          expect(bare.diffMap(u), isNotNull, reason: u.symbol);
          expect(bare.countQuantum(u), isNotNull, reason: u.symbol);
        }
        for (final u in [
          DisplayUnit.kN,
          DisplayUnit.lbf,
          DisplayUnit.kgf,
          DisplayUnit.n,
        ]) {
          expect(bare.netMap(u), isNull, reason: u.symbol);
          expect(bare.grossMap(u), isNull, reason: u.symbol);
          expect(bare.diffMap(u), isNull, reason: u.symbol);
          expect(bare.rawAtGross(u, 0), isNull, reason: u.symbol);
          expect(assigned.netMap(u), isNotNull, reason: u.symbol);
        }
      });

      test('no nominals: every unit but raw is unavailable', () {
        const noData = ChannelConverter(ChannelCalibration(board: null), 100);
        for (final u in DisplayUnit.values) {
          if (u == DisplayUnit.raw) {
            expect(noData.netMap(u), isNotNull);
          } else {
            expect(noData.netMap(u), isNull, reason: u.symbol);
          }
        }
      });
    });

    group('tare-zero invariant', () {
      test('the tare point converts to exactly zero in every unit', () {
        const tareRaw = 1.23e6;
        for (final cellAssigned in [true, false]) {
          final conv = ChannelConverter(
            ChannelCalibration(
              board: board,
              loadCell: cellAssigned ? cell : null,
            ),
            tareRaw,
          );
          for (final u in DisplayUnit.values) {
            if (conv.netMap(u) == null) continue;
            expect(conv.net(u, tareRaw), 0.0, reason: u.symbol);
          }
        }
      });

      test('the nominal chain reads exactly zero too', () {
        const tareRaw = -4.7e5;
        for (final cellAssigned in [true, false]) {
          final conv = ChannelConverter(
            ChannelCalibration(
              board: nominalBoard,
              loadCell: cellAssigned ? cell : null,
            ),
            tareRaw,
          );
          for (final u in DisplayUnit.values) {
            if (conv.netMap(u) == null) continue;
            expect(conv.net(u, tareRaw), 0.0, reason: u.symbol);
          }
        }
      });

      test('no tare: zero is the map zero point, not zero counts', () {
        final untaRed = ChannelConverter(
          ChannelCalibration(board: board, loadCell: cell),
          null,
        );
        expect(untaRed.net(DisplayUnit.mVv, 0)!.abs(), greaterThan(0));
        expect(untaRed.tareOffset(DisplayUnit.mVv), 0.0);
      });
    });

    group('net conversion', () {
      test('mV/V at a cal point is its setpoint minus the tare point', () {
        expect(
          assigned.net(DisplayUnit.mVv, board.readings[0]),
          closeTo(sp[0], 1e-9),
        );
      });

      test('raw is tare-subtracted counts', () {
        expect(
          assigned.net(DisplayUnit.raw, board.readings[0]),
          closeTo(board.readings[0] - alpha, 1e-9),
        );
      });

      test('mV follows mV/V via the nominal excitation', () {
        // The mV rung rests on the nominal chain: a calibrated board's mV/V
        // map is ratiometric (exact at the cal points), so mV differs from
        // mV/V by exactly the anchor excitation.
        expect(
          assigned.net(DisplayUnit.mV, board.readings[1]),
          closeTo(sp[1] * testNominals.excitationV, 1e-9),
        );
      });

      test('nominal mV matches the nominal chain multiplier', () {
        const nominal = ChannelConverter(
          ChannelCalibration(board: nominalBoard),
          0,
        );
        expect(
          nominal.net(DisplayUnit.mV, 1000),
          closeTo(1000 / testNominals.countsPerMvAtCellOutput, 1e-15),
        );
      });

      test('kgf scales mV/V by capacity/sensitivity; kN by 9.80665e-3', () {
        final rawValue = board.readings[0];
        final kgf = assigned.net(DisplayUnit.kgf, rawValue)!;
        expect(kgf, closeTo(sp[0] * 100, 1e-9)); // 200 kg / 2 mV/V
        expect(
          assigned.net(DisplayUnit.kN, rawValue),
          closeTo(kgf * 9.80665 / 1000, 1e-12),
        );
      });
    });

    group('gross / diff', () {
      test('gross differenced at the tare equals the net converter', () {
        final net = assigned.netMap(DisplayUnit.kgf)!;
        final gross = assigned.grossMap(DisplayUnit.kgf)!;
        for (final rawValue in [alpha, ...board.readings]) {
          expect(gross(rawValue) - gross(alpha), closeTo(net(rawValue), 1e-9));
        }
      });

      test('raw gross is identity', () {
        expect(assigned.gross(DisplayUnit.raw, 1234), 1234);
      });

      test('tareOffset is the gross value at the tare point', () {
        expect(
          assigned.tareOffset(DisplayUnit.kgf),
          closeTo(assigned.gross(DisplayUnit.kgf, alpha)!, 1e-12),
        );
      });

      test('diff is counts over the end-point sensitivity', () {
        final diff = assigned.diffMap(DisplayUnit.mVv)!;
        expect(
          diff(1000),
          closeTo(1000 / board.sensitivityCountsPerMvV, 1e-15),
        );
      });

      test('kgf diff folds in the load cell', () {
        final diff = assigned.diffMap(DisplayUnit.kgf)!;
        expect(
          diff(1000),
          closeTo(1000 / board.sensitivityCountsPerMvV * 100, 1e-12),
        );
      });

      test(
        'netMeanMvVMap matches the net map of a mean (bucket-mean parity)',
        () {
          // The invariant bucketed reductions rely on (see
          // EnvelopeSeries.meanFromMvV): the mV/V mean map must equal the
          // mean of the per-sample net maps -- possible because the net
          // conversion is affine in mV/V. Raws straddle several cal kinks.
          final net = assigned.netMap(DisplayUnit.kgf)!;
          final meanMap = assigned.netMeanMvVMap(DisplayUnit.kgf)!;
          final raws = <double>[
            alpha - 3e6,
            alpha - 1e5,
            alpha + 42.5,
            alpha + 3e6,
            120.0,
          ];
          final meanNet = raws.map(net).reduce((a, b) => a + b) / raws.length;
          final meanMvV =
              raws.map(board.mvVFromRaw).reduce((a, b) => a + b) / raws.length;
          expect(meanMap(meanMvV), closeTo(meanNet, 1e-9));
        },
      );

      test('netMeanMvVMap is unavailable for raw (raw sums are exact)', () {
        expect(assigned.netMeanMvVMap(DisplayUnit.raw), isNull);
      });
    });

    group('gross inverse (manual tare entry)', () {
      test('round-trips through the piecewise board map', () {
        final gross = assigned.grossMap(DisplayUnit.mVv)!;
        for (final rawValue in [alpha, ...board.readings, -3e6]) {
          expect(
            assigned.rawAtGross(DisplayUnit.mVv, gross(rawValue)),
            closeTo(rawValue, 1e-6),
            reason: 'raw $rawValue',
          );
        }
      });

      test('folds in the load cell scale for force units', () {
        final rawValue = board.readings[0];
        expect(
          assigned.rawAtGross(
            DisplayUnit.kgf,
            assigned.gross(DisplayUnit.kgf, rawValue)!,
          ),
          closeTo(rawValue, 1e-6),
        );
      });

      test('nominal chain round-trips', () {
        const nominal = ChannelConverter(
          ChannelCalibration(board: nominalBoard),
          null,
        );
        expect(
          nominal.rawAtGross(
            DisplayUnit.mVv,
            nominal.gross(DisplayUnit.mVv, 1000)!,
          ),
          closeTo(1000, 1e-9),
        );
      });

      test('raw is identity', () {
        expect(assigned.rawAtGross(DisplayUnit.raw, 1234), 1234);
      });
    });

    group('inverted cell', () {
      // Same board, same tare, but the cell's sign flag set: the whole
      // conversion must negate while the physical raw path stays put.
      final inverted = ChannelConverter(
        ChannelCalibration(
          board: board,
          // Only the cell differs from `assigned`: the flag alone must drive
          // the whole sign flip.
          loadCell: const LoadCellProfile(
            capacityKg: 200,
            sensitivityMvV: 2,
            inverted: true,
          ),
        ),
        alpha,
      );

      test('net flips sign in every converted unit; raw stays physical', () {
        final rawValue = board.readings[0];
        for (final u in [
          DisplayUnit.mVv,
          DisplayUnit.mV,
          DisplayUnit.kgf,
          DisplayUnit.lbf,
        ]) {
          expect(
            inverted.net(u, rawValue),
            closeTo(-assigned.net(u, rawValue)!, 1e-9),
            reason: u.symbol,
          );
        }
        expect(
          inverted.net(DisplayUnit.raw, rawValue),
          assigned.net(DisplayUnit.raw, rawValue),
        );
      });

      test('the tare point still converts to exactly zero in every unit', () {
        for (final u in DisplayUnit.values) {
          if (inverted.netMap(u) == null) continue;
          expect(inverted.net(u, alpha), 0.0, reason: u.symbol);
        }
      });

      test('diff and the per-count quantum carry the sign', () {
        expect(
          inverted.diffMap(DisplayUnit.kgf)!(1000),
          closeTo(-assigned.diffMap(DisplayUnit.kgf)!(1000), 1e-12),
        );
        expect(inverted.countQuantum(DisplayUnit.kgf)!.isNegative, isTrue);
      });

      test('the gross inverse round-trips through the flipped scale', () {
        final rawValue = board.readings[1];
        expect(
          inverted.rawAtGross(
            DisplayUnit.kgf,
            inverted.gross(DisplayUnit.kgf, rawValue)!,
          ),
          closeTo(rawValue, 1e-6),
        );
      });
    });
  });

  /// Tests for the rig-slot model and the flash document parse
  /// ([DeviceFlash.parse] / [RigSlots.fromKv] / [RigSlots.toKv]), fed by the
  /// same fixture the demo and mock devices serve.
  group('RigSlots', () {
    group('DeviceFlash.parse (fixture doc)', () {
      final flash = flashFromDoc(
        demoBoardCalibrationDoc,
        pgaGains: const [1, 1, 1, 1],
      );
      final board = flash.board as ProvisionedBoardCalibration;

      test('board channels are factory-calibrated', () {
        expect(board.channels.where((c) => c.isCalibrated), hasLength(4));
        expect(board.calGroup!.date, '2026-07-20');
      });

      test('slots parse with names and exact sensitivities', () {
        final slots = flash.slots;
        expect(slots[0]?.name, 'Thrust cell');
        expect(slots[0]?.capacityKg, 200);
        expect(slots[0]?.sensitivityMvV, closeTo(1.9993, 1e-12));

        expect(slots[1]?.name, 'Break jig');
        expect(slots[2]?.name, ''); // unnamed cell on CH 2
        expect(slots[2]?.capacityKg, 100);
        expect(slots[3], isNull); // CH 3 empty
        expect(slots[4]?.name, 'Spare 50'); // a spare
        for (int i = 5; i < kRigSlotCount; ++i) {
          expect(slots[i], isNull, reason: 'slot $i empty');
        }
      });

      test('channel cells and titles come from the first four slots', () {
        final cells = flash.slots.channelCells;
        expect(cells[0]?.name, 'Thrust cell');
        expect(cells[3], isNull);
        expect(flash.slots.channelTitles, [
          'Thrust cell',
          'Break jig',
          'CH 2 · 100 kg · 2 mV/V',
          'CH 3',
        ]);
      });
    });

    group('RigSlots kv round-trip', () {
      test('toKv(fromKv(x)) reproduces the slots', () {
        final flash = flashFromDoc(
          demoBoardCalibrationDoc,
          pgaGains: const [1, 1, 1, 1],
        );
        final kv = flash.slots.toKv();
        // Integral values emit without a fraction: an unchanged rig diffs
        // clean against the fixture's factory-written values.
        expect(kv['lc0.cap'], '200');
        expect(kv['lc0.sens'], '1.9993');
        expect(kv['lc2.sens'], '2');

        final reparsed = RigSlots.fromKv(kv);
        for (int i = 0; i < kRigSlotCount; ++i) {
          expect(reparsed[i], flash.slots[i], reason: 'slot $i');
        }
      });

      test('names flatten newlines and survive an equals sign', () {
        final slots = RigSlots.empty().withSlot(
          0,
          const LoadCellProfile(
            name: 'a=b\nc',
            capacityKg: 100,
            sensitivityMvV: 2,
          ),
        );
        final kv = slots.toKv();
        expect(kv['lc0.name'], 'a=b c');
        expect(RigSlots.fromKv(kv)[0]?.name, 'a=b c');
      });

      test('the invert key round-trips, emitted only when set', () {
        const flipped = LoadCellProfile(
          name: 'Upside-down',
          capacityKg: 50,
          sensitivityMvV: 2,
          inverted: true,
        );
        const plain = LoadCellProfile(
          name: 'Plain',
          capacityKg: 50,
          sensitivityMvV: 2,
        );
        final slots = RigSlots.empty().withSlot(0, flipped).withSlot(1, plain);
        final kv = slots.toKv();
        expect(kv['lc0.inv'], '1');
        expect(kv.containsKey('lc1.inv'), isFalse);

        final reparsed = RigSlots.fromKv(kv);
        expect(reparsed[0], flipped);
        expect(reparsed[1], plain);
      });

      test('an inv key alone does not populate a slot', () {
        // The populated-slot rule is unchanged: only cap+sens do. The orphaned
        // key stays in the KVS snapshot and the next save DELs it (it is a
        // known slot key — see rigSlotKeys).
        expect(RigSlots.fromKv(const {'lc3.inv': '1'})[3], isNull);
      });

      test('unknown keys are ignored, never re-emitted', () {
        // Keys the model doesn't know (another tool's metadata) parse away;
        // the slots' kv map can only ever name slot keys.
        const withExtras =
            'hw.rev=3\nfuture.tooling=keep me\n'
            'lc0.cap=100\nlc0.sens=2';
        final flash = flashFromDoc(withExtras, pgaGains: const [1, 1, 1, 1]);
        expect(flash.slots[0]?.capacityKg, 100);
        expect(flash.board, isA<UnprovisionedBoardCalibration>());
        expect(
          flash.slots.toKv().keys.every((k) => k.startsWith('lc')),
          isTrue,
        );
      });
    });

    group('RigSlots lenient parse', () {
      test('a degenerate slot reads as empty, not as invalid flash', () {
        // The app owns the slot keys, so a bad state reads as "no cell": force
        // units report unavailable (visible), the raw values stay in the KVS
        // snapshot, and a save reconciles the device (see RigSlots.fromKv).
        for (final kv in [
          const {'lc0.cap': '-5', 'lc0.sens': '2'}, // non-positive cap
          const {'lc0.cap': '100'}, // sens missing
          const {'lc0.sens': 'abc'}, // unparseable sens
          const {'lc0.cap': 'NaN', 'lc0.sens': '2'}, // parses, not finite
          const {'lc0.name': 'orphaned name'}, // name without values
        ]) {
          final slots = RigSlots.fromKv(kv);
          expect(slots[0], isNull, reason: '$kv');
        }
        // The neighbouring slots are unaffected.
        final slots = RigSlots.fromKv(const {
          'lc0.sens': 'abc',
          'lc1.cap': '500',
          'lc1.sens': '2',
        });
        expect(slots[0], isNull);
        expect(slots[1]?.capacityKg, 500);
      });

      test('withSwap exchanges two slots and nothing else', () {
        RigSlots fill() => RigSlots([
          for (int i = 0; i < kRigSlotCount; ++i)
            LoadCellProfile(name: 'c$i', capacityKg: 100, sensitivityMvV: 2),
        ]);
        final swapped = fill().withSwap(0, 2);
        expect(
          [for (int i = 0; i < 4; ++i) swapped[i]?.name],
          ['c2', 'c1', 'c0', 'c3'],
        );
        final back = swapped.withSwap(2, 0);
        expect(back, fill());
      });

      test('withSwap onto an empty slot is a move', () {
        const cell = LoadCellProfile(
          name: 'A',
          capacityKg: 100,
          sensitivityMvV: 2,
        );
        final slots = RigSlots.empty().withSlot(0, cell);
        final moved = slots.withSwap(0, 5);
        expect(moved[0], isNull);
        expect(moved[5]?.name, 'A');
      });
    });
  });
}
