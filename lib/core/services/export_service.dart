import 'dart:convert';
import 'package:csv/csv.dart';
import 'package:crypto/crypto.dart' as crypto;
import '../models/reading_session.dart';
import '../models/subject.dart';

class SessionExportService {
  static String exportToCsv(List<ReadingSession> sessions) {
    final List<List<dynamic>> rows = [
      [
        'id',
        'started_at_utc',
        'ended_at_utc',
        'paused_total_ms',
        'duration_ms',
        'tz_offset_min',
        'subject_id',
        'note',
        'source',
        'device_id',
        'created_at',
        'updated_at',
        'paused_at_utc',
        'pause_intervals_json',
      ]
    ];

    for (final s in sessions) {
      if (s.deletedAt != null) continue;
      rows.add([
        s.id,
        s.startedAtUtc,
        s.endedAtUtc ?? '',
        s.pausedTotalMs,
        s.durationMs,
        s.tzOffsetMin,
        s.subjectId ?? '',
        s.note ?? '',
        s.source,
        s.deviceId,
        s.createdAt,
        s.updatedAt,
        s.pausedAtUtc ?? '',
        jsonEncode(s.pauseIntervals.map((interval) => interval.toMap()).toList()),
      ]);
    }

    return const ListToCsvConverter().convert(rows);
  }

  static List<ReadingSession> importFromCsv(String csvData) {
    final rows = const CsvToListConverter().convert(csvData);
    if (rows.length <= 1) return [];

    final result = <ReadingSession>[];
    final seenSessionIds = <String>{};
    for (int i = 1; i < rows.length; i++) {
      final row = rows[i];
      if (row.length < 12) {
        throw FormatException(
          'CSV row ${i + 1} must contain at least 12 columns; found ${row.length}.',
        );
      }

      try {
        final id = row[0].toString().trim();
        if (id.isEmpty) {
          throw const FormatException('Session ID cannot be empty.');
        }
        if (!seenSessionIds.add(id)) {
          throw FormatException('Duplicate session ID "$id" in CSV backup.');
        }

        final startedAt = int.parse(row[1].toString());
        final endedAtText = row[2].toString();
        final endedAt = endedAtText.isEmpty ? null : int.parse(endedAtText);
        final pausedTotalMs = int.parse(row[3].toString());
        final durationMs = int.parse(row[4].toString());
        final tzOffsetMin = int.parse(row[5].toString());
        final createdAt = int.parse(row[10].toString());
        final updatedAt = int.parse(row[11].toString());

        final pauseIntervals = <PauseInterval>[];
        if (row.length > 13 && row[13].toString().isNotEmpty) {
          final decoded = jsonDecode(row[13].toString());
          if (decoded is! List) {
            throw const FormatException('Pause intervals must be a JSON list.');
          }
          for (var intervalIndex = 0;
              intervalIndex < decoded.length;
              intervalIndex++) {
            final item = decoded[intervalIndex];
            if (item is! Map) {
              throw FormatException(
                'Pause interval ${intervalIndex + 1} must be an object.',
              );
            }
            pauseIntervals.add(
              PauseInterval.fromMap(Map<String, dynamic>.from(item)),
            );
          }
        }

        final pausedAtText =
            row.length > 12 ? row[12].toString() : '';
        final pausedAt = pausedAtText.isEmpty ? null : int.parse(pausedAtText);

        result.add(
          ReadingSession(
            id: id,
            startedAtUtc: startedAt,
            endedAtUtc: endedAt,
            pausedTotalMs: pausedTotalMs,
            durationMs: durationMs,
            tzOffsetMin: tzOffsetMin,
            subjectId: row[6].toString().isEmpty ? null : row[6].toString(),
            note: row[7].toString().isEmpty ? null : row[7].toString(),
            source: row[8].toString().isEmpty ? 'timer' : row[8].toString(),
            deviceId: row[9].toString().isEmpty ? 'local' : row[9].toString(),
            createdAt: createdAt,
            updatedAt: updatedAt,
            // The trailing columns were added after the original 12-column
            // CSV format. Older exports remain valid and import as unpaused.
            pausedAtUtc: pausedAt,
            pauseIntervals: pauseIntervals,
          ),
        );
      } catch (error) {
        throw FormatException('CSV row ${i + 1} is invalid: $error');
      }
    }
    return result;
  }

  static String exportJsonBackupV2({
    required List<ReadingSession> sessions,
    required Map<String, dynamic> settings,
    List<Map<String, dynamic>> subjects = const [],
    String appVersion = '1.0.0',
  }) {
    final activeSessions = sessions.where((s) => s.deletedAt == null).map((s) => s.toMap()).toList();
    final backup = {
      'schema': 2,
      'exportedAt': DateTime.now().toUtc().toIso8601String(),
      'appVersion': appVersion,
      'settings': settings,
      'subjects': subjects,
      'sessions': activeSessions,
    };
    return const JsonEncoder.withIndent('  ').convert(backup);
  }

  static BackupParseResult parseBackup(String rawJson) {
    try {
      final decoded = jsonDecode(rawJson);
      if (decoded is List) {
        // Legacy v1 array format.
        return BackupParseResult(
          schema: 1,
          sessions: _decodeSessions(decoded),
          settings: null,
          subjects: const [],
        );
      }

      if (decoded is! Map<String, dynamic>) {
        return BackupParseResult(
          schema: 0,
          sessions: const [],
          errorMessage: 'Invalid JSON backup structure.',
        );
      }

      final rawSchema = decoded['schema'];
      final schema = rawSchema == null
          ? 1
          : rawSchema is num && rawSchema == rawSchema.toInt()
              ? rawSchema.toInt()
              : 0;
      if (schema < 1 || schema > 2) {
        return BackupParseResult(
          schema: schema,
          sessions: const [],
          errorMessage: schema == 0
              ? 'Backup schema version must be a positive integer.'
              : 'Unsupported backup schema version: $schema. Update PageClock before importing this backup.',
        );
      }

      final rawSessions = decoded['sessions'];
      if (rawSessions == null && schema >= 2) {
        return BackupParseResult(
          schema: schema,
          sessions: const [],
          errorMessage: 'Backup is missing its sessions collection.',
        );
      }
      if (rawSessions != null && rawSessions is! List) {
        return BackupParseResult(
          schema: schema,
          sessions: const [],
          errorMessage: 'Backup sessions must be a list.',
        );
      }

      final rawSubjects = decoded['subjects'];
      if (rawSubjects != null && rawSubjects is! List) {
        return BackupParseResult(
          schema: schema,
          sessions: const [],
          errorMessage: 'Backup subjects must be a list.',
        );
      }

      final subjects = <Map<String, dynamic>>[];
      final subjectIds = <String>{};
      final activeNames = <String>{};
      final subjectRows = rawSubjects as List? ?? const [];
      for (var index = 0; index < subjectRows.length; index++) {
        final item = subjectRows[index];
        if (item is! Map) {
          return BackupParseResult(
            schema: schema,
            sessions: const [],
            errorMessage: 'Backup subject ${index + 1} must be an object.',
          );
        }
        final subject = Map<String, dynamic>.from(item);
        final id = subject['id'];
        final name = subject['name'];
        final color = subject['color'];
        final archived = subject['archived'] ?? false;
        if (id is! String || id.trim().isEmpty ||
            name is! String || name.trim().isEmpty ||
            color is! String || color.trim().isEmpty ||
            archived is! bool) {
          return BackupParseResult(
            schema: schema,
            sessions: const [],
            errorMessage: 'Backup subject ${index + 1} has invalid required fields.',
          );
        }
        if (!subjectIds.add(id)) {
          return BackupParseResult(
            schema: schema,
            sessions: const [],
            errorMessage: 'Backup contains duplicate subject ID "$id".',
          );
        }
        if (!archived && !activeNames.add(name.trim().toLowerCase())) {
          return BackupParseResult(
            schema: schema,
            sessions: const [],
            errorMessage: 'Backup contains duplicate active subject name "$name".',
          );
        }
        subjects.add(subject);
      }

      final rawSettings = decoded['settings'];
      if (rawSettings != null && rawSettings is! Map) {
        return BackupParseResult(
          schema: schema,
          sessions: const [],
          errorMessage: 'Backup settings must be an object.',
        );
      }

      return BackupParseResult(
        schema: schema,
        sessions: _decodeSessions(rawSessions as List? ?? const []),
        settings: rawSettings == null
            ? null
            : Map<String, dynamic>.from(rawSettings as Map),
        subjects: subjects,
      );
    } catch (e) {
      return BackupParseResult(
        schema: 0,
        sessions: const [],
        errorMessage: 'Malformed JSON backup file: $e',
      );
    }
  }

  static List<ReadingSession> _decodeSessions(List<dynamic> rawSessions) {
    final sessions = <ReadingSession>[];
    final seenSessionIds = <String>{};
    for (var index = 0; index < rawSessions.length; index++) {
      final item = rawSessions[index];
      if (item is! Map) {
        throw FormatException('Session ${index + 1} must be an object.');
      }
      try {
        final session = ReadingSession.fromMap(
          Map<String, dynamic>.from(item),
        );
        if (!seenSessionIds.add(session.id)) {
          throw FormatException(
            'Duplicate session ID "${session.id}" in JSON backup.',
          );
        }
        sessions.add(session);
      } catch (error) {
        throw FormatException('Session ${index + 1} is invalid: $error');
      }
    }
    return sessions;
  }

  /// Builds a non-destructive merge plan for subject records in a backup.
  ///
  /// Existing local records always win. When an imported active subject has
  /// the same normalized name as a local active subject, session references
  /// are mapped to the local ID instead of creating a duplicate. An ID reused
  /// for a different local subject is rejected to prevent misattribution.
  static SubjectBackupPlan planSubjectImport({
    required List<Map<String, dynamic>> backupSubjects,
    required List<Subject> existingSubjects,
    Iterable<String> legacySessionSubjectIds = const [],
  }) {
    final existingById = <String, Subject>{
      for (final subject in existingSubjects) subject.id: subject,
    };
    final activeByName = <String, Subject>{
      for (final subject in existingSubjects)
        if (!subject.archived) subject.name.trim().toLowerCase(): subject,
    };
    final archivedByName = <String, Subject>{};
    final ambiguousArchivedNames = <String>{};

    void rememberArchived(Subject subject) {
      final normalizedName = subject.name.trim().toLowerCase();
      final previous = archivedByName[normalizedName];
      if (previous != null && previous.id != subject.id) {
        ambiguousArchivedNames.add(normalizedName);
      } else {
        archivedByName[normalizedName] = subject;
      }
    }

    for (final subject in existingSubjects) {
      if (subject.archived) rememberArchived(subject);
    }
    final seenIds = <String>{};
    final seenActiveNames = <String>{};
    final subjectsToImport = <Subject>[];
    final subjectIdMap = <String, String>{};

    for (var index = 0; index < backupSubjects.length; index++) {
      final incoming = Subject.fromMap(backupSubjects[index]);
      final normalizedName = incoming.name.trim().toLowerCase();
      if (incoming.id.trim().isEmpty || normalizedName.isEmpty) {
        throw FormatException('Backup subject ${index + 1} has an empty ID or name.');
      }
      if (!seenIds.add(incoming.id)) {
        throw FormatException('Backup contains duplicate subject ID "${incoming.id}".');
      }
      if (!incoming.archived && !seenActiveNames.add(normalizedName)) {
        throw FormatException('Backup contains duplicate active subject name "${incoming.name}".');
      }

      final sameId = existingById[incoming.id];
      if (sameId != null) {
        if (sameId.name.trim().toLowerCase() != normalizedName) {
          throw FormatException(
            'Subject ID "${incoming.id}" is already used by a different local subject. Rename or resolve that subject before importing.',
          );
        }
        subjectIdMap[incoming.id] = sameId.id;
        continue;
      }

      if (!incoming.archived) {
        final sameName = activeByName[normalizedName];
        if (sameName != null) {
          subjectIdMap[incoming.id] = sameName.id;
          continue;
        }
      }

      subjectsToImport.add(incoming);
      existingById[incoming.id] = incoming;
      if (!incoming.archived) {
        activeByName[normalizedName] = incoming;
      } else {
        rememberArchived(incoming);
      }
      subjectIdMap[incoming.id] = incoming.id;
    }

    // Early backups stored a display name in ReadingSession.subjectId and
    // sometimes omitted the subjects collection entirely. Resolve those
    // references to local or imported subjects before creating new records.
    for (final legacyId in legacySessionSubjectIds) {
      final trimmedId = legacyId.trim();
      if (trimmedId.isEmpty || subjectIdMap.containsKey(legacyId)) {
        continue;
      }
      // Exact local IDs always win, including older opaque IDs that do
      // not follow the current UUID or prefixed-ID conventions.
      final exactLocalSubject = existingById[trimmedId];
      if (exactLocalSubject != null) {
        subjectIdMap[legacyId] = exactLocalSubject.id;
        continue;
      }

      final normalizedName = trimmedId.toLowerCase();
      final activeMatch = activeByName[normalizedName];
      final archivedMatch = archivedByName[normalizedName];
      if (ambiguousArchivedNames.contains(normalizedName) ||
          (activeMatch != null && archivedMatch != null)) {
        throw FormatException(
          'Legacy subject name "$trimmedId" matches multiple active or archived subjects. '
          'Resolve the duplicate subject names before importing this backup.',
        );
      }
      final matchingSubject = activeMatch ?? archivedMatch;
      if (matchingSubject != null) {
        subjectIdMap[legacyId] = matchingSubject.id;
        continue;
      }

      // Unknown UUID-shaped values are stable IDs, not display names. Leave
      // them unchanged rather than creating subjects named after opaque IDs.
      final uuidParts = trimmedId.split('-');
      final looksLikeUuid = uuidParts.length == 5 &&
          uuidParts[0].length == 8 &&
          uuidParts[1].length == 4 &&
          uuidParts[2].length == 4 &&
          uuidParts[3].length == 4 &&
          uuidParts[4].length == 12 &&
          uuidParts.every(
            (part) => part.split('').every(
              (character) => '0123456789abcdef'.contains(character.toLowerCase()),
            ),
          );
      final normalizedId = trimmedId.toLowerCase();
      final looksLikeStableId = looksLikeUuid ||
          normalizedId.startsWith('legacy-') ||
          normalizedId.startsWith('sub-') ||
          normalizedId.startsWith('subject-');
      if (looksLikeStableId) {
        continue;
      }

      // General Focus is the built-in fallback, not a user-managed subject.
      // Preserve the legacy reference instead of creating a duplicate record.
      if (normalizedName == 'general focus') {
        continue;
      }

      // Deterministic IDs make repeated imports and imports on another device
      // converge on the same subject without a database migration.
      final stableId = 'legacy-' +
          crypto.sha256.convert(utf8.encode(normalizedName)).toString();
      final existingWithStableId = existingById[stableId];
      if (existingWithStableId != null) {
        if (existingWithStableId.name.trim().toLowerCase() != normalizedName) {
          throw FormatException(
            'Generated legacy subject ID collides with a different local subject.',
          );
        }
        subjectIdMap[legacyId] = existingWithStableId.id;
        continue;
      }

      final importedLegacySubject = Subject(
        id: stableId,
        name: trimmedId,
        color: '#64748B',
      );
      subjectsToImport.add(importedLegacySubject);
      existingById[stableId] = importedLegacySubject;
      activeByName[normalizedName] = importedLegacySubject;
      subjectIdMap[legacyId] = stableId;
    }

    return SubjectBackupPlan(
      subjectsToImport: subjectsToImport,
      subjectIdMap: subjectIdMap,
    );
  }

  static String exportToJson(List<ReadingSession> sessions) {
    final active = sessions.where((s) => s.deletedAt == null).map((s) => s.toMap()).toList();
    return jsonEncode(active);
  }

  static List<ReadingSession> importFromJson(String jsonData) {
    final parsed = parseBackup(jsonData);
    return parsed.sessions;
  }
}

class SubjectBackupPlan {
  final List<Subject> subjectsToImport;
  final Map<String, String> subjectIdMap;

  SubjectBackupPlan({
    required List<Subject> subjectsToImport,
    required Map<String, String> subjectIdMap,
  })  : subjectsToImport = List.unmodifiable(subjectsToImport),
        subjectIdMap = Map.unmodifiable(subjectIdMap);
}

class BackupParseResult {
  final int schema;
  final List<ReadingSession> sessions;
  final Map<String, dynamic>? settings;
  final List<Map<String, dynamic>> subjects;
  final String? errorMessage;

  bool get isValid => errorMessage == null;

  BackupParseResult({
    required this.schema,
    required this.sessions,
    this.settings,
    this.subjects = const [],
    this.errorMessage,
  });
}
