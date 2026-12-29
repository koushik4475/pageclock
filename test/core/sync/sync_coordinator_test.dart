import 'dart:convert';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:pageclock/core/account/account_scope.dart';
import 'package:pageclock/core/models/reading_session.dart';
import 'package:pageclock/core/models/subject.dart';
import 'package:pageclock/core/repository/subject_repository_contract.dart';
import 'package:pageclock/core/repository/web_session_repository.dart';
import 'package:pageclock/core/sync/cloud_session_data_source.dart';
import 'package:pageclock/core/sync/sync_coordinator.dart';
import 'package:pageclock/core/sync/sync_meta.dart';
import 'package:pageclock/core/sync/sync_status.dart';

class MockCloudSessionDataSource implements CloudSessionDataSource {
  final List<CloudSessionRow> remoteRows = [];
  final List<ReadingSession> pushedBatches = [];
  final List<ReadingSession> pushedSingles = [];

  bool failNextBatchWithPoisonPill = false;
  String poisonPillSessionId = '';
  bool failWithUserCap = false;
  bool failNextPush = false;
  bool failNextSingleWithNetwork = false;

  @override
  Future<CloudPullResponse> pullSessions({
    required String userId,
    required int afterServerSeq,
    int limit = 500,
  }) async {
    final matching = remoteRows
        .where((r) => r.serverSeq > afterServerSeq)
        .take(limit)
        .toList();

    int maxSeq = afterServerSeq;
    for (final r in matching) {
      if (r.serverSeq > maxSeq) {
        maxSeq = r.serverSeq;
      }
    }

    return CloudPullResponse(rows: matching, maxServerSeq: maxSeq);
  }

  @override
  Future<void> pushBatch({
    required String userId,
    required List<ReadingSession> sessions,
  }) async {
    if (failWithUserCap) {
      throw Exception('reading_sessions_user_cap (P0001)');
    }
    if (failNextPush) {
      failNextPush = false;
      throw Exception('Temporary network error');
    }
    if (failNextBatchWithPoisonPill) {
      failNextBatchWithPoisonPill = false;
      throw Exception('PostgrestException: Check constraint violated');
    }
    pushedBatches.addAll(sessions);
  }

  @override
  Future<void> pushSingle({
    required String userId,
    required ReadingSession session,
  }) async {
    if (failNextSingleWithNetwork) {
      failNextSingleWithNetwork = false;
      throw Exception('SocketException: Connection reset by peer');
    }
    if (session.id == poisonPillSessionId) {
      throw Exception('PostgrestException: Invalid session ID format');
    }
    pushedSingles.add(session);
  }
}

class _RejectFirstPull extends WebSessionRepository {
  _RejectFirstPull(SharedPreferences prefs, String key)
      : super(prefs, storageKey: key, isUser: true);

  bool reject = true;

  @override
  Future<void> applyRemote(List<ReadingSession> remoteRows) async {
    if (reject) {
      reject = false;
      throw StateError('Storage quota exceeded');
    }
    await super.applyRemote(remoteRows);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  ReadingSession createSession({
    required String id,
    required int updatedAt,
    int? endedAtUtc = 1700001800000,
    int? deletedAt,
    String? note = 'Sync test session',
    String? subjectId,
  }) {
    return ReadingSession(
      id: id,
      startedAtUtc: 1700000000000,
      endedAtUtc: endedAtUtc,
      durationMs: 1800000,
      tzOffsetMin: 0,
      note: note,
      subjectId: subjectId,
      source: 'timer',
      createdAt: 1700000000000,
      updatedAt: updatedAt,
      deletedAt: deletedAt,
    );
  }

  group('SyncCoordinator Engine & Lifecycle (M4)', () {
    late SharedPreferences prefs;
    late WebSessionRepository repository;
    late MockCloudSessionDataSource dataSource;
    const userId = 'usr_test_coordinator_123';

    setUp(() async {
      SharedPreferences.setMockInitialValues({});
      prefs = await SharedPreferences.getInstance();
      repository = WebSessionRepository(
        prefs,
        storageKey: AccountScope.userSessionsKey(userId),
        isUser: true,
      );
      dataSource = MockCloudSessionDataSource();
    });

    test('a failed local write leaves the pull unacknowledged until retry', () async {
      repository = _RejectFirstPull(prefs, AccountScope.userSessionsKey(userId));
      final remote = createSession(id: 'retry', updatedAt: 5000);
      dataSource.remoteRows.add(CloudSessionRow(session: remote, serverSeq: 501));
      final coordinator = SyncCoordinator(
        prefs: prefs,
        repository: repository,
        dataSource: dataSource,
        userId: userId,
        autoSync: false,
      );
      addTearDown(coordinator.dispose);
      await coordinator.sync();
      expect(coordinator.syncMeta.cursor, 0);
      expect(coordinator.syncMeta.syncedVersions, isEmpty);
      expect(await repository.getAllSessions(), isEmpty);

      await coordinator.sync();
      expect(coordinator.syncMeta.cursor, 501);
      expect(coordinator.syncMeta.syncedVersions[remote.id], remote.updatedAt);
      expect((await repository.getAllSessions()).single.id, remote.id);
      expect(dataSource.pushedBatches, isEmpty);
    });

    test('happy path: pulls remote changes and pushes local dirty sessions', () async {
      // 1. Add remote row
      final remoteSession = createSession(id: 'sess_remote_1', updatedAt: 2000, note: 'From Cloud');
      dataSource.remoteRows.add(CloudSessionRow(session: remoteSession, serverSeq: 10));

      // 2. Add local dirty session
      final localSession = createSession(id: 'sess_local_1', updatedAt: 1500, note: 'From Local Device');
      await repository.saveSession(localSession);

      final coordinator = SyncCoordinator(
        prefs: prefs,
        repository: repository,
        dataSource: dataSource,
        userId: userId,
        autoSync: false,
      );

      // Trigger sync and wait for it to complete
      await coordinator.sync();

      // Local repository now contains both sessions
      final allSessions = await repository.getAllSessions();
      expect(allSessions.length, equals(2));
      expect(allSessions.any((s) => s.id == 'sess_remote_1'), isTrue);
      expect(allSessions.any((s) => s.id == 'sess_local_1'), isTrue);

      // Push was acknowledged
      expect(dataSource.pushedBatches.any((s) => s.id == 'sess_local_1'), isTrue);

      // Cursor was updated to highest serverSeq
      expect(coordinator.syncMeta.cursor, equals(10));

      // Status is synced
      expect(coordinator.state.status, equals(SyncStatus.synced));
    });

    test('pulled rows are not echoed back in push batch', () async {
      final remoteSession = createSession(id: 'sess_remote_echo_test', updatedAt: 5000);
      dataSource.remoteRows.add(CloudSessionRow(session: remoteSession, serverSeq: 1));

      final coordinator = SyncCoordinator(
        prefs: prefs,
        repository: repository,
        dataSource: dataSource,
        userId: userId,
        autoSync: false,
      );

      await coordinator.sync();

      // Pushed batches must be empty because the pulled row was not locally dirty!
      expect(dataSource.pushedBatches, isEmpty);
      expect(coordinator.state.status, equals(SyncStatus.synced));
    });

    test('cursor overlap test: device pulls row committed with older timestamp', () async {
      final coordinator = SyncCoordinator(
        prefs: prefs,
        repository: repository,
        dataSource: dataSource,
        userId: userId,
        autoSync: false,
      );

      // Suppose device A already progressed cursor to 250
      coordinator.syncMeta.cursor = 250;
      await coordinator.syncMeta.save(prefs);

      // Device B commits an offline session with server_seq = 210 (within the 200-row overlap)
      final lateRow = createSession(id: 'sess_late_offline', updatedAt: 1000);
      dataSource.remoteRows.add(CloudSessionRow(session: lateRow, serverSeq: 210));

      // Device A syncs with default overlap (200 rows)
      await coordinator.sync(firstPullOverlap: 200);

      // Device A successfully pulled the row
      final all = await repository.getAllSessions();
      expect(all.any((s) => s.id == 'sess_late_offline'), isTrue);
    });

    test('poison-pill handling: isolates invalid row into quarantine, remaining rows sync', () async {
      final validSession = createSession(id: 'sess_valid_1', updatedAt: 1000);
      final poisonSession = createSession(id: 'sess_poison_2', updatedAt: 1000);

      await repository.saveSession(validSession);
      await repository.saveSession(poisonSession);

      dataSource.failNextBatchWithPoisonPill = true;
      dataSource.poisonPillSessionId = 'sess_poison_2';

      final coordinator = SyncCoordinator(
        prefs: prefs,
        repository: repository,
        dataSource: dataSource,
        userId: userId,
        autoSync: false,
      );

      await coordinator.sync();

      // Batch failed, single push succeeded for valid row and failed for poison row
      expect(dataSource.pushedSingles.any((s) => s.id == 'sess_valid_1'), isTrue);
      expect(coordinator.syncMeta.quarantine.containsKey('sess_poison_2'), isTrue);
      expect(coordinator.syncMeta.isDirty(poisonSession), isFalse); // Quarantined rows excluded
      expect(coordinator.state.status, equals(SyncStatus.needsAttention));
      expect(coordinator.state.quarantinedCount, equals(1));
    });

    test('automatically retries a transient push failure', () async {
      final session = createSession(id: 'sess_retry', updatedAt: 1000);
      await repository.saveSession(session);
      dataSource.failNextPush = true;
      final coordinator = SyncCoordinator(
        prefs: prefs, repository: repository, dataSource: dataSource,
        userId: userId, autoSync: false,
      );
      await coordinator.sync();
      expect(coordinator.state.status, equals(SyncStatus.offline));
      await Future<void>.delayed(const Duration(seconds: 3));
      expect(dataSource.pushedBatches.any((s) => s.id == 'sess_retry'), isTrue);
      expect(coordinator.state.status, equals(SyncStatus.synced));
      coordinator.dispose();
    });

    test('network failure during poison-pill isolation retries instead of quarantining', () async {
      final first = createSession(id: 'sess_network_first', updatedAt: 1000);
      final second = createSession(id: 'sess_network_second', updatedAt: 1001);
      await repository.saveSession(first);
      await repository.saveSession(second);
      dataSource.failNextBatchWithPoisonPill = true;
      dataSource.failNextSingleWithNetwork = true;

      final coordinator = SyncCoordinator(
        prefs: prefs,
        repository: repository,
        dataSource: dataSource,
        userId: userId,
        autoSync: false,
      );

      await coordinator.sync();
      expect(coordinator.state.status, equals(SyncStatus.offline));
      expect(coordinator.syncMeta.quarantine, isEmpty);

      await Future<void>.delayed(const Duration(seconds: 3));
      expect(coordinator.state.status, equals(SyncStatus.synced));
      expect(dataSource.pushedBatches.map((s) => s.id).toSet(),
          containsAll([first.id, second.id]));
      expect(coordinator.syncMeta.quarantine, isEmpty);
      coordinator.dispose();
    });

    test('server storage cap (P0001) surfaces account limit status', () async {
      final session = createSession(id: 'sess_limit', updatedAt: 1000);
      await repository.saveSession(session);

      dataSource.failWithUserCap = true;

      final coordinator = SyncCoordinator(
        prefs: prefs,
        repository: repository,
        dataSource: dataSource,
        userId: userId,
        autoSync: false,
      );

      await coordinator.sync();

      expect(coordinator.state.status, equals(SyncStatus.needsAttention));
      expect(coordinator.state.hasStorageCapError, isTrue);
      expect(coordinator.state.message, contains('20,000'));
    });

    test('guest import: merge option imports completed sessions and preserves guest partition', () async {
      final guestSubject = Subject(
        id: 'guest-reading-id',
        name: 'Reading',
        color: '#F97316',
      );
      final userSubjects = InMemorySubjectRepository();
      await prefs.setString(
        AccountScope.guestSubjectsKey,
        json.encode([guestSubject.toMap()]),
      );
      // 1. Populate guest partition with 1 completed and 1 running session
      final guestSessions = [
        createSession(id: 'guest_completed_1', updatedAt: 1000, endedAtUtc: 1700001800000, subjectId: guestSubject.id),
        createSession(id: 'guest_running_2', updatedAt: 1000, endedAtUtc: null), // Running timer
      ];
      await prefs.setString(
        AccountScope.guestSessionsKey,
        json.encode(guestSessions.map((s) => s.toMap()).toList()),
      );

      final coordinator = SyncCoordinator(
        prefs: prefs,
        repository: repository,
        dataSource: dataSource,
        userId: userId,
        subjects: userSubjects,
        autoSync: false,
      );

      // Verify guest prompt is required
      expect(coordinator.shouldPromptGuestImport(), isTrue);

      // User chooses Merge
      await coordinator.handleGuestImport(GuestImportChoice.merge);

      // Completed session was imported into user partition
      final userSessions = await repository.getAllSessions();
      expect(userSessions.any((s) => s.id == 'guest_completed_1'), isTrue);
      expect(userSessions.singleWhere((s) => s.id == 'guest_completed_1').subjectId,
          guestSubject.id);
      expect(await userSubjects.getAllSubjects(), hasLength(1));
      // Running timer must NEVER be imported
      expect(userSessions.any((s) => s.id == 'guest_running_2'), isFalse);

      // Invariant: Guest partition was NOT modified or deleted
      final guestRaw = prefs.getString(AccountScope.guestSessionsKey);
      expect(guestRaw, isNotNull);
      final guestList = json.decode(guestRaw!) as List<dynamic>;
      expect(guestList.length, equals(2));

      // Guest import log records this user
      final logRaw = prefs.getString(AccountScope.guestImportLogKey);
      expect(logRaw, contains(userId));
      await userSubjects.dispose();
    });

    test('guest import choice remains retryable after local merge failure', () async {
      const retryUserId = 'usr_retry_guest_import';
      final retryRepository = _RejectFirstPull(prefs, 'retry-user-sessions');
      final guest = createSession(id: 'retry-guest', updatedAt: 1000);
      await prefs.setString(
        AccountScope.guestSessionsKey,
        json.encode([guest.toMap()]),
      );
      final coordinator = SyncCoordinator(
        prefs: prefs,
        repository: retryRepository,
        dataSource: dataSource,
        userId: retryUserId,
        autoSync: false,
      );

      await expectLater(
        coordinator.handleGuestImport(GuestImportChoice.merge),
        throwsStateError,
      );
      expect(coordinator.syncMeta.importChoice, isNull);

      await coordinator.handleGuestImport(GuestImportChoice.merge);
      expect(await retryRepository.getAllSessions(), hasLength(1));
      expect(coordinator.syncMeta.importChoice, GuestImportChoice.merge);
      coordinator.dispose();
    });
  });
}
