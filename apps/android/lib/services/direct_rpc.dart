import 'dart:async';
import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:http/http.dart' as http;

// A peer belongs to one authenticated WebSocket. The only payload crossing
// the data channel is an already sealed RPC with a fresh ephemeral key.
class DirectRpc {
  static const _native = MethodChannel('agent_bridge/rtc');
  static int _serial = 0;
  final String _id = (++_serial).toString();
  final void Function(Map<String, dynamic>) signal;
  final Future<bool> Function(DirectRpc) probe;
  final void Function() changed;
  bool _closed = false;
  bool _opened = false;
  bool _ready = false;
  bool _probing = false;
  int _next = 0;
  Timer? _timer;
  Completer<http.Response>? _pending;
  int _delivered = 0;
  int get delivered => _delivered;
  bool get ready => _ready && !_closed;

  DirectRpc({required this.signal, required this.probe, required this.changed});

  static bool eligible(String endpoint) {
    final uri = Uri.tryParse(endpoint);
    if (uri == null || uri.scheme != 'https' || uri.host.isEmpty) return false;
    final host = uri.host.toLowerCase();
    return host.contains('.') &&
        !host.endsWith('.local') &&
        !host.endsWith('.ts.net') &&
        !host.contains(':') &&
        !RegExp(r'^\d+\.\d+\.\d+\.\d+$').hasMatch(host);
  }

  static bool supports(String method, String path) =>
      method == 'POST' &&
      RegExp(
        r'^/api/v1/agents/[^/]+/sessions(?:/[^/]+/messages)?$',
      ).hasMatch(path);

  Future<bool> _invoke(String action, [String? data]) async {
    try {
      return await _native.invokeMethod<bool>(action, {
            'id': _id,
            'data': ?data,
          }) ==
          true;
    } catch (_) {
      return false;
    }
  }

  Future<void> start() async {
    _native.setMethodCallHandler(_event);
    _timer = Timer(const Duration(seconds: 15), close);
    if (!await _invoke('start')) close();
  }

  Future<void> _event(MethodCall call) async {
    if (_closed || call.arguments['id'] != _id) return;
    final data = call.arguments['data'];
    switch (call.method) {
      case 'offer':
        signal({'type': 'rtc.offer', 'sdp': data});
      case 'ice':
        signal({'type': 'rtc.ice', 'candidate': data});
      case 'open':
        if (_opened) return;
        _opened = true;
        unawaited(_check());
      case 'message':
        try {
          _receive(jsonDecode(data as String) as Map<String, dynamic>);
        } catch (_) {
          close();
        }
      case 'closed':
        close();
    }
  }

  Future<void> _check() async {
    if (_closed || _probing || _pending != null) return;
    _probing = true;
    try {
      if (!await probe(this)) return close();
      if (!_closed && !_ready) {
        _ready = true;
        _timer?.cancel();
        _timer = Timer.periodic(
          const Duration(seconds: 15),
          (_) => unawaited(_check()),
        );
        changed();
      }
    } catch (_) {
      close();
    } finally {
      _probing = false;
    }
  }

  void accept(Map<String, dynamic> frame) {
    if (_closed) return;
    switch (frame['type']) {
      case 'rtc.answer':
        unawaited(_apply('answer', frame['sdp']));
      case 'rtc.ice':
        unawaited(_apply('ice', frame['candidate']));
      case 'rtc.result':
        _receive(frame);
      case 'rtc.closed':
        close();
    }
  }

  Future<void> _apply(String action, dynamic data) async {
    if (data is! String || !await _invoke(action, data)) close();
  }

  void _receive(Map<String, dynamic> frame) {
    final pending = _pending;
    if (pending == null ||
        pending.isCompleted ||
        frame['type'] != 'rtc.result' ||
        frame['id'] != _next ||
        frame['body'] is! String ||
        frame['epk'] is! String) {
      return;
    }
    pending.complete(
      http.Response(frame['body'], 200, headers: {'x-ab-epk': frame['epk']}),
    );
  }

  // Null is returned only BEFORE submission. Once native send starts, lack of
  // confirmation is terminal for this request, even if HTTP is still healthy.
  Future<http.Response?> trySend(
    String epk,
    String body,
    Duration timeout, {
    bool checking = false,
  }) async {
    if (!_opened ||
        _closed ||
        _pending != null ||
        (!checking && (!ready || _probing))) {
      return null;
    }
    if (body.length > 12000) return null;
    final data = jsonEncode({'id': ++_next, 'epk': epk, 'body': body});
    if (utf8.encode(data).length > 12288) return null;
    final pending = _pending = Completer<http.Response>();
    try {
      unawaited(
        _invoke('send', data).then((ok) {
          if (!ok && !pending.isCompleted) {
            pending.completeError(StateError('未确认发送结果'));
          }
        }),
      );
      return await pending.future.timeout(timeout);
    } catch (_) {
      close();
      throw StateError('直连中断，发送结果未确认。请先查看原对话，避免重复发送。');
    } finally {
      _pending = null;
    }
  }

  void verified() {
    if (!ready) return;
    _delivered++;
    changed();
  }

  void close({bool notify = true}) {
    if (_closed) return;
    _closed = true;
    _timer?.cancel();
    final pending = _pending;
    if (pending != null && !pending.isCompleted) {
      pending.completeError(StateError('连接已关闭'));
    }
    _native.setMethodCallHandler(null);
    unawaited(_invoke('close'));
    if (notify) {
      signal({'type': 'rtc.close'});
      if (_ready) changed();
    }
  }
}
