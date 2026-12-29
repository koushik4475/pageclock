import 'dart:async';
import 'dart:convert';
import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';
import '../models/reading_session.dart';
import 'session_repository.dart';
import '../sync/cloud_sync_session_repository.dart';
import '../sync/session_merge.dart';
import 'session_storage_lock_stub.dart'
    if (dart.library.html) 'session_storage_lock_web.dart';

/// Offline-first web repository that persists reading sessions in SharedPreferences
/// partitioned by account scope.
///
/// Features:
/// 1. Injectable storage partition key (guest vs user:<uid>).
/// 2. Locked read-merge-write with [SharedPreferences.reload] for cross-tab safety.
/// 3. Tombstone-on-clear for user scope in [hardDeleteAll] to prevent cloud resurrection.
/// 4. Sync methods for cloud coordinator ([allForSync], [applyRemote], [reloadFromStorage]).
class WebSessionRepository
    implements SessionRepository, CloudSyncSessionRepository {
  final SharedPreferences _prefs;
  final String _storageKey;
  final bool isUserScope;

  static const defaultStorageKey = 'pageclock_web_sessions_v1';

  final Map<String, ReadingSession> _cache = {};
  final _allController = StreamController<List<ReadingSession>>.broadcast();
  final _activeController = StreamController<ReadingSession?>.broadcast();

  WebSessionRepository(
    this._prefs, {
    String storageKey = defaultStorageKey,
    bool? isUser,
  })  : _storageKey = storageKey,
        isUserScope = isUser ?? storageKey.contains('_user_') {
    _loadFromStorage();
  }

  String get storageKey => _storageKey;

  void _loadFromStorage() {
    final raw = _prefs.getString(_storageKey);
    _cache.clear();
    if (raw != null && raw.isNotEmpty) {
      try {
        final list = json.decode(raw) as List<dynamic>;
        for (final item in list) {
          final session = ReadingSession.fromMap(
            Map<String, dynamic>.from(item as Map),
          );
          _cache[session.id] = session;
        }
      } catch (e) {
        debugPrint('[WebSessionRepository] Error loading sessions: $e');
      }
    }
    _broadcast();
  }

  /// Reloads repository data from storage and notifies listeners.
  /// Used by tab sync listeners and external updates.
  Future<void> reloadFromStorage() async {
    try {
      await _prefs.reload();
      _loadFromStorage();
    } catch (e) {
      debugPrint('[WebSessionRepository] Error reloading from storage: $e');
    }
  }

  Future<Map<String, ReadingSession>> _readLatest() async {
    await _prefs.reload();
    final raw = _prefs.getString(_storageKey);
    final latest = <String, ReadingSession>{};
    if (raw == null || raw.isEmpty) return latest;
    final decoded = json.decode(raw) as List<dynamic>;
    for (final item in decoded) {
      final session =
          ReadingSession.fromMap(Map<String, dynamic>.from(item as Map));
      latest[session.id] = session;
    }
    return latest;
  }

  Future<bool> _writeChange(
      bool Function(Map<String, ReadingSession>) change) async {
    return SessionStorageLock.run(_storageKey, () async {
      final latest = await _readLatest();
      final changed = change(latest);
      if (changed) {
        final list = latest.values.map((s) => s.toMap()).toList();
        final saved = await _prefs.setString(_storageKey, json.encode(list));
        if (!saved) {
          throw StateError(
            'Browser storage is full. Please export your reading data.',
          );
        }
      }
      _cache
        ..clear()
        ..addAll(latest);
      if (changed) _broadcast();
      return changed;
    });
  }

  void _broadcast() {
    final active = _getActiveInternal();
    _activeController.add(active);

    final all = _cache.values.where((s) => s.deletedAt == null).toList()
      ..sort((a, b) => b.startedAtUtc.compareTo(a.startedAtUtc));
    _allController.add(all);
  }

  ReadingSession? _getActiveInternal() {
    final openRows = _cache.values
        .where((s) => s.endedAtUtc == null && s.deletedAt == null)
        .toList()
      ..sort((a, b) => b.startedAtUtc.compareTo(a.startedAtUtc));

    if (openRows.isEmpty) return null;

    if (openRows.length > 1) {
      final now = DateTime.now().toUtc().millisecondsSinceEpoch;
      for (int i = 1; i < openRows.length; i++) {
        final orphaned = openRows[i];
        final dur = orphaned.durationMs > 0
            ? orphaned.durationMs
            : (now - orphaned.startedAtUtc - orphaned.pausedTotalMs)
                .clamp(0, 86400000);
        _cache[orphaned.id] = orphaned.copyWith(
          endedAtUtc: now,
          durationMs: dur,
          updatedAt: now,
        );
      }
    }

    return openRows.first;
  }

  @override
  Future<void> saveSession(ReadingSession session) async {
    await _writeChange((latest) {
      final merged = SessionMerge.merge(
        local: latest[session.id],
        remote: session,
      ).session;
      latest[session.id] = merged;
      return true;
    });
  }

  @override
  Future<void> updateSession(ReadingSession session) async {
    await saveSession(session);
  }

  @override
  Future<void> softDeleteSession(String id, {int? deletedAt}) async {
    await _writeChange((latest) {
      final session = latest[id];
      if (session == null) return false;
      final now = DateTime.now().toUtc().millisecondsSinceEpoch;
      final timestamp =
          deletedAt ?? (now > session.updatedAt ? now : session.updatedAt + 1);
      latest[id] = session.copyWith(
        deletedAt: timestamp,
        updatedAt: timestamp,
        clearNote: true,
      );
      return true;
    });
  }

  @override
  Future<bool> restoreSoftDeletedSession({
    required ReadingSession session,
    required int expectedDeletedAt,
  }) async {
    return _writeChange((latest) {
      final current = latest[session.id];
      if (current == null ||
          current.deletedAt != expectedDeletedAt ||
          current.updatedAt != expectedDeletedAt) return false;
      final now = DateTime.now().toUtc().millisecondsSinceEpoch;
      latest[session.id] = session.copyWith(
        clearDeletedAt: true,
        updatedAt: now > current.updatedAt ? now : current.updatedAt + 1,
      );
      return true;
    });
  }

  @override
  Future<ReadingSession?> getActiveSession() async {
    return _getActiveInternal();
  }

  @override
  Future<List<ReadingSession>> getAllSessions() async {
    final list = _cache.values.where((s) => s.deletedAt == null).toList();
    list.sort((a, b) => b.startedAtUtc.compareTo(a.startedAtUtc));
    return list;
  }

  @override
  Future<List<ReadingSession>> getSessionsBetween(
      int startUtc, int endUtc) async {
    return _cache.values
        .where((s) =>
            s.deletedAt == null &&
            s.startedAtUtc >= startUtc &&
            s.startedAtUtc <= endUtc)
        .toList();
  }

  @override
  Stream<List<ReadingSession>> watchAllSessions() {
    final initial = _cache.values.where((s) => s.deletedAt == null).toList()
      ..sort((a, b) => b.startedAtUtc.compareTo(a.startedAtUtc));
    return Stream.value(initial).concatWith([_allController.stream]);
  }

  @override
  Stream<ReadingSession?> watchActiveSession() {
    final initial = _getActiveInternal();
    return Stream.value(initial).concatWith([_activeController.stream]);
  }

  @override
  Future<void> hardDeleteAll() async {
    if (isUserScope) {
      await _writeChange((latest) {
        final now = DateTime.now().toUtc().millisecondsSinceEpoch;
        for (final entry in latest.entries.toList()) {
          final s = entry.value;
          final timestamp = now > s.updatedAt ? now : s.updatedAt + 1;
          latest[entry.key] = s.copyWith(
            deletedAt: timestamp,
            updatedAt: timestamp,
            clearNote: true,
          );
        }
        return latest.isNotEmpty;
      });
    } else {
      await SessionStorageLock.run(_storageKey, () async {
        await _prefs.reload();
        final hadStoredSessions = _prefs.containsKey(_storageKey);
        if (hadStoredSessions) {
          final removed = await _prefs.remove(_storageKey);
          if (!removed) {
            throw StateError(
                'Browser storage rejected the PageClock data reset.');
          }
        }
        _cache.clear();
        _broadcast();
      });
    }
  }

  @override
  Future<void> dispose() async {
    await _allController.close();
    await _activeController.close();
  }

  // -------------------------------------------------------------
  // Sync-only & partition inspection methods
  // -------------------------------------------------------------

  /// Returns all cached sessions including tombstones (`deletedAt != null`).
  Future<List<ReadingSession>> allForSync() async {
    return _cache.values.toList();
  }

  /// Applies remote sessions pulled from cloud into local partition.
  /// Uses LWW conflict resolution; saves to disk without side effects.
  Future<void> applyRemote(List<ReadingSession> remoteRows) async {
    if (remoteRows.isEmpty) return;
    await _writeChange((latest) {
      var changed = false;
      for (final remote in remoteRows) {
        final local = latest[remote.id];
        var shouldReplace = local == null;
        if (local != null) {
          if (remote.updatedAt > local.updatedAt) {
            shouldReplace = true;
          } else if (remote.updatedAt == local.updatedAt) {
            // Tombstone wins on tie; otherwise the server wins the tie.
            shouldReplace = remote.deletedAt != null || local.deletedAt == null;
          }
        }

        // A provider listening to this repository triggers another sync for
        // every local stream emission. Do not write/broadcast an identical
        // server row or pull->merge->push can keep scheduling itself forever.
        if (shouldReplace &&
            (local == null ||
                jsonEncode(remote.toMap()) != jsonEncode(local.toMap()))) {
          latest[remote.id] = remote;
          changed = true;
        }
      }

      return changed;
    });
  }

  @override
  void seedSampleData() {
    // Debug/testing helper
  }
}
