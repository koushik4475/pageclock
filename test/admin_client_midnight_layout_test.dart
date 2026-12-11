import 'package:flutter/material.dart';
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
    'dailyFocusMs': {'2026-11-22': 1200000},
  });

  for (final width in [320.0, 390.0, 768.0, 1280.0]) {
    testWidgets('Midnight Pro client analytics renders at width $width', (tester) async {
      await tester.binding.setSurfaceSize(Size(width, 850));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      await tester.pumpWidget(MaterialApp(home: AdminClientDetailScreen(client: client)));
      await tester.pumpAndSettle();
      expect(find.text('PageClock  /  Client Analytics'), findsOneWidget);
      expect(find.text('Lifetime focus'), findsOneWidget);
      expect(find.text('Example Reader'), findsOneWidget);
      expect(tester.takeException(), isNull);
      await tester.scrollUntilVisible(find.text('Account activity'), 250);
      expect(find.text('Completed sessions'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  }
}
