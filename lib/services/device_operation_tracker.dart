/// Counts asynchronous device operations that must finish before a recording
/// can start.
class DeviceOperationTracker {
  int _inFlight = 0;

  bool get busy => _inFlight > 0;

  /// Runs [body] while [busy] stays true until its future settles.
  Future<T> run<T>(Future<T> Function() body) {
    _inFlight++;
    final Future<T> result;
    try {
      result = body();
    } catch (e, stackTrace) {
      _inFlight--;
      return Future<T>.error(e, stackTrace);
    }
    return result.whenComplete(() {
      _inFlight--;
      assert(_inFlight >= 0);
    });
  }
}
