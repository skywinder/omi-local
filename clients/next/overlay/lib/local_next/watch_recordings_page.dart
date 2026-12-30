import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:just_audio/just_audio.dart';
import 'package:omi/ui/format/omi_duration.dart';
import 'package:omi/ui/omi_tokens.dart';
import 'package:omi/utils/l10n_extensions.dart';
import 'package:share_plus/share_plus.dart';

import 'accents.dart';
import 'next_panel.dart';
import 'recording_page.dart';
import 'recording_player_bar.dart';
import 'settings_labels.dart';
import 'watch_recordings.dart';

String _date(BuildContext context, WatchRecording row) {
  final at = row.startedAt.toLocal();
  final labels = MaterialLocalizations.of(context);
  return '${labels.formatMediumDate(at)} · ${TimeOfDay.fromDateTime(at).format(context)}';
}

String _size(int bytes) =>
    bytes < 1000000 ? '${(bytes / 1000).ceil()} KB' : '${(bytes / 1000000).toStringAsFixed(1)} MB';

String _status(BuildContext context, WatchRecordings inbox, WatchRecording row, Map<String, String> servers) {
  String label(String key) => pairedSettingsLabel(context, key);
  if (row.owner == null) return label('watchLocal');
  if (row.result != null) return label('watchText');
  if (row.owner != inbox.library?.audioOwnerId) {
    return label(
      row.stored ? 'watchStoredOther' : 'watchOther',
    ).replaceAll('{server}', servers[row.owner] ?? label('watchOriginal'));
  }
  if (inbox.uploading == row.id) {
    return inbox.confirmed >= row.parts
        ? label('watchFinish')
        : label('watchProgress').replaceAll('{count}', '${inbox.confirmed}').replaceAll('{total}', '${row.parts}');
  }
  return switch (inbox.issues[row.id]) {
    WatchIssue.update => label('watchUpdate'),
    WatchIssue.storage => label('watchStorage'),
    WatchIssue.delivery => label('watchRetry'),
    WatchIssue.receipt => label('watchMismatch'),
    WatchIssue.processing => context.l10n.processingFailed,
    WatchIssue.noSpeech => label('watchNoText'),
    null => label(row.stored ? 'watchProcessing' : 'watchWaiting'),
  };
}

class WatchRecordingsShortcut extends StatelessWidget {
  const WatchRecordingsShortcut({super.key, required this.inbox, required this.onPressed});

  final WatchRecordings inbox;
  final VoidCallback onPressed;

  @override
  Widget build(BuildContext context) => NextPanel(
    child: ListenableBuilder(
      listenable: inbox,
      builder: (context, _) => ListTile(
        onTap: onPressed,
        leading: Icon(Icons.watch_outlined, color: NextAccent.teal.of(context)),
        title: Text(inbox.items.isEmpty ? 'Apple Watch' : 'Apple Watch · ${inbox.items.length}'),
        subtitle: Text(pairedSettingsLabel(context, 'watchOffline')),
        trailing: const Icon(Icons.chevron_right),
      ),
    ),
  );
}

class WatchRecordingsPage extends StatelessWidget {
  const WatchRecordingsPage({super.key, required this.inbox, required this.servers});

  final WatchRecordings inbox;
  final Map<String, String> servers;

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    String label(String key) => pairedSettingsLabel(context, key);
    return Scaffold(
      appBar: AppBar(
        title: const Text('Apple Watch'),
        actions: [IconButton(onPressed: inbox.recheck, icon: const Icon(Icons.refresh), tooltip: l.refresh)],
      ),
      body: SafeArea(
        child: ListenableBuilder(
          listenable: inbox,
          builder: (context, _) {
            if (inbox.loading) return const Center(child: CircularProgressIndicator());
            final library = inbox.library;
            final active = library?.audioOwnerId;
            final target = inbox.autoOwner;
            final other = target != null && target != active;
            final server = servers[active] ?? library?.origin.authority ?? '';
            final autoHint = other
                ? label('watchOwner').replaceAll('{server}', servers[target] ?? label('watchOriginal'))
                : library == null
                ? label('watchConnect')
                : library.verified && !library.watchRecordings
                ? label('watchUpdate')
                : !inbox.canAssign
                ? label('watchVerify').replaceAll('{server}', server)
                : label('watchAutoHelp').replaceAll('{server}', server);
            final total = inbox.items.fold<int>(0, (n, row) => n + row.bytes);
            return RefreshIndicator(
              onRefresh: inbox.recheck,
              child: ListView.builder(
                physics: const AlwaysScrollableScrollPhysics(),
                padding: const EdgeInsets.fromLTRB(16, 4, 16, 24),
                itemCount: 1 + inbox.items.length,
                itemBuilder: (context, index) {
                  if (index == 0) {
                    return Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        NextPanel(
                          child: Column(
                            children: [
                              ListTile(
                                leading: Icon(Icons.watch_outlined, color: NextAccent.teal.of(context)),
                                title: Text(
                                  label(
                                    inbox.installed
                                        ? 'watchInstalled'
                                        : inbox.paired
                                        ? 'watchInstall'
                                        : 'watchPair',
                                  ),
                                ),
                                subtitle: inbox.installed ? Text(label('watchIntro')) : null,
                              ),
                              const Divider(height: 1),
                              SwitchListTile.adaptive(
                                title: Text(label('watchAutomatic')),
                                subtitle: Text(autoHint),
                                value: target != null,
                                onChanged: inbox.editing || target == null && !inbox.canAssign
                                    ? null
                                    : (value) =>
                                          inbox.configure(automatic: value ? active : null, returnText: inbox.sendText),
                              ),
                              const Divider(height: 1),
                              SwitchListTile.adaptive(
                                title: Text(label('watchReturn')),
                                subtitle: Text(label('watchReturnHelp')),
                                value: inbox.sendText,
                                onChanged: inbox.editing
                                    ? null
                                    : (value) => inbox.configure(automatic: target, returnText: value),
                              ),
                            ],
                          ),
                        ),
                        if (inbox.storageIssue || inbox.receiveIssue)
                          Padding(
                            padding: const EdgeInsets.only(top: 12),
                            child: Text(
                              label(inbox.storageIssue ? 'watchStorage' : 'watchReceiveIssue'),
                              style: TextStyle(color: NextAccent.red.of(context)),
                            ),
                          ),
                        Padding(
                          padding: const EdgeInsets.fromLTRB(4, 20, 4, 10),
                          child: Text(
                            inbox.items.isEmpty
                                ? label('watchEmpty')
                                : "${label('watchStored')} · ${inbox.items.length} · ${_size(total)}",
                            style: Theme.of(context).textTheme.titleSmall,
                          ),
                        ),
                        if (inbox.items.isEmpty)
                          Padding(
                            padding: const EdgeInsets.symmetric(horizontal: 4),
                            child: Text(label('watchHow'), style: TextStyle(color: OmiColors.textSecondary)),
                          ),
                      ],
                    );
                  }
                  final row = inbox.items[index - 1];
                  final failed = inbox.issues.containsKey(row.id);
                  final color =
                      (failed
                              ? NextAccent.amber
                              : row.stored
                              ? NextAccent.teal
                              : NextAccent.blue)
                          .of(context);
                  return Padding(
                    key: ValueKey(row.id),
                    padding: const EdgeInsets.only(bottom: 8),
                    child: NextPanel(
                      child: ListTile(
                        leading: Icon(
                          failed
                              ? Icons.sync_problem_outlined
                              : row.result != null
                              ? Icons.description_outlined
                              : Icons.graphic_eq,
                          color: color,
                        ),
                        title: Text(_date(context, row)),
                        subtitle: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text('${OmiDuration.offset(row.seconds)} · ${_size(row.bytes)}'),
                            Text(_status(context, inbox, row, servers), style: TextStyle(color: color)),
                          ],
                        ),
                        trailing: const Icon(Icons.chevron_right),
                        onTap: () => Navigator.of(context).push(
                          MaterialPageRoute<void>(
                            builder: (_) => _WatchDetail(inbox: inbox, id: row.id, servers: servers),
                          ),
                        ),
                      ),
                    ),
                  );
                },
              ),
            );
          },
        ),
      ),
    );
  }
}

class _WatchDetail extends StatefulWidget {
  const _WatchDetail({required this.inbox, required this.id, required this.servers});
  final WatchRecordings inbox;
  final String id;
  final Map<String, String> servers;

  @override
  State<_WatchDetail> createState() => _WatchDetailState();
}

class _WatchDetailState extends State<_WatchDetail> {
  WatchRecordings get inbox => widget.inbox;
  AudioPlayer? _player;
  bool _opening = false, _sharing = false;
  double _speed = 1;
  final _shareArea = GlobalKey();

  void _error() {
    if (mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(context.l10n.somethingWentWrong)));
  }

  Future<void> _play(WatchRecording row, {Duration? seek}) async {
    if (_opening) return;
    try {
      final player = _player ??= AudioPlayer();
      if (player.audioSource == null) {
        setState(() => _opening = true);
        await player.setFilePath(row.audio.path);
        if (!mounted) return;
        await player.setSpeed(_speed);
        if (!mounted) return;
        setState(() => _opening = false);
      }
      if (seek != null) {
        await player.seek(seek);
      } else if (player.playing && player.processingState != ProcessingState.completed) {
        await player.pause();
      } else {
        if (player.processingState == ProcessingState.completed) await player.seek(Duration.zero);
        if (mounted) await player.play();
      }
    } catch (_) {
      if (mounted) {
        await _player?.dispose();
        _player = null;
        if (mounted) setState(() => _opening = false);
        _error();
      }
    }
  }

  Future<void> _share(WatchRecording row, {bool audio = true, bool text = false}) async {
    final box = _shareArea.currentContext?.findRenderObject() as RenderBox?;
    if (_sharing || box == null) return;
    setState(() => _sharing = true);
    try {
      final files = [
        if (audio) XFile(row.audio.path, mimeType: 'audio/wav'),
        if (text) XFile(row.textPath!, mimeType: 'text/plain'),
      ];
      await SharePlus.instance.share(
        ShareParams(files: files, sharePositionOrigin: box.localToGlobal(Offset.zero) & box.size),
      );
    } catch (_) {
      _error();
    } finally {
      if (mounted) setState(() => _sharing = false);
    }
  }

  Future<void> _remove(WatchRecording row) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(pairedSettingsLabel(context, 'watchClear')),
        content: Text(pairedSettingsLabel(context, 'watchClearHelp')),
        actions: [
          TextButton(onPressed: () => Navigator.pop(context, false), child: Text(context.l10n.cancel)),
          TextButton(onPressed: () => Navigator.pop(context, true), child: Text(context.l10n.delete)),
        ],
      ),
    );
    if (!mounted || confirmed != true) return;
    await _player?.stop();
    await inbox.remove(row);
    if (!mounted) return;
    if (inbox.items.any((item) => item.id == row.id)) {
      _error();
    } else {
      Navigator.pop(context);
    }
  }

  @override
  void dispose() {
    unawaited(_player?.dispose());
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    String label(String key) => pairedSettingsLabel(context, key);
    final l = context.l10n;
    return Scaffold(
      appBar: AppBar(
        title: const Text('Apple Watch'),
        actions: [IconButton(onPressed: inbox.recheck, icon: const Icon(Icons.refresh), tooltip: l.refresh)],
      ),
      body: SafeArea(
        child: ListenableBuilder(
          listenable: inbox,
          builder: (context, _) {
            final row = inbox.items.where((item) => item.id == widget.id).firstOrNull;
            if (row == null) return const SizedBox.shrink();
            final library = inbox.library;
            final server = widget.servers[library?.audioOwnerId] ?? library?.origin.authority ?? '';
            final own = library != null && library.audioOwnerId == row.owner;
            final busy = inbox.uploading == row.id;
            return ListView(
              padding: const EdgeInsets.fromLTRB(16, 4, 16, 24),
              children: [
                NextPanel(
                  padding: const EdgeInsets.all(16),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(_date(context, row), style: Theme.of(context).textTheme.titleLarge),
                      const SizedBox(height: 6),
                      Text('WAV · 16 kHz · ${_size(row.bytes)}', style: TextStyle(color: OmiColors.textSecondary)),
                      if (row.interrupted)
                        Text(label('watchInterrupted'), style: TextStyle(color: NextAccent.amber.of(context))),
                      StreamBuilder<PlayerState>(
                        stream: _player?.playerStateStream,
                        builder: (context, state) => StreamBuilder<Duration>(
                          stream: _player?.positionStream,
                          builder: (context, position) => RecordingPlayerBar(
                            duration: _player?.duration ?? Duration(seconds: row.seconds),
                            position: position.data ?? Duration.zero,
                            playing:
                                state.data?.playing == true && state.data?.processingState != ProcessingState.completed,
                            onToggle: _opening ? null : () => _play(row),
                            onSeek: _opening ? null : (at) => _play(row, seek: at),
                            speed: _speed,
                            onSpeed: (value) async {
                              try {
                                await _player?.setSpeed(value);
                                if (mounted) setState(() => _speed = value);
                              } catch (_) {
                                _error();
                              }
                            },
                          ),
                        ),
                      ),
                      const Divider(height: 24),
                      Semantics(
                        container: true,
                        liveRegion: row.stored || inbox.issues.containsKey(row.id),
                        child: Text(
                          _status(context, inbox, row, widget.servers),
                          style: TextStyle(
                            color: (inbox.issues.containsKey(row.id) ? NextAccent.amber : NextAccent.teal).of(context),
                          ),
                        ),
                      ),
                      if (busy)
                        Padding(
                          padding: const EdgeInsets.only(top: 12),
                          child: LinearProgressIndicator(value: inbox.confirmed / (row.parts + 1)),
                        ),
                      if (row.owner == null && library != null) ...[
                        const SizedBox(height: 8),
                        if (library.verified && !library.watchRecordings)
                          Text(label('watchUpdate'))
                        else if (!inbox.canAssign)
                          Text(label('watchVerify').replaceAll('{server}', server))
                        else
                          FilledButton.icon(
                            onPressed: inbox.editing ? null : () => inbox.send(row),
                            icon: const Icon(Icons.cloud_upload_outlined),
                            label: Text(label('watchUpload').replaceAll('{server}', server)),
                          ),
                      ] else if (own && row.stored)
                        TextButton.icon(
                          onPressed: () async {
                            await _player?.pause();
                            if (!context.mounted) return;
                            await Navigator.push(
                              context,
                              MaterialPageRoute<void>(
                                builder: (_) => RecordingPage(
                                  library: library,
                                  id: row.result ?? row.groupId,
                                  fromSavedRecording: row.result == null,
                                ),
                              ),
                            );
                          },
                          icon: const Icon(Icons.library_books_outlined),
                          label: Text(label('watchOpen')),
                        )
                      else if (own && !busy)
                        TextButton.icon(onPressed: inbox.refresh, icon: const Icon(Icons.sync), label: Text(l.retry))
                      else if (row.owner == null)
                        Text(label('watchConnect')),
                      if (inbox.storageIssue)
                        Text(label('watchStorage'), style: TextStyle(color: NextAccent.red.of(context))),
                    ],
                  ),
                ),
                const SizedBox(height: 12),
                NextPanel(
                  key: _shareArea,
                  child: Column(
                    children: [
                      ListTile(
                        onTap: _sharing ? null : () => _share(row),
                        leading: Icon(Icons.ios_share, color: NextAccent.teal.of(context)),
                        title: Text(label('watchShareAudio')),
                      ),
                      if (row.textPath != null) ...[
                        const Divider(height: 1),
                        ListTile(
                          leading: Icon(Icons.text_snippet_outlined, color: NextAccent.teal.of(context)),
                          title: Text(label('watchShareText')),
                          onTap: _sharing ? null : () => _share(row, audio: false, text: true),
                        ),
                        const Divider(height: 1),
                        ListTile(
                          leading: Icon(Icons.file_copy_outlined, color: NextAccent.teal.of(context)),
                          title: Text(label('watchBoth')),
                          onTap: _sharing ? null : () => _share(row, text: true),
                        ),
                      ],
                    ],
                  ),
                ),
                if (row.textPath case final path?)
                  _Transcript(path: path)
                else if (row.stored)
                  Padding(padding: const EdgeInsets.symmetric(vertical: 12), child: Text(label('watchSavedHelp'))),
                if (row.stored)
                  Padding(
                    padding: const EdgeInsets.only(top: 16),
                    child: TextButton.icon(
                      style: TextButton.styleFrom(foregroundColor: NextAccent.red.of(context)),
                      onPressed: inbox.editing || _sharing ? null : () => _remove(row),
                      icon: const Icon(Icons.delete_outline),
                      label: Text(label('watchClear')),
                    ),
                  ),
              ],
            );
          },
        ),
      ),
    );
  }
}

class _Transcript extends StatefulWidget {
  const _Transcript({required this.path});
  final String path;
  @override
  State<_Transcript> createState() => _TranscriptState();
}

class _TranscriptState extends State<_Transcript> {
  late final _read = File(widget.path).readAsString();

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.only(top: 20),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(context.l10n.transcriptTab, style: Theme.of(context).textTheme.titleMedium),
        const SizedBox(height: 8),
        FutureBuilder<String>(
          future: _read,
          builder: (context, s) {
            if (s.hasError) return Text(pairedSettingsLabel(context, 'watchStorage'));
            if (!s.hasData) return const LinearProgressIndicator();
            if (s.data!.isEmpty) return Text(context.l10n.noTranscriptAvailable);
            return SelectableText(s.data!, style: Theme.of(context).textTheme.bodyLarge);
          },
        ),
      ],
    ),
  );
}
