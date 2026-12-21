import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:fake_async/fake_async.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:pub_semver/pub_semver.dart' as semver;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:universal_ble/universal_ble.dart';

import 'package:dynamite_app/models/firmware_release.dart';
import 'package:dynamite_app/services/app_events.dart';
import 'package:dynamite_app/services/ble_link_manager.dart';
import 'package:dynamite_app/services/demo_device.dart';
import 'package:dynamite_app/services/device_operation_tracker.dart';
import 'package:dynamite_app/services/device_session_gate.dart';
import 'package:dynamite_app/services/firmware_catalog.dart';
import 'package:dynamite_app/services/firmware_link.dart';
import 'package:dynamite_app/services/firmware_update_service.dart';
import 'package:dynamite_app/services/ota_client.dart';
import 'package:dynamite_app/services/ota_protocol.dart';
import 'package:dynamite_app/services/rig_state.dart';

import '../tool/release_version.dart';
import 'helpers/mockble.dart';

/// A write log entry: which endpoint, the bytes, and whether the write
/// requested no ATT response.
typedef Write = ({String endpoint, Uint8List bytes, bool withoutResponse});

/// A catalog serving a fixed list of releases, whatever the channel.
class _FixedCatalog implements FirmwareCatalog {
  new(this.releases, {this.download});

  final List<FirmwareRelease> releases;
  final Future<Uint8List> Function(FirmwareRelease release)? download;

  @override
  Future<List<FirmwareRelease>> available() async => releases;

  @override
  Future<Uint8List> downloadImage(FirmwareRelease release) {
    final download = this.download;
    if (download != null) return download(release);
    throw UnimplementedError('this test does not download');
  }
}

/// A catalog whose check always fails (fetch trouble).
class _ErrorCatalog implements FirmwareCatalog {
  @override
  Future<List<FirmwareRelease>> available() => throw StateError('fetch failed');

  @override
  Future<Uint8List> downloadImage(FirmwareRelease release) =>
      throw UnimplementedError('tests never download');
}

FirmwareRelease _release(String tag) => FirmwareRelease(
  tag: tag,
  version: tryParseFirmwareVersion(tag) ?? semver.Version(0, 0, 1),
  assetName: 'image.bin',
  size: 1,
  downloadUrl: Uri.parse('https://example.com/$tag.bin'),
  sha256Url: Uri.parse('https://example.com/$tag.sha256'),
);

void main() {
  /// Tests for [OtaClient] against a recorded-closure transport (the client
  /// is transport-injected, so no BLE stack is involved), driven
  /// deterministically with [fakeAsync].
  group('OtaClient', () {
    const chunkSize = 100;
    const ackTimeout = Duration(seconds: 5);

    (OtaClient, List<Write>) wire() {
      final writes = <Write>[];
      final client = OtaClient(
        chunkSize: chunkSize,
        ackTimeout: ackTimeout,
        writeControl: (bytes) async {
          writes.add((
            endpoint: 'control',
            bytes: Uint8List.fromList(bytes),
            withoutResponse: false,
          ));
        },
        writeData: (bytes) async {
          writes.add((
            endpoint: 'data',
            bytes: Uint8List.fromList(bytes),
            withoutResponse: false,
          ));
        },
      );
      return (client, writes);
    }

    void reply(OtaClient client, int opcode) =>
        client.handleNotification(Uint8List.fromList([opcode]));

    /// Capture a future's outcome into [errors] (its value is dropped).
    void track(Future<Object?> f, List<Object> errors) {
      unawaited(f.then((_) {}, onError: (Object e) => errors.add(e)));
    }

    void expectAbort(List<Object> errors) {
      expect(errors, hasLength(1));
      expect(errors.single, isA<OtaFlashException>());
      expect(errors.single.toString(), contains('device disconnected'));
      expect(errors.single.toString(), contains('Reconnect and try again'));
    }

    /// Push [client] through the happy-path handshake: request-ack, done-ack.
    /// Flushes microtasks around each step so awaited writes land.
    void completeHandshake(FakeAsync async, OtaClient client) {
      async.flushMicrotasks();
      reply(client, otaRequestAck);
      // One flush drains the whole chunk loop (every write future completes
      // immediately), landing the DONE write in the log.
      async.flushMicrotasks();
      reply(client, otaDoneAck);
      async.flushMicrotasks();
    }

    test(
      'happy path: handshake order, chunked data, all writes with response',
      () {
        fakeAsync((async) {
          final (client, writes) = wire();
          final errors = <Object>[];
          final image = Uint8List.fromList(List.generate(250, (i) => i & 0xFF));
          final progress = <int>[];
          track(client.flash(image: image, onProgress: progress.add), errors);
          completeHandshake(async, client);

          expect(errors, isEmpty);
          expect(writes.map((w) => w.endpoint).toList(), [
            'control', // REQUEST with the declared size
            'data', 'data', 'data',
            'control', // DONE
          ]);
          expect(writes[0].bytes, encodeOtaRequest(image.length));
          expect(writes[0].withoutResponse, isFalse);
          // 250 bytes at 100-byte chunks: 100 + 100 + 50.
          expect(writes.sublist(1, 4).map((w) => w.bytes.length), [
            100,
            100,
            50,
          ]);
          expect(writes[1].bytes.rangeEquals(0, 100, image), isTrue);
          expect(writes[3].bytes.rangeEquals(0, 50, image, 200), isTrue);
          expect(writes[4].bytes.single, otaDoneOpcode);
          expect(writes[4].withoutResponse, isFalse);
          // Every chunk write was with-response (flow control); none of the
          // data writes set the flag.
          expect(
            writes.where((w) => w.endpoint == 'data'),
            everyElement(
              isA<Write>().having((w) => w.withoutResponse, 'w/o', false),
            ),
          );
          expect(progress, [100, 200, 250]);
        });
      },
    );

    test(
      'a reply sent inside the write (before it resolves) is not dropped',
      () {
        fakeAsync((async) {
          // The device notifies inside its write handler, so each reply can
          // reach the host ahead of the write's completion — the live wait must
          // already be armed when the bytes go out.
          late OtaClient client;
          client = OtaClient(
            chunkSize: chunkSize,
            ackTimeout: ackTimeout,
            writeControl: (bytes) {
              final reply = bytes.first == otaRequestOpcode
                  ? otaRequestAck
                  : otaDoneAck;
              client.handleNotification(Uint8List.fromList([reply]));
              return Future<void>.value();
            },
            writeData: (_) => Future<void>.value(),
          );
          final errors = <Object>[];
          var settled = false;
          track(
            client
                .flash(image: Uint8List(250))
                .whenComplete(() => settled = true),
            errors,
          );
          async.flushMicrotasks();

          expect(settled, isTrue);
          expect(errors, isEmpty);
        });
      },
    );

    test('DONE ACK succeeds when reboot aborts an unsettled write', () {
      fakeAsync((async) {
        final doneWrite = Completer<void>();
        final client = OtaClient(
          chunkSize: chunkSize,
          ackTimeout: ackTimeout,
          writeControl: (bytes) => bytes.first == otaRequestOpcode
              ? Future<void>.value()
              : doneWrite.future,
          writeData: (_) => Future<void>.value(),
        );
        final errors = <Object>[];
        var settled = false;
        track(
          client.flash(image: Uint8List(10)).whenComplete(() => settled = true),
          errors,
        );
        async.flushMicrotasks();
        reply(client, otaRequestAck);
        async.flushMicrotasks();
        reply(client, otaDoneAck);
        async.flushMicrotasks();

        expect(settled, isTrue);
        expect(errors, isEmpty);

        client.abort();
        doneWrite.completeError(StateError('late platform failure'));
        async.flushMicrotasks();
        expect(errors, isEmpty);
      });
    });

    test('a hung control write also fails after the round-trip timeout', () {
      fakeAsync((async) {
        final write = Completer<void>();
        final client = OtaClient(
          chunkSize: chunkSize,
          ackTimeout: ackTimeout,
          writeControl: (bytes) => write.future,
          writeData: (_) => Future<void>.value(),
        );
        final errors = <Object>[];
        track(client.flash(image: Uint8List(10)), errors);
        async.flushMicrotasks();

        async.elapse(ackTimeout);
        expect(errors.single, isA<OtaFlashException>());
        expect(errors.single.toString(), contains('Timed out'));
        expect(async.pendingTimers, isEmpty);
        // The abandoned write retains an error listener after the timeout.
        write.completeError(StateError('late platform failure'));
        async.flushMicrotasks();
        expect(errors, hasLength(1));
      });
    });

    test('REQUEST NAK aborts before any data is written', () {
      fakeAsync((async) {
        final (client, writes) = wire();
        final errors = <Object>[];
        track(client.flash(image: Uint8List(10)), errors);
        async.flushMicrotasks();
        reply(client, otaRequestNak);
        async.flushMicrotasks();

        expect(errors, hasLength(1));
        expect(errors.single, isA<OtaFlashException>());
        expect(writes.where((w) => w.endpoint == 'data'), isEmpty);
      });
    });

    test('DONE NAK reports the integrity rejection', () {
      fakeAsync((async) {
        final (client, _) = wire();
        final errors = <Object>[];
        track(client.flash(image: Uint8List(10)), errors);
        async.flushMicrotasks();
        reply(client, otaRequestAck);
        async.flushMicrotasks();
        reply(client, otaDoneNak);
        async.flushMicrotasks();

        expect(errors, hasLength(1));
        expect(errors.single, isA<OtaFlashException>());
        expect(errors.single.toString(), contains('integrity'));
      });
    });

    test('a reply that never arrives fails the flash after the timeout', () {
      fakeAsync((async) {
        final (client, _) = wire();
        final errors = <Object>[];
        track(client.flash(image: Uint8List(10)), errors);
        async.flushMicrotasks();
        // REQUEST is now outstanding and nothing answers.
        async.elapse(ackTimeout);

        expect(errors, hasLength(1));
        expect(errors.single, isA<OtaFlashException>());
        expect(errors.single.toString(), contains('Timed out'));
      });
    });

    test('a client rejects a second flash without disturbing the first', () {
      fakeAsync((async) {
        final (client, writes) = wire();
        final firstErrors = <Object>[];
        final secondErrors = <Object>[];
        track(client.flash(image: Uint8List(10)), firstErrors);
        async.flushMicrotasks();

        track(client.flash(image: Uint8List(10)), secondErrors);
        async.flushMicrotasks();
        expect(secondErrors.single, isA<StateError>());
        expect(writes.single.endpoint, 'control');

        // The rejected call did not replace the first REQUEST's live wait.
        completeHandshake(async, client);
        expect(firstErrors, isEmpty);
      });
    });

    test('abort before ACK cancels the timer with a control write pending', () {
      fakeAsync((async) {
        final writeGate = Completer<void>();
        final client = OtaClient(
          chunkSize: chunkSize,
          ackTimeout: ackTimeout,
          writeControl: (bytes) => writeGate.future,
          writeData: (_) => Future<void>.value(),
        );
        final errors = <Object>[];
        track(client.flash(image: Uint8List(10)), errors);
        async.flushMicrotasks();
        expect(async.pendingTimers, hasLength(1));

        client.abort();
        async.flushMicrotasks();
        expectAbort(errors);
        expect(async.pendingTimers, isEmpty);

        // Neither timeout nor a late platform error adds another outcome.
        async.elapse(ackTimeout);
        writeGate.completeError(StateError('late platform failure'));
        async.flushMicrotasks();
        expect(errors, hasLength(1));
        expect(async.pendingTimers, isEmpty);
      });
    });

    test('abort fails the live wait', () {
      fakeAsync((async) {
        final (client, _) = wire();
        final errors = <Object>[];
        track(client.flash(image: Uint8List(10)), errors);
        async.flushMicrotasks();
        client.abort();
        async.flushMicrotasks();

        expectAbort(errors);
        expect(async.pendingTimers, isEmpty);
      });
    });

    test('abort settles flash immediately while a data write is pending', () {
      fakeAsync((async) {
        final dataGate = Completer<void>();
        final client = OtaClient(
          chunkSize: chunkSize,
          ackTimeout: ackTimeout,
          writeControl: (bytes) async {},
          writeData: (_) => dataGate.future,
        );
        final errors = <Object>[];
        track(client.flash(image: Uint8List(10)), errors);
        async.flushMicrotasks();
        reply(client, otaRequestAck);
        async.flushMicrotasks();

        client.abort();
        async.flushMicrotasks();
        expectAbort(errors);

        dataGate.complete();
        async.flushMicrotasks();
        expect(errors, hasLength(1));
      });
    });
  });

  group('FirmwareRelease & catalog', () {
    group('identity helpers', () {
      test('describeMatchesTag is the direction-agnostic identity check', () {
        expect(describeMatchesTag('v0.2.0', 'v0.2.0'), isTrue);
        expect(describeMatchesTag('0.2.0', 'v0.2.0'), isTrue);
        expect(describeMatchesTag('v0.2.0-5-g8623578', 'v0.2.0'), isFalse);
        expect(describeMatchesTag('v0.2.0', 'v0.3.0'), isFalse);
      });
    });

    group('flashableReleases', () {
      GithubRelease release(
        String tag, {
        bool draft = false,
        bool prerelease = false,
        List<String>? assets,
        int size = 1024,
      }) => GithubRelease(
        tag: tag,
        draft: draft,
        prerelease: prerelease,
        assets: [
          for (final name
              in assets ??
                  [firmwareImageName(tag), '${firmwareImageName(tag)}.sha256'])
            GithubAsset(
              name: name,
              size: size,
              url: Uri.https('x.test', '/$name'),
            ),
        ],
      );

      List<String> tagsOf(List<GithubRelease> releases) => [
        for (final r in flashableReleases(releases)) r.tag,
      ];

      test('keeps every flashable release, newest first', () {
        expect(
          tagsOf([
            release('v1.9.9'),
            release('v2.0.0-beta.2', prerelease: true),
            release('v2.0.0'),
            release('v2.0.0-beta.10', prerelease: true),
            release('v2.0.0-beta.1', prerelease: true),
            release('v2.0.0-alpha', prerelease: true),
          ]),
          [
            'v2.0.0',
            'v2.0.0-beta.10',
            'v2.0.0-beta.2',
            'v2.0.0-beta.1',
            'v2.0.0-alpha',
            'v1.9.9',
          ],
        );
      });

      test('drafts, unparseable tags, and asset-less releases are skipped', () {
        expect(
          tagsOf([
            release('v9.9.9', draft: true),
            release('nightly'),
            release('v1.2'),
            release('v0.5.0', assets: ['some_other_artifact.zip']),
            release('v0.4.0'),
          ]),
          ['v0.4.0'],
        );
        final only = flashableReleases([release('v0.4.0')]).single;
        expect(only.assetName, 'dynamite-sampler-firmware-release-v0.4.0.bin');
        expect(only.sha256Url.path, endsWith('.bin.sha256'));
      });

      test('skips releases without the .sha256 sidecar', () {
        expect(
          tagsOf([
            release('v0.5.0', assets: [firmwareImageName('v0.5.0')]),
            release('v0.4.0'),
          ]),
          ['v0.4.0'],
        );
      });

      test('one version spelled two ways keeps a total order', () {
        expect(
          tagsOf([release('v1.0.0'), release('1.0.0'), release('v0.9.0')]),
          ['1.0.0', 'v1.0.0', 'v0.9.0'],
        );
      });

      test('build metadata ties still break deterministically by tag', () {
        expect(tagsOf([release('1.0.0+foo'), release('1.0.0')]), [
          '1.0.0',
          '1.0.0+foo',
        ]);
      });
    });

    group('selectFirmwareTarget', () {
      FirmwareRelease release(String tag, {bool prerelease = false}) =>
          flashableRelease(
            GithubRelease(
              tag: tag,
              draft: false,
              prerelease: prerelease,
              assets: [
                for (final name in [
                  firmwareImageName(tag),
                  '${firmwareImageName(tag)}.sha256',
                ])
                  GithubAsset(
                    name: name,
                    size: 1024,
                    url: Uri.https('x.test', '/$name'),
                  ),
              ],
            ),
          )!;

      test('stable skips GitHub prereleases, beta includes them', () {
        final list = [
          release('0.4.0', prerelease: true),
          release('0.3.1'),
          release('0.3.0'),
        ];
        expect(
          selectFirmwareTarget(list, channel: FirmwareChannel.stable)?.tag,
          '0.3.1',
        );
        expect(
          selectFirmwareTarget(list, channel: FirmwareChannel.beta)?.tag,
          '0.4.0',
        );
      });

      test('newest is by version, not by list position', () {
        final list = [
          release('0.3.0'),
          release('0.3.1'),
          release('0.4.0', prerelease: true),
        ];
        expect(
          selectFirmwareTarget(list, channel: FirmwareChannel.stable)?.tag,
          '0.3.1',
        );
        expect(
          selectFirmwareTarget(list, channel: FirmwareChannel.beta)?.tag,
          '0.4.0',
        );
      });

      test('returns null when the channel has nothing', () {
        expect(
          selectFirmwareTarget([
            release('0.4.0', prerelease: true),
          ], channel: FirmwareChannel.stable),
          isNull,
        );
        expect(
          selectFirmwareTarget(const [], channel: FirmwareChannel.beta),
          isNull,
        );
      });
    });

    group('GithubReleaseCatalog.available', () {
      /// One well-formed GitHub release object, assets included.
      Map<String, Object?> releaseJson(
        String tag, {
        List<String>? assets,
        bool prerelease = false,
      }) => {
        'tag_name': tag,
        'draft': false,
        'prerelease': prerelease,
        'assets': [
          for (final name
              in assets ??
                  [firmwareImageName(tag), '${firmwareImageName(tag)}.sha256'])
            {
              'name': name,
              'size': 1024,
              'browser_download_url': 'https://github.com/x/$name',
            },
        ],
      };

      GithubReleaseCatalog catalogReturning(List<Object?> body) =>
          GithubReleaseCatalog(
            client: MockClient(
              (request) async => http.Response(
                jsonEncode(body),
                200,
                headers: {'content-type': 'application/json'},
              ),
            ),
          );

      test('a malformed entry fails the check instead of vanishing', () async {
        // The bad entry is the NEWEST: skipping it would answer "no update"
        // (or offer the older release) with nothing surfaced.
        final catalog = catalogReturning([
          releaseJson('v0.5.0'),
          {'tag_name': 42}, // malformed: tags are strings
        ]);
        await expectLater(
          catalog.available,
          throwsA(
            isA<StateError>().having(
              (e) => e.message,
              'message',
              contains('release #1 is malformed'),
            ),
          ),
        );
      });

      test('returns the flashable releases newest first', () async {
        final catalog = catalogReturning([
          releaseJson('v0.4.0'),
          releaseJson('v0.6.0-beta.1'),
          releaseJson('v0.5.0', assets: const []),
          releaseJson('v0.6.0'),
        ]);
        expect(
          [for (final r in await catalog.available()) r.tag],
          ['v0.6.0', 'v0.6.0-beta.1', 'v0.4.0'],
        );
      });
    });
  });

  /// Tests for [FirmwareUpdateService] against [MockBlePlatform], same
  /// fake-async harness as ble_link_manager_test. The mock device reports
  /// firmware `mock-1.0.0` (a plain git describe, what real firmware
  /// publishes), so every check compares against it.
  group('FirmwareUpdateService', () {
    const deviceId = '2';

    setUp(() {
      SharedPreferences.setMockInitialValues({});
      UniversalBle.setInstance(MockBlePlatform.instance);
      MockBlePlatform.instance.resetKnobs();
    });

    /// Manager + service + maintenance capability + event collector, built
    /// INSIDE the fake clock (the manager's startup timers must belong to it —
    /// see ble_link_manager_test). Mock prefs resolve in microtasks, so a flush
    /// is enough.
    (BleLinkManager, FirmwareUpdateService, LinkMaintenance, List<AppEvent>)
    wire(
      FakeAsync async, {
      FirmwareCatalog? catalog,
      FirmwareImagePicker? pickLocalImage,
      ValueNotifier<bool>? recording,
      DeviceOperationTracker? operations,
    }) {
      SharedPreferences? prefs;
      unawaited(SharedPreferences.getInstance().then((p) => prefs = p));
      async.flushMicrotasks();
      final events = AppEvents();
      final seen = <AppEvent>[];
      final sub = events.stream.listen(seen.add);
      addTearDown(() => unawaited(sub.cancel()));
      final rigAccess = RigState.create(prefs: prefs!, events: events);
      addTearDown(rigAccess.state.dispose);
      final linkAccess = BleLinkManager.create(
        events: events,
        demo: DemoDevice(),
        onDeviceFlash: (_, _, _, _) {},
        onAdcData: (_) {},
        onSampleRate: (_) {},
      );
      final link = linkAccess.link;
      final recordingFlag = recording ?? ValueNotifier<bool>(false);
      if (recording == null) addTearDown(recordingFlag.dispose);
      final gate = DeviceSessionGate(
        recordingChanges: recordingFlag,
        isRecording: () => recordingFlag.value,
        rigMutator: rigAccess.mutator,
        linkMaintenance: linkAccess.maintenance,
        deviceOperations: operations ?? DeviceOperationTracker(),
        connectedDeviceName: () => link.connectedDeviceName,
      );
      addTearDown(gate.dispose);
      final maintenance = gate.maintenance!;
      final service = FirmwareUpdateService(
        prefs: prefs!,
        link: FirmwareLink(
          changes: link,
          connectedDeviceId: () => link.connectedDeviceId,
          connectedDeviceInfo: () => link.connectedDeviceInfo,
          linkIsSimulated: () => link.linkIsSimulated,
        ),
        events: events,
        catalog: catalog ?? _FixedCatalog(const []),
        pickLocalImage: pickLocalImage ?? () async => null,
      );
      // Preparation-only tests must still drain the manager's initial adapter
      // query, or its pending UniversalBle queue entry leaks into the next test.
      async.elapse(MockBlePlatform.hwDelay);
      return (link, service, maintenance, seen);
    }

    /// In-scope link teardown, as ble_link_manager_test's.
    void disconnectElapse(FakeAsync async, BleLinkManager link) {
      MockBlePlatform.instance.hangDisconnect = false;
      unawaited(link.disconnectSelectedDevice());
      async.elapse(const Duration(seconds: 4));
    }

    test('a connect auto-check against a plain-describe device completes', () {
      fakeAsync((async) {
        final (link, service, _, seen) = wire(async);
        service.catalog = _FixedCatalog([_release('mock-1.0.0')]);

        unawaited(link.connectToDevice(deviceId));
        async.elapse(const Duration(seconds: 4));

        // The regression guard: a check used to park in CheckNeverRan when the
        // firmware-revision string carried no `<board>|` prefix.
        final state = service.checkState;
        expect(state, isA<CheckOk>());
        expect((state as CheckOk).result.installedDescribe, 'mock-1.0.0');
        expect(seen, isEmpty);

        disconnectElapse(async, link);
      });
    });

    test('a noted flash tag publishes a verified event on the next check', () {
      fakeAsync((async) {
        final (link, service, _, seen) = wire(async);
        service.catalog = _FixedCatalog([_release('mock-1.0.0')]);

        unawaited(link.connectToDevice(deviceId));
        async.elapse(const Duration(seconds: 4));
        // The connect's auto-check ran and the device matches the target:
        // nothing to say.
        expect(service.checkState, isA<CheckOk>());
        expect(seen, isEmpty);

        service.noteFlashAccepted(deviceId: deviceId, tag: 'mock-1.0.0');
        disconnectElapse(async, link);
        unawaited(link.connectToDevice(deviceId));
        async.elapse(const Duration(seconds: 4));

        // The reconnect's check confirmed the flashed tag — exactly once
        // (the pend is consumed).
        expect(seen.whereType<FirmwareFlashVerified>(), hasLength(1));
        disconnectElapse(async, link);
        unawaited(link.connectToDevice(deviceId));
        async.elapse(const Duration(seconds: 4));
        expect(seen.whereType<FirmwareFlashVerified>(), hasLength(1));

        disconnectElapse(async, link);
      });
    });

    test('a flash the device does not confirm leaves the check differing', () {
      fakeAsync((async) {
        final (link, service, _, seen) = wire(async);
        service.catalog = _FixedCatalog([_release('v9.9.9')]);

        unawaited(link.connectToDevice(deviceId));
        async.elapse(const Duration(seconds: 4));
        // Installed mock-1.0.0 vs target v9.9.9: the check differs, which is
        // what the persistent update indicators render.
        final first = service.checkState;
        expect(first, isA<CheckOk>());
        expect((first as CheckOk).result.differsFromDevice, isTrue);

        // Flashed v9.9.9 but the rebooted device still reports mock-1.0.0: the
        // rollback path — pend consumed, the check still differs, and NEVER a
        // verification.
        service.noteFlashAccepted(deviceId: deviceId, tag: 'v9.9.9');
        disconnectElapse(async, link);
        unawaited(link.connectToDevice(deviceId));
        async.elapse(const Duration(seconds: 4));
        expect(seen.whereType<FirmwareFlashVerified>(), isEmpty);
        final second = service.checkState;
        expect(second, isA<CheckOk>());
        expect((second as CheckOk).result.differsFromDevice, isTrue);

        disconnectElapse(async, link);
      });
    });

    test('a noted flash verifies only against the flashed device', () {
      fakeAsync((async) {
        final (link, service, _, seen) = wire(async);
        service.catalog = _FixedCatalog([_release('mock-1.0.0')]);

        unawaited(link.connectToDevice(deviceId));
        async.elapse(const Duration(seconds: 4));

        // Flashed '2', then a different board running the same release
        // connects: no verification, and the pend survives.
        service.noteFlashAccepted(deviceId: deviceId, tag: 'mock-1.0.0');
        disconnectElapse(async, link);
        unawaited(link.connectToDevice('4'));
        async.elapse(const Duration(seconds: 4));
        expect(service.checkState, isA<CheckOk>());
        expect(seen.whereType<FirmwareFlashVerified>(), isEmpty);

        // The flashed board reconnects: verified once.
        disconnectElapse(async, link);
        unawaited(link.connectToDevice(deviceId));
        async.elapse(const Duration(seconds: 4));
        expect(seen.whereType<FirmwareFlashVerified>(), hasLength(1));

        disconnectElapse(async, link);
      });
    });

    test('a failed re-check erases the previous result', () {
      fakeAsync((async) {
        final (link, service, _, seen) = wire(async);
        service.catalog = _FixedCatalog([_release('mock-1.0.0')]);

        unawaited(link.connectToDevice(deviceId));
        async.elapse(const Duration(seconds: 4));
        expect(service.checkState, isA<CheckOk>());

        service.catalog = _ErrorCatalog();
        unawaited(service.checkForUpdates());
        async.flushMicrotasks();
        expect(service.checkState, isA<CheckFailed>());
        expect(seen, isEmpty);

        disconnectElapse(async, link);
      });
    });

    void expectFlashFailed(FirmwareUpdateService service, String message) {
      expect(service.flashInProgress.value, isFalse);
      expect(
        service.flashState,
        isA<FlashFailed>().having(
          (state) => '${state.error}',
          'error',
          contains(message),
        ),
      );
    }

    test('a demo connection is explicitly unsupported, never checking', () {
      fakeAsync((async) {
        final (link, service, _, _) = wire(async);

        unawaited(link.connectToDemoDevice());
        async.elapse(const Duration(seconds: 4));

        expect(link.linkIsSimulated, isTrue);
        expect(service.firmwareUpdateSupported, isFalse);
        expect(service.checkState, isA<CheckUnsupported>());

        unawaited(service.checkForUpdates());
        async.flushMicrotasks();
        expect(service.checkState, isA<CheckUnsupported>());

        disconnectElapse(async, link);
        expect(service.checkState, isA<CheckNeverRan>());
      });
    });

    test(
      'a catalog download failure enters FlashFailed and clears the hold',
      () {
        fakeAsync((async) {
          final (_, service, maintenance, _) = wire(
            async,
            catalog: _FixedCatalog([
              _release('v1.0.0'),
            ], download: (_) => throw StateError('download failed')),
          );

          unawaited(
            service.flashRelease(_release('v1.0.0'), maintenance: maintenance),
          );
          async.flushMicrotasks();

          expectFlashFailed(service, 'download failed');
        });
      },
    );

    test('a local picker failure enters FlashFailed and clears the hold', () {
      fakeAsync((async) {
        var confirmations = 0;
        final (_, service, maintenance, _) = wire(
          async,
          pickLocalImage: () => throw StateError('picker failed'),
        );

        unawaited(
          service.flashLocal(
            maintenance: maintenance,
            confirm: (_, _) {
              confirmations++;
              return Future.value(true);
            },
          ),
        );
        async.flushMicrotasks();

        expectFlashFailed(service, 'picker failed');
        expect(confirmations, 0);
      });
    });

    test('a local read failure enters FlashFailed and clears the hold', () {
      fakeAsync((async) {
        var confirmations = 0;
        final (_, service, maintenance, _) = wire(
          async,
          pickLocalImage: () async => FirmwareImageFile(
            name: 'local.bin',
            read: () => throw StateError('read failed'),
          ),
        );

        unawaited(
          service.flashLocal(
            maintenance: maintenance,
            confirm: (_, _) {
              confirmations++;
              return Future.value(true);
            },
          ),
        );
        async.flushMicrotasks();

        expectFlashFailed(service, 'read failed');
        expect(confirmations, 0);
      });
    });

    test(
      'cancelling local preparation returns to idle and clears the hold',
      () {
        fakeAsync((async) {
          var confirmations = 0;
          final (_, service, maintenance, _) = wire(async);

          unawaited(
            service.flashLocal(
              maintenance: maintenance,
              confirm: (_, _) {
                confirmations++;
                return Future.value(true);
              },
            ),
          );
          async.flushMicrotasks();

          expect(service.flashState, isA<FlashIdle>());
          expect(service.flashInProgress.value, isFalse);
          expect(confirmations, 0);
        });
      },
    );

    test(
      'declining local confirmation returns to idle and clears the hold',
      () {
        fakeAsync((async) {
          (String, int)? confirmation;
          final (_, service, maintenance, _) = wire(
            async,
            pickLocalImage: () async => FirmwareImageFile(
              name: 'local.bin',
              read: () async => Uint8List.fromList([1, 2, 3]),
            ),
          );

          unawaited(
            service.flashLocal(
              maintenance: maintenance,
              confirm: (name, byteCount) {
                confirmation = (name, byteCount);
                return Future.value(false);
              },
            ),
          );
          async.flushMicrotasks();

          expect(confirmation, ('local.bin', 3));
          expect(service.flashState, isA<FlashIdle>());
          expect(service.flashInProgress.value, isFalse);
        });
      },
    );

    test('an OTA rejection enters FlashFailed and clears the hold', () {
      fakeAsync((async) {
        final release = _release('mock-1.0.0');
        final (link, service, maintenance, _) = wire(
          async,
          catalog: _FixedCatalog([
            release,
          ], download: (_) async => Uint8List(16)),
        );
        unawaited(link.connectToDevice(deviceId));
        async.elapse(const Duration(seconds: 4));
        MockBlePlatform.instance.refuseOtaStart = true;

        unawaited(service.flashRelease(release, maintenance: maintenance));
        async.elapse(const Duration(seconds: 4));

        expectFlashFailed(service, 'declined to start');
        disconnectElapse(async, link);
      });
    });

    test('a service-only flash succeeds and verifies after reconnect', () {
      fakeAsync((async) {
        final release = _release('mock-1.0.0');
        final (link, service, maintenance, seen) = wire(
          async,
          catalog: _FixedCatalog([
            release,
          ], download: (_) async => Uint8List(600)),
        );
        unawaited(link.connectToDevice(deviceId));
        async.elapse(const Duration(seconds: 4));

        unawaited(service.flashRelease(release, maintenance: maintenance));
        expect(service.flashInProgress.value, isTrue);
        expect(service.flashState, isA<FlashPreparing>());
        async.elapse(const Duration(seconds: 10));
        async.flushMicrotasks();

        expect(service.flashState, isA<FlashDone>());
        expect(service.flashInProgress.value, isFalse);
        expect(MockBlePlatform.instance.otaDataBytes, 600);
        expect(link.isLinkUp, isFalse);

        // No widget participated above; the service still recorded the pend.
        unawaited(link.connectToDevice(deviceId));
        async.elapse(const Duration(seconds: 4));
        expect(seen.whereType<FirmwareFlashVerified>(), hasLength(1));

        disconnectElapse(async, link);
      });
    });

    test('a second start during preparation cannot disturb the first', () {
      fakeAsync((async) {
        final download = Completer<Uint8List>();
        final release = _release('v1.0.0');
        final operations = DeviceOperationTracker();
        final (_, service, maintenance, _) = wire(
          async,
          catalog: _FixedCatalog([release], download: (_) => download.future),
          operations: operations,
        );

        var firstCompleted = false;
        unawaited(
          service
              .flashRelease(release, maintenance: maintenance)
              .then((_) => firstCompleted = true),
        );
        expect(operations.busy, isTrue);
        Object? secondError;
        unawaited(
          service
              .flashRelease(release, maintenance: maintenance)
              .then(
                (_) {},
                onError: (Object e) {
                  secondError = e;
                },
              ),
        );
        async.flushMicrotasks();

        expect(secondError, isA<StateError>());
        expect(service.flashInProgress.value, isTrue);
        expect(service.flashState, isA<FlashPreparing>());
        expect(service.clearFlashResult, throwsStateError);

        download.complete(Uint8List(1));
        async.flushMicrotasks();

        expect(firstCompleted, isTrue);
        expect(operations.busy, isFalse);
        // With no device connected, reaching runOta proves the first operation
        // continued after the second was rejected.
        expectFlashFailed(service, 'OTA requires a ready device');
      });
    });

    test('recording refuses a flash before preparation runs', () {
      fakeAsync((async) {
        final recording = ValueNotifier<bool>(false);
        addTearDown(recording.dispose);
        final operations = DeviceOperationTracker();
        var downloads = 0;
        var picks = 0;
        final release = _release('v1.0.0');
        final (_, service, maintenance, _) = wire(
          async,
          catalog: _FixedCatalog(
            [release],
            download: (_) async {
              downloads++;
              return Uint8List(1);
            },
          ),
          pickLocalImage: () async {
            picks++;
            return null;
          },
          recording: recording,
          operations: operations,
        );

        recording.value = true;
        Object? releaseError;
        Object? localError;
        unawaited(
          service
              .flashRelease(release, maintenance: maintenance)
              .then((_) {}, onError: (Object e) => releaseError = e),
        );
        unawaited(
          service
              .flashLocal(
                maintenance: maintenance,
                confirm: (_, _) async => true,
              )
              .then((_) {}, onError: (Object e) => localError = e),
        );
        async.flushMicrotasks();

        expect(releaseError, isA<StateError>());
        expect(localError, isA<StateError>());
        expect(downloads, 0);
        expect(picks, 0);
        expect(service.flashInProgress.value, isFalse);
        expect(service.flashState, isA<FlashIdle>());
        expect(operations.busy, isFalse);
      });
    });
  });

  group('release_version tool', () {
    group('ReleaseVersion parsing', () {
      test('derives every store representation', () {
        final version = ReleaseVersion.tryParse('v2.1.0-b10');

        expect(version, isNotNull);
        expect(version!.major, 2);
        expect(version.minor, 1);
        expect(version.buildNumber, 10);
        expect(version.buildName, '2.1.0');
        expect(version.msixVersion, '2.1.10.0');
      });

      test('rejects non-canonical and non-release tags', () {
        const invalid = [
          '2.1.0-b10',
          'v2.1.0',
          'v2.1.1-b10',
          'v2.1-b10',
          'v2.1.0-b0',
          'v2.1.0-b-1',
          'v02.1.0-b10',
          'v2.01.0-b10',
          'v2.1.0-b01',
          'v2.1.0-b10-extra',
        ];

        for (final tag in invalid) {
          expect(ReleaseVersion.tryParse(tag), isNull, reason: tag);
        }
      });
    });

    group('ReleaseVersion selection', () {
      test('uses numeric rather than lexical build ordering', () {
        final selected = ReleaseVersion.select([
          'v2.0.0-b9',
          'v1.9.0-b10',
          'v2.1.0-b2',
        ]);

        expect(selected.tag, 'v1.9.0-b10');
      });

      test('ignores unrelated tags', () {
        final selected = ReleaseVersion.select([
          'nightly',
          'firmware-v9.4.0',
          'v3.2.0-b12',
        ]);

        expect(selected.tag, 'v3.2.0-b12');
      });

      test('fails without a valid tag', () {
        expect(
          () => ReleaseVersion.select(['nightly']),
          throwsA(
            isA<FormatException>().having(
              (error) => error.message,
              'message',
              contains('No valid'),
            ),
          ),
        );
      });

      test('fails when the largest build number is tied', () {
        expect(
          () => ReleaseVersion.select(['v2.1.0-b10', 'v3.0.0-b10']),
          throwsA(
            isA<FormatException>().having(
              (error) => error.message,
              'message',
              contains('Ambiguous'),
            ),
          ),
        );
      });
    });

    group('release_version Git integration', () {
      late Directory checkout;

      Future<String> git(List<String> arguments) async {
        final result = await Process.run(
          'git',
          arguments,
          workingDirectory: checkout.path,
        );
        if (result.exitCode != 0) {
          throw ProcessException(
            'git',
            arguments,
            result.stderr as String,
            result.exitCode,
          );
        }
        return (result.stdout as String).trim();
      }

      Future<void> commit(String contents) async {
        File('${checkout.path}${Platform.pathSeparator}version.txt')
            .writeAsStringSync(contents);
        await git(['add', 'version.txt']);
        await git(['commit', '-m', contents]);
      }

      Future<ProcessResult> runScript(List<String> arguments) {
        final script = [
          Directory.current.path,
          'tool',
          'release_version.dart',
        ].join(Platform.pathSeparator);
        return Process.run(
          'dart',
          ['run', script, ...arguments],
          workingDirectory: checkout.path,
          runInShell: Platform.isWindows,
        );
      }

      Future<ProcessResult> resolve([String? triggeringTag]) =>
          runScript([?triggeringTag]);

      setUp(() async {
        checkout = Directory.systemTemp.createTempSync('app_version_test');
        await git(['init', '--quiet']);
        await git(['config', 'user.name', 'Version Test']);
        await git(['config', 'user.email', 'version@example.invalid']);
      });

      tearDown(() => checkout.deleteSync(recursive: true));

      test(
        'annotated and lightweight tags select one release on HEAD',
        () async {
          await commit('release');
          await git(['tag', 'v2.1.0-b9']);
          await git(['tag', '-a', 'v2.1.0-b10', '-m', 'build 10']);

          final lowerTrigger = await resolve('v2.1.0-b9');
          expect(lowerTrigger.exitCode, 0, reason: '${lowerTrigger.stderr}');
          expect(lowerTrigger.stdout, contains('tag=v2.1.0-b10'));
          expect(lowerTrigger.stdout, contains('build_name=2.1.0'));
          expect(lowerTrigger.stdout, contains('build_number=10'));
          expect(lowerTrigger.stdout, contains('publish=false'));

          final selectedTrigger = await resolve('v2.1.0-b10');
          expect(
            selectedTrigger.exitCode,
            0,
            reason: '${selectedTrigger.stderr}',
          );
          expect(selectedTrigger.stdout, contains('publish=true'));
        },
        tags: 'slow',
      );

      test('does not inherit an ancestor release tag', () async {
        await commit('tagged');
        await git(['tag', 'v2.1.0-b10']);
        await commit('later development');

        final result = await resolve();
        expect(result.exitCode, isNonZero);
        expect(result.stderr, contains('No valid'));
      }, tags: 'slow');

      test('rejects a dirty release checkout', () async {
        await commit('tagged');
        await git(['tag', 'v2.1.0-b10']);
        File('${checkout.path}${Platform.pathSeparator}dirty.txt')
            .writeAsStringSync('uncommitted');

        final result = await resolve('v2.1.0-b10');
        expect(result.exitCode, isNonZero);
        expect(result.stderr, contains('clean working tree'));
      }, tags: 'slow');

      test('rejects an invalid triggering tag', () async {
        await commit('tagged');
        await git(['tag', 'v2.1.1-b10']);

        final result = await resolve('v2.1.1-b10');
        expect(result.exitCode, isNonZero);
        expect(result.stderr, contains('Invalid release tag'));
      }, tags: 'slow');

      test('rejects a triggering tag which does not point at HEAD', () async {
        await commit('tagged');
        await git(['tag', 'v2.1.0-b10']);

        final result = await resolve('v2.1.0-b11');
        expect(result.exitCode, isNonZero);
        expect(result.stderr, contains('no longer points at HEAD'));
      }, tags: 'slow');

      test('rejects extra command-line arguments before reading Git', () async {
        final result = await runScript(['v2.1.0-b10', 'extra']);

        expect(result.exitCode, isNonZero);
        expect(result.stderr, contains('Usage:'));
      }, tags: 'slow');
    });
  });
}
