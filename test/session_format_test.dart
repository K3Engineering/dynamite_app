import 'dart:async';
import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:fake_async/fake_async.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:dynamite_app/models/channel_calibration.dart';
import 'package:dynamite_app/models/device_flash.dart';
import 'package:dynamite_app/services/live_session_writer.dart';
import 'package:dynamite_app/services/session_data.dart';
import 'package:dynamite_app/services/session_id.dart';
import 'package:dynamite_app/services/session_journal.dart';
import 'package:dynamite_app/services/session_preparation.dart';
import 'package:dynamite_app/services/sink_worker_transport.dart';

Uint8List concatBytes(List<List<int>> parts) {
  var total = 0;
  for (final p in parts) {
    total += p.length;
  }
  final out = Uint8List(total);
  var offset = 0;
  for (final p in parts) {
    out.setRange(offset, offset + p.length, p);
    offset += p.length;
  }
  return out;
}

/// A scripted worker double: records posts, captures the transport's
/// listeners, and lets each test drive acks/errors/terminations by hand.
class _FakeHandle implements SinkWorkerHandle {
  @override
  late void Function(SinkWorkerAck ack) onMessage;

  @override
  late void Function() onError;

  @override
  late void Function() onProtocolError;

  final List<SinkWorkerRequest> posts = [];
  int terminates = 0;

  /// When set, [post] throws this instead of recording.
  Error? errorOnPost;

  @override
  void post(SinkWorkerRequest request) {
    final error = errorOnPost;
    if (error != null) throw error;
    posts.add(request);
  }

  @override
  void terminate() => terminates++;

  void ackOk(int seq, {Object? result, Uint8List? bytes}) =>
      onMessage(SinkWorkerAck.ok(seq, result: result, bytes: bytes));

  void ackError(int seq, String message) =>
      onMessage(SinkWorkerAck.opError(seq, message));
}

void main() {
  /// The session journal (session_journal.dart): a strict line-1 header, whole
  /// -snapshot edit lines with last-complete-line-wins, append-only damage
  /// shapes (torn meta, torn edits) and the byte offsets the append
  /// discipline needs.
  group('SessionJournal', () {
    final meta = SessionMeta(
      name: 'lift 1',
      sampleRate: 1000,
      channelCount: 4,
      channelLabels: const ['a', 'b', 'c', 'd'],
      tares: const [null, 12.5, -3.25, null],
      calibration: const [
        ChannelCalibration(board: null),
        ChannelCalibration(board: null),
        ChannelCalibration(board: null),
        ChannelCalibration(board: null),
      ],
      displayUnit: .kgf,
      deviceInfo: const {'model': 'dyna-1', 'fw': '1.2.3'},
      deviceKvs: KvsSnapshot(
        factory: const {'adc_fsr': '1.2,nominal'},
        user: const {'lc0.cap': '200'},
      ),
      recordedAt: '2026-08-28T14:30:12.345+02:00',
      ssnOrigin: 98765,
      visibleChannels: const [true, false, true, true],
    );

    const edit1 = SessionEdit(
      name: 'lift 1 (edited)',
      notes: 'nailed it',
      visibleChannels: [false, true, true, true],
    );
    const edit2 = SessionEdit(
      name: 'lift 1 (v2)',
      notes: 'second thoughts',
      visibleChannels: [true, true, true, true],
    );

    group('SessionMeta strict parse', () {
      test('round-trips every field', () {
        final journal = parseSessionJournal(encodeSessionMeta(meta));
        expect(journal.meta.name, meta.name);
        expect(journal.meta.sampleRate, meta.sampleRate);
        expect(journal.meta.channelCount, meta.channelCount);
        expect(journal.meta.channelLabels, meta.channelLabels);
        expect(journal.meta.tares, meta.tares);
        expect(journal.meta.displayUnit, meta.displayUnit);
        expect(journal.meta.deviceInfo, meta.deviceInfo);
        expect(journal.meta.deviceKvs!.factory, meta.deviceKvs!.factory);
        expect(journal.meta.deviceKvs!.user, meta.deviceKvs!.user);
        expect(journal.meta.recordedAt, meta.recordedAt);
        expect(journal.meta.ssnOrigin, meta.ssnOrigin);
        expect(journal.meta.visibleChannels, meta.visibleChannels);
        expect(journal.edit, isNull);
        expect(journal.completeBytes, encodeSessionMeta(meta).length);
      });

      test('null deviceKvs round-trips as null', () {
        const bare = SessionMeta(
          name: '',
          sampleRate: 500,
          channelCount: 4,
          channelLabels: ['a', 'b', 'c', 'd'],
          tares: [null, null, null, null],
          calibration: [
            ChannelCalibration(board: null),
            ChannelCalibration(board: null),
            ChannelCalibration(board: null),
            ChannelCalibration(board: null),
          ],
          displayUnit: .mVv,
          deviceInfo: {},
          recordedAt: '2026-08-28T14:30:12.345Z',
          ssnOrigin: 0,
          visibleChannels: [true, true, true, true],
        );
        expect(
          parseSessionJournal(encodeSessionMeta(bare)).meta.deviceKvs,
          isNull,
        );
      });

      Map<String, dynamic> metaJson([void Function(Map<String, dynamic>)? f]) {
        final json = Map<String, dynamic>.from(
          jsonDecode(jsonEncode(meta.toJson())) as Map<String, dynamic>,
        );
        f?.call(json);
        return json;
      }

      void dropDeviceKvs(Map<String, dynamic> json) {
        json.remove('deviceKvs');
      }

      test('deviceKvs is additive and strict when present', () {
        final legacy = parseSessionJournal(
          utf8.encode('${jsonEncode(metaJson(dropDeviceKvs))}\n'),
        );
        expect(legacy.meta.deviceKvs, isNull);

        final snapshot = KvsSnapshot(
          factory: const {'charging': 'enabled'},
          user: const {'lc0.cap': '200'},
        );
        final journal = parseSessionJournal(
          utf8.encode(
            '${jsonEncode(metaJson((j) => j['deviceKvs'] = snapshot.toJson()))}\n',
          ),
        );
        expect(journal.meta.deviceKvs!.factory, snapshot.factory);
        expect(journal.meta.deviceKvs!.user, snapshot.user);

        final bad = jsonEncode(
          metaJson(
            (j) => j['deviceKvs'] = {
              'factory': <Object?>[],
              'user': <String, String>{},
            },
          ),
        );
        expect(
          () => parseSessionJournal(utf8.encode('$bad\n')),
          throwsFormatException,
        );
      });

      test('rejects a different version', () {
        final bad = jsonEncode(metaJson((j) => j['version'] = 2));
        expect(
          () => parseSessionJournal(utf8.encode('$bad\n')),
          throwsFormatException,
        );
      });

      test('rejects wrong types and wrong list lengths', () {
        for (final mutate in <void Function(Map<String, dynamic>)>[
          (Map<String, dynamic> j) => j['sampleRate'] = 0,
          (Map<String, dynamic> j) => j['sampleRate'] = '1000',
          (Map<String, dynamic> j) => j['channelCount'] = 0,
          (Map<String, dynamic> j) => j['channelLabels'] = ['a'],
          (Map<String, dynamic> j) => j['tares'] = [null, 'x', null, null],
          (Map<String, dynamic> j) =>
              j['calibration'] = <Map<String, dynamic>>[],
          (Map<String, dynamic> j) => j['visibleChannels'] = [1, 2, 3, 4],
          (Map<String, dynamic> j) => j['displayUnit'] = '',
          (Map<String, dynamic> j) => j['displayUnit'] = 'kg', // not a unit
          (Map<String, dynamic> j) => j['deviceInfo'] = 'nope',
          (Map<String, dynamic> j) => j['recordedAt'] = '',
          (Map<String, dynamic> j) => j['recordedAt'] = 'yesterday', // no ISO
          (Map<String, dynamic> j) => j['ssnOrigin'] = 1.5,
        ]) {
          final bad = jsonEncode(metaJson(mutate));
          expect(
            () => parseSessionJournal(utf8.encode('$bad\n')),
            throwsFormatException,
            reason: 'mutation should fail: $bad',
          );
        }
      });

      test('unknown keys are ignored', () {
        final json = jsonEncode(metaJson((j) => j['futureField'] = {'x': 1}));
        expect(
          parseSessionJournal(utf8.encode('$json\n')).meta.name,
          meta.name,
        );
      });

      test('damaged line 1 throws', () {
        expect(
          () => parseSessionJournal(utf8.encode('not json\n')),
          throwsFormatException,
        );
        expect(
          () => parseSessionJournal(utf8.encode('[1,2]\n')),
          throwsFormatException,
        );
        expect(
          () => parseSessionJournal(utf8.encode('{"version":1\n')),
          throwsFormatException,
        );
        expect(
          () => parseSessionJournal(utf8.encode('')),
          throwsFormatException,
        );
      });
    });

    group('edits', () {
      test('the last complete edit line wins', () {
        final bytes = concatBytes([
          encodeSessionMeta(meta),
          encodeSessionEdit(edit1),
          encodeSessionEdit(edit2),
        ]);
        final journal = parseSessionJournal(bytes);
        expect(journal.edit!.name, edit2.name);
        expect(journal.edit!.notes, edit2.notes);
        expect(journal.effectiveEdit.name, edit2.name);
      });

      test('no edit line: effective state falls back to the meta', () {
        final journal = parseSessionJournal(encodeSessionMeta(meta));
        expect(journal.effectiveEdit.name, meta.name);
        expect(journal.effectiveEdit.notes, '');
        expect(journal.effectiveEdit.visibleChannels, meta.visibleChannels);
      });

      test('a torn trailing edit loses only that edit', () {
        final torn = utf8.encode('{"name":"hal');
        final bytes = concatBytes([
          encodeSessionMeta(meta),
          encodeSessionEdit(edit1),
          torn,
        ]);
        final journal = parseSessionJournal(bytes);
        expect(journal.edit!.name, edit1.name);
        expect(
          journal.completeBytes,
          encodeSessionMeta(meta).length + encodeSessionEdit(edit1).length,
        );
      });

      test('a complete malformed edit line is corruption, not a tear', () {
        // Newline-terminated garbage is persisted corruption: the write path
        // appends whole lines, so a complete line that fails to parse must
        // fail loudly instead of silently keeping the preceding edit.
        final bytes = concatBytes([
          encodeSessionMeta(meta),
          utf8.encode('garbage\n'),
          encodeSessionEdit(edit1),
        ]);
        expect(() => parseSessionJournal(bytes), throwsFormatException);
      });
    });

    group('non-ASCII content', () {
      test(
        'byte offsets stay correct with multi-byte UTF-8 in names/notes',
        () {
          const foreignMeta = SessionMeta(
            name: 'Seßión ünïcode',
            sampleRate: 1000,
            channelCount: 4,
            channelLabels: ['a', 'b', 'c', 'd'],
            tares: [null, null, null, null],
            calibration: [
              ChannelCalibration(board: null),
              ChannelCalibration(board: null),
              ChannelCalibration(board: null),
              ChannelCalibration(board: null),
            ],
            displayUnit: .kgf,
            deviceInfo: {'note': 'mañana'},
            recordedAt: '2026-08-28T14:30:12.345Z',
            ssnOrigin: 1,
            visibleChannels: [true, true, true, true],
          );
          const foreignEdit = SessionEdit(
            name: 'grüße goß',
            notes: 'héllo wörld ü',
            visibleChannels: [true, true, true, true],
          );
          final bytes = concatBytes([
            encodeSessionMeta(foreignMeta),
            encodeSessionEdit(foreignEdit),
          ]);
          final journal = parseSessionJournal(bytes);
          expect(journal.edit!.notes, foreignEdit.notes);
          expect(journal.completeBytes, bytes.length);
        },
      );
    });
  });

  /// Raw-session codec and its fused graph-data preparation: the 24-bit packing
  /// contract, whole-frame gap sentinels, and reconstruction of held channel
  /// values plus their aggregates.
  group('SessionChunkCodec', () {
    const channels = 4;
    const codec = SessionChunkCodec(channels);

    Uint8List packFrames(List<List<int>> frames) =>
        codec.pack(frames.length, (s, ch) => frames[s][ch]);

    SessionData decode(Uint8List bytes) => decodeAndPrepareSession(
      codec: codec,
      bytes: bytes,
      calibrations: List.filled(
        channels,
        const ChannelCalibration(board: null),
      ),
      sampleRate: 1000,
      tares: List.filled(channels, null),
      ssnOrigin: 0,
    );

    group('pack enforces the 24-bit contract', () {
      test('accepts the boundary values', () {
        final bytes = packFrames([
          [SessionChunkCodec.maxAdcValue, SessionChunkCodec.minAdcValue, 0, 1],
        ]);
        final view = ByteData.sublistView(bytes);
        expect(view.getInt32(0, Endian.little), SessionChunkCodec.maxAdcValue);
        expect(view.getInt32(4, Endian.little), SessionChunkCodec.minAdcValue);
      });

      test('rejects values outside the ADC range — encoder bug', () {
        expect(
          () => packFrames([
            [SessionChunkCodec.maxAdcValue + 1, 0, 0, 0],
          ]),
          throwsArgumentError,
        );
        expect(
          () => packFrames([
            [0, 0, 0, SessionChunkCodec.minAdcValue - 1],
          ]),
          throwsArgumentError,
        );
        // The sentinel in particular must never be packable as a real value.
        expect(
          () => packFrames([
            [SessionChunkCodec.gapSentinel, 0, 0, 0],
          ]),
          throwsArgumentError,
        );
      });
    });

    group('gap sentinels', () {
      final frames = [
        [10, 20, 30, 40],
        [11, 21, 31, 41], // gap
        [12, 22, 32, 42], // gap
        [13, 23, 33, 43],
        [14, 24, 34, 44], // gap
      ];

      test('fused preparation recovers gaps and hold-fills channels', () {
        final bytes = packFrames(frames);
        codec.fillGapSentinels(bytes, [(1, 3), (4, 5)]);
        final decoded = decode(bytes);

        expect(decoded.gaps.rangesIn(0, 5).toList(), [(1, 3), (4, 5)]);
        // Gap frames hold the previous real value (frame 0 at first; the
        // last real frame 3 for the second gap).
        for (int ch = 0; ch < channels; ch++) {
          expect(decoded.channels[ch][1], frames[0][ch]);
          expect(decoded.channels[ch][2], frames[0][ch]);
          expect(decoded.channels[ch][4], frames[3][ch]);
        }
        // Real frames round-trip exactly.
        for (final s in [0, 3]) {
          for (int ch = 0; ch < channels; ch++) {
            expect(decoded.channels[ch][s], frames[s][ch]);
          }
        }
      });

      test('a gap running to the last frame closes at the frame count', () {
        final bytes = packFrames(frames);
        codec.fillGapSentinels(bytes, [(3, 5)]);
        expect(decode(bytes).gaps.rangesIn(0, 5).toList(), [(3, 5)]);
      });

      test('adjacent gap ranges merge in the decoded GapList', () {
        final bytes = packFrames(frames);
        codec.fillGapSentinels(bytes, [(1, 2), (2, 4)]);
        expect(decode(bytes).gaps.rangesIn(0, 5).toList(), [(1, 4)]);
      });

      test('trailing partial bytes throw — a torn tail is damage', () {
        final bytes = Uint8List.fromList([
          ...packFrames(frames.sublist(0, 2)),
          1,
          2,
          3,
        ]);
        expect(() => decode(bytes), throwsStateError);
      });

      test('a non-sentinel value outside the ADC range throws', () {
        final bytes = packFrames(frames);
        ByteData.sublistView(bytes)
            .setInt32(8, SessionChunkCodec.maxAdcValue + 1, Endian.little);
        expect(() => decode(bytes), throwsStateError);

        final bytes2 = packFrames(frames);
        ByteData.sublistView(bytes2)
            .setInt32(4, SessionChunkCodec.minAdcValue - 1, Endian.little);
        expect(() => decode(bytes2), throwsStateError);
      });

      test('a sentinel first frame throws — hold-fill has no predecessor', () {
        final bytes = packFrames(frames);
        codec.fillGapSentinels(bytes, [(0, 1)]);
        expect(() => decode(bytes), throwsStateError);
      });

      test('a frame mixing sentinel and real values throws', () {
        final bytes = packFrames(frames);
        ByteData.sublistView(bytes)
            .setInt32(0, SessionChunkCodec.gapSentinel, Endian.little);
        expect(() => decode(bytes), throwsStateError);
      });

      test('fillGapSentinels validates its ranges', () {
        final bytes = packFrames(frames);
        expect(() => codec.fillGapSentinels(bytes, [(4, 6)]), throwsRangeError);
        expect(() => codec.fillGapSentinels(bytes, [(2, 2)]), throwsRangeError);
        expect(
          () => codec.fillGapSentinels(bytes, [(-1, 1)]),
          throwsRangeError,
        );
      });
    });
  });

  /// Session ids (session_id.dart): fixed-width timestamp + random suffix —
  /// lexical order is chronological order, uniqueness is the suffix's job.
  group('SessionId', () {
    final shape = RegExp(r'^\d{4}-\d{2}-\d{2}T\d{2}-\d{2}-\d{2}-[a-z0-9]{4}$');

    test('matches the fixed-width layout at the example instant', () {
      final id = newSessionId(
        at: DateTime(2026, 8, 28, 14, 30, 12, 345),
        random: Random(7),
      );
      expect(id, matches(shape));
      expect(id, startsWith('2026-08-28T14-30-12-'));
    });

    test('pads every field to its width', () {
      final id = newSessionId(at: DateTime(2027, 1, 2, 3, 4, 5, 6));
      expect(id, startsWith('2027-01-02T03-04-05-'));
    });

    test('lexical order is chronological order', () {
      final rng = Random(1);
      final instants = [
        DateTime(2025, 12, 31, 23, 59, 58),
        DateTime(2025, 12, 31, 23, 59, 59),
        DateTime(2026, 1, 1, 0, 0, 0),
        DateTime(2026, 8, 28, 14, 30, 12),
        DateTime(2026, 8, 28, 14, 30, 13),
        DateTime(2027, 2, 3, 4, 5, 6),
      ];
      final ids = [for (final t in instants) newSessionId(at: t, random: rng)];
      final sorted = List.of(ids)..sort();
      expect(sorted, ids);
    });

    test('same-second creates get distinct ids', () {
      final at = DateTime(2026, 8, 28, 14, 30, 12);
      final ids = {for (int i = 0; i < 100; i++) newSessionId(at: at)};
      expect(ids.length, 100);
    });

    group('sessionIdCreatedAt', () {
      test('round-trips the encoded wall clock', () {
        final at = DateTime(2026, 8, 28, 14, 30, 12);
        expect(sessionIdCreatedAt(newSessionId(at: at)), at);
        expect(
          sessionIdCreatedAt('2027-01-02T03-04-05-x7f2'),
          DateTime(2027, 1, 2, 3, 4, 5),
        );
      });

      test('throws on anything not exactly the id shape', () {
        for (final bad in [
          'junk',
          '2026-08-28T14-30-12', // no suffix
          '2026-08-28T14:30:12-zzzz', // colons
          '2026-8-28T14-30-12-zzzz', // unpadded
          '2026-08-28T14-30-12-ZZZ!', // outside the suffix alphabet
        ]) {
          expect(() => sessionIdCreatedAt(bad), throwsFormatException);
        }
      });
    });
  });

  group('SinkWorkerTransport', () {
    late _FakeHandle handle;
    late SinkWorkerTransport transport;

    setUp(() {
      handle = _FakeHandle();
      transport = SinkWorkerTransport(handle);
    });

    SinkWorkerTransport newTransport({Duration? requestTimeout}) {
      handle = _FakeHandle();
      transport = SinkWorkerTransport(handle, requestTimeout: requestTimeout);
      return transport;
    }

    test(
      'requests post with increasing seq and acks resolve their requester',
      () async {
        final first = transport.request('probe');
        await pumpEventQueue();
        expect(handle.posts.single.seq, 0);
        expect(handle.posts.single.op, 'probe');

        handle.ackOk(0, result: 42);
        final ack = await first;
        expect(ack.result, 42);
        expect(ack.error, isNull);
      },
    );

    test('scalar params and byte payloads ride the request', () async {
      final meta = Uint8List.fromList([1, 2, 3]);
      final data = Uint8List.fromList([4, 5]);
      final pending = transport.request(
        'createSession',
        id: 'some-id',
        intParam: 128,
        bytes: meta,
        bytes2: data,
      );
      await pumpEventQueue();
      expect(handle.posts.single.id, 'some-id');
      expect(handle.posts.single.intParam, 128);
      expect(handle.posts.single.bytes, meta);
      expect(handle.posts.single.bytes2, data);
      handle.ackOk(0);
      await pending;
    });

    test(
      'one request in flight: the next posts only after the first acks',
      () async {
        final first = transport.request('probe');
        var secondRan = false;
        final second = transport
            .request('listDirIds')
            .then((_) => secondRan = true);
        await pumpEventQueue();
        expect(handle.posts.map((r) => r.op), ['probe']);
        expect(secondRan, isFalse);

        handle.ackOk(0);
        await first;
        await pumpEventQueue();
        expect(handle.posts.map((r) => r.op), ['probe', 'listDirIds']);
        handle.ackOk(1);
        await second;
        expect(secondRan, isTrue);
      },
    );

    test(
      'an op-error ack fails its request without latching the transport',
      () async {
        final first = transport.request('delete', id: 'gone');
        await pumpEventQueue();
        handle.ackError(0, 'no sessions root');
        await expectLater(
          first,
          throwsA(
            isA<StateError>().having(
              (e) => e.message,
              'message',
              contains('no sessions root'),
            ),
          ),
        );

        // The chain continues: the next request posts and acks normally.
        final second = transport.request('probe');
        await pumpEventQueue();
        expect(handle.posts, hasLength(2));
        handle.ackOk(1, result: true);
        expect((await second).result, isTrue);
        expect(handle.terminates, 0);
      },
    );

    test('an ack with an unknown seq is ignored', () async {
      handle.ackOk(99, result: 1);
      final pending = transport.request('probe');
      await pumpEventQueue();
      handle.ackOk(0);
      await pending;
    });

    test('request timeout latches: terminate once, pending and future fail with the same error', () {
      fakeAsync((async) {
        newTransport(requestTimeout: const Duration(seconds: 1));
        late Object error1;
        unawaited(
          transport
              .request('append')
              .then<void>((_) {}, onError: (Object e) => error1 = e),
        );
        async.flushMicrotasks();
        async.elapse(const Duration(seconds: 2));
        async.flushMicrotasks();
        expect(
          error1,
          isA<StateError>().having(
            (e) => e.message,
            'message',
            contains('timed out'),
          ),
        );
        expect(handle.terminates, 1);

        // Future requests fail with the latched error without posting.
        late Object error2;
        unawaited(
          transport
              .request('append')
              .then<void>((_) {}, onError: (Object e) => error2 = e),
        );
        async.flushMicrotasks();
        expect(identical(error1, error2), isTrue);
        expect(handle.posts, hasLength(1));
        expect(handle.terminates, 1);
      });
    });

    test('worker error event latches the transport', () async {
      final pending = transport.request('append');
      await pumpEventQueue();
      handle.onError();
      await expectLater(pending, throwsA(isA<StateError>()));
      await expectLater(
        transport.request('append'),
        throwsA(isA<StateError>()),
      );
      expect(handle.terminates, 1);
    });

    test('an undecodable ack latches the transport immediately', () async {
      final pending = transport.request('append');
      await pumpEventQueue();
      handle.onProtocolError();
      await expectLater(
        pending,
        throwsA(
          isA<StateError>().having(
            (e) => e.message,
            'message',
            contains('undecodable ack'),
          ),
        ),
      );
      await expectLater(
        transport.request('append'),
        throwsA(isA<StateError>()),
      );
      expect(handle.terminates, 1);
    });

    test(
      'a throwing post fails that request only; the transport stays live',
      () async {
        handle.errorOnPost = StateError('channel dead');
        await expectLater(
          transport.request('probe'),
          throwsA(isA<StateError>()),
        );
        handle.errorOnPost = null;

        final second = transport.request('probe');
        await pumpEventQueue();
        expect(handle.posts, hasLength(1));
        handle.ackOk(1);
        await second;
        expect(handle.terminates, 0);
      },
    );

    test(
      'terminate closes the transport: pending and future requests fail',
      () async {
        final pending = transport.request('append');
        await pumpEventQueue();
        transport.terminate();
        await expectLater(pending, throwsA(isA<StateError>()));
        await expectLater(
          transport.request('append'),
          throwsA(isA<StateError>()),
        );
        expect(handle.terminates, 1);

        // A second terminate is a no-op on the already-latched transport.
        transport.terminate();
        expect(handle.terminates, 1);
      },
    );

    test('latch fails queued-but-unposted requests too', () async {
      final first = transport.request('a');
      final second = transport.request('b');
      await pumpEventQueue();
      handle.onError();
      await expectLater(first, throwsA(isA<StateError>()));
      await expectLater(second, throwsA(isA<StateError>()));
      expect(handle.posts, hasLength(1)); // b never posted.
    });
  });
}
