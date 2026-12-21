import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:meta/meta.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../models/board_calibration.dart';
import '../models/device_flash.dart';
import '../models/load_cell.dart';
import 'app_events.dart';
import 'link_backend.dart';

/// The read state and its separately held mutation and link-event companions
/// from [RigState.create].
class RigAccess {
  const new({
    required this.state,
    required this.mutator,
    required this.linkEvents,
  });

  final RigState state;
  final RigMutator mutator;
  final RigLinkEvents linkEvents;
}

/// Unguarded rig mutations. Kept separate from [RigState] so widgets receive
/// reads through Provider and writes only through `DeviceSessionGate`.
class RigMutator {
  // Private constructors cannot use the lint's `new` shorthand.
  // ignore: unnecessary_type_name_in_constructor
  RigMutator._(this._state);

  final RigState _state;

  void setSlot(int i, LoadCellProfile cell, String deviceName) =>
      _state._setSlot(i, cell, deviceName);

  void clearSlot(int i) => _state._clearSlot(i);

  void swapSlots(int a, int b) => _state._swapSlots(a, b);

  void revert() => _state._revert();

  Future<bool> saveToDevice() => _state._saveToDevice();

  Future<bool> revertUserCalibration() => _state._revertUserCalibration();
}

/// Link-driven rig transitions that stay available in every session state.
class RigLinkEvents {
  // Private constructors cannot use the lint's `new` shorthand.
  // ignore: unnecessary_type_name_in_constructor
  RigLinkEvents._(this._state);

  final RigState _state;

  void onFlashRead(
    String deviceId,
    String deviceName,
    LinkBackend backend,
    DeviceFlash flash,
  ) => _state._onFlashRead(deviceId, deviceName, flash, backend);

  void onLinkDropped() => _state._onLinkDropped();
}

/// Owns the rig: the slot list read from the connected device, unsaved edits,
/// and the cross-device cell history. Unsaved edits die with a disconnect or
/// a replaced document; typed-in cell values survive in [history].
class RigState extends ChangeNotifier {
  // Private constructor needs the type name for the lint's `new` shorthand.
  // ignore: unnecessary_type_name_in_constructor
  RigState._({required this._prefs, required this._events}) {
    _loadHistory();
  }

  /// Builds the read model and its separately-held mutation capabilities.
  static RigAccess create({
    required SharedPreferences prefs,
    required AppEvents events,
  }) {
    final state = RigState._(prefs: prefs, events: events);
    return RigAccess(
      state: state,
      mutator: RigMutator._(state),
      linkEvents: RigLinkEvents._(state),
    );
  }

  static const String _keyHistory = 'rig_history';

  /// History is a suggestion list, not an archive; least-recently-seen evicted.
  static const int historyCap = 50;

  final SharedPreferences _prefs;
  final AppEvents _events;

  /// The rig's document state (see [_DocState]).
  _DocState _doc = const _NoDoc();

  List<RigHistoryEntry> _history = [];

  // -- Reads -----------------------------------------------------------------

  /// Pending edits when dirty, else the device's flash state.
  RigSlots get effectiveSlots => switch (_doc) {
    _NoDoc() => RigSlots.empty(),
    _Clean(:final flash) => flash.slots,
    _Dirty(:final slots) => slots,
  };

  /// Cells converting the four channels (slots 0–3 of [effectiveSlots]).
  List<LoadCellProfile?> get channelCells => effectiveSlots.channelCells;

  /// Live-view row titles: cell title or bare 'CH n'.
  List<String> get channelTitles => effectiveSlots.channelTitles;

  bool get hasPending => _doc is _Dirty;

  /// Whether this connection has delivered its flash document.
  bool get hasDeviceDoc => _doc is _LoadedDoc;

  /// The board half of the flash document.
  BoardCalibration? get boardCalibration => switch (_doc) {
    _NoDoc() => null,
    _LoadedDoc(:final flash) => flash.board,
  };

  /// The raw KVS snapshot as last read (refreshed by a verified save).
  KvsSnapshot? get kvsSnapshot => switch (_doc) {
    _NoDoc() => null,
    _LoadedDoc(:final flash) => flash.kvs,
  };

  List<RigHistoryEntry> get history => List.unmodifiableOf(_history);

  // -- Connection events ------------------------------------------------------

  /// A flash document arrived during connect: adopt it and record every
  /// populated slot in the cell history. Fires once per connect in practice.
  ///
  /// A second read mid-connection replaces the document; any pending edits
  /// seeded from the old document are discarded ([RigEditsDiscarded] is
  /// emitted): keeping them would apply a buffer to a document it was never
  /// diffed against, so a save could write the old document's slots to a
  /// different device.
  void _onFlashRead(
    String deviceId,
    String deviceName,
    DeviceFlash flash,
    LinkBackend backend,
  ) {
    assert(deviceId.isNotEmpty, 'a flash read belongs to an identified device');

    final replacedDirty = _doc is _Dirty;
    if (replacedDirty) _events.emit(const RigEditsDiscarded());
    // Assert fires with the safe state already established: debug/test trips
    // loudly, release lands on the discard branch above.
    _doc = _Clean(_RigDocument(flash: flash, backend: backend));
    assert(
      !replacedDirty,
      'flash read while dirty: unsaved edits were discarded',
    );

    // Every populated slot was seen now; one persist for the batch.
    final now = DateTime.now();
    var seenAny = false;
    for (int i = 0; i < kRigSlotCount; ++i) {
      final cell = flash.slots[i];
      if (cell != null) {
        _upsertHistory(cell, deviceName, now, persist: false);
        seenAny = true;
      }
    }
    if (seenAny) unawaited(_persistHistory());

    notifyListeners();
  }

  /// The link went away: the flash document and any unsaved edits die with the
  /// connection ([RigEditsDiscarded] is emitted for the latter).
  void _onLinkDropped() {
    final doc = _doc;
    if (doc is _NoDoc) return;
    if (doc is _Dirty) _events.emit(const RigEditsDiscarded());
    _doc = const _NoDoc();
    notifyListeners();
  }

  // -- Edits (UI gestures; require a read doc — see [hasDeviceDoc]) ------------

  /// Run [edit] over the effective slots and store the result as the pending
  /// buffer, promoting a clean document to dirty. The buffer always sits next
  /// to the document it seeded from, so a save can never apply a buffer to a
  /// superseded document.
  void _edit(RigSlots Function(RigSlots base) edit) {
    final doc = _doc;
    _doc = switch (doc) {
      _NoDoc() => throw StateError('edits require a read flash document'),
      _Clean(:final document, :final flash) => _Dirty(
        document,
        edit(flash.slots),
      ),
      _Dirty(:final document, :final slots) => _Dirty(document, edit(slots)),
    };
  }

  /// Place [cell] into slot [i]; recorded in history immediately.
  void _setSlot(int i, LoadCellProfile cell, String deviceName) {
    _edit((slots) => slots.withSlot(i, cell));
    _upsertHistory(cell, deviceName, DateTime.now());
    notifyListeners();
  }

  /// Empty slot [i]; not recorded in history (unlike [RigState._setSlot]).
  void _clearSlot(int i) {
    _edit((slots) => slots.withSlot(i, null));
    notifyListeners();
  }

  /// Swap the contents of slots [a] and [b] (the drag gesture). Insert-style
  /// reorder is not offered: a swap never shifts the list under the user's
  /// finger.
  void _swapSlots(int a, int b) {
    if (a == b) return;
    _edit((slots) => slots.withSwap(a, b));
    notifyListeners();
  }

  /// Discard pending edits; the flash state becomes effective again.
  void _revert() {
    final doc = _doc;
    if (doc is! _Dirty) return;
    _doc = _Clean(doc.document);
    notifyListeners();
  }

  /// Write the edited slots to the device, then verify with a read-back. False
  /// on failure; pending edits are kept so the user can retry or revert.
  @useResult
  Future<bool> _saveToDevice() async {
    final doc = _doc;
    if (doc is! _Dirty) return true;
    final edited = doc.slots;
    final KvsSnapshot readBack;
    final RigSlots verified;
    try {
      readBack = await doc.backend.writeSlots(
        doc.flash.kvs,
        edited.toKv(),
        reconcileAll: doc.document.slotBaseIsUncertain,
      );
      verified = RigSlots.fromKv(readBack.user);
    } catch (_) {
      _markSlotBaseUncertain(doc);
      return false;
    }
    // A mismatched read-back and a state that moved under the in-flight write
    // (an edit, a re-read, or a link drop all replace the state object) are
    // the same answer to the caller. Compare in the DEVICE's serialized form:
    // toKv is what the write sent, so the documented normalizations (whitespace
    // runs in names flatten, integral values lose their fraction) can't fail
    // every save on formatting alone.
    if (!mapEquals(verified.toKv(), edited.toKv()) || !identical(_doc, doc)) {
      _markSlotBaseUncertain(doc);
      return false;
    }
    // Adopt the read-back's slots (with any normalization), the read-time
    // board, and the fresh KVS.
    _doc = _Clean(
      _RigDocument(
        backend: doc.backend,
        flash: DeviceFlash(
          board: doc.flash.board,
          slots: verified,
          kvs: readBack,
          pgaGains: doc.flash.pgaGains,
        ),
      ),
    );
    notifyListeners();
    return true;
  }

  /// Delete the User-namespace recalibration so the factory calibration applies
  /// again, returning the verifying snapshot under the same feed pause. False
  /// on a backend failure, leaving the document untouched. A missing document
  /// is a caller bug. The lc* slot keys are disjoint from the board's
  /// cal.*/ch* keys, so pending slot edits stay attached to the new base.
  @useResult
  Future<bool> _revertUserCalibration() async {
    final doc = _doc;
    if (doc is! _LoadedDoc) {
      throw StateError('calibration revert requires a read flash document');
    }
    late final KvsSnapshot readBack;
    try {
      readBack = await doc.backend.revertUserCalibration(doc.flash.kvs);
    } catch (_) {
      return false;
    }
    if (!identical(_doc, doc)) return false;
    final updated = _RigDocument(
      backend: doc.backend,
      flash: DeviceFlash.fromKvs(readBack, pgaGains: doc.flash.pgaGains),
    );
    _doc = switch (doc) {
      _Dirty(:final slots) => _Dirty(updated, slots),
      _Clean() => _Clean(updated),
    };
    notifyListeners();
    return true;
  }

  /// A failed attempt can leave confirmed device writes on either side of the
  /// old base, including when the user edited while the attempt was in flight.
  /// Pin a full reconciliation to every edit buffer still sharing that base.
  void _markSlotBaseUncertain(_Dirty failed) {
    if (failed.document.slotBaseIsUncertain) return;
    final current = _doc;
    if (current is! _LoadedDoc ||
        !identical(current.document, failed.document)) {
      return;
    }
    final updated = _RigDocument(
      flash: failed.flash,
      backend: failed.backend,
      slotBaseIsUncertain: true,
    );
    _doc = switch (current) {
      _Clean() => _Clean(updated),
      _Dirty(:final slots) => _Dirty(updated, slots),
    };
  }

  // -- History persistence ------------------------------------------------------

  /// Newest-first, stable: Dart's sort is not, and ties on lastSeen are common
  /// (a flash read stamps every slot with the same now), so tie-break on the
  /// original index to keep first-seen order.
  void _sortHistory() {
    final decorated = [
      for (var i = 0; i < _history.length; ++i) (i, _history[i]),
    ];
    decorated.sort((a, b) {
      final byRecency = b.$2.lastSeen.compareTo(a.$2.lastSeen);
      return byRecency != 0 ? byRecency : a.$1.compareTo(b.$1);
    });
    _history = [for (final d in decorated) d.$2];
  }

  void _upsertHistory(
    LoadCellProfile cell,
    String deviceName,
    DateTime now, {
    bool persist = true,
  }) {
    for (final e in _history) {
      if (e.cell == cell) {
        e.lastSeen = now;
        e.deviceName = deviceName;
        _sortHistory();
        if (persist) unawaited(_persistHistory());
        return;
      }
    }
    _history.add(
      RigHistoryEntry(cell: cell, lastSeen: now, deviceName: deviceName),
    );
    _sortHistory();
    if (_history.length > historyCap) {
      _history = _history.sublist(0, historyCap);
    }
    if (persist) unawaited(_persistHistory());
  }

  Future<void> _persistHistory() => _prefs.setString(
    _keyHistory,
    jsonEncode([for (final e in _history) e.toJson()]),
  );

  void _loadHistory() {
    final raw = _prefs.getString(_keyHistory);
    if (raw == null || raw.isEmpty) return;
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! List) return;
      _history = [for (final e in decoded) ?_tryParseHistoryEntry(e)];
    } catch (e) {
      debugPrint('Failed to parse rig history: $e');
    }
  }

  /// A malformed entry drops just itself, not the whole history.
  static RigHistoryEntry? _tryParseHistoryEntry(Object? e) {
    try {
      return RigHistoryEntry.fromJson(Map<String, dynamic>.from(e! as Map));
    } catch (_) {
      return null;
    }
  }
}

// ---------------------------------------------------------------------------
// Document state
// ---------------------------------------------------------------------------

/// The rig's document state: nothing read yet, the document as read, or the
/// document plus an unsaved edit buffer. Sealed so "edits without a document"
/// cannot exist: the buffer lives in [_Dirty], next to the document it
/// seeded from. The state object is replaced (never mutated) on every
/// transition, so identity comparison pins a state in time (see
/// [RigMutator.saveToDevice]).
sealed class _DocState {
  const new();
}

/// No flash document read yet, or it died with the link (see
/// [RigLinkEvents.onLinkDropped]).
final class _NoDoc extends _DocState {
  const new();
}

/// A flash value and the backend that read it. Saves pin both the write target
/// and its diff base to this one delivery.
final class _RigDocument {
  const new({
    required this.flash,
    required this.backend,
    this.slotBaseIsUncertain = false,
  });

  final DeviceFlash flash;
  final LinkBackend backend;

  /// The next slot save must not trust equality with the last verified base.
  final bool slotBaseIsUncertain;
}

sealed class _LoadedDoc extends _DocState {
  const new(this.document);

  final _RigDocument document;

  DeviceFlash get flash => document.flash;

  LinkBackend get backend => document.backend;
}

/// The flash document as read; no unsaved edits.
final class _Clean extends _LoadedDoc {
  const new(super.document);
}

/// The flash document plus [slots], its unsaved edit buffer (seeded from the
/// document by the first edit — see [RigState._edit]).
final class _Dirty extends _LoadedDoc {
  const new(super.document, this.slots);

  /// The pending edit buffer.
  final RigSlots slots;
}

/// A "last seen" cell, offered as a quick pick when filling a slot. Advisory
/// app memory only; the device is the rig's truth. Identity is the profile
/// value, so two physically distinct identical cells are one entry.
class RigHistoryEntry {
  new({required this.cell, required this.lastSeen, required this.deviceName});

  final LoadCellProfile cell;
  DateTime lastSeen;

  /// Device the entry was last seen on, for display.
  String deviceName;

  Map<String, dynamic> toJson() => {
    'cell': cell.toJson(),
    'lastSeen': lastSeen.millisecondsSinceEpoch,
    'deviceName': deviceName,
  };

  factory fromJson(Map<String, dynamic> json) => RigHistoryEntry(
    cell: LoadCellProfile.fromJson(
      Map<String, dynamic>.from(json['cell'] as Map),
    ),
    lastSeen: DateTime.fromMillisecondsSinceEpoch(json['lastSeen'] as int),
    deviceName: json['deviceName'] as String? ?? '',
  );
}
