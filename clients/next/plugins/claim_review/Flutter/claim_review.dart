import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:omi/local_next/live_preview.dart';

typedef _FinalLine = ({int key, int ms, String text});

/// One binding per library page. No listener is installed until the user
/// selects a model. The native side rotates the feed token on every change.
class NextClaimReview {
  static const _channel = MethodChannel('org.omilocal.next/claim-review');
  static NextClaimReview? _active;
  static int _nextBinding = 0;

  NextLivePreview? _preview;
  int _binding = 0;
  String? _feed;
  int _version = 0;
  int _nextKey = 0;
  int _revision = 0;
  final _keys = <String, int>{};
  final _initial = <String>{};
  final _retiredStreams = <String>{};
  List<_FinalLine> _last = const [];
  double _cutoff = 0;
  String? _initialStream;
  String? _stream;

  Future<bool> settings(NextLivePreview preview, String language) async {
    if (!identical(_preview, preview)) {
      _active?.close();
      _active = this;
      _binding = ++_nextBinding;
      _preview = preview;
      _channel.setMethodCallHandler(_subscription);
    }
    return _call('settings', {'language': language});
  }

  void close() {
    if (!identical(_active, this)) return;
    _unsubscribe();
    _preview = null;
    _active = null;
    _channel.setMethodCallHandler(null);
    unawaited(_call('close', {}));
  }

  void _unsubscribe() {
    if (_feed != null) _preview?.removeListener(_changed);
    _feed = null;
    _keys.clear();
    _initial.clear();
    _retiredStreams.clear();
    _last = const [];
    _stream = null;
    _initialStream = null;
    _cutoff = 0;
  }

  Future<void> _subscription(MethodCall call) async {
    final args = call.arguments;
    final preview = _preview;
    if (call.method != 'subscription' || args is! Map || args['binding'] != _binding || preview == null) return;
    _unsubscribe();
    final feed = args['feed'];
    if (feed is! String || feed.isEmpty) return;
    _feed = feed;
    _version = preview.contentVersion;
    _revision = 0;
    _nextKey = 0;
    _stream = _initialStream = preview.lines.lastOrNull?.previewId;
    for (final line in preview.lines) {
      if (line.previewId != _stream) _retiredStreams.add(line.previewId);
    }
    for (final line in preview.lines.reversed.take(16)) {
      _initial.add(line.id);
      if (line.previewId == _initialStream && line.audioEnd > _cutoff) _cutoff = line.audioEnd;
    }
    preview.addListener(_changed);
  }

  void _changed() {
    final preview = _preview;
    final feed = _feed;
    if (preview == null || feed == null || preview.contentVersion == _version) return;
    _version = preview.contentVersion;
    final lines = preview.lines; // Never use visibleLines, saved text or translations.
    final stream = lines.lastOrNull?.previewId;
    if (stream != null && stream != _stream && !_retiredStreams.contains(stream)) {
      if (_stream != null) _retiredStreams.add(_stream!);
      _stream = stream;
    }
    final retained = <String>{};
    final rows = <_FinalLine>[];
    for (final line in lines.reversed.take(16)) {
      if (line.isDraft || line.previewId != _stream || _initial.contains(line.id)) continue;
      if (stream == _initialStream && line.audioStart < _cutoff) continue;
      if (line.text.length > 768 || !line.start.isFinite || line.start < 0 || line.start > 86400) continue;
      retained.add(line.id);
      rows.add((key: _keys.putIfAbsent(line.id, () => ++_nextKey), text: line.text, ms: (line.start * 1000).round()));
    }
    _keys.removeWhere((key, _) => !retained.contains(key));
    if (listEquals(_last, rows)) return;
    _last = rows;
    unawaited(_publish(feed, rows));
  }

  Future<void> _publish(String feed, List<_FinalLine> rows) async {
    final sent = await _call('snapshot', {
      'feed': feed,
      'revision': ++_revision,
      'lines': [
        for (final row in rows.reversed) {'key': row.key, 'text': row.text, 'ms': row.ms, 'final': true},
      ],
    });
    if (!sent && feed == _feed) close();
  }

  Future<bool> _call(String method, Map<String, Object> arguments) async {
    try {
      final result = await _channel.invokeMethod<bool>(method, {'binding': _binding, ...arguments});
      return result == true;
    } on MissingPluginException {
      return false;
    } on PlatformException {
      return false;
    }
  }
}
