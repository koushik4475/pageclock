import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import '../lib/features/admin/client_operations.dart';

void main() {
  for (final width in [320.0, 1280.0]) {
    testWidgets('Owner can review and cancel delegation at width $width', (tester) async {
      await tester.binding.setSurfaceSize(Size(width, 700));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      await tester.pumpWidget(ProviderScope(overrides: [
        clientAdminStatusProvider('sample').overrideWith((ref) async =>
          {'actorRole': 'owner', 'role': 'client', 'blocked': false}),
      ], child: const MaterialApp(home: Scaffold(body: ClientActions(id: 'sample', name: 'Reader')))));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Grant admin access'));
      await tester.pumpAndSettle();
      expect(find.text('Grant admin access for Reader?'), findsOneWidget);
      await tester.tap(find.text('Cancel'));
      await tester.pumpAndSettle();
      expect(find.text('Block'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  }
  testWidgets('Deputy cannot moderate peer or delegate', (tester) async {
    await tester.pumpWidget(ProviderScope(overrides: [
      clientAdminStatusProvider('peer').overrideWith((ref) async =>
        {'actorRole': 'sub_admin', 'role': 'sub_admin', 'blocked': false}),
    ], child: const MaterialApp(home: Scaffold(body: ClientActions(id: 'peer', name: 'Reader')))));
    await tester.pumpAndSettle();
    expect(find.text('Block'), findsNothing);
    expect(find.text('Revoke admin access'), findsNothing);
    expect(find.text('Send notification'), findsOneWidget);
  });
}
