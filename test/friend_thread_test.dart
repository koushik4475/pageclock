import 'package:flutter_test/flutter_test.dart';
import 'package:pageclock/features/friends/friends_screen.dart';

void main() {
  test('both participants subscribe to the same thread and other peers stay separate', () {
    expect(friendThreadId('b','a'), 'a_b');
    expect(friendThreadId('a','b'), 'a_b');
    expect(friendThreadId('a','c'), isNot(friendThreadId('a','b')));
  });
}
