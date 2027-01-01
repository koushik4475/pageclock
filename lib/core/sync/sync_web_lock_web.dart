import 'dart:async';
import 'dart:js_interop';

@JS('navigator')
external _Navigator? get _navigator;

extension type _Navigator(JSObject _) implements JSObject {
  external _LockManager? get locks;
}

extension type _LockManager(JSObject _) implements JSObject {
  external JSPromise<JSAny?> request(
    String name,
    JSObject options,
    JSFunction callback,
  );
}

/// Web implementation of cross-tab leader election using Web Locks API.
///
/// Prevents concurrent tabs from pushing overlapping batches simultaneously.
/// If Web Locks is unavailable or rejected by the browser sandbox, executes
/// directly as merges are fully idempotent.
class SyncWebLock {
  const SyncWebLock._();

  static Future<T?> runWithLock<T>(
    String lockName,
    Future<T> Function() action,
  ) async {
    try {
      final locks = _navigator?.locks;
      if (locks != null) {
        final completer = Completer<T?>();
        final options = {'ifAvailable': true}.jsify()! as JSObject;

        void callback(JSAny? lock) {
          if (lock == null) {
            // Another tab is actively holding the sync lock
            completer.complete(null);
            return;
          }
          unawaited(
            action().then(
              completer.complete,
              onError: completer.completeError,
            ),
          );
        }

        locks.request(lockName, options, callback.toJS);
        return await completer.future;
      }
    } catch (_) {
      // Fallback
    }
    return action();
  }
}
