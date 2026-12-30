import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:uuid/uuid.dart';
import 'package:uuid/validation.dart';

import 'live_preview.dart';
import 'paired_library.dart';

enum WatchPhase { idle, requesting, recording, paused, saving }

/// A watch snapshot is independent of the durable iPhone inbox. Old context
/// can describe the library but must never enable a control on its own.
class WatchState {
  WatchState._(Map data)
    : phase = WatchPhase.values.byName(data['phase'] as String),
      timestamp = data['timestamp'] as int,
      session = data['session'] as String?,
      sequence = data['sequence'] as int?,
      id = data['id'] as String?,
      samples = data['samples'] as int? ?? 0,
      battery = data['battery'] as int?,
      startBattery = data['startBattery'] as int?,
      dimmed = data['dimmed'] as int? ?? 0,
      charging = data['charging'] == true,
      files = data['files'] as int,
      pending = data['pending'] as int,
      bytes = data['bytes'] as int,
      canStart = data['canStart'] == true,
      requestPending = data['requestPending'] == true,
      allowLive = data['allowLive'] == true;

  final WatchPhase phase;
  final String? id, session;
  final int? sequence;
  final int timestamp, samples, files, pending, bytes, dimmed;
  final int? battery, startBattery;
  final bool charging, canStart, requestPending, allowLive;
  bool get recording => phase == WatchPhase.recording || phase == WatchPhase.paused;
  bool get paused => phase == WatchPhase.paused;
  int get seconds => samples ~/ 16000;

  static WatchState? parse(Object? data) {
    if (data is! Map || data['version'] != 1) return null;
    try {
      final value = WatchState._(data);
      if (value.timestamp <= 0 ||
          value.timestamp >= 4102444800000 ||
          (value.session == null) != (value.sequence == null) ||
          value.sequence != null && value.sequence! <= 0 ||
          value.session != null && !UuidValidation.isValidUUID(fromString: value.session!) ||
          value.files < 0 ||
          value.bytes < 0 ||
          value.pending < 0 ||
          value.pending > value.files ||
          value.samples < 0 ||
          value.samples > 12 * 3600 * 16000 ||
          value.battery != null && (value.battery! < 0 || value.battery! > 100) ||
          value.startBattery != null && (value.startBattery! < 0 || value.startBattery! > 100) ||
          value.dimmed < 0 ||
          value.dimmed > 12 * 3600 ||
          value.recording != (value.id != null) ||
          value.id != null && !UuidValidation.isValidUUID(fromString: value.id!)) {
        return null;
      }
      return value;
    } catch (_) {
      return null;
    }
  }
}

/// Commands are acknowledged by the watch. Live is scoped to one foreground
/// viewer, one recording and one verified server. No frame is an upload receipt.
class WatchDevice extends ChangeNotifier {
  WatchDevice(this.channel);

  final MethodChannel channel;
  PairedLibrary? _server;
  NextLivePreview? preview;
  WatchState? state;
  bool reachable = false, confirmed = false, busy = false, failed = false, linkIssue = false;
  bool get requested => state?.requestPending == true && state?.phase == WatchPhase.idle;
  bool _foreground = true, _polling = false, _closed = false;
  int _generation = 0;
  Timer? _heartbeat;
  String? _recording, _token;
  int _next = 0, _sent = 0;
  DateTime? _lastFrame;
  bool get viewing => _recording != null;
  int get seconds => math.max(state?.seconds ?? 0, viewing ? _next ~/ 16000 : 0);
  bool get receiving => _lastFrame != null && DateTime.now().difference(_lastFrame!) < const Duration(seconds: 6);
  bool get ready => _foreground && reachable && confirmed && state != null;
  bool get _authorized {
    final server = _server;
    return server != null &&
        server.verified &&
        server.watchLive &&
        server.watchLiveStatus != 'disabled' &&
        server.ownerChange.permitsCapture &&
        server.connection.value != NextServerConnection.rejected &&
        server.connection.value != NextServerConnection.invalid;
  }

  // A standalone watch memo stays on the watch. Only an active viewer
  // sends frames through this pairing and needs to pin its provider.
  bool _streaming() => viewing && state?.phase == WatchPhase.recording;

  void bind(PairedLibrary? server) {
    if (identical(server, _server)) return;
    leave();
    _server?.ownerChange.detachCapture(_streaming);
    preview?.dispose();
    _server = server;
    server?.ownerChange.attachCapture(_streaming, changes: this);
    preview = server == null ? null : NextLivePreview(server.audioOwnerId, server.connectPreview);
  }

  void checkAccess() {
    if (viewing && !_authorized) leave();
  }

  void foreground(bool active) {
    if (_foreground == active) return;
    _foreground = active;
    if (!active) leave();
    _schedule();
  }

  void reset() {
    leave();
    state = null;
    reachable = confirmed = linkIssue = failed = false;
    _schedule();
  }

  void connection(bool value, {Object? context}) {
    if (context != null) update(context);
    if (value == reachable) return;
    reachable = value;
    _schedule();
  }

  void _schedule() {
    _generation++;
    _heartbeat?.cancel();
    _polling = busy = confirmed = false;
    if (_foreground && reachable && !_closed) {
      unawaited(refresh());
    }
    _changed();
  }

  // Changes arrive through application context. A direct heartbeat confirms
  // the active watch, with less radio traffic when no recording is running.
  void _scheduleHeartbeat() {
    _heartbeat?.cancel();
    if (_closed || !_foreground || !reachable) return;
    final idle = ready && state!.phase == WatchPhase.idle && !requested;
    _heartbeat = Timer(Duration(seconds: idle ? 20 : 5), () => unawaited(refresh()));
  }

  void _changed() {
    if (!_closed) notifyListeners();
  }

  void update(Object? raw, {bool direct = false}) {
    final next = WatchState.parse(raw);
    if (next != null) _apply(next, direct: direct);
  }

  void _apply(WatchState next, {required bool direct}) {
    final previous = state;
    if (previous != null) {
      // Only a direct reply can establish a new watch session. Older v1
      // companions have no sequence, so use wall time only for cached context.
      if (next.session != previous.session) {
        if (!direct) return;
      } else if (next.sequence != null) {
        if (next.sequence! <= previous.sequence!) return;
      } else if (!direct && next.timestamp < previous.timestamp) {
        return;
      }
    }
    if (direct) {
      confirmed = true;
      linkIssue = false;
      failed = false;
    }
    if (state?.id != next.id && !direct) confirmed = false;
    state = next;
    if (viewing && (next.id != _recording || !next.allowLive)) {
      leave();
    } else if (viewing && next.paused) {
      preview?.end(_recording!);
      _lastFrame = null;
    } else if (viewing &&
        _authorized &&
        next.phase == WatchPhase.recording &&
        preview?.phase == NextPreviewPhase.idle) {
      preview?.begin(_recording!, 'apple_watch', 'pcm16');
    }
    _changed();
  }

  Future<bool> _send(String op, {String? id, String? token}) async {
    final generation = _generation;
    try {
      final result = await channel
          .invokeMapMethod<String, dynamic>('watchControl', {
            'op': op,
            if (id != null) 'id': id,
            if (token != null) 'token': token,
          })
          .timeout(const Duration(seconds: 6));
      if (_closed || generation != _generation || op == 'leave') return false;
      final snapshot = WatchState.parse(result?['watchState']);
      if (snapshot == null) throw const FormatException('Invalid watch reply');
      _apply(snapshot, direct: true);
      return result?['accepted'] == true;
    } catch (_) {
      if (!_closed && generation == _generation && op != 'leave') {
        confirmed = false;
        linkIssue = true;
        _changed();
      }
      return false;
    }
  }

  Future<void> refresh() async {
    if (_closed || !_foreground || !reachable || _polling || busy) return;
    _heartbeat?.cancel();
    final generation = _generation;
    _polling = true;
    checkAccess();
    final live = viewing && state?.phase == WatchPhase.recording;
    final viewer = _token;
    if (live) {
      await _send('live', id: _recording, token: viewer);
    } else {
      await _send('status');
    }
    if (generation != _generation || _closed) return;
    _polling = false;
    if (viewing && state?.phase == WatchPhase.recording && (!live || viewer != _token)) {
      unawaited(refresh());
    } else {
      _scheduleHeartbeat();
    }
  }

  Future<void> control(String operation, {String? recording}) async {
    final current = state;
    if (_closed || !ready || current == null || busy || current.id != recording) return;
    final allowed = switch (operation) {
      'requestStart' => current.canStart && !requested && current.phase == WatchPhase.idle,
      'pause' => current.phase == WatchPhase.recording,
      'resume' => current.paused,
      'stop' => current.recording,
      _ => false,
    };
    if (!allowed) return;
    final generation = _generation;
    busy = true;
    failed = false;
    _changed();
    final accepted = await _send(operation, id: current.id);
    if (generation != _generation || _closed) return;
    failed = !accepted;
    busy = false;
    _changed();
    _scheduleHeartbeat();
    if (!failed && viewing && !receiving) unawaited(refresh());
  }

  // The caller captures both identities before opening the consent dialog.
  bool view(String recording, PairedLibrary server) {
    if (_closed ||
        viewing ||
        !ready ||
        !_authorized ||
        !identical(server, _server) ||
        state?.phase != WatchPhase.recording ||
        state?.id != recording ||
        state?.allowLive != true) {
      return false;
    }
    _recording = recording;
    _token = const Uuid().v4();
    _next = state!.samples;
    _sent = 0;
    _lastFrame = null;
    preview!.begin(recording, 'apple_watch', 'pcm16');
    unawaited(refresh());
    _changed();
    return true;
  }

  void leave() {
    final id = _recording;
    if (id == null) return;
    final token = _token;
    _recording = _token = null;
    _lastFrame = null;
    preview?.end(id);
    unawaited(_send('leave', id: id, token: token));
    _changed();
  }

  bool frame(Object? value) {
    if (_closed ||
        !viewing ||
        !_foreground ||
        !_authorized ||
        state?.phase != WatchPhase.recording ||
        value is! Map ||
        value['id'] != _recording ||
        value['token'] != _token) {
      return false;
    }
    final pcm = value['pcm'];
    final first = value['first'];
    if (pcm is! Uint8List ||
        pcm.isEmpty ||
        pcm.length.isOdd ||
        pcm.length > 32000 ||
        first is! int ||
        first < _next ||
        first + pcm.length ~/ 2 > 12 * 3600 * 16000) {
      return false;
    }
    final wasReceiving = receiving;
    final before = seconds;
    for (int i = 0; i < pcm.length; i += 4096) {
      final chunk = Uint8List.sublistView(pcm, i, math.min(i + 4096, pcm.length));
      preview!.addPersisted(
        _recording!,
        'apple_watch',
        'pcm16',
        chunk,
        startSeconds: _sent / 16000,
        elapsedSeconds: (first + i ~/ 2) / 16000,
      );
      _sent += chunk.length ~/ 2;
    }
    _next = first + pcm.length ~/ 2;
    _lastFrame = DateTime.now();
    if (!wasReceiving || before != seconds) _changed();
    return true;
  }

  @override
  void dispose() {
    _closed = true;
    _generation++;
    _heartbeat?.cancel();
    leave();
    _server?.ownerChange.detachCapture(_streaming);
    preview?.dispose();
    super.dispose();
  }
}
