import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../lib/features/admin/client_operations.dart';
import 'package:flutter_test/flutter_test.dart';
import '../lib/features/admin/admin_dashboard_screen.dart';
import '../lib/features/admin/admin_service.dart';

void main() {
  final client = AdminClient.fromJson({
    'id': 'example-client',
    'name': 'Example Reader',
    'email': 'reader@example.com',
    'totalFocusMs': 71100000,
    'weekFocusMs': 3600000,
    'todayFocusMs': 420000,
    'currentStreak': 5,
    'bestStreak': 5,
    'sessionCount': 39,
    'dailyFocusMs': {},
  });

  for (final width in [320.0, 390.0, 768.0, 1280.0]) {
    testWidgets('admin client profile fits at width $width', (tester) async {
      await tester.binding.setSurfaceSize(Size(width, 850));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      await tester.pumpWidget(ProviderScope(
        overrides: [
          clientAdminStatusProvider(client.id).overrideWith((ref) async =>
            {'actorRole': 'owner', 'role': 'client', 'blocked': false}),
        ],
        child: MaterialApp(home: AdminClientDetailScreen(client: client)),
      ));
      await tester.pumpAndSettle();
      expect(find.text('Client overview'), findsOneWidget);
      expect(find.text('Lifetime focus'), findsOneWidget);
      expect(find.text('Example Reader'), findsOneWidget);
      expect(find.text('Grant admin access'), findsOneWidget);
      expect(tester.takeException(), isNull);
      await tester.scrollUntilVisible(find.text('Account activity'), 240);
      expect(find.text('Completed sessions'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  }
}
