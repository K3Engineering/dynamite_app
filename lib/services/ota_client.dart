import 'dart:async';

import 'package:flutter/foundation.dart';

import 'ota_protocol.dart';

/// A flash session failure with plain-language copy for the UI.
class OtaFlashException implements Exception {
  const new(this.message);

  final String message;

  @override
  String toString() => message;
}

/// OTA flash client for the firmware's OTA GATT service (see ble_ota.cpp).
/// Single-session: one [flash] per instance, and the owning transport tears
/// it down afterwards via [abort] (mirroring [KvsClient]'s per-link shape).
///
/// The wire sequence: REQUEST with the declared size -> ACK/NAK -> image
/// bytes on the Data characteristic -> DONE -> ACK/NAK, after which the
/// device restarts on its own (~0.5 s later). Two rules come from the
/// reference client (firmware/ota_update.py):
///
///  * Data chunks MUST use write-with-response: the firmware applies each
///    chunk inside the write handler and the ATT ack is the flow control.
///    Chunking to write-without-response would silently overflow it.
///  * The final DONE is written WITHOUT response — a with-response DONE
///    hangs. TODO: re-verify against current firmware; drop this if fixed.
class OtaClient {
  new({
    required this.writeControl,
    required this.writeData,
    this.chunkSize = 244,
    this.ackTimeout = const Duration(seconds: 30),
  });

  /// Write the Control characteristic. [withoutResponse] is used only for
  /// the final DONE (see class doc).
  final Future<void> Function(Uint8List bytes, {bool withoutResponse})
  writeControl;

  /// Write one image chunk to the Data characteristic (with-response).
  final Future<void> Function(Uint8List bytes) writeData;

  /// Image chunk size: min(MTU - 3, 244); the cap fits platforms that don't
  /// report an MTU (web) but negotiate 247.
  final int chunkSize;

  /// Upper bound on one Control round trip (start covers erasing the slot,
  /// finalize covers digest-checking the image).
  final Duration ackTimeout;

  static const _abortError = OtaFlashException(
    'The firmware update was interrupted because the device disconnected. '
    'Reconnect and try again.',
  );

  /// Raced against every platform await in [flash]: a platform write future
  /// can sit stuck until the BLE stack's own timeout, so link teardown must
  /// release the caller (the flash screen) rather than wait for it. The error
  /// copy stays handled here so it can never surface as an unhandled future
  /// error once [flash]'s race settles without it.
  final Completer<Never> _abort = Completer<Never>()..future.ignore();
  bool get _aborted => _abort.isCompleted;

  Completer<Uint8List>? _waiting;

  bool _started = false;

  /// Entry point for Control notifications. Settles only the live wait.
  void handleNotification(Uint8List data) {
    final waiting = _waiting;
    if (waiting == null || waiting.isCompleted) return;
    waiting.complete(data);
  }

  /// Fail the live wait, if any, and settle [flash] even with a platform write
  /// still pending.
  void abort() {
    // Abort cannot error [_waiting]: until its control write settles it may
    // have no listener, which would turn this cancellation into an unhandled
    // future error. Every await in [flash] already races [_abort].
    _waiting = null;
    if (!_aborted) _abort.completeError(_abortError);
  }

  /// Flash [image] onto the device's next OTA slot. Returns once the device
  /// has accepted the image (it then reboots into it on its own);
  /// [onProgress] reports cumulative bytes written. Throws
  /// [OtaFlashException] on any device refusal or protocol failure.
  Future<void> flash({
    required Uint8List image,
    void Function(int sentBytes)? onProgress,
  }) async {
    if (_aborted) throw _abortError;
    if (_started) throw StateError('OtaClient is single-use');
    _started = true;

    final request = await _transact(
      encodeOtaRequest(image.length),
      'start the update',
    );
    if (request == otaRequestNak) {
      throw const OtaFlashException('The device declined to start.');
    }
    if (request != otaRequestAck) {
      throw OtaFlashException(_unexpected(request, 'start the update'));
    }

    for (var offset = 0; offset < image.length; offset += chunkSize) {
      if (_aborted) throw _abortError;
      final end = offset + chunkSize;
      await Future.any([
        writeData(
          image.sublist(offset, end > image.length ? image.length : end),
        ),
        _abort.future,
      ]);
      onProgress?.call(end > image.length ? image.length : end);
    }

    // DONE is sent without response (see class doc).
    final done = await _transact(
      Uint8List.fromList(const [otaDoneOpcode]),
      'finalize the update',
      withoutResponse: true,
    );
    if (done == otaDoneNak) {
      throw const OtaFlashException(
        'The device rejected the image (integrity check failed).',
      );
    }
    if (done != otaDoneAck) {
      throw OtaFlashException(_unexpected(done, 'finalize the update'));
    }
  }

  String _unexpected(int got, String what) =>
      'Unexpected reply 0x${got.toRadixString(16)} while waiting for the '
      'device to $what.';

  /// One handshake round trip. The wait is armed BEFORE the write goes out: the
  /// device notifies inside its write handler, so the reply can race the
  /// write's completion and a later-armed wait would drop it.
  Future<int> _transact(
    Uint8List bytes,
    String what, {
    bool withoutResponse = false,
  }) async {
    if (_aborted) throw _abortError;
    final waiting = Completer<Uint8List>();
    _waiting = waiting;
    Timer? timer;
    try {
      final write = writeControl(bytes, withoutResponse: withoutResponse);
      final timeout = Completer<Never>()..future.ignore();
      timer = Timer(ackTimeout, () {
        timeout.completeError(TimeoutException('OTA ACK', ackTimeout));
      });
      final operation = () async {
        await write;
        return await Future.any<Uint8List>([waiting.future, timeout.future]);
      }();

      int responseCode(Uint8List data) {
        if (data.isEmpty) {
          throw OtaFlashException(
            'Empty reply while waiting for the device to $what.',
          );
        }
        return data[0];
      }

      try {
        return responseCode(
          await Future.any<Uint8List>([operation, _abort.future]),
        );
      } on OtaFlashException catch (e) {
        // An ACK inside the write handler proves the protocol result even if
        // teardown aborts the still-pending platform write. On a healthy link,
        // [operation] still requires both the write and the response.
        if (!identical(e, _abortError) || !waiting.isCompleted) rethrow;
        return responseCode(await waiting.future);
      }
    } on TimeoutException {
      throw OtaFlashException('Timed out waiting for the device to $what.');
    } finally {
      timer?.cancel();
      _waiting = null;
    }
  }
}
