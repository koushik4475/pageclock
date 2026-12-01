import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pageclock/features/admin/campaign_message.dart';

void main() {
  test('templates retain headings, emphasis, entities and list breaks', () {
    final span = campaignText('<h1>Hello &amp; welcome</h1><ul><li><b>Read</b></li></ul>');
    expect(span.toPlainText(), 'Hello & welcome\n• Read\n');
    final heading = span.children!.first as TextSpan;
    expect(heading.style!.fontWeight, FontWeight.bold);
  });

  test('active content never appears in recipient text', () {
    expect(campaignText('<p>News</p><script>secret</script><iframe>other</iframe>')
        .toPlainText(), 'News\n');
  });
}
