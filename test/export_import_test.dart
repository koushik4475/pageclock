import 'dart:convert';
import 'package:flutter_test/flutter_test.dart';
import 'package:pageclock/core/models/reading_session.dart';
import 'package:pageclock/core/models/subject.dart';
import 'package:pageclock/core/services/export_service.dart';

void main() {
  group('Export/Import Roundtrip Tests (PRD Acceptance #8)', () {
    final sampleSessions = [
      ReadingSession(
        id: 'session-1',
        startedAtUtc: 1700000000000,
        endedAtUtc: 1700001800000,
        durationMs: 1800000,
        tzOffsetMin: 330,
        subjectId: 'sub-deep-work',
        note: 'Chapter 4',
        source: 'timer',
        deviceId: 'pixel-8',
        createdAt: 1700000000000,
        updatedAt: 1700001800000,
      ),
      ReadingSession(
        id: 'session-2',
        startedAtUtc: 1700086400000,
        endedAtUtc: 1700090000000,
        durationMs: 3600000,
        tzOffsetMin: 330,
        subjectId: null,
        note: null,
        source: 'manual',
        deviceId: 'macbook',
        createdAt: 1700086400000,
        updatedAt: 1700090000000,
      ),
    ];

    test('CSV Export and Import roundtrip preserves all fields', () {
      final csv = SessionExportService.exportToCsv(sampleSessions);
      final imported = SessionExportService.importFromCsv(csv);

      expect(imported.length, equals(2));
      expect(imported[0].id, equals(sampleSessions[0].id));
      expect(imported[0].startedAtUtc, equals(sampleSessions[0].startedAtUtc));
      expect(imported[0].durationMs, equals(sampleSessions[0].durationMs));
      expect(imported[0].tzOffsetMin, equals(sampleSessions[0].tzOffsetMin));
      expect(imported[0].subjectId, equals('sub-deep-work'));
      expect(imported[0].note, equals('Chapter 4'));
      expect(imported[0].source, equals('timer'));

      expect(imported[1].id, equals(sampleSessions[1].id));
      expect(imported[1].durationMs, equals(sampleSessions[1].durationMs));
      expect(imported[1].source, equals('manual'));
    });

    test('CSV export and import preserve a currently paused session', () {
      final pausedAt = 1700176400000;
      final pausedSession = ReadingSession(
        id: 'session-paused',
        startedAtUtc: 1700172800000,
        pausedAtUtc: pausedAt,
        pausedTotalMs: 5 * 60 * 1000,
        durationMs: 0,
        tzOffsetMin: 330,
        subjectId: 'sub-deep-work',
        note: 'Chapter 5',
        source: 'timer',
        deviceId: 'pixel-8',
        createdAt: 1700172800000,
        updatedAt: pausedAt,
      );

      final csv = SessionExportService.exportToCsv([pausedSession]);
      final imported = SessionExportService.importFromCsv(csv);

      expect(imported, hasLength(1));
      expect(imported.single.pausedAtUtc, equals(pausedAt));
      expect(imported.single.pausedTotalMs, equals(pausedSession.pausedTotalMs));
      expect(imported.single.isPaused, isTrue);
      expect(
        imported.single.calculateCurrentDurationMs(pausedAt + 60 * 60 * 1000),
        equals(pausedAt - pausedSession.startedAtUtc - pausedSession.pausedTotalMs),
      );
    });

    test('CSV importer remains compatible with legacy 12-column exports', () {
      const legacyCsv = 'id,started_at_utc,ended_at_utc,paused_total_ms,duration_ms,tz_offset_min,subject_id,note,source,device_id,created_at,updated_at\r\n'
          'legacy-session,1700000000000,1700001800000,0,1800000,330,,,,local,1700000000000,1700001800000';

      final imported = SessionExportService.importFromCsv(legacyCsv);

      expect(imported, hasLength(1));
      expect(imported.single.id, equals('legacy-session'));
      expect(imported.single.endedAtUtc, equals(1700001800000));
      expect(imported.single.pausedAtUtc, isNull);
      expect(imported.single.durationMs, equals(1800000));
    });

    test('CSV import rejects duplicate session IDs before restore', () {
      const csv = 'id,started_at_utc,ended_at_utc,paused_total_ms,duration_ms,tz_offset_min,subject_id,note,source,device_id,created_at,updated_at\r\n'
          'duplicate-session,1700000000000,1700001800000,0,1800000,330,,,,local,1700000000000,1700001800000\r\n'
          'duplicate-session,1700086400000,1700090000000,0,3600000,330,,,,manual,1700086400000,1700090000000';

      expect(
        () => SessionExportService.importFromCsv(csv),
        throwsA(
          isA<FormatException>().having(
            (error) => error.message,
            'message',
            contains('Duplicate session ID "duplicate-session"'),
          ),
        ),
      );
    });

    test('CSV import rejects truncated rows instead of silently dropping them', () {
      const csv = 'id,started_at_utc,ended_at_utc,paused_total_ms,duration_ms,tz_offset_min,subject_id,note,source,device_id,created_at,updated_at\r\n'
          'valid-session,1700000000000,1700001800000,0,1800000,330,,,,local,1700000000000,1700001800000\r\n'
          'truncated-session,1700000000000,1700001800000';

      expect(
        () => SessionExportService.importFromCsv(csv),
        throwsA(
          isA<FormatException>().having(
            (error) => error.message,
            'message',
            contains('CSV row 3 must contain at least 12 columns'),
          ),
        ),
      );
    });

    test('CSV import rejects malformed pause metadata rather than losing pause history', () {
      const csv = 'id,started_at_utc,ended_at_utc,paused_total_ms,duration_ms,tz_offset_min,subject_id,note,source,device_id,created_at,updated_at,paused_at_utc,pause_intervals_json\r\n'
          'broken-pause,1700000000000,1700001800000,60000,1740000,330,,,,local,1700000000000,1700001800000,,not-json';

      expect(
        () => SessionExportService.importFromCsv(csv),
        throwsA(
          isA<FormatException>().having(
            (error) => error.message,
            'message',
            contains('CSV row 2 is invalid'),
          ),
        ),
      );
    });

    test('CSV import rejects non-object pause interval entries', () {
      const csv = 'id,started_at_utc,ended_at_utc,paused_total_ms,duration_ms,tz_offset_min,subject_id,note,source,device_id,created_at,updated_at,paused_at_utc,pause_intervals_json\r\n'
          'broken-pause,1700000000000,1700001800000,60000,1740000,330,,,,local,1700000000000,1700001800000,,[1]';

      expect(
        () => SessionExportService.importFromCsv(csv),
        throwsA(isA<FormatException>()),
      );
    });

    test('JSON Export and Import roundtrip preserves all fields', () {
      final json = SessionExportService.exportToJson(sampleSessions);
      final imported = SessionExportService.importFromJson(json);

      expect(imported.length, equals(2));
      expect(imported[0].id, equals(sampleSessions[0].id));
      expect(imported[0].subjectId, equals('sub-deep-work'));
      expect(imported[1].id, equals(sampleSessions[1].id));
      expect(imported[1].source, equals('manual'));
    });

    test('CSV and JSON roundtrips preserve completed pause intervals', () {
      final start = 1700200000000;
      final session = ReadingSession(
        id: 'pause-roundtrip',
        startedAtUtc: start,
        endedAtUtc: start + 90 * 60000,
        pausedTotalMs: 30 * 60000,
        durationMs: 60 * 60000,
        tzOffsetMin: 330,
        pauseIntervals: [
          PauseInterval(
            startedAtUtc: start + 15 * 60000,
            endedAtUtc: start + 45 * 60000,
          ),
        ],
        createdAt: start,
        updatedAt: start + 90 * 60000,
      );

      final csvImported =
          SessionExportService.importFromCsv(SessionExportService.exportToCsv([session]));
      expect(csvImported.single.pauseIntervals, hasLength(1));
      expect(csvImported.single.pauseIntervals.single.startedAtUtc, start + 15 * 60000);
      expect(csvImported.single.pauseIntervals.single.endedAtUtc, start + 45 * 60000);

      final jsonImported =
          SessionExportService.importFromJson(SessionExportService.exportToJson([session]));
      expect(jsonImported.single.pauseIntervals, hasLength(1));
      expect(jsonImported.single.activeDurationMs(), 60 * 60000);
    });

    test('legacy JSON backups without pause intervals remain compatible', () {
      final start = 1700300000000;
      final legacy = {
        'id': 'legacy-json',
        'started_at_utc': start,
        'ended_at_utc': start + 60 * 60000,
        'paused_total_ms': 15 * 60000,
        'duration_ms': 45 * 60000,
        'tz_offset_min': 0,
        'created_at': start,
        'updated_at': start + 60 * 60000,
      };

      final imported = SessionExportService.importFromJson('[${jsonEncode(legacy)}]');
      expect(imported.single.pauseIntervals, isEmpty);
      expect(imported.single.activeDurationMs(), 45 * 60000);
    });

    test('JSON v2 backup preserves active and archived subjects', () {
      final subjects = [
        const Subject(id: 'reading', name: 'Reading', color: '#2563EB'),
        const Subject(
          id: 'archived-research',
          name: 'Old Research',
          color: '#F97316',
          archived: true,
        ),
      ];

      final backup = SessionExportService.exportJsonBackupV2(
        sessions: sampleSessions,
        settings: const {'durationFormat': 'hours'},
        subjects: subjects.map((subject) => subject.toMap()).toList(),
      );
      final decoded = jsonDecode(backup) as Map<String, dynamic>;
      expect(decoded['subjects'], hasLength(2));

      final parsed = SessionExportService.parseBackup(backup);
      expect(parsed.isValid, isTrue);
      expect(parsed.subjects, hasLength(2));
      expect(parsed.subjects.map((item) => item['id']),
          ['reading', 'archived-research']);
      expect(parsed.subjects.last['archived'], isTrue);
    });

    test('JSON backup rejects duplicate session IDs without partial data', () {
      final session = sampleSessions.first.toMap();
      final parsed = SessionExportService.parseBackup(jsonEncode({
        'schema': 2,
        'sessions': [
          session,
          {...session, 'started_at_utc': 1700086400000},
        ],
        'subjects': <Map<String, dynamic>>[],
      }));

      expect(parsed.isValid, isFalse);
      expect(parsed.sessions, isEmpty);
      expect(parsed.errorMessage, contains('Duplicate session ID "session-1"'));
    });

    test('backup parser rejects unsupported future schemas without partial data', () {
      final parsed = SessionExportService.parseBackup(
        jsonEncode({'schema': 3, 'sessions': sampleSessions.map((s) => s.toMap()).toList()}),
      );

      expect(parsed.isValid, isFalse);
      expect(parsed.sessions, isEmpty);
      expect(parsed.errorMessage, contains('Unsupported backup schema version: 3'));
    });

    test('backup parser rejects malformed and ambiguous subject collections', () {
      final malformed = SessionExportService.parseBackup(jsonEncode({
        'schema': 2,
        'sessions': <Map<String, dynamic>>[],
        'subjects': [
          {'id': 'missing-color', 'name': 'Reading'},
        ],
      }));
      expect(malformed.isValid, isFalse);
      expect(malformed.errorMessage, contains('invalid required fields'));

      final duplicateNames = SessionExportService.parseBackup(jsonEncode({
        'schema': 2,
        'sessions': <Map<String, dynamic>>[],
        'subjects': [
          {'id': 'one', 'name': 'Reading', 'color': '#2563EB'},
          {'id': 'two', 'name': ' reading ', 'color': '#F97316'},
        ],
      }));
      expect(duplicateNames.isValid, isFalse);
      expect(duplicateNames.errorMessage, contains('duplicate active subject name'));
    });

    test('subject backup plan remaps name conflicts to the existing local ID', () {
      const local = Subject(
        id: 'local-reading',
        name: 'Reading',
        color: '#16A34A',
      );
      final plan = SessionExportService.planSubjectImport(
        backupSubjects: [
          {
            'id': 'backup-reading',
            'name': ' reading ',
            'color': '#2563EB',
          },
          {
            'id': 'backup-research',
            'name': 'Research',
            'color': '#F97316',
            'archived': true,
          },
        ],
        existingSubjects: [local],
      );

      expect(plan.subjectIdMap, {
        'backup-reading': 'local-reading',
        'backup-research': 'backup-research',
      });
      expect(plan.subjectsToImport, hasLength(1));
      expect(plan.subjectsToImport.single.id, 'backup-research');
      expect(plan.subjectsToImport.single.archived, isTrue);
    });

    test('subject backup plan rejects an ID collision with a different local subject', () {
      const local = Subject(
        id: 'shared-id',
        name: 'Local Reading',
        color: '#16A34A',
      );

      expect(
        () => SessionExportService.planSubjectImport(
          backupSubjects: [
            {
              'id': 'shared-id',
              'name': 'Different Subject',
              'color': '#2563EB',
            },
          ],
          existingSubjects: [local],
        ),
        throwsA(isA<FormatException>()),
      );
    });
    test('legacy session subject names map to matching local stable IDs', () {
      const localReading = Subject(
        id: 'subject-reading-stable',
        name: 'Reading',
        color: '#2563EB',
      );
      const archivedResearch = Subject(
        id: 'subject-research-archived',
        name: 'Research',
        color: '#F97316',
        archived: true,
      );

      final plan = SessionExportService.planSubjectImport(
        backupSubjects: const [],
        existingSubjects: [localReading, archivedResearch],
        legacySessionSubjectIds: [
          ' reading ',
          'RESEARCH',
        ],
      );

      expect(plan.subjectIdMap, {
        ' reading ': 'subject-reading-stable',
        'RESEARCH': 'subject-research-archived',
      });
      expect(plan.subjectsToImport, isEmpty);
    });

    test('explicit backup subject mappings take precedence over legacy name matching', () {
      const local = Subject(
        id: 'subject-legacy-name',
        name: 'A different display name',
        color: '#16A34A',
      );

      final plan = SessionExportService.planSubjectImport(
        backupSubjects: const [
          {
            'id': 'legacy-id',
            'name': 'Research',
            'color': '#2563EB',
          },
        ],
        existingSubjects: [local],
        legacySessionSubjectIds: ['legacy-id'],
      );

      expect(plan.subjectIdMap['legacy-id'], 'legacy-id');
      expect(plan.subjectsToImport.single.id, 'legacy-id');
    });

    test('legacy names map to archived subjects imported from the same backup', () {
      final plan = SessionExportService.planSubjectImport(
        backupSubjects: const [
          {
            'id': 'backup-old-research',
            'name': 'Old Research',
            'color': '#F97316',
            'archived': true,
          },
        ],
        existingSubjects: const [],
        legacySessionSubjectIds: ['Old Research'],
      );

      expect(plan.subjectIdMap, {
        'backup-old-research': 'backup-old-research',
        'Old Research': 'backup-old-research',
      });
      expect(plan.subjectsToImport, hasLength(1));
      expect(plan.subjectsToImport.single.archived, isTrue);
    });

    test('rejects a legacy name shared by active and archived subjects', () {
      const active = Subject(
        id: 'subject-reading-active',
        name: 'Reading',
        color: '#2563EB',
      );
      const archived = Subject(
        id: 'subject-reading-archived',
        name: 'Reading',
        color: '#F97316',
        archived: true,
      );

      expect(
        () => SessionExportService.planSubjectImport(
          backupSubjects: const [],
          existingSubjects: const [active, archived],
          legacySessionSubjectIds: ['Reading'],
        ),
        throwsA(isA<FormatException>()),
      );
    });

    test('rejects a legacy name shared by multiple archived subjects', () {
      const first = Subject(
        id: 'subject-research-old',
        name: 'Research',
        color: '#2563EB',
        archived: true,
      );
      const second = Subject(
        id: 'subject-research-older',
        name: 'Research',
        color: '#F97316',
        archived: true,
      );

      expect(
        () => SessionExportService.planSubjectImport(
          backupSubjects: const [],
          existingSubjects: const [first, second],
          legacySessionSubjectIds: ['Research'],
        ),
        throwsA(isA<FormatException>()),
      );
    });

    test('unmatched legacy display names create deterministic subjects', () {
      final firstPlan = SessionExportService.planSubjectImport(
        backupSubjects: const [],
        existingSubjects: const [],
        legacySessionSubjectIds: [
          'New Subject',
          ' new subject ',
          'NEW SUBJECT',
        ],
      );

      expect(firstPlan.subjectsToImport, hasLength(1));
      final imported = firstPlan.subjectsToImport.single;
      expect(imported.name, 'New Subject');
      expect(imported.color, '#64748B');
      expect(imported.id, startsWith('legacy-'));
      expect(firstPlan.subjectIdMap, {
        'New Subject': imported.id,
        ' new subject ': imported.id,
        'NEW SUBJECT': imported.id,
      });

      final repeatedPlan = SessionExportService.planSubjectImport(
        backupSubjects: const [],
        existingSubjects: firstPlan.subjectsToImport,
        legacySessionSubjectIds: ['new subject'],
      );
      expect(repeatedPlan.subjectsToImport, isEmpty);
      expect(repeatedPlan.subjectIdMap['new subject'], imported.id);
    });

    test('preserves exact local opaque IDs before interpreting legacy names', () {
      const local = Subject(
        id: 'abc123',
        name: 'Research',
        color: '#2563EB',
      );

      final plan = SessionExportService.planSubjectImport(
        backupSubjects: const [],
        existingSubjects: const [local],
        legacySessionSubjectIds: ['abc123'],
      );

      expect(plan.subjectIdMap, {'abc123': 'abc123'});
      expect(plan.subjectsToImport, isEmpty);
    });

    test('UUID and prefixed stable IDs are not mistaken for display names', () {
      const stableIds = [
        '123e4567-e89b-12d3-a456-426614174000',
        'sub-deep-work',
        'subject-reading',
        'legacy-previously-imported',
      ];
      final plan = SessionExportService.planSubjectImport(
        backupSubjects: const [],
        existingSubjects: const [],
        legacySessionSubjectIds: stableIds,
      );

      expect(plan.subjectsToImport, isEmpty);
      expect(plan.subjectIdMap, isEmpty);
    });

    test('General Focus legacy fallback does not create a duplicate subject', () {
      final plan = SessionExportService.planSubjectImport(
        backupSubjects: const [],
        existingSubjects: const [],
        legacySessionSubjectIds: ['General Focus', ' general focus '],
      );

      expect(plan.subjectsToImport, isEmpty);
      expect(plan.subjectIdMap, isEmpty);
    });

  });
}
