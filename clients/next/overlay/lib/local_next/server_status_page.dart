import 'dart:async';

import 'package:flutter/material.dart';
import 'package:omi/services/local_runtime_status_model.dart';
import 'package:omi/utils/l10n_extensions.dart';

import 'accents.dart';
import 'paired_library.dart';
import 'processing.dart';
import 'processing_page.dart';
import 'settings_labels.dart';

typedef _ServiceModels = ({Map<String, String> names, String? summaryProfile, bool translationInheritsSummary});

class NextServerStatusPage extends StatelessWidget {
  const NextServerStatusPage({super.key, required this.library, required this.serverName});

  final PairedLibrary library;
  final String serverName;

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(title: Text(pairedSettingsLabel(context, 'serverStatus'))),
    body: ListView(
      padding: const EdgeInsets.all(16),
      children: [NextServerStatusPanel(library: library, title: serverName)],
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
  static const _noModels = (names: <String, String>{}, summaryProfile: null, translationInheritsSummary: false);
  _ServiceModels _models = _noModels;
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
    _models = _noModels;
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
    if (_canRead && !_unsupported) unawaited(_refresh());
  }

  Future<void> _refresh() async {
    if (!_canRead || _loading) return;
    _timer?.cancel();
    final generation = _generation;
    setState(() => _loading = true);
    try {
      final modelRead = widget.library.readProcessing().then(_modelNames).catchError((Object _) => _noModels);
      final status = await widget.library.readRuntimeStatus();
      final models = await modelRead;
      if (_canRead && generation == _generation) {
        setState(() {
          _status = status;
          _models = models;
          _error = null;
          _unsupported = status == null;
        });
      }
    } catch (error) {
      if (_canRead && generation == _generation) {
        setState(() {
          _status = null;
          _models = _noModels;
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

  _ServiceModels _modelNames(Map<String, dynamic> data) {
    final effective = data['effective'];
    if (effective is! Map) return _noModels;
    final result = <String, String>{};
    for (final stage in ['live', 'stt', 'diarization', 'summary', 'translation']) {
      final profile = effective[stage];
      if (profile is! Map) continue;
      if (profile['settings'] is! Map) continue;
      final settings = profile['settings'] as Map;
      final value = settings[stage == 'diarization' ? 'speaker_model' : 'model'];
      if (value is String && value.trim().isNotEmpty && value.length <= 100 && !value.runes.any((r) => r < 32)) {
        result[stage] = value.trim();
      }
    }
    final summary = effective['summary'];
    final translation = effective['translation'];
    final summaryName = summary is Map ? summary['name'] : null;
    return (
      names: result,
      summaryProfile: summaryName is String ? summaryName.trim() : null,
      translationInheritsSummary: summary is Map && translation is Map && translation['inherited_from'] == 'summary',
    );
  }

  void _openService(NextProcessingStage stage) {
    final library = widget.library;
    Navigator.of(context).push<void>(
      MaterialPageRoute(
        builder: (_) => LocalNextProcessingPage(
          client: library.processingClient(
            permitsActivation: () => library.ownerChange.permitsCapture && !library.ownerChange.captureBusy,
          ),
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
        _ => (Icons.help_outline, Theme.of(context).disabledColor),
      };
      return ListTile(
        key: ValueKey('next-server-service-$key'),
        dense: true,
        visualDensity: VisualDensity.compact,
        minVerticalPadding: 2,
        title: Text(title, maxLines: 1, overflow: TextOverflow.ellipsis),
        subtitle: model == null
            ? null
            : Text(model, maxLines: 1, overflow: TextOverflow.ellipsis, key: ValueKey('next-server-stage-$key')),
        trailing: Tooltip(
          message: description,
          child: Icon(
            icon,
            key: ValueKey('next-server-status-$key'),
            color: color,
            size: 18,
            semanticLabel: description,
          ),
        ),
        onTap: stage == null ? null : () => _openService(stage),
      );
    }

    final live = status?.liveTranscriptState;
    final liveState = switch (live) {
      LocalLiveTranscriptState.ready || LocalLiveTranscriptState.streaming => 1,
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
      1 => l.modelReady,
      2 => pairedSettingsLabel(context, 'providerUnavailable'),
      3 => l.processing,
      _ => l.unknown,
    };
    final summary = status?.stages['summary'];
    final observedSummary =
        status?.stagesStale == false &&
            summary?.state == LocalStageState.ready &&
            _models.summaryProfile != null &&
            summary?.name != _models.summaryProfile
        ? summary?.name
        : null;
    final summaryModel = observedSummary ?? _models.names['summary'];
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
          _models.names['live'],
          liveState,
          live == LocalLiveTranscriptState.disabled ? l.off : stateLabel(liveState),
        ),
        row(
          'live-diarization',
          pairedSettingsLabel(context, 'serverLiveDiarization'),
          NextProcessingStage.live,
          status == null ? null : liveLabeledSegments(context, status.labeledSegments),
          diarizationState,
          diarization == LocalDiarizationState.disabled ? l.off : stateLabel(diarizationState),
        ),
        for (final (key, label, stage) in [
          ('stt', l.transcription, NextProcessingStage.stt),
          ('diarization', pairedSettingsLabel(context, 'diarization'), NextProcessingStage.diarization),
          ('summary', l.summary, NextProcessingStage.summary),
          ('translation', pairedSettingsLabel(context, 'liveTranslation'), NextProcessingStage.translation),
        ])
          Builder(
            builder: (context) {
              final shared = stage == NextProcessingStage.translation && _models.translationInheritsSummary;
              final specificProvider = status?.stages[key];
              final provider = specificProvider ?? (shared ? summary : null);
              final state = status?.stagesStale == true
                  ? 0
                  : switch (provider?.state) {
                      LocalStageState.ready => 1,
                      LocalStageState.unavailable || LocalStageState.misconfigured => 2,
                      _ => 0,
                    };
              final description = status?.stagesStale == true
                  ? l.unknown
                  : switch (provider?.state) {
                      LocalStageState.disabled => l.off,
                      LocalStageState.misconfigured => pairedSettingsLabel(context, 'providerMisconfigured'),
                      _ => stateLabel(state),
                    };
              final model = stage == NextProcessingStage.summary || shared ? summaryModel : _models.names[key];
              final tooltip = shared && specificProvider == null
                  ? "${pairedSettingsLabel(context, 'serverTranslationUsesSummary')} · $description"
                  : description;
              return row(key, label, stage, model, state, tooltip);
            },
          ),
      ],
    );
  }
}
