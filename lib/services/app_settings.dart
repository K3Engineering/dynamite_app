import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../models/device_profile.dart';
import '../models/display_unit.dart';

enum LiveReadoutLayout {
  columns,
  strips,
  badges;

  static LiveReadoutLayout fromName(String? name) =>
      LiveReadoutLayout.values.firstWhere(
        (layout) => layout.name == name,
        orElse: () => LiveReadoutLayout.columns,
      );
}

/// Application-wide settings, persisted via SharedPreferences.
///
/// Deliberately NOT here: channel labels (gone — row titles come from the
/// rig's load cell slots) and everything load cell (device slots, history —
/// owned by `RigState`).
class AppSettings extends ChangeNotifier {
  /// [_prefs] is injected (see `main`): the instance is available
  /// synchronously, so the load happens right here in the constructor and
  /// can never race a later setter.
  new({required this._prefs}) {
    // A missing or unrecognizable stored value falls back to the platform
    // default unit (mV/V — see [_displayUnit]).
    _displayUnit = DisplayUnit.fromName(_prefs.getString(_keyUnit));

    final active = _prefs.getStringList(_keyActiveChannels);
    if (active != null && active.length == kAdcChannelCount) {
      _activeChannels = active.map((s) => s == 'true').toList();
    }

    _liveReadoutLayout = LiveReadoutLayout.fromName(
      _prefs.getString(_keyLiveReadoutLayout),
    );
    _liveConfidenceDimming = _prefs.getBool(_keyLiveConfidenceDimming) ?? false;
    _livePeakToPeak = _prefs.getBool(_keyLivePeakToPeak) ?? false;

    _wakelockEnabled = _prefs.getBool(_keyWakelock) ?? false;

    _showDebugLiveValues = _prefs.getBool(_keyDebugLiveValues) ?? false;
  }

  static const String _keyUnit = 'display_unit';
  static const String _keyActiveChannels = 'active_channels';
  static const String _keyWakelock = 'wakelock_enabled';
  static const String _keyDebugLiveValues = 'debug_live_values';
  static const String _keyLiveReadoutLayout = 'live_readout_layout';
  static const String _keyLiveConfidenceDimming = 'live_confidence_dimming';
  static const String _keyLivePeakToPeak = 'live_peak_to_peak';

  final SharedPreferences _prefs;

  // mV/V is the default: it converts with board calibration alone, so a
  // fresh install shows meaningful numbers before any load cell is assigned
  // (force units need per-channel load-cell profiles).
  DisplayUnit _displayUnit = DisplayUnit.mVv;
  DisplayUnit get displayUnit => _displayUnit;

  /// Which channels are shown in the live view. Local to the live tab —
  /// each recorded session carries its own visibility set.
  List<bool> _activeChannels = List.filled(kAdcChannelCount, true);
  List<bool> get activeChannels => List.unmodifiableOf(_activeChannels);

  List<int> get activeChannelIndices => [
    for (int i = 0; i < _activeChannels.length; i++)
      if (_activeChannels[i]) i,
  ];

  bool _wakelockEnabled = false;
  bool get wakelockEnabled => _wakelockEnabled;

  /// Whether the live view shows the noise statistic (RMS by default).
  bool _showDebugLiveValues = false;
  bool get showDebugLiveValues => _showDebugLiveValues;

  LiveReadoutLayout _liveReadoutLayout = LiveReadoutLayout.columns;
  LiveReadoutLayout get liveReadoutLayout => _liveReadoutLayout;

  bool _liveConfidenceDimming = false;
  bool get liveConfidenceDimming => _liveConfidenceDimming;

  // False selects AC RMS; true selects peak-to-peak.
  bool _livePeakToPeak = false;
  bool get livePeakToPeak => _livePeakToPeak;

  Future<void> setDisplayUnit(DisplayUnit unit) async {
    _displayUnit = unit;
    notifyListeners();
    await _prefs.setString(_keyUnit, unit.name);
  }

  Future<void> setChannelActive(int index, bool active) async {
    _activeChannels[index] = active;
    notifyListeners();
    await _prefs.setStringList(
      _keyActiveChannels,
      _activeChannels.map((b) => b.toString()).toList(),
    );
  }

  Future<void> setWakelockEnabled(bool enabled) async {
    _wakelockEnabled = enabled;
    notifyListeners();
    await _prefs.setBool(_keyWakelock, enabled);
  }

  Future<void> setShowDebugLiveValues(bool enabled) async {
    _showDebugLiveValues = enabled;
    notifyListeners();
    await _prefs.setBool(_keyDebugLiveValues, enabled);
  }

  Future<void> setLiveReadoutLayout(LiveReadoutLayout layout) async {
    _liveReadoutLayout = layout;
    notifyListeners();
    await _prefs.setString(_keyLiveReadoutLayout, layout.name);
  }

  Future<void> setLiveConfidenceDimming(bool enabled) async {
    _liveConfidenceDimming = enabled;
    notifyListeners();
    await _prefs.setBool(_keyLiveConfidenceDimming, enabled);
  }

  Future<void> setLivePeakToPeak(bool enabled) async {
    _livePeakToPeak = enabled;
    notifyListeners();
    await _prefs.setBool(_keyLivePeakToPeak, enabled);
  }
}
