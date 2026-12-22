import 'dart:async';

import 'package:flutter/foundation.dart';

import '../utils/edge_watcher.dart';

/// One-second rebuild clock for the Devices tab's relative "last seen" ages.
/// Listening to link changes only starts or stops the clock; ticks notify this
/// object rather than every listener of the link manager.
class DeviceFreshnessTicker extends ChangeNotifier {
  new({required Listenable source, required this.hasDevices}) {
    _watcher = EdgeWatcher<bool>(
      sources: [source],
      now: () => _visible && hasDevices(),
      seed: false,
      effect: _setRunning,
    );
  }

  final bool Function() hasDevices;
  late final EdgeWatcher<bool> _watcher;
  Timer? _timer;
  bool _visible = false;

  void setVisible(bool visible) {
    if (_visible == visible) return;
    _visible = visible;
    // Visibility changes without a source notification.
    _watcher.check();
  }

  void _setRunning(bool running) {
    if (running) {
      _timer = Timer.periodic(
        const Duration(seconds: 1),
        (_) => notifyListeners(),
      );
    } else {
      _timer?.cancel();
      _timer = null;
    }
  }

  /// Safe to repeat; hot-restart cleanup has two independent entry points.
  void stop() {
    _watcher.dispose();
    _timer?.cancel();
    _timer = null;
  }

  @override
  void dispose() {
    stop();
    super.dispose();
  }
}
