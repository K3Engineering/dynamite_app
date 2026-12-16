import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../models/device_profile.dart';
import '../models/display_unit.dart';
import '../models/stats_table_options.dart';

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

    _wakelockEnabled = _prefs.getBool(_keyWakelock) ?? false;

    _showDebugLiveValues = _prefs.getBool(_keyDebugLiveValues) ?? false;

    _statsTableLayout = StatsTableLayout.fromName(
      _prefs.getString(_keyStatsTableLayout),
    );
    _channelHeaderStyle = ChannelHeaderStyle.fromName(
      _prefs.getString(_keyChannelHeaderStyle),
    );
    _clipIndicatorStyle = ClipIndicatorStyle.fromName(
      _prefs.getString(_keyClipIndicatorStyle),
    );
  }

  static const String _keyUnit = 'display_unit';
  static const String _keyActiveChannels = 'active_channels';
  static const String _keyWakelock = 'wakelock_enabled';
  static const String _keyDebugLiveValues = 'debug_live_values';
  static const String _keyStatsTableLayout = 'stats_table_layout';
  static const String _keyChannelHeaderStyle = 'channel_header_style';
  static const String _keyClipIndicatorStyle = 'clip_indicator_style';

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

  /// Whether the live view shows the debug-only "AC RMS" stat row.
  bool _showDebugLiveValues = false;
  bool get showDebugLiveValues => _showDebugLiveValues;

  StatsTableLayout _statsTableLayout = StatsTableLayout.channelsAsColumns;
  StatsTableLayout get statsTableLayout => _statsTableLayout;

  ChannelHeaderStyle _channelHeaderStyle = ChannelHeaderStyle.eyeIcons;
  ChannelHeaderStyle get channelHeaderStyle => _channelHeaderStyle;

  ClipIndicatorStyle _clipIndicatorStyle = ClipIndicatorStyle.headerIcon;
  ClipIndicatorStyle get clipIndicatorStyle => _clipIndicatorStyle;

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

  Future<void> setStatsTableLayout(StatsTableLayout value) async {
    _statsTableLayout = value;
    notifyListeners();
    await _prefs.setString(_keyStatsTableLayout, value.storageName);
  }

  Future<void> setChannelHeaderStyle(ChannelHeaderStyle value) async {
    _channelHeaderStyle = value;
    notifyListeners();
    await _prefs.setString(_keyChannelHeaderStyle, value.storageName);
  }

  Future<void> setClipIndicatorStyle(ClipIndicatorStyle value) async {
    _clipIndicatorStyle = value;
    notifyListeners();
    await _prefs.setString(_keyClipIndicatorStyle, value.storageName);
  }
}
