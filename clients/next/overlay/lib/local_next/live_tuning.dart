import 'package:flutter/material.dart';
import 'package:omi/utils/l10n_extensions.dart';

import 'live_preview.dart';
import 'paired_library.dart';
import 'processing.dart';
import 'settings_labels.dart';

class NextLiveTuningSheet extends StatefulWidget {
  const NextLiveTuningSheet({super.key, required this.library, this.preview});
  final PairedLibrary library;
  final NextLivePreview? preview;

  @override
  State<NextLiveTuningSheet> createState() => _NextLiveTuningSheetState();
}

class _NextLiveTuningSheetState extends State<NextLiveTuningSheet> {
  NextLiveTuning? _confirmed;
  int _speakers = 2;
  double _buffer = 1;
  bool _includeDrafts = true;
  NextProcessingFailure? _failure;
  bool _busy = false, _saved = false;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() => _run(widget.library.readLiveTuning);

  Future<void> _run(Future<NextLiveTuning?> Function() request, {bool saving = false}) async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _failure = null;
      _saved = false;
    });
    try {
      final state = await request();
      if (!mounted) return;
      setState(() {
        _confirmed = state;
        if (state != null) {
          _speakers = state.speakers;
          _buffer = state.bufferSeconds;
          _includeDrafts = state.includeDrafts;
        }
        _saved = saving;
      });
    } on NextProcessingFailure catch (error) {
      if (!mounted) return;
      setState(() {
        _confirmed = null;
        _failure = error;
      });
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  String _savedLabel(NextLiveTuning settings) {
    if (!settings.supportsLiveUpdates) return 'liveSpeakerSaved';
    final stream = widget.preview?.speakerStatus;
    if (stream?.revision == settings.revision) {
      return stream?.state == 'applied' ? 'liveTuningApplied' : 'liveTuningUnconfirmed';
    }
    if (stream?.state == 'unsupported') return 'liveTuningUnconfirmed';
    if (settings.activeStreams > 0 && widget.preview != null) return 'liveTuningWaiting';
    return 'liveTuningSaved';
  }

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    final confirmed = _confirmed;
    final canEditLive = confirmed?.supportsLiveUpdates == true && !_busy;
    final changed =
        confirmed != null &&
        (_speakers != confirmed.speakers ||
            _buffer != confirmed.bufferSeconds ||
            _includeDrafts != confirmed.includeDrafts);
    return SafeArea(
      child: SingleChildScrollView(
        padding: const EdgeInsets.all(20),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(pairedSettingsLabel(context, 'liveTuningTitle'), style: Theme.of(context).textTheme.titleLarge),
            if (confirmed != null) ...[
              if (!confirmed.supportsLiveUpdates) Text(pairedSettingsLabel(context, 'liveTuningLegacy')),
              ListTile(
                contentPadding: EdgeInsets.zero,
                title: Text(pairedSettingsLabel(context, 'liveSpeakerLimit')),
                trailing: DropdownButton<int>(
                  key: const ValueKey('next-live-speakers'),
                  value: _speakers,
                  items: [
                    for (var value = 1; value <= 4; value++) DropdownMenuItem(value: value, child: Text('$value')),
                  ],
                  onChanged: _busy
                      ? null
                      : (value) {
                          if (value == null) return;
                          setState(() {
                            _speakers = value;
                            _saved = false;
                          });
                        },
                ),
              ),
              Text(
                pairedSettingsLabel(context, 'liveTuningBuffer').replaceFirst('{seconds}', _buffer.toStringAsFixed(1)),
              ),
              Slider(
                key: const ValueKey('next-live-buffer'),
                value: _buffer,
                min: 0,
                max: 10,
                divisions: 100,
                label: _buffer.toStringAsFixed(1),
                onChanged: canEditLive
                    ? (value) => setState(() {
                        _buffer = (value * 10).round() / 10;
                        _saved = false;
                      })
                    : null,
              ),
              SwitchListTile(
                key: const ValueKey('next-live-drafts-visible'),
                contentPadding: EdgeInsets.zero,
                title: Text(pairedSettingsLabel(context, 'liveTuningDrafts')),
                value: _includeDrafts,
                onChanged: canEditLive
                    ? (value) => setState(() {
                        _includeDrafts = value;
                        _saved = false;
                      })
                    : null,
              ),
              if (_saved)
                if (widget.preview case final preview?)
                  ListenableBuilder(
                    listenable: preview,
                    builder: (context, _) => Text(pairedSettingsLabel(context, _savedLabel(confirmed))),
                  )
                else
                  Text(pairedSettingsLabel(context, _savedLabel(confirmed))),
            ],
            if (_busy) const LinearProgressIndicator(),
            if (_failure case final failure?)
              Text(processingFailureLabel(context, failure))
            else if (!_busy && confirmed == null)
              Text(pairedSettingsLabel(context, 'liveSpeakerUnsupported')),
            Wrap(
              spacing: 8,
              children: [
                FilledButton(
                  onPressed: _busy || confirmed == null || !changed
                      ? null
                      : () => _run(
                          () => widget.library.saveLiveTuning(
                            confirmed,
                            speakers: _speakers,
                            bufferSeconds: _buffer,
                            includeDrafts: _includeDrafts,
                          ),
                          saving: true,
                        ),
                  child: Text(l.saveChanges),
                ),
                TextButton(onPressed: _busy ? null : _load, child: Text(l.refresh)),
              ],
            ),
          ],
        ),
      ),
    );
  }
}
