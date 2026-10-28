import 'dart:async';

import 'package:flutter/foundation.dart';

import '../analysis/test_result.dart';
import '../models/damaged_session.dart';
import '../models/device_profile.dart';
import '../models/session_catalog.dart';
import '../models/session_summary.dart';
import '../utils/future_chain.dart';
import 'derived_channels.dart';
import 'live_session_writer.dart';
import 'session_data.dart';
import 'session_id.dart';
import 'session_journal.dart';
import 'session_preparation.dart';
import 'session_store_backend.dart';

/// The catalog read/edit surface and its separately held recording-lifecycle
/// companion from [SessionStore.create].
class SessionAccess {
  const new({required this.store, required this.recorder});

  final SessionStore store;
  final SessionRecorder recorder;
}

/// Recording-lifecycle operations on the session store.
///
/// Kept separate from [SessionStore] (which is exposed to the widget tree via
/// Provider) so screens can never open or finalize a recording-directory
/// directly; only `RecordingController` receives this capability.
class SessionRecorder {
  // Private constructor cannot use the lint's `new` shorthand.
  // ignore: unnecessary_type_name_in_constructor
  SessionRecorder._(this._store);

  final SessionStore _store;

  LiveSessionWriter startSession(
    SessionHeader header, {
    required int sourceRingCapacity,
    required void Function(Object error) onWriteError,
  }) => _store._startSession(
    header,
    sourceRingCapacity: sourceRingCapacity,
    onWriteError: onWriteError,
  );

  Future<void> finalizeSession({required LiveSessionWriter writer}) =>
      _store._finalizeSession(writer: writer);

  /// Open a new session directory for its first packet.
  /// Exposed for the store's crash/interrupt tests.
  @visibleForTesting
  Future<SessionDataSink> createDataSink({
    required SessionMeta meta,
    required Uint8List firstData,
  }) => _store._createDataSink(meta: meta, firstData: firstData);

  @visibleForTesting
  Future<void> touchFinal(String id) => _store._touchFinal(id);

  @visibleForTesting
  Future<void> abortSession(String id) => _store._abortSession(id);
}

/// The per-session file store: the catalog cache and serialized operation
/// queue over [SessionFilesBackend] (which owns the file layout and damage
/// model). Recording-side operations are exposed only through
/// [SessionRecorder].
class SessionStore {
  // Private constructor cannot use the lint's `new` shorthand.
  // ignore: unnecessary_type_name_in_constructor
  SessionStore._(Future<SessionFilesBackend> backend) : _backend = backend;

  /// Builds the store and its separately-held recording capability.
  static SessionAccess create(Future<SessionFilesBackend> backend) {
    final store = SessionStore._(backend);
    return SessionAccess(store: store, recorder: SessionRecorder._(store));
  }

  /// Wrap [backend] (a temp root in tests) instead of the platform default.
  @visibleForTesting
  static SessionAccess over(SessionFilesBackend backend) =>
      SessionStore.create(Future.value(backend));

  /// Wrap a backend future (a rejecting one exercises the construction-failure
  /// path).
  @visibleForTesting
  static SessionAccess overFuture(Future<SessionFilesBackend> backend) =>
      SessionStore.create(backend);

  final Future<SessionFilesBackend> _backend;

  // -- Catalog and operation ordering ----------------------------------------

  final ValueNotifier<SessionCatalogState> _catalog = ValueNotifier(
    const SessionCatalogLoading(),
  );
  final FutureChain _opQueue = FutureChain();

  /// The session the store's own writer is recording, if any. Set and read only
  /// inside the operation queue, so it can't race a scan.
  String? _liveSessionId;

  ValueListenable<SessionCatalogState> get catalog => _catalog;

  /// Byte-size revisions: every append ack plus every catalog publication.
  final StreamController<void> _bytes = StreamController.broadcast();

  void _bumpBytes() => _bytes.add(null);

  /// The live recording's bytes so far (journal + acked data): the only
  /// used-bytes input outside the catalog, since the live dir never lists.
  int _liveBytes = 0;

  /// Every revision of [_bytes]; the capacity strip listens here.
  Stream<void> get byteChanges => _bytes.stream;

  Future<T> _enqueue<T>(
    Future<T> Function(SessionFilesBackend files) operation,
  ) => _opQueue.run(() async {
    final SessionFilesBackend files;
    try {
      files = await _backend;
    } catch (error, stackTrace) {
      // Backend construction is terminal; surface it as a Failed catalog
      // instead of spinning on Loading forever.
      _catalog.value = SessionCatalogFailed(error, stackTrace);
      Error.throwWithStackTrace(error, stackTrace);
    }
    return operation(files);
  });

  StateError _catalogUnavailableError(Object error) =>
      StateError('Session catalog is unavailable: $error');

  void _requireCatalogAvailable() {
    if (_catalog.value case SessionCatalogFailed(:final error)) {
      throw _catalogUnavailableError(error);
    }
  }

  Future<void> ensureCatalogLoaded() {
    if (_catalog.value is SessionCatalogReady) return Future.value();
    return _withCatalog<void>((_, _) async {});
  }

  /// Queue a re-scan after every earlier operation. Also a Failed catalog's
  /// only way back.
  Future<void> refreshCatalog() => _enqueue(_publishCatalog);

  /// Runs on [_opQueue]. The scan is inline: awaiting a separately queued scan
  /// here would wait on an operation behind this one.
  Future<SessionCatalog> _loadCatalogIfNeeded(SessionFilesBackend files) async {
    if (_catalog.value is SessionCatalogLoading) {
      await _publishCatalog(files);
    }
    _requireCatalogAvailable();
    // A publish leaves the catalog Ready or throws; Failed threw above.
    return switch (_catalog.value) {
      SessionCatalogReady(:final catalog) => catalog,
      _ => throw StateError('catalog not ready after publish'),
    };
  }

  /// Run [operation] on the serialized queue with the catalog guaranteed
  /// loaded and available, handed to the operation as a value so downstream
  /// availability is the parameter's type, not a re-check. Mutations apply
  /// their own delta to the published catalog (see [_refreshCatalogEntry]);
  /// reads need nothing more.
  Future<T> _withCatalog<T>(
    Future<T> Function(SessionFilesBackend files, SessionCatalog catalog)
    operation,
  ) => _enqueue((files) async {
    final catalog = await _loadCatalogIfNeeded(files);
    return operation(files, catalog);
  });

  /// Re-publish after a mutation whose effect is known exactly; callers run in
  /// the operation queue, so no re-scan is needed.
  void _publishDelta(SessionCatalog Function(SessionCatalog current) update) {
    if (_catalog.value case SessionCatalogReady(:final catalog)) {
      _catalog.value = SessionCatalogReady(update(catalog));
      _bumpBytes();
      return;
    }
    throw StateError('catalog delta requires a ready catalog');
  }

  /// Splice [id]'s freshly classified entry into the catalog. Only one
  /// session's I/O; on failure it falls back to a full publish.
  Future<void> _refreshCatalogEntry(
    SessionFilesBackend files,
    String id,
  ) async {
    _ListedEntry entry;
    try {
      entry = await _classify(files, id);
    } catch (e) {
      debugPrint('Classify failed for session $id, rescanning catalog: $e');
      await _publishCatalog(files);
      return;
    }
    _publishDelta((catalog) => _spliceEntry(catalog, id, entry));
  }

  /// [catalog] with [id]'s entry replaced by [entry]'s verdict (or
  /// removed); SessionCatalog's constructor owns the ordering.
  SessionCatalog _spliceEntry(
    SessionCatalog catalog,
    String id,
    _ListedEntry entry,
  ) {
    final sessions = [...catalog.sessions]..removeWhere((s) => s.id == id);
    final damaged = [...catalog.damaged]..removeWhere((d) => d.id == id);
    final byteSizes = {...catalog.byteSizes}..remove(id);
    _applyClassifiedEntry(id, entry, sessions, damaged, byteSizes);
    return SessionCatalog(
      sessions: sessions,
      damaged: damaged,
      byteSizes: byteSizes,
    );
  }

  /// Add [entry]'s verdict for [id] to the catalog collections.
  void _applyClassifiedEntry(
    String id,
    _ListedEntry entry,
    List<SessionSummary> sessions,
    List<DamagedSession> damaged,
    Map<String, int> byteSizes,
  ) {
    switch (entry) {
      case final _SessionEntry session:
        sessions.add(
          _summaryFor(
            session.id,
            session.journal,
            session.dataBytes,
            interrupted: session.interrupted,
          ),
        );
        byteSizes[id] = session.byteTotal;
      case final _DamagedEntry damagedEntry:
        damaged.add(damagedEntry.damaged);
        byteSizes[id] = damagedEntry.byteTotal;
      case _UnlistedEntry():
    }
  }

  Future<void> _publishCatalog(SessionFilesBackend files) async {
    try {
      _catalog.value = SessionCatalogReady(await _readCatalog(files));
      _bumpBytes();
    } catch (error, stackTrace) {
      _catalog.value = SessionCatalogFailed(error, stackTrace);
      Error.throwWithStackTrace(error, stackTrace);
    }
  }

  // -- Recording side --------------------------------------------------------

  /// Open a new session directory for its first packet: id, dir, journal, and
  /// first data append in one round trip. Called by the writer at its FIRST
  /// write only; a no-data recording leaves no artifact.
  Future<SessionDataSink> _createDataSink({
    required SessionMeta meta,
    required Uint8List firstData,
  }) => _enqueue((files) async {
    _requireCatalogAvailable();
    final metaBytes = encodeSessionMeta(meta);
    final sink = await files.createSession(
      newSessionId(),
      metaBytes,
      firstData,
    );
    // The store owns the dir until _touchFinal/_abortSession; while live it is
    // invisible to listings, so no catalog load is forced.
    _liveBytes = metaBytes.length + firstData.length;
    _bumpBytes();
    _liveSessionId = sink.id;
    return NotifyingSessionDataSink._(sink, (ackedDataLength) {
      _liveBytes = metaBytes.length + ackedDataLength;
      _bumpBytes();
    });
  });

  /// Publish after recording without requiring an available catalog first.
  /// A delta is sufficient when Ready; Loading and Failed need a full scan.
  Future<void> _refreshAfterRecording(SessionFilesBackend files, String id) =>
      switch (_catalog.value) {
        SessionCatalogReady() => _refreshCatalogEntry(files, id),
        _ => _publishCatalog(files),
      };

  /// Write the completion marker (the only write of it anywhere).
  /// finalizeSession calls this after its count check passed; anything else
  /// gets [_abortSession]. Catalog failure cannot veto the marker or cleanup.
  Future<void> _touchFinal(String id) => _enqueue((files) async {
    try {
      await files.touchFinal(id);
    } finally {
      // Marker or not, the recording is over: the dir's outcome is whatever
      // the next catalog entry reads off disk, not the store's ownership.
      _liveSessionId = null;
      _liveBytes = 0;
    }
    await _refreshAfterRecording(files, id);
  });

  /// The writer latched a failure: [id] gets no marker. Drops ownership even
  /// when the catalog is unavailable, then publishes the interrupted verdict.
  Future<void> _abortSession(String id) => _enqueue((files) async {
    _liveSessionId = null;
    _liveBytes = 0;
    await _refreshAfterRecording(files, id);
  });

  // -- Listing and load ------------------------------------------------------

  /// The full directory read; per-directory sizes fall out of the classify.
  Future<SessionCatalog> _readCatalog(SessionFilesBackend files) async {
    final sessions = <SessionSummary>[];
    final damaged = <DamagedSession>[];
    final sizes = <String, int>{};
    for (final id in await files.listDirIds()) {
      final entry = await _classify(files, id);
      _applyClassifiedEntry(id, entry, sessions, damaged, sizes);
    }
    return SessionCatalog(
      sessions: sessions,
      damaged: damaged,
      byteSizes: sizes,
    );
  }

  Future<_ListedEntry> _classify(SessionFilesBackend files, String id) async {
    // The live dir is being appended off this queue; short-circuit before any
    // I/O so a mid-append stat can't read as damage.
    if (id == _liveSessionId) return const _UnlistedEntry();
    final dataBytes = await files.dataByteLength(id);
    final journalBytes = await files.readJournal(id);
    final hasData = dataBytes > 0;
    final hasMeta = journalBytes != null && journalBytes.isNotEmpty;
    // The `final` marker is zero bytes, so data + journal is the byte total.
    final byteTotal = dataBytes + (journalBytes?.length ?? 0);
    // Every damage verdict shares the identity and byte count above; only the
    // reason differs.
    _ListedEntry damaged(String reason) => _DamagedEntry(
      DamagedSession(
        id: id,
        hasData: hasData,
        hasMeta: hasMeta,
        reason: reason,
      ),
      byteTotal: byteTotal,
    );

    try {
      sessionIdCreatedAt(id);
    } on FormatException {
      return damaged('Not a session this store wrote (malformed id)');
    }

    SessionJournal journal;
    try {
      if (journalBytes == null) throw const FormatException('no journal');
      journal = parseSessionJournal(journalBytes);
    } on FormatException {
      return damaged('Session metadata unreadable');
    }

    final frameBytes = SessionChunkCodec(journal.meta.channelCount).frameBytes;
    if (dataBytes % frameBytes != 0) {
      // A write torn mid-frame: no prefix of this file is the recording,
      // so the session is damaged rather than silently shortened.
      return damaged('Sample data ends mid-frame');
    }
    final frames = dataBytes ~/ frameBytes;
    if (frames < 1) {
      // Crash-at-create artifact: the header line landed, the first data
      // append never did.
      return damaged('Recording never produced data');
    }
    // No completion marker: an interrupted recording. It loads and exports
    // like a complete session but lists as interrupted, and is never promoted.
    return _SessionEntry(
      id: id,
      journal: journal,
      dataBytes: dataBytes,
      interrupted: !await files.isFinalized(id),
      byteTotal: byteTotal,
    );
  }

  SessionSummary _summaryFor(
    String id,
    SessionJournal journal,
    int dataBytes, {
    required bool interrupted,
  }) {
    final meta = journal.meta;
    final edit = journal.effectiveEdit;
    final frames = dataBytes ~/ SessionChunkCodec(meta.channelCount).frameBytes;
    return SessionSummary(
      id: id,
      name: edit.name,
      notes: edit.notes,
      createdAt: sessionIdCreatedAt(id),
      durationMs: frames * 1000 ~/ meta.sampleRate,
      channelCount: meta.channelCount,
      sampleRate: meta.sampleRate,
      displayUnit: meta.displayUnit,
      deviceInfo: meta.deviceInfo,
      recordedAt: meta.recordedAt,
      channelLabels: meta.channelLabels,
      visibleChannels: edit.visibleChannels,
      interrupted: interrupted,
      testResult: edit.testResult,
    );
  }

  /// Read a session back: strict journal, whole frames from data.raw, sentinel
  /// runs becoming [SessionData.gaps]. Anything malformed throws.
  void _requireSessionLoadable(
    SessionCatalog catalog,
    String id,
    String operation,
  ) {
    if (catalog.session(id) == null) {
      throw StateError('$operation: session $id is unavailable or damaged');
    }
  }

  Future<SessionData> loadSession(String id) =>
      _withCatalog((files, catalog) async {
        _requireSessionLoadable(catalog, id, 'loadSession');
        final journalBytes = await files.readJournal(id);
        if (journalBytes == null) {
          throw StateError('loadSession: no journal for session $id');
        }
        final journal = parseSessionJournal(journalBytes);
        final meta = journal.meta;
        final data = await files.readData(id);
        if (data == null) {
          throw StateError('loadSession: no data for session $id');
        }
        return decodeAndPrepareSession(
          codec: SessionChunkCodec(meta.channelCount),
          bytes: data,
          calibrations: meta.calibration,
          sampleRate: meta.sampleRate,
          tares: meta.tares,
          ssnOrigin: meta.ssnOrigin,
          deviceKvs: meta.deviceKvs,
          // Derived channels replay from raw + frozen calibration against the
          // record-time profile snapshot; sessions recorded before it existed
          // take the CURRENT config (pre-release: devs can wipe those).
          mathProfile: meta.mathProfile ?? DerivedChannels.instance.profile,
        );
      });

  /// data.raw's bytes verbatim, for the damaged entry's hand-recovery export.
  /// Throws when absent. Rides the queue only for ordering against mutations.
  Future<Uint8List> rawDataBytes(String id) => _enqueue((files) async {
    final bytes = await files.readData(id);
    if (bytes == null || bytes.isEmpty) {
      throw StateError('no data bytes for session $id');
    }
    return bytes;
  });

  /// The journal's bytes verbatim, for the damaged entry's metadata export.
  Future<Uint8List> rawJournalBytes(String id) => _enqueue((files) async {
    final bytes = await files.readJournal(id);
    if (bytes == null || bytes.isEmpty) {
      throw StateError('no metadata bytes for session $id');
    }
    return bytes;
  });

  // -- Edits and destructive ops ---------------------------------------------

  /// Append one whole-snapshot edit line (last complete wins), truncating to
  /// the last complete line first so the new line never lands behind torn
  /// bytes.
  Future<void> editSession(
    String id,
    SessionEdit Function(SessionEdit current) update,
  ) => _withCatalog((files, catalog) async {
    _requireSessionLoadable(catalog, id, 'editSession');
    final journalBytes = await files.readJournal(id);
    if (journalBytes == null) {
      throw StateError('editSession: no journal for session $id');
    }
    final journal = parseSessionJournal(journalBytes);
    final edit = update(journal.effectiveEdit);
    final append = encodeSessionEdit(edit);
    await files.truncateJournal(id, journal.completeBytes);
    await files.appendJournal(id, append);
    await _refreshCatalogEntry(files, id);
  });

  Future<void> toggleVisibleChannel(String id, int index) =>
      editSession(id, (current) {
        final visible = [...current.visibleChannels];
        visible[index] = !visible[index];
        return current.copyWith(visibleChannels: visible);
      });

  Future<void> renameSession(String id, String name) =>
      editSession(id, (current) => current.copyWith(name: name));

  Future<void> setSessionNotes(String id, String notes) =>
      editSession(id, (current) => current.copyWith(notes: notes));

  /// Attach (or clear) a guided-test analysis. Whole-snapshot edit like the
  /// others; unknown/predating readers ignore the key.
  Future<void> setSessionTestResult(String id, TestResult? result) =>
      editSession(
        id,
        (current) => SessionEdit(
          name: current.name,
          notes: current.notes,
          visibleChannels: current.visibleChannels,
          testResult: result,
        ),
      );

  /// Delete the session directory.
  Future<void> deleteSession(String id) => _withCatalog((files, _) async {
    await files.delete(id);
    _publishDelta(
      (catalog) => _spliceEntry(catalog, id, const _UnlistedEntry()),
    );
  });

  // -- Recording lifecycle ---------------------------------------------------

  /// Start a streaming session from the caller-snapshotted [header]. Pure
  /// construction: the directory is only created by the writer's first packet,
  /// so this never fails and never leaves a data-less artifact. The caller
  /// snapshots everything, so this layer never imports the hub. The header's
  /// channel count must match the device's: the writer packs frames that
  /// wide, and the readback decodes with exactly the width in the journal.
  LiveSessionWriter _startSession(
    SessionHeader header, {
    required int sourceRingCapacity,
    required void Function(Object error) onWriteError,
  }) {
    // A wrong width is a silently corrupt journal + frame stream on disk, so
    // a real throw, not a debug assert: the one call site passes
    // kAdcChannelCount, so reaching this is a programming error.
    if (header.channelCount != kAdcChannelCount) {
      throw ArgumentError.value(
        header.channelCount,
        'header.channelCount',
        'must equal kAdcChannelCount ($kAdcChannelCount): journal and data '
            'frames would disagree',
      );
    }
    return LiveSessionWriter(
      header,
      sourceRingCapacity: sourceRingCapacity,
      onWriteError: onWriteError,
      sinkFactory: (meta, firstData) =>
          _createDataSink(meta: meta, firstData: firstData),
    );
  }

  /// Finalize a streaming session: drain the write queue, release the sink,
  /// verify the persisted length against the accepted-frames claim, and write
  /// the completion marker only if every step was clean. Throws on the first
  /// failure; the caller surfaces it, and a failure leaves no marker (the
  /// session lists as interrupted). If no data ever reached storage, there is
  /// nothing to finalize.
  Future<void> _finalizeSession({required LiveSessionWriter writer}) async {
    // TODO(known-issue): dart:io file ops have no timeout — a wedged
    // flush() (an ailing disk) hangs finalize, and stopSession with it,
    // forever. Web is covered by SinkWorkerTransport's per-request timeout.
    await writer.flush();
    final run = writer.run;
    // The writer latches the first write error; cleanup folds in only if none
    // latched yet.
    Object? error = writer.writeError;
    try {
      await writer.closeSink();
      if (run != null) {
        final id = run.sink.id;
        // Observe the closed artifact rather than trusting the last append ack.
        final persisted = await _enqueue((files) => files.dataByteLength(id));
        final expected = writer.expectedDataBytes;
        if (persisted != expected) {
          throw StateError(
            'Session $id: persisted $persisted bytes but counted $expected '
            '— the storage layer dropped samples',
          );
        }
        if (error == null) {
          await _touchFinal(id);
        }
      }
    } catch (e) {
      error ??= e;
    }
    if (error != null) {
      if (run != null) {
        try {
          await _abortSession(run.sink.id);
        } catch (_) {
          // Cleanup's catalog error must not replace the recording failure.
        }
      }
      // Not `throw error`: only_throw_errors bans throwing Object?. Latched
      // writer errors are StateErrors with no trace to preserve anyway.
      Error.throwWithStackTrace(error, StackTrace.current);
    }
  }

  /// Total bytes of every session file: the catalog's sizes plus the live
  /// recording's acked bytes. Stray files don't count.
  Future<int> usedBytes() =>
      _withCatalog((_, catalog) async => catalog.totalBytes + _liveBytes);
}

sealed class _ListedEntry {
  const new({required this.byteTotal});

  /// The directory's bytes as the scan found them (data + journal).
  final int byteTotal;
}

final class _SessionEntry extends _ListedEntry {
  const new({
    required this.id,
    required this.journal,
    required this.dataBytes,
    required this.interrupted,
    required super.byteTotal,
  });

  final String id;
  final SessionJournal journal;
  final int dataBytes;

  /// Loadable but unvouched: no completion marker. The listing flags it
  /// permanently.
  final bool interrupted;
}

final class _DamagedEntry extends _ListedEntry {
  const new(this.damaged, {required super.byteTotal});
  final DamagedSession damaged;
}

/// The store's in-flight recording dir, invisible to listings (its bytes come
/// from the store's live total).
final class _UnlistedEntry extends _ListedEntry {
  const new() : super(byteTotal: 0);
}

/// A [SessionDataSink] wrapper reporting every ack's absolute data.raw length,
/// so the store's live byte total tracks the recording.
class NotifyingSessionDataSink implements SessionDataSink {
  new _(this.inner, this.onAppend);

  final SessionDataSink inner;

  /// Called with the ack's absolute data.raw length after every append.
  final void Function(int ackedDataLength) onAppend;

  @override
  String get id => inner.id;

  @override
  Future<int> append(Uint8List bytes) async {
    final length = await inner.append(bytes);
    onAppend(length);
    return length;
  }

  @override
  Future<void> close() => inner.close();
}
