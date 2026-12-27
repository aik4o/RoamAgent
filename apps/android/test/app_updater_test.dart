import 'dart:convert';
import 'dart:io';

import 'package:agent_bridge_android/services/app_updater.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const releases = 'https://github.com/aik4o/RoamAgent/releases';
  const apk = 'AgentBridge-android.apk';
  final bytes = List.filled(110000, 42);
  late Directory cache;

  setUp(() {
    cache = Directory.systemTemp.createTempSync('roam-update-');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(const MethodChannel('agent_bridge/device'), (call) async {
      if (call.method == 'getUpdatesCacheDir') return cache.path;
      return {'versionName': '0.1.110', 'versionCode': 110};
    });
  });
  tearDown(() => cache.deleteSync(recursive: true));

  Future<AppUpdateRelease?> check({String tag = 'v0.1.111', String? digest}) {
    return AppUpdater.checkLatestRelease(client: MockClient((req) async {
      expect(req.url.toString(), '$releases/latest/download/update.json');
      return http.Response.bytes(utf8.encode(jsonEncode({
        'tag': tag,
        'notes': '更新说明',
        'assets': {
          apk: {
            'size': bytes.length,
            'sha256': digest ?? sha256.convert(bytes).toString(),
            'url': 'https://example.invalid/other.apk',
          },
        },
      })), 200);
    }));
  }

  Future<String> download(AppUpdateRelease release, List<int> body) {
    return http.runWithClient(
      () => AppUpdater.downloadApk(release, onProgress: (_, _, _) {}),
      () => MockClient((req) async {
        expect(req.url.toString(), '$releases/download/v0.1.111/$apk');
        return http.Response.bytes(body, 200);
      }),
    );
  }

  test('pins the APK to the manifest tag and verifies its digest', () async {
    final release = (await check())!;
    expect(release.notes, '更新说明');
    expect(release.remoteBuildNumber, 111);
    final path = await download(release, bytes);
    expect(await File(path).length(), bytes.length);
    expect(await check(tag: 'v0.1.110'), isNull);
    expect(await check(tag: 'v0.1.99'), isNull);
  });

  test('rejects invalid metadata and removes corrupt or truncated APKs', () async {
    await expectLater(check(tag: 'v0.1.111/../other'), throwsFormatException);
    await expectLater(check(digest: ''), throwsFormatException);
    final release = (await check())!;
    await expectLater(download(release, List.filled(bytes.length, 41)), throwsException);
    expect(cache.listSync(), isEmpty);
    await expectLater(download(release, bytes.sublist(1)), throwsException);
    expect(cache.listSync(), isEmpty);
  });

  testWidgets('a failed manual check never reports the latest version', (tester) async {
    await tester.pumpWidget(const MaterialApp(home: Scaffold(body: SizedBox())));
    await http.runWithClient(
      () => AppUpdater.checkAndPromptIfAvailable(tester.element(find.byType(Scaffold)), manual: true),
      () => MockClient((_) async => http.Response('unavailable', 403)),
    );
    await tester.pump();
    expect(find.textContaining('检查更新失败'), findsOneWidget);
    expect(find.textContaining('已是最新版本'), findsNothing);
  });
}
