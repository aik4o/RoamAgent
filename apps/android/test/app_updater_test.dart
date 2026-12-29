import 'dart:async';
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

  Future<AppUpdateRelease?> check({
    String tag = 'v0.1.111', String? digest, String? revision,
    String installed = '', bool automatic = false,
  }) {
    final client = MockClient((req) async {
      expect(req.url.toString(), '$releases/latest/download/update.json');
      return http.Response.bytes(utf8.encode(jsonEncode({
        'tag': tag,
        'notes': '更新说明',
        'assets': {
          apk: {
            'size': bytes.length,
            'sha256': digest ?? sha256.convert(bytes).toString(),
            'revision': ?revision,
            'url': 'https://example.invalid/other.apk',
          },
        },
      })), 200);
    });
    return AppUpdater.checkLatestRelease(
      client: client, automatic: automatic, installedRevision: installed,
    );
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

  test('only automatic checks skip a known unchanged Android revision', () async {
    final revision = 'a' * 64;
    expect(await check(revision: revision, installed: revision, automatic: true), isNull);
    expect((await check(revision: revision, installed: revision))!.androidUnchanged, isTrue);
    expect(await check(revision: revision, installed: 'b' * 64, automatic: true), isNotNull);
    expect(await check(installed: revision, automatic: true), isNotNull);
    expect(await check(revision: '', automatic: true), isNotNull);
    expect(await check(revision: 'bad', installed: 'bad', automatic: true), isNotNull);
    await expectLater(check(revision: revision, installed: revision, automatic: true, digest: ''),
        throwsFormatException);
  });

  testWidgets('double tap downloads once and hands one verified file to the installer', (tester) async {
    final release = (await check())!;
    final pending = Completer<String>();
    var downloads = 0;
    var installs = 0;
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      const MethodChannel('agent_bridge/device'), (call) async {
        expect(call.method, 'installApk');
        expect(call.arguments['path'], 'test.apk');
        installs++;
        return true;
      },
    );
    await tester.pumpWidget(const MaterialApp(home: Scaffold()));
    final context = tester.element(find.byType(Scaffold));
    unawaited(AppUpdater.showUpdateDialog(context, release, download: (_, {required onProgress}) {
      downloads++;
      onProgress(0.5, 55000, 110000);
      return pending.future;
    }));
    unawaited(AppUpdater.showUpdateDialog(context, release));
    await tester.pumpAndSettle();
    await tester.tap(find.text('立即更新'));
    await tester.tap(find.text('立即更新'));
    await tester.pump();
    expect(downloads, 1);
    expect(installs, 0);
    expect(tester.widget<LinearProgressIndicator>(find.byType(LinearProgressIndicator)).value, 0.5);
    expect(find.textContaining('50%'), findsOneWidget);
    pending.complete('test.apk');
    await tester.pumpAndSettle();
    expect(installs, 1);
    expect(find.byType(AlertDialog), findsNothing);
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

  testWidgets('install permission needs a deliberate retry without another download', (tester) async {
    final revision = 'a' * 64;
    final release = (await check(revision: revision, installed: revision))!;
    var downloads = 0;
    var attempts = 0;
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      const MethodChannel('agent_bridge/device'), (call) async {
        expect(call.method, 'installApk');
        expect(call.arguments['path'], 'same.apk');
        if (++attempts == 1) throw PlatformException(code: 'NEED_INSTALL_PERM');
        return true;
      },
    );
    await tester.pumpWidget(const MaterialApp(home: Scaffold()));
    unawaited(AppUpdater.showUpdateDialog(
      tester.element(find.byType(Scaffold)), release,
      download: (_, {required onProgress}) async {
        downloads++;
        return 'same.apk';
      },
    ));
    await tester.pumpAndSettle();
    expect(find.textContaining('可跳过本次更新'), findsOneWidget);
    await tester.tap(find.text('立即更新'));
    await tester.pumpAndSettle();
    expect(find.textContaining('返回后点“立即安装”'), findsOneWidget);
    expect(attempts, 1);
    await tester.tap(find.text('立即安装'));
    await tester.pumpAndSettle();
    expect(attempts, 2);
    expect(downloads, 1);
    expect(find.byType(AlertDialog), findsNothing);
  });

  for (final screen in [const Size(360, 640), const Size(640, 320)]) {
    testWidgets('long update notes scroll independently of progress and errors on $screen', (tester) async {
      tester.view.physicalSize = screen;
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final pending = Completer<String>();
      var requests = 0;
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        const MethodChannel('agent_bridge/device'), (call) async {
          expect(call.method, 'getUpdatesCacheDir');
          requests++;
          return pending.future;
        },
      );
      await tester.pumpWidget(const MaterialApp(home: Scaffold()));
      final release = AppUpdateRelease(
        tagName: 'v0.1.125', title: 'RoamAgent', notes: '多行更新说明\n' * 120,
        apkDownloadUrl: '', apkSizeBytes: 1048576, remoteBuildNumber: 125, apkSha256: '',
      );
      final context = tester.element(find.byType(Scaffold));
      unawaited(AppUpdater.showUpdateDialog(context, release));
      await tester.pumpAndSettle();
      await tester.tap(find.text('立即更新'));
      await tester.pump();
      final bar = find.byType(LinearProgressIndicator);
      final scroll = find.byType(SingleChildScrollView);
      final top = tester.getTopLeft(bar).dy;
      expect(tester.getBottomLeft(scroll).dy, lessThanOrEqualTo(top));
      expect(tester.getBottomLeft(find.textContaining('正在下载')).dy,
          lessThan(tester.getTopLeft(find.text('稍后再说')).dy));
      await tester.drag(scroll, const Offset(0, -180));
      await tester.pump(const Duration(milliseconds: 400));
      expect(tester.getTopLeft(bar).dy, top);
      expect(requests, 1);
      pending.completeError(PlatformException(code: 'cache', message: '缓存不可用'));
      await tester.pumpAndSettle();
      expect(bar, findsNothing);
      expect(tester.getTopLeft(find.text('缓存不可用')).dy,
          greaterThanOrEqualTo(tester.getBottomLeft(scroll).dy));
      expect(tester.takeException(), isNull);
      await tester.tap(find.text('稍后再说'));
      await tester.pumpAndSettle();
    });
  }
}
