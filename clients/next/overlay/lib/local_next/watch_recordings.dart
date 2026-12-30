import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:omi/backend/schema/conversation.dart';
import 'package:omi/services/capture/local_audio_journal.dart';
import 'package:uuid/uuid.dart';

import 'paired_library.dart';
import 'watch_device.dart';

class WatchRecording {
  WatchRecording.fromMap(Map row)
    : id = row['id'] as String,
      startedAt = DateTime.fromMillisecondsSinceEpoch(row['startedMS'] as int, isUtc: true),
      samples = row['samples'] as int,
      partSamples = row['partSamples'] as int,
      offset = row['offset'] as int,
      bytes = row['bytes'] as int,
      interrupted = row['interrupted'] == true,
      nextPart = row['nextPart'] as int,
      audio = File(row['path'] as String),
      owner = row['owner'] as String?,
      result = row['result'] as String?,
      textPath = row['textPath'] as String? {
    if (samples < 1 ||
        partSamples != 960000 ||
        offset < 44 ||
        offset + samples * 2 > bytes ||
        nextPart < 0 ||
        nextPart > parts + 1 ||
        nextPart > 0 && owner == null ||
        result != null && (!stored || textPath == null)) {
      throw const FormatException('Invalid watch recording');
    }
  }

  final String id;
  final DateTime startedAt;
  final int samples, partSamples, offset, bytes, nextPart;
  final bool interrupted;
  final File audio;
  final String? owner, result, textPath;
  int get parts => (samples + partSamples - 1) ~/ partSamples;
  bool get stored => nextPart == parts + 1;
  int get seconds => math.max(1, (samples / 16000).round());
  String get groupId => PairedLibrary.savedGroupResultsId(id);

  // Each immutable WAV is its own resumable outbox. Derive the same v3
  // envelopes after restart, including packet boundaries and UTF-8 key order.
  Future<Uint8List> envelope(int index) async {
    if (owner == null || index < 0 || index > parts) throw LocalDeliveryIssue.localFile;
    final finish = index == parts;
    final first = finish ? 0 : index * partSamples;
    final start = startedAt.add(Duration(microseconds: first * 1000000 ~/ 16000));
    final header = utf8.encode(
      jsonEncode({
        'version': 3,
        'group_version': 1,
        'kind': finish ? 'finish' : 'audio',
        'recording_id': id,
        'id': finish ? id : const Uuid().v5(id, 'watch-pcm-v1-$index'),
        'index': index,
        'group_started_at': startedAt.toIso8601String(),
        'started_at': start.toIso8601String(),
        if (!finish) 'first_sample': first,
        'silence_seconds': 0,
        'source': 'apple_watch',
        'codec': 'pcm16',
        'server_id': owner,
        'preroll_frames': 0,
      }),
    );
    final count = finish ? 0 : math.min<int>(partSamples, samples - first) * 2;
    const frame = 4096;
    final body = Uint8List(12 + header.length + count + 4 * ((count + frame - 1) ~/ frame));
    final data = ByteData.sublistView(body);
    body.setAll(0, LocalAudioJournal.magic);
    data.setUint32(8, header.length);
    body.setAll(12, header);
    if (finish) return body;
    final file = await audio.open();
    try {
      if (await file.length() != bytes) throw LocalDeliveryIssue.localFile;
      await file.setPosition(offset + 2 * first);
      final pcm = await file.read(count);
      if (pcm.length != count) throw LocalDeliveryIssue.localFile;
      var cursor = 12 + header.length;
      for (var pos = 0; pos < count; pos += frame) {
        final size = math.min(count - pos, frame);
        data.setUint32(cursor, size);
        body.setRange(cursor + 4, cursor + 4 + size, pcm, pos);
        cursor += 4 + size;
      }
      return body;
    } finally {
      await file.close();
    }
  }
}

enum WatchIssue { storage, update, delivery, receipt, processing, noSpeech }

enum WatchPairing { checking, unsupported, unpaired, unconfirmed, installed }

class WatchRecordings extends ChangeNotifier with WidgetsBindingObserver {
  WatchRecordings({this.channel = const MethodChannel('org.omilocal.next/watch')}) : device = WatchDevice(channel) {
    WidgetsBinding.instance.addObserver(this);
    channel.setMethodCallHandler((call) async {
      if (_disposed) return null;
      switch (call.method) {
        case 'changed':
          unawaited(refresh());
        case 'watchFrame':
          return device.frame(call.arguments);
        case 'watchState':
          if (pairing == WatchPairing.installed) {
            device.update(call.arguments);
            unawaited(device.refresh());
          } else {
            unawaited(refresh());
          }
        case 'watchReset':
          pairing = WatchPairing.checking;
          device.reset();
          _changed();
        case 'watchReachable':
          if (pairing == WatchPairing.installed) {
            device.connection(call.arguments == true);
          } else if (call.arguments == true) {
            unawaited(refresh());
          }
      }
      return null;
    });
  }

  final MethodChannel channel;
  final WatchDevice device;
  PairedLibrary? _library;
  PairedLibrary? get library => _library;
  bool get canAssign {
    final active = _library;
    return active != null &&
        active.verified &&
        active.watchRecordings &&
        active.ownerChange.permitsCapture &&
        active.connection.value != NextServerConnection.rejected &&
        active.connection.value != NextServerConnection.invalid;
  }

  VoidCallback? onArchived;
  List<WatchRecording> items = const [];
  String? autoOwner;
  WatchPairing pairing = WatchPairing.checking;
  bool sendText = true, receiveIssue = false;
  bool loading = true, storageIssue = false;
  String? uploading;
  int confirmed = 0;
  final issues = <String, WatchIssue>{};
  bool _disposed = false, _again = false, _editing = false;
  bool get editing => _editing;
  Future<void>? _current;
  Timer? _retry;
  int _rotation = 0, _delay = 15;

  Future<void> bind(PairedLibrary? library) {
    _library?.connection.removeListener(_changed);
    _library?.ownerChange.removeListener(_changed);
    _library = library;
    device.bind(library);
    library?.connection.addListener(_changed);
    library?.ownerChange.addListener(_changed);
    issues.clear();
    return refresh();
  }

  void _changed() {
    device.checkAccess();
    if (!_disposed) notifyListeners();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    device.foreground(state == AppLifecycleState.resumed);
    if (state == AppLifecycleState.resumed) unawaited(refresh());
  }

  Future<void> _change(String method, Map<String, Object?> args) async {
    if (_disposed || _editing) return;
    _editing = true;
    _changed();
    try {
      await channel.invokeMethod<void>(method, args);
      await _snapshot();
      unawaited(refresh());
    } catch (_) {
      storageIssue = true;
    } finally {
      _editing = false;
      _changed();
    }
  }

  Future<void> configure({required String? automatic, required bool returnText}) async {
    if (automatic != null && automatic != autoOwner && (automatic != _library?.audioOwnerId || !canAssign)) {
      return;
    }
    await _change('configure', {'owner': automatic, 'sendText': returnText});
  }

  Future<void> send(WatchRecording row) async {
    final active = _library;
    if (active == null || !canAssign || row.owner != null) return;
    await _change('bind', {'id': row.id, 'owner': active.audioOwnerId});
  }

  Future<void> remove(WatchRecording row) async {
    if (!row.stored) return;
    await _change('remove', {'id': row.id});
  }

  Future<void> _snapshot() async {
    final snapshot = await channel.invokeMapMethod<String, dynamic>('snapshot');
    if (snapshot == null) throw LibraryFailure.storage;
    final rows = (snapshot['items'] as List).cast<Map>().map(WatchRecording.fromMap).toList();
    if (_disposed) return;
    items = rows;
    pairing = WatchPairing.values.firstWhere(
      (value) => value.name == snapshot['pairing'],
      orElse: () => WatchPairing.checking,
    );
    if (pairing == WatchPairing.installed) {
      device.connection(snapshot['reachable'] == true, context: snapshot['watchState']);
    } else {
      device.reset();
    }
    sendText = snapshot['sendText'] == true;
    receiveIssue = snapshot['issue'] == true;
    autoOwner = snapshot['autoOwner'] as String?;
    storageIssue = snapshot['damaged'] == true;
    loading = false;
    _changed();
  }

  Future<void> refresh() {
    _delay = 15;
    return _schedule();
  }

  // Pull-to-refresh can discover an updated server before there is an outbox
  // entry. Never bind a file just to discover the server's capabilities.
  Future<void> recheck() async {
    if (pairing == WatchPairing.checking) {
      try {
        await channel.invokeMethod<void>('reconnectWatch');
      } on PlatformException {
        // The next snapshot still exposes saved recordings during a connection failure.
      }
    }
    final active = _library;
    if (active != null &&
        (!canAssign || !active.watchLive || active.watchLiveStatus != 'ready') &&
        !items.any((row) => row.owner == active.audioOwnerId && row.result == null)) {
      try {
        await active.verify();
      } catch (_) {
        // The connection notifier carries the failure. Keep the inbox usable offline.
      }
    }
    await Future.wait([refresh(), device.refresh()]);
  }

  Future<void> _schedule() {
    if (_disposed) return Future.value();
    final running = _current;
    if (running != null) {
      _again = true;
      return running;
    }
    _retry?.cancel();
    return _current = _drain().whenComplete(() {
      _current = null;
      if (_disposed) return;
      if (_again) {
        unawaited(_schedule());
      } else if (storageIssue ||
          items.any(
            (row) =>
                row.owner != null &&
                row.owner == _library?.audioOwnerId &&
                row.result == null &&
                issues[row.id] != WatchIssue.noSpeech,
          )) {
        _retry = Timer(Duration(seconds: _delay), () => unawaited(_schedule()));
        _delay = math.min(300, _delay * 2);
      }
    });
  }

  Future<void> _drain() async {
    do {
      _again = false;
      await _run();
    } while (_again && !_disposed);
  }

  Future<void> _run() async {
    try {
      await _snapshot();
      final active = _library;
      if (_disposed || active == null) return;
      final pending = items.where((row) => row.owner == active.audioOwnerId && row.result == null).toList();
      if (pending.isEmpty) return;
      if (!active.verified || !active.watchRecordings) {
        try {
          await active.verify();
        } catch (_) {
          for (final row in pending) {
            issues[row.id] = WatchIssue.delivery;
          }
          return;
        }
      }
      if (_disposed || !identical(active, _library)) return;
      if (!active.watchRecordings) {
        for (final row in pending) {
          issues[row.id] = WatchIssue.update;
        }
        return;
      }
      for (final row in pending.where((row) => !row.stored)) {
        if (_disposed || !identical(active, _library)) return;
        uploading = row.id;
        confirmed = row.nextPart;
        issues.remove(row.id);
        _changed();
        try {
          await _upload(active, row);
        } on LocalDeliveryIssue catch (error) {
          issues[row.id] = error == LocalDeliveryIssue.receipt ? WatchIssue.receipt : WatchIssue.storage;
        } on PlatformException {
          issues[row.id] = WatchIssue.storage;
        } on FileSystemException {
          issues[row.id] = WatchIssue.storage;
        } catch (_) {
          issues[row.id] = WatchIssue.delivery;
        }
      }
      uploading = null;
      if (_disposed || !identical(active, _library)) return;
      if (pending.any((row) => !row.stored)) await _snapshot();
      final waiting = items
          .where((row) => row.owner == active.audioOwnerId && row.stored && row.result == null)
          .toList();
      // Bound archive lookups per pass even after a long trip offline.
      for (var n = 0; n < math.min(4, waiting.length); n++) {
        if (_disposed || !identical(active, _library)) return;
        final row = waiting[_rotation++ % waiting.length];
        issues.remove(row.id);
        try {
          await _collectText(active, row);
        } on PlatformException {
          issues[row.id] = WatchIssue.storage;
        } catch (_) {
          issues[row.id] = WatchIssue.delivery;
        }
      }
      if (waiting.isNotEmpty) await _snapshot();
    } catch (_) {
      storageIssue = true;
    } finally {
      loading = false;
      uploading = null;
      _changed();
    }
  }

  Future<void> _upload(PairedLibrary active, WatchRecording row) async {
    final identity = {'id': row.id, 'owner': active.audioOwnerId};
    await channel.invokeMethod<void>('verify', identity);
    for (var i = row.nextPart; i <= row.parts; i++) {
      if (_disposed || !identical(active, _library)) return;
      final body = await row.envelope(i);
      if (_disposed || !identical(active, _library)) return;
      final receipt = await active.uploadPart(body, row.owner!);
      LocalAudioJournal.requireReceipt(body, receipt);
      await channel.invokeMethod<void>('ack', {...identity, 'index': i});
      _delay = 15;
      confirmed = i + 1;
      _changed();
    }
    if (!_disposed && identical(active, _library)) onArchived?.call();
  }

  Future<void> _collectText(PairedLibrary active, WatchRecording row) async {
    final group = await active.refreshSavedRecording(row.groupId);
    final local = group.externalIntegration?.localRecording;
    if (group.id != row.groupId || group.source?.name != 'apple_watch' || local?['group'] != true) {
      throw LibraryFailure.malformed;
    }
    final results = (local?['results'] as List?)?.whereType<Map>().toList() ?? const [];
    final ready = results.where((child) => child['status'] == 'completed' && child['source'] == 'apple_watch');
    if (ready.isEmpty) {
      final states = results.map((child) => child['external_data']?['local_recording']?['status']);
      if (local?['status'] == 'no_speech' || states.isNotEmpty && states.every((s) => s == 'no_speech')) {
        issues[row.id] = WatchIssue.noSpeech;
      }
      if (states.contains('failed')) {
        issues[row.id] = WatchIssue.processing;
      }
      return;
    }
    if (_disposed || !identical(active, _library)) return;
    final resultId = ready.first['id'] as String;
    final detail = await active.detail(resultId);
    if (detail.id != resultId ||
        detail.status != ConversationStatus.completed ||
        detail.isLocked ||
        detail.deleted ||
        detail.source?.name != 'apple_watch' ||
        detail.externalIntegration?.localTranscript?['recording_results_id'] != row.groupId) {
      throw LibraryFailure.malformed;
    }
    final text = detail.transcriptSegments.map((s) => s.text.trim()).where((s) => s.isNotEmpty).join('\n');
    if (_disposed || !identical(active, _library)) return;
    if (text.isEmpty) {
      issues[row.id] = WatchIssue.noSpeech;
      return;
    }
    await channel.invokeMethod<void>('transcript', {
      'id': row.id,
      'owner': active.audioOwnerId,
      'result': resultId,
      'text': text,
    });
    if (!_disposed && identical(active, _library)) onArchived?.call();
  }

  @override
  void dispose() {
    _disposed = true;
    _library?.connection.removeListener(_changed);
    _library?.ownerChange.removeListener(_changed);
    _retry?.cancel();
    WidgetsBinding.instance.removeObserver(this);
    device.dispose();
    channel.setMethodCallHandler(null);
    super.dispose();
  }
}
