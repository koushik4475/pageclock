import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:pageclock/features/settings/toggl_settings_screen.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  for (final sample in [('1.0.2', '502', '1.0.2+502'), ('2.0.1', '', '2.0.1'), ('', '', 'Version unavailable')]) {
    test('Settings reports installed package as ${sample.$3}', () async {
      PackageInfo.setMockInitialValues(
        appName: 'PageClock', packageName: 'pageclock', version: sample.$1,
        buildNumber: sample.$2, buildSignature: '',
      );
      final container = ProviderContainer();
      addTearDown(container.dispose);
      expect(await container.read(installedVersionProvider.future), sample.$3);
    });
  }
}
