import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pageclock/features/reports/widgets/contribution_heatmap.dart';

void main() {
  testWidgets('weekday labels remain visible beside recent weeks on a phone',
      (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(320, 800);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.view.resetPhysicalSize);

    DateTime? tappedDate;
    final today = DateTime.now();
    final date = DateTime(today.year, today.month, today.day);
    final todayKey =
        ValueKey('heatmap-day-${date.year}-${date.month}-${date.day}');

    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: ContributionHeatmap(
          dailyTotals: {date: 42},
          weeksToShow: 18,
          onCellTap: (day, _) => tappedDate = day,
        ),
      ),
    ));
    await tester.pumpAndSettle();

    final sun = find.text('Sun');
    final todayCell = find.byKey(todayKey);
    expect(sun, findsOneWidget);
    expect(todayCell, findsOneWidget);
    final labelPosition = tester.getTopLeft(sun);
    expect(labelPosition.dx, greaterThanOrEqualTo(0));
    final initialCellPosition = tester.getTopLeft(todayCell);
    expect(tester.getRect(sun).left, lessThan(tester.getRect(todayCell).left));
    expect(tester.getRect(todayCell).right, lessThanOrEqualTo(320));
    expect(tester.getSize(todayCell), const Size(48, 48));

    await tester.tap(todayCell);
    expect(tappedDate, date);

    await tester.drag(find.byType(SingleChildScrollView), const Offset(120, 0));
    await tester.pumpAndSettle();
    expect(tester.getTopLeft(sun), labelPosition);
    expect(tester.getTopLeft(todayCell).dx, greaterThan(initialCellPosition.dx));
    expect(tester.takeException(), isNull);
  });
}
