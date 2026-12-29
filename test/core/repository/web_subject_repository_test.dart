import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:pageclock/core/models/subject.dart';
import 'package:pageclock/core/repository/subject_repository_contract.dart';
import 'package:pageclock/core/repository/web_subject_repository.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  Subject subject(String id, String name, {bool archived = false}) => Subject(
        id: id,
        name: name,
        color: '#F97316',
        archived: archived,
      );

  group('WebSubjectRepository', () {
    test('backup import merges once, skips duplicates and preserves conflicts', () async {
      final prefs = await SharedPreferences.getInstance();
      final repository = WebSubjectRepository(
        prefs,
        storageKey: 'subjects_guest',
      );
      await repository.saveSubject(subject('local', 'Reading'));

      final result = await repository.importSubjects([
        subject('local', 'Changed by backup'),
        subject('imported', 'Coding'),
        subject('conflict', ' reading '),
        subject('archived', 'Old Reading', archived: true),
      ]);

      expect(result.added, 2);
      expect(result.duplicateIds, 1);
      expect(result.nameConflicts, 1);
      final all = await repository.getAllSubjects();
      expect(all, hasLength(3));
      expect(all.singleWhere((item) => item.id == 'local').name, 'Reading');
      expect(all.singleWhere((item) => item.id == 'archived').archived, isTrue);

      final repeated = await repository.importSubjects([
        subject('imported', 'Coding'),
        subject('archived', 'Old Reading', archived: true),
      ]);
      expect(repeated.added, 0);
      expect(repeated.duplicateIds, 2);
      await repository.dispose();
    });

    test(
      'persists active and archived subjects across repository instances',
      () async {
        final prefs = await SharedPreferences.getInstance();
        final first = WebSubjectRepository(prefs, storageKey: 'subjects_guest');

        await first.saveSubject(subject('reading', '  Reading  '));
        await first.setArchived('reading', true);
        await first.dispose();

        final reopened = WebSubjectRepository(
          prefs,
          storageKey: 'subjects_guest',
        );
        final all = await reopened.getAllSubjects();
        expect(all, hasLength(1));
        expect(all.single.name, 'Reading');
        expect(all.single.archived, isTrue);
        expect(
          await reopened.getAllSubjects(includeArchived: false),
          isEmpty,
        );
        await reopened.dispose();
      },
    );

    test(
      'rejects duplicate active names but permits reuse after archive',
      () async {
        final prefs = await SharedPreferences.getInstance();
        final repository = WebSubjectRepository(
          prefs,
          storageKey: 'subjects_guest',
        );

        await repository.saveSubject(subject('one', 'Reading'));
        await expectLater(
          repository.saveSubject(subject('two', ' reading ')),
          throwsA(isA<SubjectNameConflictException>()),
        );

        await repository.setArchived('one', true);
        await repository.saveSubject(subject('two', 'Reading'));
        expect(
          (await repository.getAllSubjects(includeArchived: false))
              .map((item) => item.id),
          ['two'],
        );

        await expectLater(
          repository.setArchived('one', false),
          throwsA(isA<SubjectNameConflictException>()),
        );
        await repository.dispose();
      },
    );

    test('clearAll removes the persisted subject partition', () async {
      final prefs = await SharedPreferences.getInstance();
      final repository = WebSubjectRepository(prefs, storageKey: 'subjects_guest');
      await repository.saveSubject(subject('one', 'Reading'));
      await repository.saveSubject(subject('two', 'Coding'));

      await repository.clearAll();

      expect(await repository.getAllSubjects(), isEmpty);
      expect(prefs.getString('subjects_guest'), isNull);
      await repository.dispose();
    });

    test('watch stream does not miss writes after its initial snapshot', () async {
      final prefs = await SharedPreferences.getInstance();
      final repository = WebSubjectRepository(
        prefs,
        storageKey: 'subjects_guest',
      );
      final iterator = StreamIterator(repository.watchSubjects());

      expect(await iterator.moveNext(), isTrue);
      expect(iterator.current, isEmpty);

      await repository.saveSubject(subject('reading', 'Reading'));
      expect(await iterator.moveNext(), isTrue);
      expect(iterator.current.single.name, 'Reading');

      await iterator.cancel();
      await repository.dispose();
    });

    test('keeps guest and user subject partitions isolated', () async {
      final prefs = await SharedPreferences.getInstance();
      final guest = WebSubjectRepository(prefs, storageKey: 'subjects_guest');
      final user = WebSubjectRepository(
        prefs,
        storageKey: 'subjects_user_alice',
      );

      await guest.saveSubject(subject('guest-reading', 'Guest Reading'));
      await user.saveSubject(subject('user-reading', 'User Reading'));

      expect(
        (await guest.getAllSubjects()).map((item) => item.name),
        ['Guest Reading'],
      );
      expect(
        (await user.getAllSubjects()).map((item) => item.name),
        ['User Reading'],
      );
      await guest.dispose();
      await user.dispose();
    });

    test('preserves malformed stored data and blocks writes until repaired', () async {
      const key = 'subjects_guest';
      const malformed = '[{"id":"valid","name":"Reading","color":"#F97316"},17]';
      SharedPreferences.setMockInitialValues({key: malformed});
      final prefs = await SharedPreferences.getInstance();
      final repository = WebSubjectRepository(prefs, storageKey: key);

      expect(repository.storageIssue, isNotNull);
      expect(await repository.getAllSubjects(), isEmpty);
      await expectLater(
        repository.saveSubject(subject('new', 'New subject')),
        throwsA(isA<SubjectStorageCorruptionException>()),
      );
      expect(prefs.getString(key), malformed);

      await prefs.setString(
        key,
        '[{"id":"repaired","name":"Reading","color":"#F97316"}]',
      );
      await repository.reloadFromStorage();

      expect(repository.storageIssue, isNull);
      expect(
        (await repository.getAllSubjects()).map((item) => item.id),
        ['repaired'],
      );
      await repository.dispose();
    });


    test('merges sequential writes from other tabs before saving', () async {
      final prefs = await SharedPreferences.getInstance();
      final tabA = WebSubjectRepository(prefs, storageKey: 'subjects_guest');
      final tabB = WebSubjectRepository(prefs, storageKey: 'subjects_guest');

      await tabA.saveSubject(subject('a', 'Reading'));
      await expectLater(
        tabB.saveSubject(subject('duplicate', ' reading ')),
        throwsA(isA<SubjectNameConflictException>()),
      );

      await tabB.saveSubject(subject('b', 'Research'));
      await tabA.reloadFromStorage();
      expect(
        (await tabA.getAllSubjects()).map((item) => item.id),
        ['a', 'b'],
      );

      await tabA.saveSubject(subject('a', 'Deep Reading'));
      await tabB.reloadFromStorage();
      expect(
        (await tabB.getAllSubjects()).map((item) => item.name),
        ['Deep Reading', 'Research'],
      );

      await tabA.dispose();
      await tabB.dispose();
    });

    test('does not partially load or overwrite a non-list payload', () async {
      const key = 'subjects_guest';
      const malformed = '{"legacy":"unknown"}';
      SharedPreferences.setMockInitialValues({key: malformed});
      final prefs = await SharedPreferences.getInstance();
      final repository = WebSubjectRepository(prefs, storageKey: key);

      expect(repository.storageIssue, isNotNull);
      await expectLater(
        repository.setArchived('missing', true),
        throwsA(isA<SubjectStorageCorruptionException>()),
      );
      expect(prefs.getString(key), malformed);
      await repository.dispose();
    });
  });
}
