import 'dart:async';

import 'package:flutter/material.dart';
import 'package:just_audio/just_audio.dart';
import 'package:omi/backend/schema/conversation.dart';
import 'package:omi/backend/schema/person.dart';
import 'package:omi/backend/schema/transcript_segment.dart';
import 'package:omi/ui/format/omi_duration.dart';
import 'package:omi/utils/l10n_extensions.dart';

import 'paired_library.dart';
import 'recording_edit.dart';
import 'recording_playback.dart';
import 'settings_labels.dart';

final _turnId = RegExp(r'^[a-fA-F0-9]{8}(?:-[a-fA-F0-9]{4}){3}-[a-fA-F0-9]{12}$');

bool isVoiceTurn(TranscriptSegment line) =>
    _turnId.hasMatch(line.id) &&
    line.start.isFinite &&
    line.end.isFinite &&
    line.start >= 0 &&
    line.end > line.start &&
    line.end - line.start <= 60;

String? voiceRevision(ServerConversation recording) {
  final value = recording.externalIntegration?.localTranscript?['voice_revision'];
  return value is String && value.isNotEmpty ? value : null;
}

String voiceError(BuildContext context, Object? error) => pairedSettingsLabel(context, switch (error) {
  VoiceProfileFailure.full => 'voiceFull',
  VoiceProfileFailure.unsuitable => 'voiceUnsuitable',
  VoiceProfileFailure.stale => 'voiceStale',
  VoiceProfileFailure.missingAudio => 'voiceMissing',
  VoiceProfileFailure.uncertain => 'voiceUncertain',
  _ => 'voiceUnavailable',
});

typedef _Directory = ({List<Person> people, Map<String, int> profiles});

/// With a recording ID, choose whose samples to add from that recording.
class VoiceProfilesPage extends StatefulWidget {
  const VoiceProfilesPage({
    super.key,
    required this.library,
    this.recordingId,
    this.initialTurn,
    this.initialRevision,
    this.contactsOnly = false,
  });
  final PairedLibrary library;
  final String? recordingId, initialTurn, initialRevision;
  final bool contactsOnly;
  @override
  State<VoiceProfilesPage> createState() => _VoiceProfilesState();
}

class _VoiceProfilesState extends State<VoiceProfilesPage> {
  late Future<_Directory> _directory = _load();
  bool _busy = false;

  Future<_Directory> _load() async {
    final (people, profiles) = await (widget.library.readLocalPeople(), widget.library.readVoiceProfiles()).wait;
    return (people: people, profiles: profiles);
  }

  void _refresh() {
    final updated = _load();
    setState(() {
      _directory = updated;
    });
  }

  Future<void> _add() async {
    await showDialog<void>(
      context: context,
      builder: (_) => RecordingTextEditor(
        label: pairedSettingsLabel(context, 'localSpeakerAdd'),
        initial: '',
        maxLength: 100,
        multiline: false,
        onSave: (name) async {
          await widget.library.createLocalPerson(name);
        },
      ),
    );
    if (mounted) _refresh();
  }

  Future<void> _remove(String target, String name) async {
    final confirm = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(pairedSettingsLabel(context, 'voiceRemove')),
        content: Text(pairedSettingsLabel(context, 'voiceRemoveConfirm').replaceFirst('{name}', name)),
        actions: [
          TextButton(onPressed: () => Navigator.pop(context, false), child: Text(context.l10n.cancel)),
          TextButton(onPressed: () => Navigator.pop(context, true), child: Text(context.l10n.delete)),
        ],
      ),
    );
    if (!mounted || confirm != true) return;
    setState(() => _busy = true);
    try {
      await widget.library.removeVoiceProfile(target);
    } catch (error) {
      if (mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(voiceError(context, error))));
    } finally {
      if (mounted) {
        setState(() {
          _busy = false;
          _directory = _load();
        });
      }
    }
  }

  Future<void> _select(String target, String name) async {
    final id =
        widget.recordingId ??
        await Navigator.of(
          context,
        ).push<String>(MaterialPageRoute(builder: (_) => _VoiceRecordings(library: widget.library)));
    if (!mounted || id == null) return;
    final saved = await Navigator.of(context).push<bool>(
      MaterialPageRoute(
        builder: (_) => VoiceSamplesPage(
          library: widget.library,
          recordingId: id,
          target: target,
          name: name,
          initialTurn: widget.initialTurn,
          initialRevision: widget.initialRevision,
        ),
      ),
    );
    if (!mounted) return;
    if (saved == true && widget.recordingId != null) {
      Navigator.pop(context, true);
    } else {
      _refresh();
    }
  }

  Future<void> _review(String target, String name) async {
    await Navigator.of(context).push(MaterialPageRoute<void>(
      builder: (_) => _SavedVoiceSamples(
        library: widget.library, target: target, name: name,
        add: () => _select(target, name),
      ),
    ));
    if (mounted) _refresh();
  }

  @override
  Widget build(BuildContext context) {
    final choosing = widget.recordingId != null;
    return Scaffold(
      appBar: AppBar(
        title: Text(pairedSettingsLabel(context, choosing ? 'voiceChoosePerson' : 'voiceProfiles')),
        actions: [
          IconButton(
            onPressed: _busy ? null : _add,
            icon: const Icon(Icons.person_add_alt_1),
            tooltip: pairedSettingsLabel(context, 'localSpeakerAdd'),
          ),
        ],
      ),
      body: FutureBuilder<_Directory>(
        future: _directory,
        builder: (context, snapshot) {
          if (snapshot.hasError) return _VoiceRetry(error: snapshot.error, retry: _refresh);
          final data = snapshot.data;
          if (data == null) return const Center(child: CircularProgressIndicator());
          return ListView(
            children: [
              for (final entry in {
                if (!widget.contactsOnly) 'self': pairedSettingsLabel(context, 'voiceMyVoice'),
                for (final person in data.people) person.id: person.name,
              }.entries)
                ListTile(
                  leading: Icon(entry.key == 'self' ? Icons.record_voice_over : Icons.person_outline),
                  title: Text(entry.value),
                  subtitle: Text(
                    (data.profiles[entry.key] ?? 0) > 0
                        ? pairedSettingsLabel(
                            context,
                            'voiceSampleCount',
                          ).replaceFirst('{count}', '${data.profiles[entry.key]}')
                        : pairedSettingsLabel(context, 'voiceAddSamples'),
                  ),
                  onTap: _busy ? null : () => !choosing && (data.profiles[entry.key] ?? 0) > 0
                      ? _review(entry.key, entry.value) : _select(entry.key, entry.value),
                  trailing: !choosing && (data.profiles[entry.key] ?? 0) > 0
                      ? Row(mainAxisSize: MainAxisSize.min, children: [
                          IconButton(
                            icon: const Icon(Icons.queue_music),
                            tooltip: pairedSettingsLabel(context, 'voiceReview'),
                            onPressed: _busy ? null : () => _review(entry.key, entry.value),
                          ),
                          IconButton(
                            icon: const Icon(Icons.delete_outline),
                            tooltip: pairedSettingsLabel(context, 'voiceRemove'),
                            onPressed: _busy ? null : () => _remove(entry.key, entry.value),
                          ),
                        ])
                      : const Icon(Icons.chevron_right),
                ),
            ],
          );
        },
      ),
    );
  }
}

class _SavedVoiceSamples extends StatefulWidget {
  const _SavedVoiceSamples({required this.library, required this.target, required this.name, required this.add});
  final PairedLibrary library;
  final String target, name;
  final Future<void> Function() add;
  @override
  State<_SavedVoiceSamples> createState() => _SavedVoiceSamplesState();
}

class _SavedVoiceSamplesState extends State<_SavedVoiceSamples> {
  late Future<List<Map<String, Object?>>> samples = widget.library.readVoiceSamples(widget.target);
  AudioPlayer? player;
  RecordingPlayback? source;
  String? playing;
  bool busy = false;

  Future<void> _listen(String id, String recording, TranscriptSegment turn) async {
    if (busy) return;
    setState(() => busy = true);
    try {
      final p = player ??= AudioPlayer();
      final stop = playing == id;
      await p.stop();
      await source?.close();
      source = null;
      if (stop) {
        if (mounted) setState(() => playing = null);
        return;
      }
      final audio = await RecordingPlayback.open(widget.library, recording);
      if (!mounted) { await audio.close(); return; }
      source = audio;
      await p.setAudioSource(ClippingAudioSource(child: AudioSource.uri(audio.uri),
        start: Duration(microseconds: (turn.start * 1000000).round()),
        end: Duration(microseconds: (turn.end * 1000000).round())));
      if (!mounted) return;
      setState(() => playing = id);
      unawaited(p.play().then<void>((_) {
        if (mounted && playing == id) setState(() => playing = null);
      }, onError: (Object _) {
        if (mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(context.l10n.audioPlaybackUnavailable)));
      }));
    } catch (_) {
      if (mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(context.l10n.audioPlaybackUnavailable)));
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  Future<void> _delete(String id) async {
    final yes = await showDialog<bool>(context: context, builder: (context) => AlertDialog(
      title: Text(pairedSettingsLabel(context, 'voiceDeleteSample')),
      content: Text(pairedSettingsLabel(context, 'voiceDeleteSampleConfirm')),
      actions: [TextButton(onPressed: () => Navigator.pop(context, false), child: Text(context.l10n.cancel)),
        TextButton(onPressed: () => Navigator.pop(context, true), child: Text(context.l10n.delete))],
    ));
    if (!mounted || yes != true) return;
    setState(() => busy = true);
    try {
      await widget.library.removeVoiceSample(widget.target, id);
      if (mounted) setState(() => samples = widget.library.readVoiceSamples(widget.target));
    } catch (error) {
      if (mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(voiceError(context, error))));
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  @override
  void dispose() {
    unawaited(player?.dispose());
    unawaited(source?.close());
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(title: Text(widget.name), actions: [IconButton(
      icon: const Icon(Icons.add), tooltip: pairedSettingsLabel(context, 'voiceAddSamples'),
      onPressed: busy ? null : () async { await widget.add(); if (mounted) setState(() => samples = widget.library.readVoiceSamples(widget.target)); },
    )]),
    body: FutureBuilder<List<Map<String, Object?>>>(future: samples, builder: (context, snapshot) {
      if (snapshot.hasError) return _VoiceRetry(error: snapshot.error, retry: () => setState(() => samples = widget.library.readVoiceSamples(widget.target)));
      final rows = snapshot.data;
      if (rows == null) return const Center(child: CircularProgressIndicator());
      return ListView.builder(itemCount: rows.length, itemBuilder: (context, index) {
        final row = rows[index], sampleId = row['id'], recording = row['conversation_id'], ids = row['segment_ids'];
        return ExpansionTile(
          title: Text(pairedSettingsLabel(context, 'voiceSample').replaceFirst('{number}', '${index + 1}')),
          subtitle: recording is String && ids is List ? null : Text(pairedSettingsLabel(context, 'voiceLegacySample')),
          trailing: sampleId is String ? IconButton(icon: const Icon(Icons.delete_outline),
            tooltip: pairedSettingsLabel(context, 'voiceDeleteSample'), onPressed: busy ? null : () => _delete(sampleId)) : null,
          children: recording is String && ids is List ? [
            FutureBuilder<ServerConversation>(future: widget.library.detail(recording), builder: (context, detail) {
              if (!detail.hasData) {
                return Padding(padding: const EdgeInsets.all(16), child: detail.hasError
                  ? Text(pairedSettingsLabel(context, 'voiceSourceUnavailable')) : const CircularProgressIndicator());
              }
              final turns = detail.data!.transcriptSegments.where((line) => ids.contains(line.id) && isVoiceTurn(line)).toList();
              if (turns.length != ids.length) return Text(pairedSettingsLabel(context, 'voiceSourceUnavailable'));
              return Column(children: [for (final line in turns) ListTile(
                title: Text(line.text), subtitle: Text('${OmiDuration.offset(line.start)} – ${OmiDuration.offset(line.end)}'),
                trailing: IconButton(icon: Icon(playing == line.id ? Icons.stop : Icons.play_arrow),
                  tooltip: pairedSettingsLabel(context, 'voiceListen'), onPressed: busy ? null : () => _listen(line.id, recording, line)),
              )]);
            }),
          ] : [
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16),
              child: Text(pairedSettingsLabel(context, 'voiceLegacySampleHint')),
            ),
            TextButton(
              onPressed: busy ? null : () async {
                await widget.add();
                if (mounted) setState(() => samples = widget.library.readVoiceSamples(widget.target));
              },
              child: Text(pairedSettingsLabel(context, 'voiceAddSamples')),
            ),
          ],
        );
      });
    }),
  );
}

class _VoiceRetry extends StatelessWidget {
  const _VoiceRetry({required this.error, required this.retry});
  final Object? error;
  final VoidCallback retry;
  @override
  Widget build(BuildContext context) => Center(
    child: Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        Text(voiceError(context, error), textAlign: TextAlign.center),
        TextButton(onPressed: retry, child: Text(context.l10n.retry)),
      ],
    ),
  );
}

class _VoiceRecordings extends StatefulWidget {
  const _VoiceRecordings({required this.library});
  final PairedLibrary library;
  @override
  State<_VoiceRecordings> createState() => _VoiceRecordingsState();
}

class _VoiceRecordingsState extends State<_VoiceRecordings> {
  final _rows = <String, ServerConversation>{};
  int _offset = 0;
  bool _loading = false, _more = true;
  Object? _error;

  @override
  void initState() {
    super.initState();
    _next();
  }

  Future<void> _next() async {
    if (_loading) return;
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final page = await widget.library.list(_offset);
      if (!mounted) return;
      for (final row in page.rows) {
        if (row.status == ConversationStatus.completed &&
            !row.isLocked &&
            row.externalIntegration?.localTranscript != null) {
          _rows[row.id] = row;
        }
      }
      _offset += page.consumed;
      _more = page.more && page.consumed > 0;
    } catch (error) {
      _error = error;
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(title: Text(pairedSettingsLabel(context, 'voiceChooseRecording'))),
    body: ListView(
      children: [
        for (final row in _rows.values)
          ListTile(
            title: Text(row.structured.title.trim().isEmpty ? context.l10n.untitledConversation : row.structured.title),
            subtitle: Text(
              MaterialLocalizations.of(context).formatCompactDate((row.startedAt ?? row.createdAt).toLocal()),
            ),
            onTap: () => Navigator.pop(context, row.id),
          ),
        if (_loading)
          const LinearProgressIndicator()
        else if (_error != null)
          _VoiceRetry(error: _error, retry: _next)
        else if (_more)
          TextButton(onPressed: _next, child: Text(pairedSettingsLabel(context, 'voiceMoreRecordings')))
        else if (_rows.isEmpty)
          Padding(padding: const EdgeInsets.all(16), child: Text(pairedSettingsLabel(context, 'voiceNoRecordings'))),
      ],
    ),
  );
}

class VoiceSamplesPage extends StatefulWidget {
  const VoiceSamplesPage({
    super.key,
    required this.library,
    required this.recordingId,
    required this.target,
    required this.name,
    this.initialTurn,
    this.initialRevision,
  });
  final String? initialTurn, initialRevision;
  final PairedLibrary library;
  final String recordingId, target, name;
  @override
  State<VoiceSamplesPage> createState() => _VoiceSamplesState();
}

class _VoiceSamplesState extends State<VoiceSamplesPage> {
  late Future<ServerConversation> _recording = _load();
  Future<ServerConversation> _load() async {
    final row = await widget.library.detail(widget.recordingId);
    final initial = widget.initialTurn;
    if (initial != null && mounted) {
      if (voiceRevision(row) == widget.initialRevision &&
          row.transcriptSegments.where((line) => line.id == initial && isVoiceTurn(line)).length == 1) {
        _selected.add(initial);
      } else {
        _error = VoiceProfileFailure.stale;
      }
    }
    return row;
  }

  final _selected = <String>{};
  AudioPlayer? _player;
  RecordingPlayback? _source;
  bool _opening = false, _saving = false;
  String? _playing;
  Object? _error;

  void _reload() => setState(() {
    _recording = widget.library.detail(widget.recordingId);
    _selected.clear();
    _error = null;
  });

  Future<void> _listen(TranscriptSegment line) async {
    if (_opening || _saving) return;
    setState(() => _opening = true);
    try {
      final stop = _playing == line.id;
      final player = _player ??= AudioPlayer();
      await player.stop();
      if (!mounted) return;
      if (stop) {
        setState(() => _playing = null);
        return;
      }
      final source = _source ?? await RecordingPlayback.open(widget.library, widget.recordingId);
      if (!mounted) {
        await source.close();
        return;
      }
      _source = source;
      await player.setAudioSource(
        ClippingAudioSource(
          child: AudioSource.uri(source.uri),
          start: Duration(microseconds: (line.start * 1000000).round()),
          end: Duration(microseconds: (line.end * 1000000).round()),
        ),
      );
      if (!mounted) return;
      setState(() => _playing = line.id);
      unawaited(
        player.play().then<void>(
          (_) {
            if (mounted && _playing == line.id) setState(() => _playing = null);
          },
          onError: (Object _) {
            if (mounted) _playFailed();
          },
        ),
      );
    } catch (_) {
      if (mounted) _playFailed();
    } finally {
      if (mounted) setState(() => _opening = false);
    }
  }

  void _playFailed() {
    setState(() => _playing = null);
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(context.l10n.audioPlaybackUnavailable)));
  }

  @override
  void dispose() {
    unawaited(_player?.dispose());
    unawaited(_source?.close());
    super.dispose();
  }

  Future<void> _save(String revision) async {
    if (_saving) return;
    setState(() {
      _saving = true;
      _error = null;
    });
    try {
      await widget.library.addVoiceSample(widget.target, widget.recordingId, _selected.toList(), revision);
      if (mounted) Navigator.pop(context, true);
    } catch (error) {
      if (mounted) setState(() => _error = error);
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  @override
  Widget build(BuildContext context) => PopScope(
    canPop: !_saving,
    child: Scaffold(
      appBar: AppBar(title: Text(widget.name)),
      body: FutureBuilder<ServerConversation>(
        future: _recording,
        builder: (context, snapshot) {
          if (snapshot.hasError) return _VoiceRetry(error: snapshot.error, retry: _reload);
          final row = snapshot.data;
          if (row == null) return const Center(child: CircularProgressIndicator());
          final revision = voiceRevision(row);
          if (revision == null) return _VoiceRetry(error: VoiceProfileFailure.missingAudio, retry: _reload);
          final seen = <String>{};
          final repeated = {
            for (final line in row.transcriptSegments)
              if (!seen.add(line.id)) line.id,
          };
          final lines = row.transcriptSegments
              .where((line) => isVoiceTurn(line) && !repeated.contains(line.id))
              .toList();
          final seconds = lines
              .where((line) => _selected.contains(line.id))
              .fold<double>(0, (total, line) => total + line.end - line.start);
          final stale = _error == VoiceProfileFailure.stale || _error == VoiceProfileFailure.uncertain;
          return SafeArea(
            child: Column(
              children: [
                Padding(
                  padding: const EdgeInsets.all(16),
                  child: Text(pairedSettingsLabel(context, 'voiceInstructions')),
                ),
                Expanded(
                  child: ListView.builder(
                    itemCount: lines.length,
                    itemBuilder: (context, index) {
                      final line = lines[index], checked = _selected.contains(line.id);
                      return CheckboxListTile(
                        value: checked,
                        title: Text(line.text),
                        subtitle: Text('${OmiDuration.offset(line.start)} – ${OmiDuration.offset(line.end)}'),
                        onChanged:
                            _saving ||
                                stale ||
                                (!checked && (_selected.length >= 12 || seconds + line.end - line.start > 60))
                            ? null
                            : (value) => setState(() {
                                if (value == true) {
                                  _selected.add(line.id);
                                } else {
                                  _selected.remove(line.id);
                                }
                                _error = null;
                              }),
                        secondary: IconButton(
                          icon: Icon(_playing == line.id ? Icons.stop : Icons.play_arrow),
                          tooltip: pairedSettingsLabel(context, 'voiceListen'),
                          onPressed: _opening || _saving ? null : () => _listen(line),
                        ),
                      );
                    },
                  ),
                ),
                if (lines.isEmpty) Text(pairedSettingsLabel(context, 'voiceEmptyTurns')),
                if (_error != null) Text(voiceError(context, _error), textAlign: TextAlign.center),
                if (stale)
                  TextButton(onPressed: _reload, child: Text(context.l10n.refresh))
                else
                  FilledButton(
                    onPressed: _saving || seconds < 5 ? null : () => _save(revision),
                    child: Text(pairedSettingsLabel(context, 'voiceEnroll')),
                  ),
              ],
            ),
          );
        },
      ),
    ),
  );
}
