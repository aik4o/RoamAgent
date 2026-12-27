import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import '../models/chat_file.dart';

const _device = MethodChannel('agent_bridge/device');

Future<List<PickedChatFile>> pickChatFiles(
  BuildContext context, {
  bool? images,
}) async {
  final filter =
      images ??
      await showModalBottomSheet<bool>(
        context: context,
        showDragHandle: true,
        builder: (ctx) => SafeArea(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              ListTile(
                leading: const Icon(Icons.photo_library_outlined),
                title: const Text('图片'),
                onTap: () => Navigator.pop(ctx, true),
              ),
              ListTile(
                leading: const Icon(Icons.attach_file),
                title: const Text('文件'),
                onTap: () => Navigator.pop(ctx, false),
              ),
              const Padding(
                padding: EdgeInsets.all(12),
                child: Text('最多 6 个附件，合计不超过 8 MB'),
              ),
            ],
          ),
        ),
      );
  if (filter == null) return [];
  final files = await _device.invokeListMethod<dynamic>('pickChatFiles', {
    'images': filter,
  });
  return [
    for (final file in files ?? const [])
      PickedChatFile(file['name'] as String, file['bytes'] as Uint8List),
  ];
}

typedef ChatFileLoader = Future<Uint8List> Function(ChatFile);

class ChatFileCard extends StatefulWidget {
  final ChatFile file;
  final ChatFileLoader load;
  const ChatFileCard({super.key, required this.file, required this.load});

  @override
  State<ChatFileCard> createState() => _ChatFileCardState();
}

class _ChatFileCardState extends State<ChatFileCard> {
  bool busy = false;
  String? error;
  Uint8List? preview;

  @override
  void initState() {
    super.initState();
    if (widget.file.isImage) _fetch(save: false);
  }

  Future<void> _fetch({required bool save}) async {
    if (busy) return;
    setState(() {
      busy = true;
      error = null;
    });
    try {
      final bytes = preview ?? await widget.load(widget.file);
      if (!mounted) return;
      if (widget.file.isImage) preview = bytes;
      if (save) {
        final saved = await _device.invokeMethod<bool>('saveChatFile', {
          'name': widget.file.name,
          'bytes': bytes,
        });
        if (saved == true && mounted) {
          ScaffoldMessenger.of(
            context,
          ).showSnackBar(SnackBar(content: Text('已保存 ${widget.file.name}')));
        }
      }
    } catch (e) {
      error = e is PlatformException ? e.message : e.toString();
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  void _zoom() {
    final bytes = preview;
    if (bytes == null) return;
    showDialog<void>(
      context: context,
      builder: (ctx) => Dialog.fullscreen(
        backgroundColor: Colors.black,
        child: SafeArea(
          child: Stack(
            children: [
              Positioned.fill(
                child: InteractiveViewer(
                  maxScale: 6,
                  child: Image.memory(
                    bytes,
                    fit: BoxFit.contain,
                    cacheWidth: 2048,
                    errorBuilder: (_, _, _) => const Center(
                      child: Text(
                        '无法预览，请保存文件后查看',
                        style: TextStyle(color: Colors.white),
                      ),
                    ),
                  ),
                ),
              ),
              Align(
                alignment: Alignment.topRight,
                child: IconButton.filledTonal(
                  onPressed: () => Navigator.pop(ctx),
                  icon: const Icon(Icons.close),
                  tooltip: '关闭',
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    return Card(
      margin: const EdgeInsets.symmetric(vertical: 4),
      clipBehavior: Clip.antiAlias,
      elevation: 0,
      color: colors.surface,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (preview != null)
            InkWell(
              onTap: _zoom,
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxHeight: 210),
                child: Image.memory(
                  preview!,
                  width: double.infinity,
                  fit: BoxFit.contain,
                  cacheWidth: 640,
                  errorBuilder: (_, _, _) => const Padding(
                    padding: EdgeInsets.all(12),
                    child: Text('无法预览，可保存原文件'),
                  ),
                ),
              ),
            ),
          ListTile(
            dense: true,
            contentPadding: const EdgeInsets.only(left: 10, right: 2),
            minLeadingWidth: 20,
            leading: Icon(
              widget.file.isImage
                  ? Icons.image_outlined
                  : Icons.insert_drive_file_outlined,
              size: 21,
            ),
            title: Text(
              widget.file.name,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
            ),
            subtitle: error != null
                ? Text(error!, style: TextStyle(color: colors.error))
                : null,
            onTap: busy
                ? null
                : () => preview == null && widget.file.isImage
                      ? _fetch(save: false)
                      : _fetch(save: true),
            trailing: busy
                ? const Padding(
                    padding: EdgeInsets.all(12),
                    child: SizedBox.square(
                      dimension: 20,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    ),
                  )
                : IconButton(
                    tooltip: '保存到手机',
                    icon: const Icon(Icons.download_outlined),
                    onPressed: () => _fetch(save: true),
                  ),
          ),
        ],
      ),
    );
  }
}
