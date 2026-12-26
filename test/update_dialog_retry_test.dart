import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pageclock/features/app_update/apk_downloader.dart';
import 'package:pageclock/features/app_update/update_dialog.dart';
import 'package:pageclock/features/app_update/update_model.dart';

class _PendingDownloader extends ApkDownloader {
  final Completer<File> result = Completer<File>();

  @override
  Future<File> downloadAndVerifyApk({
    required String url,
    String? expectedSha256,
    void Function(DownloadProgress)? onProgress,
    CancellationToken? cancelToken,
  }) =>
      result.future;
}

void main() {
  testWidgets('an old cancelled result cannot stop or install a retry',
      (tester) async {
    final first = _PendingDownloader();
    final second = _PendingDownloader();
    var attempts = 0;
    final release = AppReleaseInfo(
      tagName: 'v1.0.2+520',
      versionName: '1.0.2',
      buildNumber: 520,
      releaseNotes: '',
      apkDownloadUrl:
          'https://github.com/koushik4475/pageclock/releases/download/v1.0.2+520/PageClock.apk',
      expectedSha256: '0' * 64,
      apkSize: 100,
      publishedAt: DateTime.utc(2026),
    );
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: UpdateDialog(
          releaseInfo: release,
          downloaderFactory: () => attempts++ == 0 ? first : second,
        ),
      ),
    ));

    await tester.tap(find.text('Update Now'));
    await tester.pump();
    await tester.tap(find.text('Cancel Download'));
    await tester.pump();
    await tester.tap(find.text('Update Now'));
    await tester.pump();
    expect(attempts, 2);

    first.result.completeError(const DownloadCancelledException());
    await tester.pump();

    expect(find.text('Cancel Download'), findsOneWidget);
    expect(find.text('Install Update'), findsNothing);
    await tester.pumpWidget(const SizedBox.shrink());
  });
}
