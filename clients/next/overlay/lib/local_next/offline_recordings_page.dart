import 'dart:async';

import 'package:flutter/material.dart';
import 'package:omi/ui/components/omi_page_states.dart';
import 'package:omi/utils/l10n_extensions.dart';

import 'offline_downloads.dart';
import 'offline_recordings.dart';
import 'paired_library.dart';
import 'recording_page.dart';
import 'settings_labels.dart';

class OfflineRecordingsPage extends StatefulWidget {
  const OfflineRecordingsPage({super.key, required this.library, required this.downloads});

  final PairedLibrary library;
  final NextOfflineDownloads downloads;

  @override
  State<OfflineRecordingsPage> createState() => _OfflineRecordingsPageState();
}

class _OfflineRecordingsPageState extends State<OfflineRecordingsPage> {
  late Future<({List<OfflineRecording> rows, int bytes})> _downloaded = _list();
  late int _revision;
  String? _removing;

  @override
  void initState() {
    super.initState();
    _revision = widget.downloads.revision;
    widget.downloads.addListener(_onDownloadsChanged);
    unawaited(widget.downloads.ready);
  }

  @override
  void dispose() {
    widget.downloads.removeListener(_onDownloadsChanged);
    super.dispose();
  }

  void _onDownloadsChanged() => setState(() {
    if (_revision != widget.downloads.revision) {
      _revision = widget.downloads.revision;
      _downloaded = _list();
    }
  });

  Future<({List<OfflineRecording> rows, int bytes})> _list() async {
    if (!widget.library.canOpenOffline) throw LibraryFailure.key;
    final store = widget.library.offlineRecordings;
    final (rows, bytes) = await (store.list(), store.bytesUsed()).wait;
    if (!widget.library.canOpenOffline) throw LibraryFailure.key;
    return (rows: rows, bytes: bytes);
  }

  void _reload() => setState(() {
    _downloaded = _list();
  });

  Future<void> _remove(OfflineRecording item) async {
    setState(() => _removing = item.card.id);
    try {
      await widget.library.offlineRecordings.remove(item.card.id);
      if (mounted) widget.downloads.copyRemoved();
    } catch (_) {
      if (mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text(pairedSettingsLabel(context, 'nextOfflineStorageFailed'))));
      }
    } finally {
      if (mounted) setState(() => _removing = null);
    }
  }

  Future<void> _setEnabled(bool value) async {
    try {
      await widget.downloads.setEnabled(value);
    } catch (_) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(context.l10n.failedToSaveCheckConnection)));
      }
    }
  }

  Future<void> _clear() async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(pairedSettingsLabel(context, 'nextOfflineClear')),
        content: Text(pairedSettingsLabel(context, 'nextOfflineClearHint')),
        actions: [
          TextButton(onPressed: () => Navigator.pop(context, false), child: Text(context.l10n.cancel)),
          TextButton(onPressed: () => Navigator.pop(context, true), child: Text(context.l10n.delete)),
        ],
      ),
    );
    if (!mounted || confirmed != true) return;
    try {
      await widget.downloads.clearAll();
    } catch (_) {
      if (mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text(pairedSettingsLabel(context, 'nextOfflineStorageFailed'))));
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    String text(String key) => pairedSettingsLabel(context, key);
    String size(int bytes) {
      final mebibytes = (bytes / (1 << 20)).toStringAsFixed(1);
      return text('nextOfflineSize').replaceAll('{size}', bytes > 0 && mebibytes == '0.0' ? '<0.1' : mebibytes);
    }

    final downloads = widget.downloads;
    return Scaffold(
      appBar: AppBar(title: Text(text('nextOfflineRecordings'))),
      body: FutureBuilder(
        future: _downloaded,
        builder: (context, snapshot) {
          final storage = snapshot.data;
          final rows = storage?.rows ?? const <OfflineRecording>[];
          return ListView.builder(
            itemCount: rows.length + 1,
            itemBuilder: (context, index) {
              if (index == 0) {
                return Column(
                  children: [
                    SwitchListTile(
                      title: Text(text('nextOfflineAutoDownload')),
                      subtitle: Text(text('nextOfflineAutoDownloadHint')),
                      value: downloads.enabled,
                      onChanged: downloads.canChange && _removing == null ? _setEnabled : null,
                    ),
                    if (storage != null)
                      ListTile(
                        title: Text(text('nextOfflineStorage')),
                        subtitle: Text(text('nextOfflineUsage').replaceAll('{size}', size(storage.bytes))),
                      ),
                    if (downloads.storageLimited) ListTile(subtitle: Text(text('nextOfflineAutoLimit'))),
                    ListTile(
                      leading: const Icon(Icons.delete_outline),
                      title: Text(text('nextOfflineClear')),
                      enabled: (storage?.bytes ?? 0) > 0 && downloads.canChange && _removing == null,
                      onTap: _clear,
                    ),
                    const Divider(),
                    if (storage == null)
                      if (snapshot.connectionState == ConnectionState.done)
                        OmiErrorState(message: text('nextOfflineStorageFailed'), onRetry: _reload)
                      else
                        const OmiLoadingState()
                    else if (rows.isEmpty)
                      ListTile(subtitle: Text(text('nextOfflineEmpty'))),
                  ],
                );
              }
              final item = rows[index - 1];
              final card = item.card;
              final date = MaterialLocalizations.of(context).formatCompactDate(card.createdAt.toLocal());
              return ListTile(
                key: ValueKey(card.id),
                title: Text(recordingTitle(context, card)),
                subtitle: Text('$date · ${size(item.bytes)}'),
                trailing: IconButton(
                  icon: const Icon(Icons.delete_outline),
                  tooltip: text('nextOfflineRemove'),
                  onPressed: _removing != null || downloads.changing ? null : () => _remove(item),
                ),
                onTap: _removing != null
                    ? null
                    : () => Navigator.of(context).push<void>(
                        MaterialPageRoute(
                          builder: (_) => RecordingPage(library: widget.library, id: card.id, offlineOnly: true),
                        ),
                      ),
              );
            },
          );
        },
      ),
    );
  }
}
