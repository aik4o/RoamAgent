import 'dart:convert';
import 'dart:io';
import 'package:crypto/crypto.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:http/http.dart' as http;

typedef DownloadProgress = void Function(double progress, int receivedBytes, int totalBytes);

class AppUpdateRelease {
  final String tagName;
  final String title;
  final String notes;
  final String apkDownloadUrl;
  final int apkSizeBytes;
  final int remoteBuildNumber;
  final String apkSha256;
  final bool androidUnchanged;

  const AppUpdateRelease({
    required this.tagName,
    required this.title,
    required this.notes,
    required this.apkDownloadUrl,
    required this.apkSizeBytes,
    required this.remoteBuildNumber,
    required this.apkSha256,
    this.androidUnchanged = false,
  });

  String get formattedSize {
    if (apkSizeBytes <= 0) return '';
    final mb = apkSizeBytes / (1024 * 1024);
    return '${mb.toStringAsFixed(1)} MB';
  }
}

class AppUpdater {
  static const _deviceChannel = MethodChannel('agent_bridge/device');
  static const String githubRepo = String.fromEnvironment(
    'GITHUB_REPO',
    defaultValue: 'aik4o/RoamAgent',
  );
  static const int bakedBuildNumber = int.fromEnvironment(
    'APP_BUILD_NUMBER',
    defaultValue: 0,
  );
  static const String bakedVersionName = String.fromEnvironment(
    'APP_VERSION_NAME',
    defaultValue: '',
  );
  static const String bakedCommitSha = String.fromEnvironment(
    'APP_COMMIT_SHA',
    defaultValue: '',
  );

  static const _releases = 'https://github.com/$githubRepo/releases';
  static const _apkName = 'AgentBridge-android.apk';
  static String? _dismissedTagThisSession;
  static bool _dialogOpen = false;

  static Future<(String versionName, int buildNumber)> currentVersionInfo() async {
    try {
      final info = await _deviceChannel.invokeMapMethod<String, dynamic>('getAppVersionInfo');
      if (info != null) {
        final vName = (info['versionName'] ?? '').toString().trim();
        final vCode = (info['versionCode'] as num?)?.toInt() ?? 1;
        return (
          vName.isNotEmpty ? vName : (bakedVersionName.isNotEmpty ? bakedVersionName : '0.1.0'),
          bakedBuildNumber > vCode ? bakedBuildNumber : vCode,
        );
      }
    } catch (_) {}
    return (
      bakedVersionName.isNotEmpty ? bakedVersionName : '0.1.0',
      bakedBuildNumber > 0 ? bakedBuildNumber : 1,
    );
  }

  /// Parse numeric build / semver tuple from GitHub release tag (e.g. `v0.1.105` -> `[0, 1, 105]`).
  static List<int> parseVersionParts(String raw) {
    final cleaned = raw.trim().replaceFirst(RegExp(r'^[vV]'), '').split('+').first.split('-').first;
    final parts = cleaned
        .split('.')
        .map((s) => int.tryParse(s.trim()) ?? 0)
        .toList();
    while (parts.length < 3) {
      parts.add(0);
    }
    return parts;
  }

  static bool isRemoteNewer({
    required String localVersionName,
    required int localBuildNumber,
    required String remoteTag,
    required int remoteBuildNumber,
  }) {
    if (remoteBuildNumber > 0 && localBuildNumber > 0 && remoteBuildNumber != localBuildNumber) {
      return remoteBuildNumber > localBuildNumber;
    }
    final localParts = parseVersionParts(localVersionName);
    final remoteParts = parseVersionParts(remoteTag);
    for (var i = 0; i < 3; i++) {
      if (remoteParts[i] != localParts[i]) {
        return remoteParts[i] > localParts[i];
      }
    }
    return false;
  }

  static Future<AppUpdateRelease?> checkLatestRelease({
    http.Client? client,
    bool automatic = false,
    String installedRevision = const String.fromEnvironment('ANDROID_REVISION'),
  }) async {
    final httpClient = client ?? http.Client();
    final shouldClose = client == null;
    try {
      final res = await httpClient.get(
        Uri.parse('$_releases/latest/download/update.json'),
        headers: const {'User-Agent': 'RoamAgentAndroid/1.0'},
      ).timeout(const Duration(seconds: 10));
      if (res.statusCode != 200) {
        throw HttpException('更新清单请求失败 (HTTP ${res.statusCode})');
      }
      final data = jsonDecode(utf8.decode(res.bodyBytes)) as Map<String, dynamic>;
      final tag = data['tag'];
      final asset = data['assets']?[_apkName];
      final apkSize = asset?['size'];
      final digest = asset?['sha256'];
      if (tag is! String || !RegExp(r'^v0\.1\.[1-9][0-9]{0,7}$').hasMatch(tag) ||
          apkSize is! int || apkSize <= 0 ||
          digest is! String || !RegExp(r'^[a-f0-9]{64}$').hasMatch(digest)) {
        throw const FormatException('更新清单无效');
      }

      final notes = (data['notes'] as String? ?? '').trim();
      final remoteBuild = parseVersionParts(tag)[2];
      final (localVer, localBuild) = await currentVersionInfo();
      if (bakedCommitSha.isNotEmpty &&
          notes.startsWith('Build #$remoteBuild · $bakedCommitSha') &&
          remoteBuild <= localBuild) {
        return null;
      }
      if (!isRemoteNewer(
        localVersionName: localVer,
        localBuildNumber: localBuild,
        remoteTag: tag,
        remoteBuildNumber: remoteBuild,
      )) {
        return null;
      }

      // Joint releases can advance the Hub version without any Android changes.
      final unchanged = RegExp(r'^[a-f0-9]{64}$').hasMatch(installedRevision) &&
          asset['revision'] == installedRevision;
      if (automatic && unchanged) return null;
      return AppUpdateRelease(
        tagName: tag,
        title: 'RoamAgent $tag',
        notes: notes,
        apkDownloadUrl: '$_releases/download/$tag/$_apkName',
        apkSizeBytes: apkSize,
        remoteBuildNumber: remoteBuild,
        apkSha256: digest,
        androidUnchanged: unchanged,
      );
    } finally {
      if (shouldClose) httpClient.close();
    }
  }

  static Future<String> downloadApk(
    AppUpdateRelease release, {
    required DownloadProgress onProgress,
  }) async {
    final cacheDir = await _deviceChannel.invokeMethod<String>('getUpdatesCacheDir');
    if (cacheDir == null || cacheDir.isEmpty) {
      throw Exception('无法访问应用缓存目录');
    }
    final targetPath = '$cacheDir/AgentBridge-update.apk';
    final file = File(targetPath);
    if (await file.exists()) {
      await file.delete();
    }

    final client = http.Client();
    try {
      final req = http.Request('GET', Uri.parse(release.apkDownloadUrl));
      req.headers['User-Agent'] = 'RoamAgentAndroid/1.0';
      final resp = await client.send(req).timeout(const Duration(seconds: 25));
      if (resp.statusCode < 200 || resp.statusCode >= 300) {
        throw Exception('下载失败 (HTTP ${resp.statusCode})');
      }
      final total = resp.contentLength ?? release.apkSizeBytes;
      var received = 0;
      final sink = file.openWrite();
      try {
        await for (final chunk in resp.stream.timeout(const Duration(seconds: 25))) {
          sink.add(chunk);
          received += chunk.length;
          final pct = total > 0 ? (received / total).clamp(0.0, 1.0) : 0.0;
          onProgress(pct, received, total);
        }
        await sink.flush();
      } finally {
        await sink.close();
      }
      if (received < 1024 * 100 || received != release.apkSizeBytes ||
          (await sha256.bind(file.openRead()).first).toString() != release.apkSha256) {
        throw Exception('安装包大小或校验值不符，请重试');
      }
      return targetPath;
    } catch (_) {
      if (await file.exists()) await file.delete();
      rethrow;
    } finally {
      client.close();
    }
  }

  static Future<void> installDownloadedApk(String path) async {
    await _deviceChannel.invokeMethod('installApk', {'path': path});
  }

  static Future<void> checkAndPromptIfAvailable(
    BuildContext context, {
    bool manual = false,
  }) async {
    final AppUpdateRelease? release;
    try {
      release = await checkLatestRelease(automatic: !manual);
    } catch (_) {
      if (manual && context.mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('检查更新失败，请稍后重试')),
        );
      }
      return;
    }
    if (!context.mounted) return;
    if (release == null) {
      if (manual) {
        final (ver, build) = await currentVersionInfo();
        if (context.mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(content: Text('当前已是最新版本 (v$ver · #$build)')),
          );
        }
      }
      return;
    }
    if (!manual && _dismissedTagThisSession == release.tagName) {
      return;
    }
    await showUpdateDialog(context, release);
  }

  static Future<void> showUpdateDialog(
    BuildContext context,
    AppUpdateRelease release, {
    Future<String> Function(AppUpdateRelease, {required DownloadProgress onProgress}) download = downloadApk,
  }) async {
    if (_dialogOpen) return;
    _dialogOpen = true;
    var downloading = false;
    var progress = 0.0;
    var downloadedMb = 0.0;
    var totalMb = release.apkSizeBytes / (1024 * 1024);
    String? downloadedPath;
    String? errMsg;

    await showDialog<void>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setDialogState) {
          Future<void> startOrInstall() async {
            if (downloading) return;
            setDialogState(() {
              downloading = true;
              progress = 0;
              downloadedMb = 0;
              errMsg = null;
            });
            try {
              final path = downloadedPath ??
                  await download(
                    release,
                    onProgress: (p, rec, tot) {
                      if (!ctx.mounted) return;
                      setDialogState(() {
                        progress = p;
                        downloadedMb = rec / (1024 * 1024);
                        if (tot > 0) totalMb = tot / (1024 * 1024);
                      });
                    },
                  );
              if (!ctx.mounted) return;
              downloadedPath = path;
              if (ModalRoute.of(ctx)?.isCurrent != true) return;
              await installDownloadedApk(path);
              if (ctx.mounted && ModalRoute.of(ctx)?.isCurrent == true) {
                _dismissedTagThisSession = release.tagName;
                Navigator.pop(ctx);
              }
            } on PlatformException catch (e) {
              errMsg = e.code == 'NEED_INSTALL_PERM'
                  ? '请允许安装此来源的应用，返回后点“立即安装”。'
                  : e.message ?? e.code;
            } catch (e) {
              errMsg = e.toString();
            } finally {
              if (ctx.mounted) setDialogState(() => downloading = false);
            }
          }

          final dialog = AlertDialog(
            insetPadding: const EdgeInsets.symmetric(horizontal: 20, vertical: 12),
            contentPadding: const EdgeInsets.fromLTRB(24, 14, 24, 12),
            title: Row(
              children: [
                Icon(Icons.system_update_rounded, color: Theme.of(ctx).colorScheme.primary),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    '发现新版本 ${release.tagName}',
                    style: const TextStyle(fontSize: 17, fontWeight: FontWeight.w700),
                  ),
                ),
              ],
            ),
            content: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Flexible(
                  child: SingleChildScrollView(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        if (release.androidUnchanged)
                          const Padding(
                            padding: EdgeInsets.only(bottom: 8),
                            child: Text('手机端代码未变，可跳过本次更新。'),
                          ),
                        if (release.formattedSize.isNotEmpty)
                          Padding(
                            padding: const EdgeInsets.only(bottom: 8),
                            child: Text(
                              '${release.formattedSize} · GitHub Releases',
                              style: TextStyle(
                                fontSize: 12,
                                color: Theme.of(ctx).colorScheme.onSurfaceVariant,
                              ),
                            ),
                          ),
                        if (release.notes.isNotEmpty)
                          Container(
                            padding: const EdgeInsets.all(10),
                            decoration: BoxDecoration(
                              color: Theme.of(ctx).colorScheme.surfaceContainerHighest.withValues(alpha: 0.5),
                              borderRadius: BorderRadius.circular(10),
                            ),
                            child: Text(
                              release.notes,
                              style: const TextStyle(fontSize: 12.5, height: 1.45),
                            ),
                          ),
                      ],
                    ),
                  ),
                ),
                if (downloading) ...[
                  const SizedBox(height: 14),
                  LinearProgressIndicator(
                    value: progress > 0 ? progress : null,
                    minHeight: 6,
                    borderRadius: BorderRadius.circular(3),
                  ),
                  const SizedBox(height: 6),
                  Text(
                    downloadedPath != null
                        ? '正在打开系统安装器…'
                        : progress == 1
                            ? '正在校验安装包…'
                            : '正在下载 ${downloadedMb.toStringAsFixed(1)} / ${totalMb.toStringAsFixed(1)} MB (${(progress * 100).round()}%)',
                    style: TextStyle(
                      fontSize: 12,
                      color: Theme.of(ctx).colorScheme.onSurfaceVariant,
                    ),
                  ),
                ],
                if (errMsg != null) ...[
                  const SizedBox(height: 10),
                  Text(
                    errMsg!,
                    maxLines: 3,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(fontSize: 12, color: Theme.of(ctx).colorScheme.error),
                  ),
                ],
              ],
            ),
            actions: [
              TextButton(
                onPressed: downloading
                    ? null
                    : () {
                        _dismissedTagThisSession = release.tagName;
                        Navigator.pop(ctx);
                      },
                child: const Text('稍后再说'),
              ),
              FilledButton(
                onPressed: downloading ? null : startOrInstall,
                child: Text(downloadedPath != null ? '立即安装' : '立即更新'),
              ),
            ],
          );
          return PopScope(canPop: !downloading, child: dialog);
        },
      ),
    ).whenComplete(() => _dialogOpen = false);
  }
}
