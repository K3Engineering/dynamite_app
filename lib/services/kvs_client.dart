import 'dart:async';
import 'dart:collection';
import 'dart:convert';

import 'package:flutter/foundation.dart';

import 'kvs_protocol.dart';

/// Request/response client for the device's KVS. The firmware answers each
/// command write with exactly one notification, so commands are serialized and
/// matched by echoed text (see [parseKvsResponse]). A command settles only once
/// its write and response BOTH land; missing the response (or the write) fails
/// after [commandTimeout]. Device answers (missing key, 'B' busy, 'E' error)
/// are ordinary protocol responses; any transport/frame failure instead means
/// the GATT channel's wire state is unknown, which spends the client and
/// invokes [onBrokenLink] so the owner tears down the link. [abort] fails all
/// pending work immediately and spends the client without calling [onBrokenLink].
class KvsClient {
  new({
    required this.write,
    required this.onBrokenLink,
    this.commandTimeout = const Duration(seconds: 3),
  });

  /// One command frame: a write to the link's KVS characteristic, supplied by
  /// the link manager (which owns the platform BLE call).
  final Future<void> Function(Uint8List bytes) write;

  /// Called on the first transport/timeout failure that strands wire state.
  /// The owner supplies link teardown; the client has no connection handle.
  final void Function() onBrokenLink;

  /// Upper bound on one command's write + response round trip; below the BLE
  /// stack's own timeout so an unanswered command fails while callers can react.
  final Duration commandTimeout;

  final ListQueue<_KvsCommand> _queue = ListQueue();
  _KvsCommand? _current;
  bool _aborted = false;

  /// The value under [key], or null when the device has no such key. 'B'/'E'
  /// answers throw, as do transport and protocol failures.
  Future<String?> get(String folder, String key) async {
    final response = await _execute(encodeKvsGet(folder, key));
    response.throwIfBusyOrError();
    return response.status == KvsStatus.ok ? response.payload : null;
  }

  /// True when the device accepted the write; 'B'/'E' answers throw.
  Future<bool> set(String folder, String key, String value) async {
    final response = await _execute(encodeKvsSet(folder, key, value));
    response.throwIfBusyOrError();
    return response.status == KvsStatus.ok;
  }

  /// True when the key existed and was deleted; 'B'/'E' answers throw.
  Future<bool> delete(String folder, String key) async {
    final response = await _execute(encodeKvsDelete(folder, key));
    response.throwIfBusyOrError();
    return response.status == KvsStatus.ok;
  }

  /// All keys in [folder], via IDX iteration. Ends at the first index the
  /// device rejects; a busy/error answer throws (a truncated listing must not
  /// pass as complete). Order is the device's storage order — arbitrary but
  /// stable within a snapshot.
  Future<List<String>> listKeys(String folder) async {
    final out = <String>[];
    while (true) {
      final response = await _execute(encodeKvsIndex(folder, out.length));
      response.throwIfBusyOrError();
      if (response.status != KvsStatus.ok) break;
      out.add(parseKvsIndexPayload(response.payload).$1);
    }
    return out;
  }

  Future<Map<String, String>> listFolder(String folder) async {
    final out = <String, String>{};
    while (true) {
      final response = await _execute(encodeKvsRange(folder, out.length));
      response.throwIfBusyOrError();
      if (response.status != KvsStatus.ok) break;

      final data = parseKvsRangePayload(response.payload);
      out.addAll(data.$1);
      if (data.$2) break;
    }
    return out;
  }

  /// Entry point for KVS notifications (routed here by the link manager).
  /// Firmware notifies inside its write handler, so a frame can land before
  /// the ATT write ack: [response] records it until [_pump]'s awaited write
  /// also settles. A frame can only settle the live command; duplicates and
  /// stale answers drop, and garbage throws only from [parseKvsResponse].
  void handleNotification(Uint8List data) {
    final current = _current;
    if (current == null || current.response.isCompleted) return;
    try {
      final response = parseKvsResponse(current.request, data);
      if (response == null) {
        debugPrint('Dropping stale KVS frame; live: "${current.request}"');
        return;
      }
      current.response.complete(response);
    } on FormatException catch (e) {
      current.response.completeError(e);
    }
  }

  /// Fail every pending and queued command immediately (link teardown). The
  /// live operation is raced against [_KvsCommand.unwind], so [_pump] also
  /// returns now and its timeout is cancelled even if the platform write never
  /// settles. Late frames drop; late write errors are consumed by the race.
  /// The owner already knows it tore down the link, so [onBrokenLink] is not
  /// invoked.
  void abort() {
    _aborted = true;
    final error = StateError('KVS link torn down');
    final current = _current;
    _current = null;
    if (current != null && !current.unwind.isCompleted) {
      current.unwind.complete();
    }
    for (final command in _queue) {
      if (!command.result.isCompleted) command.result.completeError(error);
    }
    _queue.clear();
  }

  Future<KvsResponse> _execute(String request) {
    final command = _KvsCommand(request);
    if (_aborted) {
      return Future.error(StateError('KVS client aborted'));
    }
    _queue.add(command);
    if (_queue.length == 1) unawaited(_pump());
    return command.result.future;
  }

  Future<void> _pump() async {
    while (_queue.isNotEmpty) {
      final command = _queue.first;
      _current = command;
      try {
        // The caller's future resolves only after BOTH settle, so an early
        // notification cannot release a caller (its feed-pause envelope) or a
        // queued command while this write is still in flight on the platform.
        final operation = () async {
          await write(Uint8List.fromList(utf8.encode(command.request)));
          return await command.response.future;
        }();
        // Future.any keeps an error handler on the abandoned operation after
        // abort wins. The unwind branch deliberately throws into [_pump]'s
        // catch, whose _aborted check suppresses onBrokenLink.
        final reply = await Future.any<KvsResponse>([
          operation,
          command.unwind.future.then(
            (_) => throw StateError('KVS link torn down'),
          ),
        ]).timeout(commandTimeout);
        if (!command.result.isCompleted) command.result.complete(reply);
      } catch (e) {
        // Any transport/timeout/frame error leaves wire state ambiguous (the
        // request may already be executing on-device): end the link rather
        // than matching this command's late frame to a later identical one.
        // [_aborted] means the owner already tore the link down itself.
        if (!_aborted) {
          if (!command.result.isCompleted) command.result.completeError(e);
          abort();
          onBrokenLink();
        }
      } finally {
        _current = null;
        // [abort] may have drained the queue while this command was
        // outstanding — only dequeue if it's still there.
        if (_queue.isNotEmpty && identical(_queue.first, command)) {
          _queue.removeFirst();
        }
      }
    }
  }
}

class _KvsCommand {
  new(this.request);

  final String request;

  /// Filled by [KvsClient.handleNotification]; held open until [_pump]'s
  /// awaited write has also settled (see [_pump]).
  final Completer<KvsResponse> response = Completer()..future.ignore();

  /// Completed only by [KvsClient.abort] to release [_pump] independently of
  /// the platform write and device response.
  final Completer<void> unwind = Completer();

  /// The future the caller awaits.
  final Completer<KvsResponse> result = Completer();
}
