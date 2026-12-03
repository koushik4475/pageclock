import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pageclock/features/friends/friends_workspace.dart';

void main() {
  testWidgets('desktop keeps contacts and chat visible; phones show the selected pane', (tester) async {
    addTearDown(() => tester.view.resetPhysicalSize());
    addTearDown(() => tester.view.resetDevicePixelRatio());
    tester.view.devicePixelRatio = 1;
    Widget workspace({Widget? conversation}) => MaterialApp(home: Scaffold(body: FriendsWorkspace(
      directory: const Text('Contacts'), conversation: conversation, onClose: () {},
    )));
    tester.view.physicalSize = const Size(1280, 800);
    await tester.pumpWidget(workspace());
    expect(find.text('Select a friend to open a conversation'), findsOneWidget);
    await tester.pumpWidget(workspace(conversation: const Text('Chat')));
    expect(find.text('Contacts'), findsOneWidget);
    expect(find.text('Chat'), findsOneWidget);
    tester.view.physicalSize = const Size(360, 740);
    await tester.pumpAndSettle();
    expect(find.text('Contacts'), findsNothing);
    expect(find.text('Chat'), findsOneWidget);
    await tester.pumpWidget(workspace());
    expect(find.text('Contacts'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
}
