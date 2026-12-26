import 'dart:convert';
import 'dart:io';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:http/http.dart' as http;

class AppUpdateRelease {
  final String tagName;
  final String title;
  final String notes;
  final String apkDownloadUrl;
  final int apkSizeBytes;
  final int remoteBuildNumber;
  final String publishedAt;

  const AppUpdateRelease({
    required this.tagName,
    required this.title,
    required this.notes,
    required this.apkDownloadUrl,
    required this.apkSizeBytes,
    required this.remoteBuildNumber,
    required this.publishedAt,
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

  static String? _dismissedTagThisSession;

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

  static Future<AppUpdateRelease?> checkLatestRelease({http.Client? client}) async {
    final httpClient = client ?? http.Client();
    final shouldClose = client == null;
    try {
      final uri = Uri.parse('https://api.github.com/repos/$githubRepo/releases/latest');
      final res = await httpClient.get(
        uri,
        headers: const {
          'Accept': 'application/vnd.github+json',
          'User-Agent': 'RoamAgentAndroid/1.0',
        },
      ).timeout(const Duration(seconds: 10));
      if (res.statusCode != 200) return null;

      final data = jsonDecode(res.body);
      if (data is! Map<String, dynamic>) return null;
      final tag = (data['tag_name'] ?? '').toString().trim();
      final title = (data['name'] ?? tag).toString().trim();
      final notes = (data['body'] ?? '').toString().trim();
      final publishedAt = (data['published_at'] ?? '').toString().trim();

      final assets = (data['assets'] as List? ?? const []).whereType<Map>();
      String apkUrl = '';
      int apkSize = 0;
      for (final asset in assets) {
        final name = (asset['name'] ?? '').toString().toLowerCase();
        if (name.endsWith('.apk')) {
          apkUrl = (asset['browser_download_url'] ?? '').toString().trim();
          apkSize = (asset['size'] as num?)?.toInt() ?? 0;
          break;
        }
      }
      if (tag.isEmpty || apkUrl.isEmpty) return null;

      // Extract trailing build number from tags like `v0.1.105` or `Build #105`
      int remoteBuild = 0;
      final buildMatch = RegExp(r'Build\s*#(\d+)').firstMatch(notes);
      if (buildMatch != null) {
        remoteBuild = int.tryParse(buildMatch.group(1) ?? '') ?? 0;
      } else {
        final parts = parseVersionParts(tag);
        if (parts.length >= 3 && parts[2] > 0) {
          remoteBuild = parts[2];
        }
      }

      final (localVer, localBuild) = await currentVersionInfo();
      if (bakedCommitSha.isNotEmpty &&
          title.contains(bakedCommitSha) &&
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

      return AppUpdateRelease(
        tagName: tag,
        title: title.isNotEmpty ? title : tag,
        notes: notes,
        apkDownloadUrl: apkUrl,
        apkSizeBytes: apkSize,
        remoteBuildNumber: remoteBuild,
        publishedAt: publishedAt,
      );
    } catch (_) {
      return null;
    } finally {
      if (shouldClose) httpClient.close();
    }
  }

  static Future<String> downloadApk(
    AppUpdateRelease release, {
    required void Function(double progress, int receivedBytes, int totalBytes) onProgress,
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
        await for (final chunk in resp.stream) {
          sink.add(chunk);
          received += chunk.length;
          final pct = total > 0 ? (received / total).clamp(0.0, 1.0) : 0.0;
          onProgress(pct, received, total);
        }
        await sink.flush();
      } finally {
        await sink.close();
      }
      if (received < 1024 * 100) {
        throw Exception('下载的安装包不完整，请重试');
      }
      return targetPath;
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
    final release = await checkLatestRelease();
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

  static Future<void> showUpdateDialog(BuildContext context, AppUpdateRelease release) async {
    var downloading = false;
    var progress = 0.0;
    var downloadedMb = 0.0;
    var totalMb = release.apkSizeBytes / (1024 * 1024);
    String? downloadedPath;
    String? errMsg;

    await showDialog<void>(
      context: context,
      barrierDismissible: !downloading,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setDialogState) {
          Future<void> startOrInstall() async {
            setDialogState(() {
              downloading = true;
              errMsg = null;
            });
            try {
              final path = downloadedPath ??
                  await downloadApk(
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
              downloadedPath = path;
              await installDownloadedApk(path);
              if (ctx.mounted) {
                setDialogState(() => downloading = false);
              }
            } on PlatformException catch (e) {
              if (ctx.mounted) {
                setDialogState(() {
                  downloading = false;
                  errMsg = e.message ?? e.code;
                });
              }
            } catch (e) {
              if (ctx.mounted) {
                setDialogState(() {
                  downloading = false;
                  errMsg = e.toString();
                });
              }
            }
          }

          return AlertDialog(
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
            content: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  if (release.formattedSize.isNotEmpty)
                    Padding(
                      padding: const EdgeInsets.only(bottom: 8),
                      child: Text(
                        '安装包大小：${release.formattedSize} · 来源：GitHub Releases',
                        style: TextStyle(
                          fontSize: 12,
                          color: Theme.of(ctx).colorScheme.onSurfaceVariant,
                        ),
                      ),
                    ),
                  if (release.notes.isNotEmpty)
                    Container(
                      width: double.infinity,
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
                  if (downloading) ...[
                    const SizedBox(height: 14),
                    LinearProgressIndicator(value: progress > 0 ? progress : null),
                    const SizedBox(height: 6),
                    Text(
                      totalMb > 0
                          ? '正在下载 ${downloadedMb.toStringAsFixed(1)} / ${totalMb.toStringAsFixed(1)} MB (${(progress * 100).round()}%)'
                          : '正在下载安装包...',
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
                      style: TextStyle(fontSize: 12, color: Theme.of(ctx).colorScheme.error),
                    ),
                  ],
                ],
              ),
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
        },
      ),
    );
  }
}
