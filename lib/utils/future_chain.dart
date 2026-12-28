import 'dart:async';

/// Serializes async ops FIFO: each op starts only after every previously
/// enqueued op has settled. An op's result and error go to its own caller
/// only — the chain copy swallows errors, so one failed op never blocks or
/// poisons the ones behind it. Same-chain re-entrant [run] throws [StateError]
/// instead of deadlocking; operations already on a chain must compose directly.
class FutureChain {
  static final Object _operationZoneKey = Object();

  Future<void> _tail = Future<void>.value();

  Future<T> run<T>(Future<T> Function() op) {
    // Zones follow async/await; identity leaves cross-chain composition legal.
    if (identical(Zone.current[_operationZoneKey], this)) {
      throw StateError(
        'Re-entrant FutureChain.run would deadlock; '
        'call the unqueued internal operation instead',
      );
    }

    final result = _tail.then<T>(
      (_) => runZoned(op, zoneValues: {_operationZoneKey: this}),
    );
    _tail = result.then<void>((_) {}, onError: (_) {});
    return result;
  }
}
