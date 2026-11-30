import 'dart:async';
import 'dart:typed_data';

import 'package:fake_async/fake_async.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:universal_ble/universal_ble.dart';

import 'package:dynamite_app/models/firmware_release.dart';
import 'package:dynamite_app/services/app_events.dart';
import 'package:dynamite_app/services/ble_link_manager.dart';
import 'package:dynamite_app/services/demo_device.dart';
import 'package:dynamite_app/services/firmware_catalog.dart';
import 'package:dynamite_app/services/firmware_update_service.dart';

import 'helpers/mockble.dart';

/// A catalog serving a fixed list of releases, whatever the channel.
class _FixedCatalog implements FirmwareCatalog {
  new(this.releases);

  final List<FirmwareRelease> releases;

  @override
  Future<List<FirmwareRelease>> available() async => releases;

  @override
  Future<Uint8List> downloadImage(FirmwareRelease release) =>
      throw UnimplementedError('tests never download');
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
  version: FirmwareVersion.tryParse(tag) ?? const FirmwareVersion(0, 0, 1),
  assetName: 'image.bin',
  size: 1,
  downloadUrl: Uri.parse('https://example.com/$tag.bin'),
  sha256Url: Uri.parse('https://example.com/$tag.sha256'),
);

/// Tests for [FirmwareUpdateService] against [MockBlePlatform], same
/// fake-async harness as ble_link_manager_test. The mock device reports
/// firmware `mock-1.0.0` (a plain git describe, what real firmware
/// publishes), so every check compares against it.
void main() {
  const deviceId = '2';

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    UniversalBle.setInstance(MockBlePlatform.instance);
    MockBlePlatform.instance.resetKnobs();
  });

  /// Manager + service + event collector, built INSIDE the fake clock (the
  /// manager's startup timers must belong to it — see ble_link_manager_test).
  /// Mock prefs resolve in microtasks, so a flush is enough.
  (BleLinkManager, FirmwareUpdateService, List<AppEvent>) wire(
    FakeAsync async,
  ) {
    SharedPreferences? prefs;
    unawaited(SharedPreferences.getInstance().then((p) => prefs = p));
    async.flushMicrotasks();
    final events = AppEvents();
    final seen = <AppEvent>[];
    final sub = events.stream.listen(seen.add);
    addTearDown(() => unawaited(sub.cancel()));
    final link = BleLinkManager(
      events: events,
      demo: DemoDevice(),
      onDeviceFlash: (_) {},
      onBoardCalibrationUpdated: (_) {},
      onAdcData: (_) {},
      onSampleRate: (_) {},
    );
    final service = FirmwareUpdateService(
      prefs: prefs!,
      link: link,
      events: events,
      catalog: _FixedCatalog(const []),
    );
    return (link, service, seen);
  }

  /// In-scope link teardown, as ble_link_manager_test's.
  void disconnectElapse(FakeAsync async, BleLinkManager link) {
    MockBlePlatform.instance.hangDisconnect = false;
    unawaited(link.disconnectSelectedDevice());
    async.elapse(const Duration(seconds: 4));
  }

  test('a connect auto-check against a plain-describe device completes', () {
    fakeAsync((async) {
      final (link, service, seen) = wire(async);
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
      final (link, service, seen) = wire(async);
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
      final (link, service, seen) = wire(async);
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
      final (link, service, seen) = wire(async);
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
      final (link, service, seen) = wire(async);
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
}
