import '../db/app_database.dart';

Future<void> deleteUserStorage(String userId) async {
  await AppDatabase.deleteScopedDatabase('pageclock_user_$userId.sqlite');
}
