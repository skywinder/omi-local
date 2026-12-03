import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'offline_recordings.dart';
import 'paired_library.dart';

class NextOfflineDownloads extends ChangeNotifier {
  NextOfflineDownloads(this._library, {required bool Function() isForeground, DateTime Function()? now})
    : _isForeground = isForeground,
      _now = now ?? DateTime.timestamp;

  static const _clearedKey = 'next.offline.clearedAt';
  final PairedLibrary _library;
  final bool Function() _isForeground;
  final DateTime Function() _now;
  late final _settingKey = 'next.offline.enabledSince.${_library.audioOwnerId}';
  late final Future<void> ready = _restore();
  SharedPreferences? _preferences;
  int _enabledSince = 0;
  int _generation = 0;
  bool _disposed = false;
  bool _changing = false;
  Future<void>? _syncing;
  final _overLimit = <String>{};
  int _revision = 0;

  bool get enabled => _enabledSince != 0;
  bool get changing => _changing;
  bool get canChange => _preferences != null && !_changing;
  bool get storageLimited => _overLimit.isNotEmpty;
  int get revision => _revision;

  void _changed() {
    if (!_disposed) notifyListeners();
  }

  Future<void> _restore() async {
    try {
      final preferences = await SharedPreferences.getInstance();
      _enabledSince = preferences.getInt(_settingKey) ?? 0;
      _preferences = preferences;
    } on Exception {
      // Keep manual downloads usable if the automatic download preference is unavailable.
    }
    _changed();
  }

  Future<void> setEnabled(bool value) async {
    await ready;
    if (_disposed || !canChange || enabled == value) return;
    final next = value ? _now().microsecondsSinceEpoch : 0;
    await _change(() async {
      if (!await _preferences!.setInt(_settingKey, next)) throw OfflineRecordingFailure.unavailable;
      _enabledSince = next;
      _overLimit.clear();
    });
    if (value) unawaited(sync());
  }

  Future<void> clearAll() async {
    await ready;
    if (_disposed || !canChange) return;
    await _change(() async {
      final cutoff = _now().microsecondsSinceEpoch;
      if (!await _preferences!.setInt(_clearedKey, cutoff)) throw OfflineRecordingFailure.unavailable;
      await _library.offlineRecordings.clearAll();
      _overLimit.clear();
    }, storageChanged: true);
  }

  Future<void> _change(Future<void> Function() change, {bool storageChanged = false}) async {
    _changing = true;
    _generation++;
    _changed();
    try {
      await change();
    } finally {
      _changing = false;
      if (storageChanged) _revision++;
      _changed();
    }
  }

  void copyRemoved() {
    _overLimit.clear();
    _revision++;
    _changed();
  }

  Future<void> sync() => _syncing ??= _sync().whenComplete(() => _syncing = null);

  Future<void> _sync() async {
    await ready;
    final generation = _generation;
    bool canDownload() =>
        !_disposed && enabled && !_changing && _generation == generation && _isForeground() && _library.isSignedIn;
    if (!canDownload() || !_library.audioPlayback) return;

    final clearedAt = _preferences!.getInt(_clearedKey) ?? 0;
    final cutoff = DateTime.fromMicrosecondsSinceEpoch(
      clearedAt > _enabledSince ? clearedAt : _enabledSince,
      isUtc: true,
    );
    final candidates = <String>{};
    var offset = 0;
    try {
      while (canDownload()) {
        final page = await _library.listOfflineCandidates(offset, cutoff);
        candidates.addAll(
          page.rows.where((row) => row.createdAt.isAfter(cutoff) && canDownloadOffline(row)).map((row) => row.id),
        );
        if (!page.more || page.consumed <= 0) break;
        offset += page.consumed;
      }
      for (final id in candidates) {
        if (!canDownload()) return;
        if (_overLimit.contains(id)) continue;
        try {
          if (await _library.saveOfflineRecording(id, autoDownload: canDownload)) {
            _revision++;
            _changed();
          }
        } on OfflineRecordingFailure catch (failure) {
          if (failure == OfflineRecordingFailure.limit && canDownload()) {
            _overLimit.add(id);
            _changed();
          }
        } on Exception {
          // A recording can disappear after the list request. Retry on the next check.
        }
      }
    } on Exception {
      // A transient paired-server or storage failure can retry on the foreground heartbeat.
    }
  }

  @override
  void dispose() {
    _disposed = true;
    super.dispose();
  }
}
