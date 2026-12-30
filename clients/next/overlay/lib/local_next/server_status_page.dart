import 'dart:async';

import 'package:flutter/material.dart';
import 'package:omi/services/local_runtime_status_model.dart';
import 'package:omi/utils/l10n_extensions.dart';

import 'accents.dart';
import 'next_panel.dart';
import 'paired_library.dart';
import 'processing.dart';
import 'processing_page.dart';
import 'settings_labels.dart';

class NextServerStatusPage extends StatelessWidget {
  const NextServerStatusPage({super.key, required this.library, required this.serverName});

  final PairedLibrary library;
  final String serverName;

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(title: Text(pairedSettingsLabel(context, 'serverStatus'))),
    body: SafeArea(
      top: false,
      child: ListView(
        padding: const EdgeInsets.all(16),
        children: [
          NextPanel(
            child: NextServerStatusPanel(library: library, title: serverName),
          ),
        ],
      ),
    ),
  );
}

class NextServerStatusPanel extends StatefulWidget {
  const NextServerStatusPanel({super.key, required this.library, this.title});

  final PairedLibrary library;
  final String? title;

  @override
  State<NextServerStatusPanel> createState() => _NextServerStatusPanelState();
}

class _NextServerStatusPanelState extends State<NextServerStatusPanel> with WidgetsBindingObserver {
  LocalRuntimeStatus? _status;
  NextProcessingSettings? _settings;
  DateTime? _firstReportAt;
  Object? _error;
  Timer? _timer;
  bool _visible = false, _foreground = false, _loading = false, _unsupported = false;
  int _generation = 0;

  bool get _canRead => mounted && _visible && _foreground;

  @override
  void initState() {
    super.initState();
    final binding = WidgetsBinding.instance;
    _foreground = binding.lifecycleState == null || binding.lifecycleState == AppLifecycleState.resumed;
    binding.addObserver(this);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final visible = ModalRoute.isCurrentOf(context) ?? true;
    if (visible == _visible) return;
    _visible = visible;
    _resetPoll();
  }

  @override
  void didUpdateWidget(NextServerStatusPanel oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.library == oldWidget.library) return;
    _status = null;
    _settings = null;
    _firstReportAt = null;
    _error = null;
    _unsupported = false;
    _resetPoll();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    final foreground = state == AppLifecycleState.resumed;
    if (foreground == _foreground) return;
    _foreground = foreground;
    _resetPoll();
  }

  void _resetPoll() {
    _generation++;
    _timer?.cancel();
    // A server without diagnostics can still change its processing registry while this route is covered.
    if (_canRead) unawaited(_refresh());
  }

  Future<void> _refresh() async {
    if (!_canRead || _loading) return;
    _timer?.cancel();
    final generation = _generation;
    setState(() => _loading = true);
    try {
      final modelRead = widget.library
          .readProcessing()
          .then<NextProcessingSettings?>(NextProcessingSettings.fromJson)
          .catchError((Object _) => null);
      final status = await widget.library.readRuntimeStatus();
      final models = await modelRead;
      if (_canRead && generation == _generation) {
        setState(() {
          if (models?.revision != _settings?.revision) _firstReportAt = null;
          _firstReportAt ??= status?.stagesCheckedAt;
          _status = status;
          _settings = models;
          _error = null;
          _unsupported = status == null;
        });
      }
    } catch (error) {
      if (_canRead && generation == _generation) {
        setState(() {
          _status = null;
          _settings = null;
          _error = error;
          _unsupported = false;
        });
      }
    } finally {
      _loading = false;
      if (_canRead) {
        if (generation != _generation) {
          unawaited(_refresh());
        } else {
          setState(() {});
          if (!_unsupported && _error != LibraryFailure.key) {
            _timer = Timer(const Duration(seconds: 5), _refresh);
          }
        }
      }
    }
  }

  @override
  void dispose() {
    _timer?.cancel();
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  // A fresh worker report can still describe the previous profile after Apply.
  LocalStageStatus? _observation(NextProcessingStage stage) {
    final status = _status;
    final active = _settings?.active(stage);
    if (status == null || status.stagesStale) return null;
    if (_settings == null) {
      // A delayed idle report cannot identify which Live endpoint is now serving new sessions.
      return stage == NextProcessingStage.live ? null : status.stages[stage.name];
    }
    if (active == null) return null;
    final inherited = active.inheritedFrom == NextProcessingStage.summary;
    final entry = status.stages[stage.name] ?? (inherited ? status.stages['summary'] : null);
    if (entry == null || entry.state == LocalStageState.disabled) return null;
    if (entry.configurationRevision != null && entry.configurationRevision != active.configurationRevision) return null;
    if (entry.kind != null && entry.kind != active.kind) return null;
    // An automatic summary reports the loaded model in place of the card name.
    final auto = (stage == NextProcessingStage.summary || inherited) && active.model == null;
    // A loaded model name alone cannot identify the profile on pre-revision servers.
    if (entry.configurationRevision == null) {
      if (auto) return null;
      // A delayed probe of a previous Live URL can have a later timestamp and the same name.
      if (active.configurationRevision != null) {
        if (stage == NextProcessingStage.live) return null;
        final first = _firstReportAt;
        if (first == null || status.stagesCheckedAt?.isAfter(first) != true) return null;
      }
    }
    if (entry.name != null &&
        entry.name != active.name &&
        !(auto || (stage.usesTextModel && entry.name == active.model))) {
      return null;
    }
    return entry;
  }

  void _openService(NextProcessingStage stage) {
    final library = widget.library;
    final gate = library.ownerChange;
    final client = library.processingClient(permitsActivation: () => gate.permitsCapture && !gate.captureBusy);
    Navigator.of(context).push<void>(
      MaterialPageRoute(
        builder: (_) => LocalNextProcessingPage(
          client: client,
          capture: gate,
          serverLabel: widget.title ?? pairedSettingsLabel(context, 'serverStatus'),
          isRecording: () => library.ownerChange.captureBusy,
          initialStage: stage,
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    final status = _status;
    final theme = Theme.of(context);
    final checkedAt = status?.stagesCheckedAt;
    final connection = switch (_error) {
      LibraryFailure.key => l.invalidKey,
      _ when _unsupported => pairedSettingsLabel(context, 'serverStatusUnsupported'),
      _ when _error != null => pairedSettingsLabel(context, 'serverStatusUnavailable'),
      _ when status != null => l.connected,
      _ => l.loading,
    };
    Widget row(String key, String title, NextProcessingStage? stage, String? model, int state, String description) {
      final (icon, color) = switch (state) {
        1 => (Icons.check_circle, NextAccent.green.of(context)),
        2 => (Icons.error, NextAccent.red.of(context)),
        3 => (Icons.schedule, NextAccent.amber.of(context)),
        4 => (Icons.info_outline, NextAccent.amber.of(context)),
        _ => (Icons.help_outline, Theme.of(context).disabledColor),
      };
      final active = stage == null ? null : _settings?.active(stage);
      final name = key == 'live-diarization' ? null : active?.name;
      return ListTile(
        key: ValueKey('next-server-service-$key'),
        minVerticalPadding: 8,
        title: Text(title, style: theme.textTheme.titleSmall),
        subtitle: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            if (name != null && name != model) Text(name, style: theme.textTheme.bodyMedium),
            if (model != null) Text(model, style: theme.textTheme.bodySmall, key: ValueKey('next-server-stage-$key')),
            Row(
              children: [
                Icon(icon, key: ValueKey('next-server-status-$key'), color: color, size: 16),
                const SizedBox(width: 5),
                Expanded(
                  child: Text(description, style: theme.textTheme.bodySmall?.copyWith(color: color)),
                ),
              ],
            ),
          ],
        ),
        trailing: stage == null ? null : const Icon(Icons.chevron_right),
        onTap: stage == null ? null : () => _openService(stage),
      );
    }

    int providerState(LocalStageStatus? provider) => switch (provider?.state) {
      LocalStageState.ready => 1,
      LocalStageState.unavailable || LocalStageState.misconfigured => 2,
      LocalStageState.available => 4,
      _ => 0,
    };

    final live = status?.liveTranscriptState;
    final liveProfile = _settings?.active(NextProcessingStage.live);
    final liveReport = _observation(NextProcessingStage.live);
    final liveState = switch (live) {
      LocalLiveTranscriptState.streaming => 1,
      // Before the first save the local worker has no registry monitor.
      LocalLiveTranscriptState.ready
          when _settings?.revision == 0 && liveProfile?.kind == 'parakeet-local' && status!.stages.isEmpty =>
        1,
      // An idle relay answers ready even if its recognizer is offline.
      LocalLiveTranscriptState.ready when liveProfile != null || _settings == null => providerState(liveReport),
      LocalLiveTranscriptState.ready => _settings!.supports(NextProcessingStage.live) ? 0 : 1,
      LocalLiveTranscriptState.unavailable || LocalLiveTranscriptState.failed => 2,
      LocalLiveTranscriptState.busy => 3,
      _ => 0,
    };
    final diarization = status?.diarizationState;
    final diarizationState = switch (diarization) {
      LocalDiarizationState.ready || LocalDiarizationState.labeled => 1,
      LocalDiarizationState.unavailable || LocalDiarizationState.degraded || LocalDiarizationState.failed => 2,
      LocalDiarizationState.busy || LocalDiarizationState.pending => 3,
      _ => 0,
    };
    String stateLabel(int state) => switch (state) {
      1 => pairedSettingsLabel(context, 'processingReady'),
      2 => pairedSettingsLabel(context, 'providerUnavailable'),
      3 => l.processing,
      4 => pairedSettingsLabel(context, 'processingResponded'),
      _ => l.unknown,
    };
    return Column(
      children: [
        ListTile(
          dense: true,
          visualDensity: VisualDensity.compact,
          title: Text(widget.title ?? pairedSettingsLabel(context, 'serverStatus')),
          subtitle: Text(connection, key: const ValueKey('next-server-connection')),
          trailing: IconButton(
            onPressed: _loading ? null : _refresh,
            icon: const Icon(Icons.refresh),
            tooltip: l.refresh,
          ),
        ),
        if (status != null && _settings == null) Text(pairedSettingsLabel(context, 'processingNoRegistry')),
        if (status != null)
          row(
            'audio',
            pairedSettingsLabel(context, 'serverStatusAudio'),
            null,
            null,
            switch (status.captureState) {
              LocalCaptureState.received => 1,
              LocalCaptureState.decodeError => 2,
              LocalCaptureState.waitingAudio => 3,
              LocalCaptureState.idle => 0,
            },
            switch (status.captureState) {
              LocalCaptureState.received => l.secondsCount(status.audioSeconds.floor()),
              LocalCaptureState.decodeError => l.error,
              LocalCaptureState.waitingAudio => l.waitingForData,
              LocalCaptureState.idle => pairedSettingsLabel(context, 'serverNoAudioStream'),
            },
          ),
        row(
          'live',
          l.liveTranscript,
          NextProcessingStage.live,
          liveProfile?.model ?? (_settings == null ? liveReport?.name : null),
          liveState,
          switch (live) {
            LocalLiveTranscriptState.disabled => l.off,
            LocalLiveTranscriptState.streaming => pairedSettingsLabel(context, 'processingStreaming'),
            LocalLiveTranscriptState.busy => pairedSettingsLabel(context, 'processingLiveBusy'),
            LocalLiveTranscriptState.ready when liveReport?.state == LocalStageState.misconfigured =>
              pairedSettingsLabel(context, 'providerMisconfigured'),
            _ => stateLabel(liveState),
          },
        ),
        row(
          'live-diarization',
          pairedSettingsLabel(context, 'serverLiveDiarization'),
          NextProcessingStage.live,
          status == null ? null : liveLabeledSegments(context, status.labeledSegments),
          diarizationState,
          diarization == LocalDiarizationState.disabled ? l.off : stateLabel(diarizationState),
        ),
        const Divider(),
        if (status?.stagesStale == true || checkedAt != null)
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 4),
            child: Text(
              status?.stagesStale == true
                  ? pairedSettingsLabel(context, 'serverStageStale')
                  : "${pairedSettingsLabel(context, 'processingChecked')} · ${TimeOfDay.fromDateTime(checkedAt!).format(context)}",
              style: theme.textTheme.bodySmall,
            ),
          ),
        for (final stage in NextProcessingStage.values.where((stage) => stage != NextProcessingStage.live))
          Builder(
            builder: (context) {
              final active = _settings?.active(stage);
              final shared = active?.inheritedFrom == NextProcessingStage.summary;
              final provider = _observation(stage);
              final off =
                  (_settings?.supports(stage) == true && active == null) || provider?.state == LocalStageState.disabled;
              final state = providerState(provider);
              final description = off
                  ? l.off
                  : provider?.state == LocalStageState.misconfigured
                  ? pairedSettingsLabel(context, 'providerMisconfigured')
                  : stateLabel(state);
              final observed = stage == NextProcessingStage.summary || shared
                  ? _observation(NextProcessingStage.summary)
                  : null;
              final model =
                  active?.model ??
                  (_settings == null ? provider?.name : null) ??
                  (observed?.state == LocalStageState.ready &&
                          observed?.name != _settings?.active(NextProcessingStage.summary)?.name
                      ? observed?.name
                      : null);
              return row(
                stage.name,
                processingStageLabel(context, stage),
                stage,
                model,
                state,
                shared ? "${pairedSettingsLabel(context, 'serverTranslationUsesSummary')} · $description" : description,
              );
            },
          ),
      ],
    );
  }
}
