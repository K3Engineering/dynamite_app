import 'dart:async';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../models/device_info.dart';
import '../models/firmware_release.dart';
import 'app_events.dart';
import 'firmware_catalog.dart';
import 'firmware_link.dart';

/// One release-check result against the connected device.
@immutable
class FirmwareCheck {
  const new({
    required this.channel,
    required this.installedDescribe,
    required this.candidates,
  });

  /// The channel the check resolved for; its result is only valid for this one.
  final FirmwareChannel channel;

  /// The device's installed identity: the DIS firmware-revision string as
  /// reported (the build's git describe).
  final String installedDescribe;

  /// Every flashable release the catalog offered at check time, newest first.
  /// The update screen's version picker is this same list, so browsing "other
  /// versions" costs no second fetch and can't show a release the channel
  /// logic would refuse.
  final List<FirmwareRelease> candidates;

  /// The channel's target among [candidates]; null when the channel has
  /// nothing (nothing published yet, or only prereleases on stable).
  FirmwareRelease? get target =>
      selectFirmwareTarget(candidates, channel: channel);

  /// An update (of any direction — the offer rule is "differs, flash the
  /// channel target") is worth offering.
  bool get differsFromDevice {
    final target = this.target;
    return target != null && !describeMatchesTag(installedDescribe, target.tag);
  }
}

/// The release-check lifecycle. One state at a time, so illegal
/// combinations (a result alongside a failure) are unrepresentable. Only
/// [CheckOk] carries a result; a failed re-check blanks the prior target.
@immutable
sealed class FirmwareCheckState {
  const new();
}

/// No check has produced a result for the current link (app start, or the
/// disconnect reset in [FirmwareUpdateService]). With a real link up this is
/// only the transient window before the auto-check's DIS read lands.
class CheckNeverRan extends FirmwareCheckState {
  const new();
}

/// A check is fetching; its outcome replaces this state.
class CheckRunning extends FirmwareCheckState {
  const new();
}

/// Checks are unavailable on this device. The demo has no meaningful
/// installed revision to compare with the catalog.
class CheckUnsupported extends FirmwareCheckState {
  const new();
}

/// The check completed; [result] is the comparison of the device's
/// installed firmware against the channel target.
class CheckOk extends FirmwareCheckState {
  const new(this.result);
  final FirmwareCheck result;
}

/// The check failed: fetch trouble (see
/// [FirmwareUpdateService.checkForUpdates]).
class CheckFailed extends FirmwareCheckState {
  const new(this.error);
  final Object error;
}

/// The flash workflow, including image preparation. The service owns these
/// states so no caller has to coordinate single-flight or wake-lock cleanup.
@immutable
sealed class FirmwareFlashState {
  const new();
}

/// No operation, or the most recent operation ended without flashing.
class FlashIdle extends FirmwareFlashState {
  const new();
}

/// The image is being selected, read, confirmed, or downloaded.
class FlashPreparing extends FirmwareFlashState {
  const new(this.headline, this.step);

  final String headline;
  final String step;
}

/// The device is receiving the image; [progress] is the fraction sent.
class Flashing extends FirmwareFlashState {
  const new(this.progress);

  final double progress;
}

/// Image accepted; the device reboots on its own.
class FlashDone extends FirmwareFlashState {
  const new();
}

/// Preparation or flashing failed; [error] is shown verbatim.
class FlashFailed extends FirmwareFlashState {
  const new(this.error);

  final Object error;
}

/// A picked local image. [readAsBytes] stays separate from picking so both I/O
/// failures pass through the flash workflow independently.
class FirmwareImageFile {
  const new({required this.name, required this.read});

  final String name;
  final Future<Uint8List> Function() read;

  Future<Uint8List> readAsBytes() => read();
}

typedef FirmwareImagePicker = Future<FirmwareImageFile?> Function();
typedef FlashConfirmation = Future<bool> Function(String name, int byteCount);

/// Platform adapter for local-image preparation. Tests inject a picker into
/// [FirmwareUpdateService] instead of installing file-picker platform mocks.
Future<FirmwareImageFile?> pickFirmwareImage() async {
  final file = await FilePicker.pickFile(
    type: .custom,
    allowedExtensions: ['bin'],
  );
  if (file == null) return null;
  return FirmwareImageFile(name: file.name, read: file.readAsBytes);
}

/// Owns release checks, one complete flash workflow at a time, and the
/// post-flash verdict. The screen supplies confirmation UI and renders these
/// states; it does not own OTA bookkeeping. [link] is listened to from the
/// constructor — construction is the wiring.
class FirmwareUpdateService extends ChangeNotifier {
  new({
    required this._prefs,
    required this._link,
    required this._events,
    required this.catalog,
    this.pickLocalImage = pickFirmwareImage,
  }) {
    _channel = FirmwareChannel.fromName(_prefs.getString(_keyChannel));
    _link.linkPhase.addListener(_maybeAutoCheck);
  }

  static const _keyChannel = 'firmware_channel';

  final SharedPreferences _prefs;
  final FirmwareLink _link;
  final AppEvents _events;

  /// Injectable platform preparation; public so tests can supply deterministic
  /// picker/read behavior when constructing the service.
  final FirmwareImagePicker pickLocalImage;

  // Existing check tests replace the catalog between operations.
  FirmwareCatalog catalog;

  final ValueNotifier<bool> _flashInProgress = ValueNotifier(false);

  /// Held high from preparation entry through every flash exit. The wakelock
  /// policy takes it as a second keep-awake input (the feed is unsubscribed
  /// during a flash, which would otherwise clear the streaming-based hold).
  ValueListenable<bool> get flashInProgress => _flashInProgress;

  FirmwareFlashState _flashState = const FlashIdle();
  FirmwareFlashState get flashState => _flashState;

  FirmwareChannel _channel = FirmwareChannel.stable;
  FirmwareChannel get channel => _channel;

  /// The demo has neither a real revision nor an OTA service.
  bool get firmwareUpdateSupported => !_link.linkIsSimulated;

  /// The one piece of mutable check data; every transition is a single
  /// assignment (see [FirmwareCheckState]).
  FirmwareCheckState checkState = const CheckNeverRan();

  /// The device id the background check already ran for; reset on link
  /// drop. Only this background path consults it — UI-triggered checks
  /// always run.
  String? _checkedForDevice;

  /// The release tag a just-completed flash claims to have installed and the
  /// device it was flashed onto, held until a successful check of that device
  /// proves or disproves it (see [noteFlashAccepted]).
  ({String deviceId, String tag})? _pendingFlash;

  Future<void> setChannel(FirmwareChannel channel) async {
    if (channel == _channel) return;
    _channel = channel;
    if (checkState case CheckOk(:final result)) {
      checkState = CheckOk(
        FirmwareCheck(
          channel: channel,
          installedDescribe: result.installedDescribe,
          candidates: result.candidates,
        ),
      );
    }
    notifyListeners();
    await _prefs.setString(_keyChannel, channel.name);
  }

  /// Flash [release] after the screen has confirmed it. Catalog download is
  /// part of the operation, not a preliminary screen task.
  Future<void> flashRelease(
    FirmwareRelease release, {
    required FirmwareFlashAccess maintenance,
  }) => _runFlash(
    maintenance: maintenance,
    initialStage: FlashPreparing(
      'Downloading ${release.assetName}…',
      'Step 1 of 2, downloading',
    ),
    prepare: () async =>
        (image: await catalog.downloadImage(release), tag: release.tag),
  );

  /// Select, read, and confirm a local image, then flash it. Null from the
  /// picker or false from [confirm] returns to [FlashIdle] without an error.
  Future<void> flashLocal({
    required FirmwareFlashAccess maintenance,
    required FlashConfirmation confirm,
  }) => _runFlash(
    maintenance: maintenance,
    initialStage: const FlashPreparing(
      'Preparing local image…',
      'Step 1 of 2, reading',
    ),
    prepare: () async {
      final file = await pickLocalImage();
      if (file == null) return null;
      _setFlashState(
        FlashPreparing('Reading ${file.name}…', 'Step 1 of 2, reading'),
      );
      final image = await file.readAsBytes();
      if (!await confirm(file.name, image.length)) return null;
      return (image: image, tag: null);
    },
  );

  /// Clear a terminal result when its page is dismissed. Active operations
  /// cannot be hidden by another screen resetting the shared state.
  void clearFlashResult() {
    if (_flashInProgress.value) {
      throw StateError('Cannot clear an active firmware flash');
    }
    _setFlashState(const FlashIdle());
  }

  Future<void> _runFlash({
    required FirmwareFlashAccess maintenance,
    required FlashPreparing initialStage,
    required Future<({Uint8List image, String? tag})?> Function() prepare,
  }) {
    if (_flashInProgress.value) {
      return Future<void>.error(
        StateError('A firmware flash is already in progress'),
      );
    }
    return maintenance.runOperation(() async {
      _flashInProgress.value = true;
      _setFlashState(initialStage);
      try {
        final prepared = await prepare();
        if (prepared == null) {
          _setFlashState(const FlashIdle());
          return;
        }

        // runOta disconnects before returning, so the pending verdict cannot
        // read the id off the link afterwards.
        final deviceId = _link.connectedDeviceId;
        final image = prepared.image;
        _setFlashState(const Flashing(0));
        await maintenance.runOta(
          (client) => client.flash(
            image: image,
            onProgress: (sent) {
              _setFlashState(Flashing(sent / image.length));
            },
          ),
        );
        final tag = prepared.tag;
        if (tag != null) noteFlashAccepted(tag: tag, deviceId: deviceId);
        _setFlashState(const FlashDone());
      } catch (e) {
        _setFlashState(FlashFailed(e));
      } finally {
        _flashInProgress.value = false;
      }
    });
  }

  /// Record that [deviceId] accepted a flash of [tag]. The device reboots on
  /// its own, so the verdict rides the next check of that device (typically the
  /// reconnect's auto-check): a match emits [FirmwareFlashVerified] and the
  /// pend is consumed either way (a mismatch raises the update banner). The
  /// pend is keyed by device because another board could spuriously "verify" a
  /// flash it never saw. A from-file flash records nothing — no identity to
  /// compare. Tests use this to exercise verification without an OTA session.
  @visibleForTesting
  void noteFlashAccepted({required String deviceId, required String tag}) {
    assert(deviceId.isNotEmpty);
    _pendingFlash = (deviceId: deviceId, tag: tag);
  }

  /// Check the connected device against the release catalog. No-op while a
  /// check is running or without a link's DIS identity read. A demo link gets
  /// an explicit terminal state rather than a no-op that looks like checking.
  Future<void> checkForUpdates() async {
    if (_link.linkIsSimulated) {
      checkState = const CheckUnsupported();
      notifyListeners();
      return;
    }
    if (checkState is CheckRunning) return;
    final info = _link.connectedDeviceInfo;
    if (info == null) return;
    // Snapshot link inputs; the worker must not re-read them after it suspends.
    await _runCheck(info: info, deviceId: _link.connectedDeviceId);
  }

  Future<void> _runCheck({
    required DeviceInfo info,
    required String deviceId,
  }) async {
    checkState = const CheckRunning();
    notifyListeners();

    List<FirmwareRelease>? candidates;
    Object? error;
    try {
      candidates = await catalog.available();
    } catch (e) {
      error = e;
    }

    // The link can drop mid-fetch; one DeviceInfo per connection means
    // identity rejects a stale result before it can overwrite the
    // disconnect reset to [CheckNeverRan].
    if (!identical(_link.connectedDeviceInfo, info)) return;

    if (candidates != null) {
      final check = FirmwareCheck(
        channel: _channel,
        installedDescribe: info.firmwareRev,
        candidates: candidates,
      );
      checkState = CheckOk(check);
      final pending = _pendingFlash;
      if (pending != null && pending.deviceId == deviceId) {
        _pendingFlash = null;
        if (describeMatchesTag(check.installedDescribe, pending.tag)) {
          _events.emit(FirmwareFlashVerified(check.installedDescribe));
        }
      }
    } else {
      checkState = CheckFailed(error!);
    }
    notifyListeners();
  }

  /// The background check: once per real GATT link, after the DIS identity
  /// read lands. Re-notifies of the same link are skipped.
  void _maybeAutoCheck() {
    final deviceId = _link.connectedDeviceId;
    if (deviceId.isEmpty) {
      _checkedForDevice = null;
      checkState = const CheckNeverRan();
      notifyListeners();
      return;
    }
    if (_link.linkIsSimulated) {
      checkState = const CheckUnsupported();
      notifyListeners();
      return;
    }
    if (_link.connectedDeviceInfo == null) return;
    if (_checkedForDevice == deviceId) return;
    _checkedForDevice = deviceId;
    unawaited(checkForUpdates());
  }

  void _setFlashState(FirmwareFlashState state) {
    _flashState = state;
    notifyListeners();
  }

  @override
  void dispose() {
    _link.linkPhase.removeListener(_maybeAutoCheck);
    _flashInProgress.dispose();
    super.dispose();
  }
}
