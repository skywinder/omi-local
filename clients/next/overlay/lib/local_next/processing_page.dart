import 'dart:async';

import 'package:flutter/material.dart';
import 'package:omi/utils/l10n_extensions.dart';

import 'accents.dart';
import 'next_panel.dart';
import 'processing.dart';
import 'processing_editor.dart';
import 'settings_labels.dart';
import 'summary_templates_page.dart';

class LocalNextProcessingPage extends StatefulWidget {
  const LocalNextProcessingPage({
    super.key,
    required this.client,
    required this.serverLabel,
    required this.isRecording,
    this.capture,
    this.initialStage,
  });

  final NextProcessingClient client;
  final String serverLabel;
  final bool Function() isRecording;
  final Listenable? capture;
  final NextProcessingStage? initialStage;

  @override
  State<LocalNextProcessingPage> createState() => _ProcessingPageState();
}

typedef _Check = ({NextProcessingProbe? result, NextProcessingFailure? error, DateTime time});

class _ProcessingPageState extends State<LocalNextProcessingPage> {
  NextProcessingSettings? _settings;
  final _selected = <NextProcessingStage, String>{};
  NextProcessingFailure? _failure;
  bool _busy = false;
  bool _switchRejected = false;
  NextProcessingProfile? _checking;
  final _checks = <NextProcessingProfile, _Check>{};
  final _expiry = <NextProcessingProfile, Timer>{};

  void _clearChecks() {
    for (final timer in _expiry.values) {
      timer.cancel();
    }
    _expiry.clear();
    _checks.clear();
    _checking = null;
  }

  @override
  void initState() {
    super.initState();
    widget.capture?.addListener(_captureChanged);
    _refresh();
  }

  @override
  void didUpdateWidget(LocalNextProcessingPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.capture != widget.capture) {
      oldWidget.capture?.removeListener(_captureChanged);
      widget.capture?.addListener(_captureChanged);
    }
    if (oldWidget.client != widget.client) {
      _busy = false;
      _settings = null;
      _selected.clear();
      _refresh();
    }
  }

  @override
  void dispose() {
    widget.capture?.removeListener(_captureChanged);
    _clearChecks();
    super.dispose();
  }

  void _captureChanged() => setState(() {});

  Future<void> _refresh() => _request(widget.client.fetch);

  Future<void> _request(Future<NextProcessingSettings> Function() operation, {bool switching = false}) async {
    if (_busy) return;
    final client = widget.client;
    setState(() {
      _busy = true;
      _failure = null;
      _switchRejected = false;
      _clearChecks();
    });
    try {
      final settings = await operation();
      if (!mounted || widget.client != client) return;
      setState(() {
        _settings = settings;
        _selected.clear();
        for (final stage in NextProcessingStage.values) {
          final active = settings.active(stage);
          if (active != null && active.inheritedFrom == null) _selected[stage] = active.id;
        }
      });
    } catch (error) {
      if (!mounted || widget.client != client) return;
      setState(() {
        _failure = error is NextProcessingFailure ? error : NextProcessingFailure.unavailable;
        _switchRejected = switching && _failure == NextProcessingFailure.conflict;
        // A lost write response can follow publication. Read before offering another write.
        _settings = null;
        _selected.clear();
      });
    } finally {
      if (mounted && widget.client == client) setState(() => _busy = false);
    }
  }

  Future<void> _activate(NextProcessingStage stage) async {
    final settings = _settings;
    final id = _selected[stage];
    if (_busy || settings == null || widget.isRecording() || !settings.canActivate(stage, id)) return;
    await _request(() => widget.client.activate(settings, stage, id), switching: true);
  }

  Future<void> _edit(NextProcessingSettings state, NextProcessingStage stage, [NextProcessingProfile? profile]) async {
    final client = widget.client;
    if (_busy || state != _settings || !state.allowsProfileControl(stage) || (profile != null && !profile.canEdit)) {
      return;
    }
    await Navigator.of(context).push<void>(
      MaterialPageRoute(
        builder: (_) => NextProcessingEditor(
          client: client,
          settings: state,
          stage: stage,
          profile: profile,
          serverLabel: widget.serverLabel,
          isCurrentClient: () => mounted && widget.client == client,
        ),
      ),
    );
    // The server can accept a save even if the editor closes before the response arrives.
    if (mounted && widget.client == client && ModalRoute.of(context)?.isCurrent == true) await _refresh();
  }

  Future<void> _delete(NextProcessingSettings state, NextProcessingProfile profile) async {
    final client = widget.client;
    if (_busy || !state.canDelete(profile)) return;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) {
        final l = context.l10n;
        return AlertDialog(
          title: Text(l.delete),
          content: Text(l.deleteItemConfirmation(profile.name)),
          actions: [
            TextButton(onPressed: () => Navigator.pop(context, false), child: Text(l.cancel)),
            TextButton(onPressed: () => Navigator.pop(context, true), child: Text(l.delete)),
          ],
        );
      },
    );
    if (!mounted || widget.client != client || confirmed != true || state != _settings) return;
    await _request(() => client.delete(state, profile));
  }

  Future<void> _probe(NextProcessingSettings state, NextProcessingProfile profile) async {
    if (_busy || state != _settings || !profile.canProbe) return;
    setState(() {
      _busy = true;
      _checking = profile;
      _expiry.remove(profile)?.cancel();
      _checks.remove(profile);
    });
    NextProcessingProbe? result;
    NextProcessingFailure? failure;
    try {
      result = await widget.client.probeSaved(state, profile);
    } on NextProcessingFailure catch (error) {
      failure = error;
    }
    if (!mounted || _checking != profile) return;
    setState(() {
      _busy = false;
      _checking = null;
      if (failure == NextProcessingFailure.conflict || failure == NextProcessingFailure.unauthorized) {
        _clearChecks();
        _settings = null;
        _selected.clear();
        _failure = failure;
        return;
      }
      _checks[profile] = (result: result, error: failure, time: DateTime.now());
      _expiry[profile] = Timer(const Duration(minutes: 3), () {
        setState(() {
          _checks.remove(profile);
          _expiry.remove(profile);
        });
      });
    });
  }

  Widget _result(_Check check) {
    final result = check.result;
    final label = result != null
        ? processingProbeLabel(context, result.state)
        : check.error == NextProcessingFailure.unavailable
        ? pairedSettingsLabel(context, 'processingCheckFailed')
        : processingFailureLabel(context, check.error!);
    final accent = switch (result?.state) {
      NextProbeState.ready => NextAccent.green,
      NextProbeState.available => NextAccent.amber,
      _ => NextAccent.red,
    };
    final time = TimeOfDay.fromDateTime(check.time).format(context);
    final parts = [
      label,
      if (result?.latencyMs case final ms?)
        pairedSettingsLabel(context, 'processingLatency').replaceFirst('{ms}', '$ms'),
      time,
    ];
    return Semantics(
      liveRegion: true,
      child: Text(parts.join(' · '), style: Theme.of(context).textTheme.bodySmall?.copyWith(color: accent.of(context))),
    );
  }

  WidgetStateProperty<Color?> get _radioColor => WidgetStateProperty.resolveWith(
    (states) => states.contains(WidgetState.selected) ? NextAccent.teal.of(context) : null,
  );

  Widget _choice(NextProcessingSettings state, NextProcessingProfile profile) {
    final theme = Theme.of(context);
    final canCheck = profile.canProbe;
    final chosen = _selected[profile.stage] == profile.id;
    final title = RadioListTile<String>(
      fillColor: _radioColor,
      contentPadding: EdgeInsets.zero,
      value: profile.id,
      enabled: !_busy,
      title: Text(profile.name, style: chosen ? theme.textTheme.titleSmall : theme.textTheme.bodyMedium),
      subtitle: profile.model == null || profile.model == profile.name
          ? null
          : Text(profile.model!, style: theme.textTheme.bodySmall),
    );
    final action = TextButton(
      key: ValueKey('next-probe-${profile.id}'),
      style: TextButton.styleFrom(foregroundColor: NextAccent.teal.of(context)),
      onPressed: _busy ? null : () => _probe(state, profile),
      child: Text(pairedSettingsLabel(context, _checking == profile ? 'nextCheckingServer' : 'processingCheck')),
    );
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        if (canCheck)
          LayoutBuilder(
            builder: (context, constraints) {
              if (constraints.maxWidth < MediaQuery.textScalerOf(context).scale(14) * 18) {
                return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [title, action]);
              }
              return Row(
                children: [
                  Expanded(child: title),
                  action,
                ],
              );
            },
          )
        else ...[
          title,
          Padding(
            padding: const EdgeInsetsDirectional.only(start: 56, bottom: 6),
            child: Text(pairedSettingsLabel(context, 'processingCheckWeb'), style: theme.textTheme.bodySmall),
          ),
        ],
        if (_checks[profile] case final check?)
          Padding(padding: const EdgeInsetsDirectional.only(start: 56, bottom: 8), child: _result(check)),
      ],
    );
  }

  Widget _stage(BuildContext context, NextProcessingSettings state, NextProcessingStage stage) {
    final l = context.l10n;
    final effective = state.active(stage);
    final explicitId = effective?.inheritedFrom == null ? effective?.id : null;
    final options = state.choices(stage);
    final selected = options.where((p) => p.id == _selected[stage]).firstOrNull;
    final pending =
        effective != null &&
        selected != null &&
        explicitId == selected.id &&
        effective.configurationRevision != null &&
        selected.configurationRevision != null &&
        effective.configurationRevision != selected.configurationRevision;
    final changed = explicitId != _selected[stage] || pending;
    final blocked = widget.isRecording() || !(widget.client.permitsActivation?.call() ?? true);
    final enabled = !_busy && !blocked && state.canActivate(stage, _selected[stage]);
    final clearLabel = stage == NextProcessingStage.translation
        ? pairedSettingsLabel(context, 'processingUseSummaryModel')
        : l.off;
    final pendingLabel = switch (stage) {
      _ when pending => 'processingPending',
      _ when selected != null => 'processingSelected',
      NextProcessingStage.live => 'processingNoLive',
      NextProcessingStage.diarization => 'processingNoSpeakers',
      NextProcessingStage.summary => 'processingNoSummary',
      _ => 'processingSelected',
    };
    final theme = Theme.of(context);
    return Padding(
      padding: const EdgeInsets.only(bottom: 12),
      child: NextPanel(
        padding: const EdgeInsets.all(14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(processingStageLabel(context, stage), style: theme.textTheme.titleMedium),
            const SizedBox(height: 4),
            Text(
              '${l.active} · ${effective?.name ?? l.off}',
              key: ValueKey('next-${stage.name}-active'),
              style: theme.textTheme.bodyMedium?.copyWith(color: NextAccent.teal.of(context)),
            ),
            if (effective?.model != null && (pending || effective!.inheritedFrom != null))
              Text(effective.model!, style: theme.textTheme.bodySmall),
            if (effective?.inheritedFrom == NextProcessingStage.summary) Text('${l.defaultLabel} · ${l.summary}'),
            if (state.allowsProfileControl(stage)) ...[
              const Divider(height: 16),
              RadioGroup<String>(
                groupValue: _selected[stage] ?? '',
                onChanged: (value) {
                  if (_busy || value == null) return;
                  setState(() {
                    if (value.isEmpty) {
                      _selected.remove(stage);
                    } else {
                      _selected[stage] = value;
                    }
                  });
                },
                child: Column(
                  children: [
                    for (final option in options) _choice(state, option),
                    if (stage.canClearSelection)
                      RadioListTile<String>(
                        fillColor: _radioColor,
                        contentPadding: EdgeInsets.zero,
                        value: '',
                        enabled: !_busy,
                        title: Text(clearLabel, style: theme.textTheme.bodyMedium),
                      ),
                  ],
                ),
              ),
              if (changed)
                for (final message in [pendingLabel, if (blocked) 'processingBlocked'])
                  Padding(
                    padding: const EdgeInsets.symmetric(vertical: 6),
                    child: Text(
                      pairedSettingsLabel(context, message),
                      style: theme.textTheme.bodySmall?.copyWith(color: NextAccent.amber.of(context)),
                    ),
                  ),
              Wrap(
                spacing: 8,
                children: [
                  if (changed)
                    FilledButton(
                      key: ValueKey('next-${stage.name}-confirm'),
                      onPressed: enabled ? () => _activate(stage) : null,
                      child: Text(pairedSettingsLabel(context, 'processingApply')),
                    ),
                  TextButton.icon(
                    key: ValueKey('next-${stage.name}-add'),
                    onPressed: _busy ? null : () => _edit(state, stage),
                    icon: const Icon(Icons.add),
                    label: Text(l.add),
                  ),
                  if (selected != null && selected.canEdit)
                    TextButton(
                      key: ValueKey('next-${stage.name}-edit'),
                      onPressed: _busy ? null : () => _edit(state, stage, selected),
                      child: Text(l.edit),
                    ),
                  if (selected != null && state.canDelete(selected))
                    TextButton(
                      key: ValueKey('next-${stage.name}-delete'),
                      style: TextButton.styleFrom(foregroundColor: NextAccent.red.of(context)),
                      onPressed: _busy ? null : () => _delete(state, selected),
                      child: Text(l.delete),
                    ),
                ],
              ),
            ] else
              Text(pairedSettingsLabel(context, 'processingServerManaged')),
          ],
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    final state = _settings;
    return Scaffold(
      appBar: AppBar(
        title: Text('${l.processing} · ${widget.serverLabel}', overflow: TextOverflow.ellipsis),
        actions: [IconButton(tooltip: l.refresh, onPressed: _busy ? null : _refresh, icon: const Icon(Icons.refresh))],
      ),
      body: SafeArea(
        top: false,
        child: ListView(
          padding: const EdgeInsets.all(16),
          children: [
            if (_busy && _checking == null) const LinearProgressIndicator(),
            if (_failure case final failure?) ...[
              Text(
                _switchRejected
                    ? pairedSettingsLabel(context, 'processingSwitchError')
                    : processingFailureLabel(context, failure),
                style: TextStyle(color: NextAccent.red.of(context)),
              ),
              Align(
                alignment: AlignmentDirectional.centerStart,
                child: TextButton(onPressed: _busy ? null : _refresh, child: Text(l.refresh)),
              ),
            ],
            if (state != null) ...[
              Text(pairedSettingsLabel(context, 'processingCheckHint')),
              const SizedBox(height: 4),
              Text(
                pairedSettingsLabel(context, 'localProcessingApplyHelp'),
                style: Theme.of(context).textTheme.bodySmall,
              ),
              const SizedBox(height: 8),
              if (widget.initialStage == null || widget.initialStage == NextProcessingStage.summary)
                if (widget.client.summaryTemplatesRequest case final request?)
                  ListTile(
                    title: Text(l.summaryTemplate),
                    trailing: const Icon(Icons.chevron_right),
                    onTap: _busy
                        ? null
                        : () async {
                            await Navigator.of(
                              context,
                            ).push<void>(MaterialPageRoute(builder: (_) => SummaryTemplatesPage(request: request)));
                            if (mounted) await _refresh();
                          },
                  ),
              for (final stage in NextProcessingStage.values)
                if ((widget.initialStage == null || widget.initialStage == stage) && state.supports(stage))
                  _stage(context, state, stage),
              if (widget.initialStage != null && !state.supports(widget.initialStage!))
                Text(pairedSettingsLabel(context, 'processingServerManaged')),
            ],
          ],
        ),
      ),
    );
  }
}
