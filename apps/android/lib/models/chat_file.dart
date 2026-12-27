import 'dart:convert';
import 'dart:typed_data';

class PickedChatFile {
  final String name;
  final Uint8List bytes;

  const PickedChatFile(this.name, this.bytes);

  Map<String, dynamic> encode() => {'name': name, 'data': base64Encode(bytes)};
}

class ChatFile {
  final String id;
  final String name;
  final String target;

  const ChatFile(this.id, this.name, this.target);

  bool get isImage => RegExp(
    r'\.(png|jpeg|jpg|gif|webp|bmp)$',
    caseSensitive: false,
  ).hasMatch(name);

  static List<ChatFile> parse(dynamic raw) {
    if (raw is! List) return const [];
    return [
      for (final entry in raw.whereType<Map>())
        if (entry['id'] is String &&
            entry['name'] is String &&
            entry['target'] is String)
          ChatFile(entry['id'], entry['name'], entry['target']),
    ];
  }

  String displayText(String text) {
    final path = RegExp.escape(target);
    return text
        .replaceAllMapped(
          RegExp('!?\\[([^\\]\\n]*)\\]\\((?:<$path>|$path)\\)'),
          (m) => m[1] == name || m[0]!.startsWith('!') ? '' : m[1]!,
        )
        .trim();
  }
}
