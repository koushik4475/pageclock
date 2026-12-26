import 'dart:js_interop';

import 'session_storage_lock_stub.dart' as local;

@JS('navigator.locks')
external _LockManager? get _locks;

extension type _LockManager(JSObject _) implements JSObject {
  external JSPromise<JSAny?> request(JSString name, JSFunction callback);
}

/// Hold the browser's exclusive lock until the entire storage write settles.
class SessionStorageLock {
  static Future<T> run<T>(String key, Future<T> Function() action) async {
    final locks = _locks;
    if (locks == null) return local.SessionStorageLock.run(key, action);

    late Future<T> result;
    JSPromise<JSAny?> write(JSAny? lock) {
      result = Future.sync(action);
      // Keep Dart errors and their stack traces on the original future.
      return result.then<JSAny?>((_) => null,
          onError: (Object _, StackTrace __) => null).toJS;
    }

    await locks.request('pageclock-storage-$key'.toJS, write.toJS).toDart;
    return result;
  }
}
