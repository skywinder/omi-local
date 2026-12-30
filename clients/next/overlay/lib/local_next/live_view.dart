import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:omi/backend/schema/person.dart';
import 'package:omi/backend/schema/transcript_segment.dart';
import 'package:omi/models/stt_provider.dart';
import 'package:omi/ui/omi_tokens.dart';
import 'package:omi/utils/l10n_extensions.dart';
import 'package:omi/widgets/transcript.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:omi/providers/locale_provider.dart';

import 'accents.dart';
import 'next_panel.dart';
import 'live_preview.dart';
import 'cv1_transport.dart';
import 'device_diagnostics_page.dart';
import 'server_connection_indicator.dart';
import 'live_tuning.dart';
import 'paired_library.dart';
import 'recording_page.dart';
import 'settings_labels.dart';

enum LiveMuteState { unmuted, unconfirmed, confirmed }

class LocalNextLiveButton extends StatefulWidget {
  const LocalNextLiveButton({
    super.key,
    required this.preview,
    required this.capture,
    required this.isRecording,
    this.muteState,
    required this.onStop,
    this.inputNotice,
    this.recordingTime,
    this.captureControls,
    this.captureSettings,
    this.silenceThreshold,
    this.silencePreference,
    required this.serverLabel,
    this.library,
    this.cv1,
    this.launcher,
    this.canStop,
  });

  final NextLivePreview preview;
  final Listenable capture;
  final bool Function() isRecording;
  final LiveMuteState Function()? muteState;
  final Future<void> Function() onStop;
  final bool Function()? canStop;
  final String? Function(BuildContext)? inputNotice;
  final Widget? Function(BuildContext)? recordingTime;
  final List<Widget> Function(BuildContext)? captureControls;
  final WidgetBuilder? captureSettings;
  final int? Function()? silenceThreshold;
  final Listenable? silencePreference;
  final String serverLabel;
  final PairedLibrary? library;
  final Cv1Connection? cv1;
  final Widget Function(BuildContext, Future<void> Function())? launcher;

  @override
  State<LocalNextLiveButton> createState() => _LocalNextLiveButtonState();
}

class _TranslationPreferences {
  const _TranslationPreferences({this.enabled = false, this.twoWay = false, this.target = '', this.other = ''});

  final bool enabled, twoWay;
  final String target, other;

  static _TranslationPreferences? decode(List<String>? values) {
    if (values == null || (values.length != 2 && values.length != 4)) return null;
    final [target, other, ...flags] = values;
    final code = RegExp(r'^[a-z]{2,3}$');
    if ((target.isNotEmpty && !code.hasMatch(target)) ||
        (other.isNotEmpty && (!code.hasMatch(other) || other == target)) ||
        flags.any((flag) => flag != '0' && flag != '1')) {
      return null;
    }
    return _TranslationPreferences(
      enabled: target.isNotEmpty && (flags.isEmpty || flags.first == '1'),
      twoWay: other.isNotEmpty && (flags.isEmpty || flags.last == '1'),
      target: target,
      other: other,
    );
  }

  List<String> encode() => [target, other, enabled ? '1' : '0', twoWay ? '1' : '0'];

  _TranslationPreferences copyWith({bool? enabled, bool? twoWay, String? target, String? other}) =>
      _TranslationPreferences(
        enabled: enabled ?? this.enabled,
        twoWay: twoWay ?? this.twoWay,
        target: target ?? this.target,
        other: other ?? this.other,
      );
}

class _LocalNextLiveButtonState extends State<LocalNextLiveButton> {
  MaterialPageRoute<void>? _route;
  bool _routeHadCapture = false;
  int _changes = 0;
  Future<void> _saving = Future.value();
  final _translation = ValueNotifier(const _TranslationPreferences());
  String get _key => 'next.live.translation.${widget.preview.owner}';

  @override
  void initState() {
    super.initState();
    widget.capture.addListener(_captureChanged);
    if (widget.launcher == null) _restore();
  }

  Future<void> _restore() async {
    final preview = widget.preview;
    final key = _key;
    final changes = _changes;
    var restored = const _TranslationPreferences();
    try {
      await _saving;
      final settings = await SharedPreferences.getInstance();
      restored = _TranslationPreferences.decode(settings.getStringList(key)) ?? restored;
    } catch (_) {
      // An unreadable preference leaves translation off for this pairing.
    }
    if (mounted && preview == widget.preview && changes == _changes) {
      _applyTranslation(restored);
    }
  }

  void _applyTranslation(_TranslationPreferences settings) {
    _translation.value = settings;
    widget.preview.setTranslation(
      settings.enabled ? settings.target : '',
      other: settings.enabled && settings.twoWay ? settings.other : '',
    );
  }

  void _change(_TranslationPreferences settings) {
    _changes++;
    _applyTranslation(settings);
    final key = _key;
    final messenger = ScaffoldMessenger.of(context);
    final label = context.l10n.failedToSaveCheckConnection;
    _saving = _saving
        .then((_) async {
          final prefs = await SharedPreferences.getInstance();
          if (!await prefs.setStringList(key, settings.encode())) throw StateError('Translation settings unavailable');
        })
        .catchError((Object _) {
          if (mounted && messenger.mounted) messenger.showSnackBar(SnackBar(content: Text(label)));
        });
  }

  void _captureChanged() {
    if (_route == null) return;
    if (widget.isRecording()) {
      _routeHadCapture = true;
    } else if (_routeHadCapture) {
      _endRoute();
    }
  }

  void _endRoute() {
    final route = _route;
    _route = null;
    if (route != null) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (route.isActive) route.navigator?.removeRoute(route);
      });
    }
  }

  @override
  void didUpdateWidget(LocalNextLiveButton oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.capture != widget.capture) {
      oldWidget.capture.removeListener(_captureChanged);
      widget.capture.addListener(_captureChanged);
    }
    if (oldWidget.preview != widget.preview) {
      _endRoute();
      if (widget.launcher == null) _restore();
    } else {
      _captureChanged();
    }
  }

  @override
  void dispose() {
    widget.capture.removeListener(_captureChanged);
    _endRoute();
    _translation.dispose();
    super.dispose();
  }

  Future<void> _open() async {
    if (_route != null) return;
    final view = widget;
    if (view.launcher != null) unawaited(_restore());
    _routeHadCapture = view.isRecording();
    late final MaterialPageRoute<void> route;
    route = _route = MaterialPageRoute<void>(
      builder: (_) => _LivePage(
        view: view,
        translation: _translation,
        change: (settings) {
          if (mounted && widget.preview == view.preview && _route == route) _change(settings);
        },
      ),
    );
    await Navigator.of(context).push(route);
    if (_route == route) _route = null;
  }

  @override
  Widget build(BuildContext context) => widget.launcher?.call(context, _open) ?? _strip();

  Widget _strip() => ListenableBuilder(
    listenable: Listenable.merge([widget.capture, widget.preview]),
    builder: (context, _) {
      final preview = widget.preview;
      final recording = widget.isRecording();
      final mute = widget.muteState?.call() ?? LiveMuteState.unmuted;
      final muted = recording && mute != LiveMuteState.unmuted;
      final status = _liveStatus(context, preview, recording: recording, mute: mute);
      final (accent, icon) = switch ((recording, muted, preview.phase)) {
        (_, true, _) => (NextAccent.slate, Icons.mic_off_outlined),
        (true, _, NextPreviewPhase.listening) => (NextAccent.teal, Icons.graphic_eq),
        (true, _, NextPreviewPhase.unavailable) => (NextAccent.coral, Icons.subtitles_off_outlined),
        (true, _, NextPreviewPhase.connecting) => (NextAccent.amber, Icons.hourglass_top),
        _ => (NextAccent.slate, Icons.subtitles_outlined),
      };
      final latest = muted ? null : preview.visibleLines.lastOrNull;
      final name = latest?.isUser == true ? context.l10n.you : latest?.personName;
      final words = latest?.text.replaceAll(RegExp(r'\s+'), ' ').trim() ?? '';
      final speaker = latest?.isDraft == true ? pairedSettingsLabel(context, 'nextDraft') : name;
      final line = speaker == null || words.isEmpty ? words : '$speaker · $words';
      final notice = recording ? widget.inputNotice?.call(context) : null;
      final showStatus = muted || preview.phase == NextPreviewPhase.unavailable || preview.reason == 'reconnecting';
      final secondary = muted ? status : notice ?? (showStatus || line.isEmpty ? status : line);
      final theme = Theme.of(context).textTheme;
      return Padding(
        padding: const EdgeInsets.fromLTRB(16, 8, 16, 0),
        child: NextPanel(
          child: InkWell(
            key: const ValueKey('next-live-strip'),
            onTap: _open,
            child: ConstrainedBox(
              constraints: const BoxConstraints(minHeight: 48),
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
                child: Row(
                  spacing: 8,
                  children: [
                    if (!muted)
                      DecoratedBox(
                        decoration: BoxDecoration(color: accent.tint(context), borderRadius: BorderRadius.circular(10)),
                        child: Padding(
                          padding: const EdgeInsets.all(8),
                          child: Icon(icon, color: accent.of(context), size: 20),
                        ),
                      ),
                    Expanded(
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(context.l10n.liveTranscript, style: theme.titleSmall),
                          Semantics(
                            liveRegion: muted,
                            child: Text(
                              secondary,
                              style: theme.bodySmall,
                              maxLines: showStatus || notice != null ? null : 1,
                              overflow: TextOverflow.ellipsis,
                            ),
                          ),
                        ],
                      ),
                    ),
                    if (recording) ...?widget.captureControls?.call(context),
                    const Icon(Icons.chevron_right, size: 18),
                  ],
                ),
              ),
            ),
          ),
        ),
      );
    },
  );
}

String _liveStatus(
  BuildContext context,
  NextLivePreview preview, {
  required bool recording,
  required LiveMuteState mute,
}) {
  final l = context.l10n;
  if (!recording) {
    return pairedSettingsLabel(context, preview.visibleLines.isEmpty ? 'nextIdleTranscript' : 'nextLastTranscript');
  }
  if (mute == LiveMuteState.unconfirmed) return pairedSettingsLabel(context, 'nextHardwareMuteUnknown');
  if (mute == LiveMuteState.confirmed) return l.muted;
  return switch (preview.phase) {
    NextPreviewPhase.idle => l.deviceOnboardingListening,
    NextPreviewPhase.connecting => preview.reason == 'reconnecting' ? l.reconnecting : l.deviceOnboardingListening,
    NextPreviewPhase.listening when preview.withdrawnText != null => pairedSettingsLabel(context, 'nextLiveRevising'),
    NextPreviewPhase.listening => l.deviceOnboardingListening,
    NextPreviewPhase.unavailable when preview.reason == 'disabled' => pairedSettingsLabel(context, 'nextLiveDisabled'),
    NextPreviewPhase.unavailable when preview.reason == 'session_limit' => pairedSettingsLabel(
      context,
      'liveSessionLimit',
    ),
    NextPreviewPhase.unavailable => l.transcriptionUnavailableRecordingContinues,
  };
}

class _LivePage extends StatefulWidget {
  const _LivePage({required this.view, required this.translation, required this.change});
  final LocalNextLiveButton view;
  final ValueListenable<_TranslationPreferences> translation;
  final ValueChanged<_TranslationPreferences> change;
  @override
  State<_LivePage> createState() => _LivePageState();
}

class _LivePageState extends State<_LivePage> {
  final _pages = GlobalKey<NavigatorState>();
  bool _stopping = false;
  Future<void> _stop() async {
    if (_stopping) return;
    setState(() => _stopping = true);
    try {
      await widget.view.onStop();
    } finally {
      if (mounted) setState(() => _stopping = false);
    }
  }

  Future<void> _openSettings(BuildContext context, LocalNextLiveButton view) {
    Future<int?> readLimit() async {
      try {
        return (await view.library?.readLiveTuning())?.speakers;
      } catch (_) {
        // The settings row reports an unavailable limit and still opens the retry sheet.
        return null;
      }
    }

    var configured = readLimit();
    return Navigator.of(context).push<void>(
      MaterialPageRoute(
        builder: (context) => Scaffold(
          appBar: AppBar(title: Text(context.l10n.settings)),
          body: SafeArea(
            child: StatefulBuilder(
              builder: (context, refresh) => SingleChildScrollView(
                padding: const EdgeInsets.all(16),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    if (view.library case final library?)
                      NextServerIndicator(library: library, name: view.serverLabel)
                    else
                      Text(view.serverLabel),
                    const SizedBox(height: 12),
                    NextPanel(
                      child: ListenableBuilder(
                        listenable: Listenable.merge([view.preview, view.capture, view.silencePreference]),
                        builder: (context, _) => Column(
                          children: [
                            if (view.library case final library?)
                              ListTile(
                                key: const ValueKey('next-live-speaker-control'),
                                leading: const Icon(Icons.groups_outlined),
                                title: Text(pairedSettingsLabel(context, 'liveTuningTitle')),
                                subtitle: _speakerLimit(context, view, configured),
                                trailing: const Icon(Icons.chevron_right),
                                onTap: () async {
                                  await showModalBottomSheet<void>(
                                    context: context,
                                    isScrollControlled: true,
                                    builder: (_) => NextLiveTuningSheet(
                                      library: library,
                                      preview: view.isRecording() ? view.preview : null,
                                    ),
                                  );
                                  if (context.mounted) {
                                    final updated = readLimit();
                                    refresh(() {
                                      configured = updated;
                                    });
                                  }
                                },
                              ),
                            if (view.silenceThreshold != null) _silenceLimit(context, view),
                          ],
                        ),
                      ),
                    ),
                    _translationSettings(),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  Future<void> _openTranslation(BuildContext context) =>
      showModalBottomSheet<void>(context: context, isScrollControlled: true, builder: (_) => _translationSettings());

  Widget _translationSettings() =>
      _TranslationSettings(preview: widget.view.preview, preferences: widget.translation, change: widget.change);

  Future<void> _openSilence(BuildContext context, WidgetBuilder settings) => showModalBottomSheet<void>(
    context: context,
    builder: (context) => SafeArea(child: settings(context)),
  );

  Widget _speakerLimit(BuildContext context, LocalNextLiveButton view, Future<int?> configured) => FutureBuilder<int?>(
    future: configured,
    builder: (context, snapshot) {
      final recording = view.isRecording();
      final status = recording ? view.preview.speakerStatus : null;
      final applied = status?.state == 'applied' ? status?.speakers : null;
      final speakers = applied ?? snapshot.data;
      final label = switch (status?.state) {
        'failed' => 'liveSpeakerUnconfirmed',
        'unsupported' => 'liveSpeakerUnavailable',
        _ when speakers != null => recording && applied == null ? 'liveSpeakerConfigured' : 'liveSpeakerValue',
        _ when snapshot.connectionState == ConnectionState.waiting => 'liveSpeakerLoading',
        _ => 'liveSpeakerUnavailable',
      };
      final text = Text(
        pairedSettingsLabel(context, label).replaceFirst('{count}', speakers?.toString() ?? ''),
        style: Theme.of(context).textTheme.bodySmall,
      );
      final described = switch (status?.state) {
        'failed' => Tooltip(message: pairedSettingsLabel(context, 'liveSpeakerApplyFailed'), child: text),
        'unsupported' => Tooltip(message: pairedSettingsLabel(context, 'liveSpeakerUnsupported'), child: text),
        _ => text,
      };
      return Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          described,
          Text(
            liveLabeledSegments(context, view.preview.labeledSegments),
            style: Theme.of(context).textTheme.bodySmall,
          ),
        ],
      );
    },
  );

  Widget _silenceLimit(BuildContext context, LocalNextLiveButton view) {
    final seconds = view.silenceThreshold?.call();
    return ListTile(
      key: const ValueKey('next-live-silence-control'),
      leading: const Icon(Icons.call_split_outlined),
      title: Text(
        seconds != null && seconds > 0
            ? pairedSettingsLabel(context, 'nextSplitAfterSilence').replaceFirst('{seconds}', seconds.toString())
            : pairedSettingsLabel(context, 'nextSplitAfterSilenceOff'),
      ),
      trailing: view.captureSettings == null ? null : const Icon(Icons.chevron_right),
      onTap: view.captureSettings == null ? null : () => _openSilence(context, view.captureSettings!),
    );
  }

  Widget _translationButton(BuildContext context, LocalNextLiveButton view) {
    final enabled = view.preview.targetLanguage.isNotEmpty;
    final status = view.preview.translationStatus;
    final label = !enabled
        ? 'nextTranslationOff'
        : status == 'failed' || status == 'unconfigured'
        ? 'nextTranslationUnavailable'
        : status == 'ready'
        ? 'nextTranslationReady'
        : 'nextTranslationWaiting';
    return IconButton(
      key: const ValueKey('next-live-translation-control'),
      tooltip: pairedSettingsLabel(context, label),
      iconSize: 18,
      icon: Stack(
        clipBehavior: Clip.none,
        children: [
          const Icon(Icons.translate),
          if (!enabled) const Positioned(right: -4, bottom: -3, child: Icon(Icons.block, size: 11)),
          if (enabled && (status == 'failed' || status == 'unconfigured'))
            const Positioned(right: -4, bottom: -3, child: Icon(Icons.error_outline, size: 11)),
        ],
      ),
      color: enabled && status == 'ready' ? OmiColors.success : OmiColors.textTertiary,
      onPressed: () => _openTranslation(context),
    );
  }

  Widget _statusRow(BuildContext context, LocalNextLiveButton view, String status, bool recording) {
    final preview = view.preview;
    final muted = (view.muteState?.call() ?? LiveMuteState.unmuted) != LiveMuteState.unmuted;
    final notice = recording && !muted ? view.inputNotice?.call(context) : null;
    final timer = view.recordingTime?.call(context);
    final label = Semantics(
      liveRegion: true,
      child: Text(
        notice ??
            (recording &&
                    !muted &&
                    preview.showingSavedLines &&
                    preview.phase != NextPreviewPhase.unavailable &&
                    preview.reason == null
                ? pairedSettingsLabel(context, 'nextSavedText')
                : status),
        key: const ValueKey('live-status'),
        style: Theme.of(context).textTheme.bodySmall?.copyWith(color: OmiColors.textSecondary),
      ),
    );
    final group = preview.savedGroupId;
    final warning = preview.phase == NextPreviewPhase.unavailable || muted || notice != null;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        ConstrainedBox(
          constraints: const BoxConstraints(minHeight: 36),
          child: LayoutBuilder(
            builder: (context, box) {
              if (timer != null && (warning || box.maxWidth < MediaQuery.textScalerOf(context).scale(260))) {
                return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [timer, label]);
              }
              return Row(
                spacing: 8,
                children: [
                  Icon(
                    Icons.circle,
                    size: 7,
                    color:
                        (warning
                                ? NextAccent.amber
                                : recording
                                ? NextAccent.teal
                                : NextAccent.slate)
                            .of(context),
                  ),
                  Expanded(child: label),
                  if (timer != null)
                    Expanded(
                      child: Align(alignment: AlignmentDirectional.centerEnd, child: timer),
                    ),
                ],
              );
            },
          ),
        ),
        if (group != null)
          Align(
            alignment: AlignmentDirectional.centerStart,
            child: TextButton.icon(
              icon: const Icon(Icons.check_circle_outline, size: 17),
              label: Text(pairedSettingsLabel(context, 'nextLiveBoundarySaved')),
              onPressed: view.library == null
                  ? null
                  : () => Navigator.of(context).push<void>(
                      MaterialPageRoute(
                        builder: (_) => RecordingPage(
                          library: view.library!,
                          id: PairedLibrary.savedGroupResultsId(group),
                          fromSavedRecording: true,
                        ),
                      ),
                    ),
            ),
          ),
        const Divider(height: 1),
      ],
    );
  }

  // The recorder can stop remotely while a language picker or tuning sheet
  // is open. Keep those routes inside the viewer so they leave with it.
  @override
  Widget build(BuildContext context) => NavigatorPopHandler<Object?>(
    onPopWithResult: (_) => _pages.currentState?.maybePop(),
    child: Navigator(
      key: _pages,
      onGenerateRoute: (settings) => MaterialPageRoute<void>(settings: settings, builder: _content),
    ),
  );

  Widget _content(BuildContext context) {
    final view = widget.view;
    final preview = view.preview;
    final l = context.l10n;
    return ListenableBuilder(
      listenable: Listenable.merge([view.capture, preview, view.silencePreference]),
      builder: (context, _) {
        final recording = view.isRecording();
        final status = _liveStatus(
          context,
          preview,
          recording: recording,
          mute: view.muteState?.call() ?? LiveMuteState.unmuted,
        );
        return Scaffold(
          appBar: AppBar(
            leading: BackButton(onPressed: () => Navigator.of(this.context).maybePop()),
            title: Cv1HeaderTitle(title: l.liveTranscript, link: view.cv1),
            actions: [
              _translationButton(context, view),
              IconButton(
                icon: const Icon(Icons.tune),
                tooltip: l.settings,
                onPressed: () => _openSettings(context, view),
              ),
            ],
          ),
          body: SafeArea(
            child: LayoutBuilder(
              builder: (context, box) => Column(
                children: [
                  ConstrainedBox(
                    constraints: BoxConstraints(maxHeight: box.maxHeight * .36),
                    child: SingleChildScrollView(
                      primary: false,
                      padding: const EdgeInsets.symmetric(horizontal: 16),
                      child: _statusRow(context, view, status, recording),
                    ),
                  ),
                  Expanded(
                    child: !recording && preview.visibleLines.isEmpty && preview.withdrawnText == null
                        ? Center(
                            child: Padding(
                              padding: const EdgeInsets.all(16),
                              child: Text(
                                pairedSettingsLabel(context, 'nextStartForText'),
                                textAlign: TextAlign.center,
                              ),
                            ),
                          )
                        : _Transcript(
                            lines: preview.visibleLines,
                            contentVersion: preview.contentVersion,
                            withdrawn: preview.withdrawnText,
                          ),
                  ),
                  if (recording)
                    Padding(
                      padding: const EdgeInsets.fromLTRB(16, 4, 16, 6),
                      child: Row(
                        spacing: 12,
                        key: const ValueKey('next-live-actions'),
                        mainAxisAlignment: MainAxisAlignment.end,
                        mainAxisSize: MainAxisSize.max,
                        children: [
                          ...?view.captureControls?.call(context),
                          Flexible(
                            child: Tooltip(
                              message: l.stopRecording,
                              child: FilledButton.icon(
                                key: const ValueKey('next-live-stop'),
                                style: FilledButton.styleFrom(
                                  minimumSize: const Size(136, 48),
                                  backgroundColor: NextAccent.red.of(context),
                                ),
                                onPressed: _stopping || view.canStop?.call() == false ? null : _stop,
                                icon: const Icon(Icons.stop),
                                label: Text(l.stop),
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),
                ],
              ),
            ),
          ),
        );
      },
    );
  }
}

class _Transcript extends StatefulWidget {
  const _Transcript({required this.lines, required this.contentVersion, this.withdrawn});
  final int contentVersion;
  final String? withdrawn;
  final List<NextPreviewLine> lines;

  @override
  State<_Transcript> createState() => _TranscriptState();
}

class _TranscriptState extends State<_Transcript> {
  final ordinals = <(String, String), int>{};

  @override
  Widget build(BuildContext context) {
    final lines = widget.lines;
    final withdrawn = widget.withdrawn;
    if (lines.isEmpty && withdrawn == null) return const SizedBox.expand();
    final committed = <TranscriptSegment>[];
    final drafts = <NextPreviewLine>[];
    final people = <String, Person>{};
    var unknownSpeaker = false;
    for (final line in lines) {
      if (line.isDraft) {
        drafts.add(line);
        continue;
      }
      final speaker = line.speaker ?? '';
      unknownSpeaker |= speaker.isEmpty && !line.isUser && line.personId == null;
      if (line.personId case final id?) {
        if (line.personName case final name?) {
          final epoch = DateTime.fromMillisecondsSinceEpoch(0, isUtc: true);
          people[id] = Person(id: id, name: name, createdAt: epoch, updatedAt: epoch);
        }
      }
      committed.add(
        TranscriptSegment(
          id: line.id,
          text: line.text,
          speaker: speaker,
          speakerId: speaker.isEmpty ? -1 : ordinals.putIfAbsent((line.previewId, speaker), () => ordinals.length),
          isUser: line.isUser,
          personId: line.personId,
          speakerLabelSource: line.labelSource,
          start: line.start,
          end: line.end,
          translations: [
            for (final entry in line.translations.entries) Translation(lang: entry.key, text: entry.value),
          ],
        ),
      );
    }
    final accent = withdrawn != null ? NextAccent.slate : NextAccent.teal;
    final draft = drafts.isEmpty && withdrawn == null
        ? null
        : Padding(
            key: const ValueKey('next-live-drafts'),
            padding: const EdgeInsetsDirectional.fromSTEB(56, 4, 16, 4),
            child: Align(
              alignment: AlignmentDirectional.centerStart,
              child: Container(
                constraints: BoxConstraints(maxWidth: MediaQuery.sizeOf(context).width * .75),
                padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
                decoration: BoxDecoration(
                  color: accent.tint(context),
                  border: Border.all(color: accent.of(context).withValues(alpha: .45)),
                  borderRadius: const BorderRadiusDirectional.only(
                    topStart: Radius.circular(6),
                    topEnd: Radius.circular(18),
                    bottomStart: Radius.circular(18),
                    bottomEnd: Radius.circular(18),
                  ),
                ),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      withdrawn == null
                          ? pairedSettingsLabel(context, 'nextDraft')
                          : pairedSettingsLabel(context, 'nextLiveWithdrawn'),
                      style: OmiType.subhead.copyWith(color: accent.of(context)),
                    ),
                    if (withdrawn != null) Text(withdrawn, style: OmiType.body),
                    for (final line in drafts) ...[
                      Text(line.text, style: OmiType.body),
                      for (final entry in line.translations.entries)
                        Text(
                          '${entry.key.toUpperCase()} · ${entry.value}',
                          style: OmiType.subhead.copyWith(color: OmiColors.textSecondary),
                        ),
                    ],
                  ],
                ),
              ),
            ),
          );
    return TranscriptWidget(
      segments: committed,
      contentVersion: widget.contentVersion,
      liveSpeakerColors: true,
      localPeople: people.values.toList(),
      unresolvedSpeakers: unknownSpeaker,
      followLatest: true,
      topMargin: false,
      bottomMargin: 0,
      jumpToLatestButtonBottom: 8,
      showTranslationNotice: false,
      trailingItem: draft,
    );
  }
}

class _TranslationSettings extends StatelessWidget {
  const _TranslationSettings({required this.preview, required this.preferences, required this.change});
  final NextLivePreview preview;
  final ValueListenable<_TranslationPreferences> preferences;
  final ValueChanged<_TranslationPreferences> change;

  @override
  Widget build(BuildContext context) {
    final localeCode = Localizations.localeOf(context).languageCode;
    return SafeArea(
      child: ListenableBuilder(
        listenable: Listenable.merge([preview, preferences]),
        builder: (context, _) {
          final settings = preferences.value;
          final target = settings.target, other = settings.other;
          final options = {...SttLanguages.common}..removeWhere((code, _) => !RegExp(r'^[a-z]{2,3}$').hasMatch(code));
          if (target.isNotEmpty) options.putIfAbsent(target, () => target.toUpperCase());
          if (other.isNotEmpty) options.putIfAbsent(other, () => other.toUpperCase());
          final codes = options.keys.toList()
            ..sort((a, b) {
              if (a == b) return 0;
              if (a == localeCode) return -1;
              if (b == localeCode) return 1;
              return options[a]!.compareTo(options[b]!);
            });
          final primary = _LanguagePicker(
            value: target,
            options: options,
            codes: codes.where((code) => code != other).toList(),
            title: pairedSettingsLabel(context, 'liveTranslationTargetLanguage'),
          );
          final secondary = _LanguagePicker(
            value: other,
            options: options,
            codes: codes.where((code) => code != target).toList(),
            title: pairedSettingsLabel(context, 'nextTranslationSecondLanguage'),
          );

          return SingleChildScrollView(
            primary: false,
            padding: const EdgeInsets.all(OmiSpacing.md),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                if (settings.enabled &&
                    (preview.translationStatus == 'unconfigured' || preview.translationStatus == 'failed'))
                  Padding(
                    padding: const EdgeInsets.only(bottom: OmiSpacing.md),
                    child: Text(
                      pairedSettingsLabel(
                        context,
                        preview.translationStatus == 'unconfigured'
                            ? 'liveTranslationUnconfigured'
                            : 'liveTranslationFailed',
                      ),
                    ),
                  ),
                SwitchListTile(
                  key: const ValueKey('next-live-translation-enabled'),
                  contentPadding: EdgeInsets.zero,
                  title: Text(pairedSettingsLabel(context, 'liveTranslation')),
                  value: settings.enabled,
                  onChanged: (enabled) async {
                    final code = enabled && target.isEmpty ? await primary.pick(context) : target;
                    if (context.mounted && code != null) change(settings.copyWith(enabled: enabled, target: code));
                  },
                ),
                SwitchListTile(
                  key: const ValueKey('next-live-translation-two-way'),
                  contentPadding: EdgeInsets.zero,
                  title: Text(pairedSettingsLabel(context, 'liveTranslationBidirectional')),
                  value: settings.twoWay,
                  onChanged: (twoWay) async {
                    final code = twoWay && other.isEmpty ? await secondary.pick(context) : other;
                    if (context.mounted && code != null) change(settings.copyWith(twoWay: twoWay, other: code));
                  },
                ),
                primary.field(
                  context,
                  const ValueKey('next-live-target'),
                  (code) => change(settings.copyWith(target: code)),
                ),
                secondary.field(
                  context,
                  const ValueKey('next-live-other'),
                  (code) => change(settings.copyWith(other: code)),
                ),
              ],
            ),
          );
        },
      ),
    );
  }
}

class _LanguagePicker {
  const _LanguagePicker({required this.value, required this.options, required this.codes, required this.title});
  final String value;
  final Map<String, String> options;
  final List<String> codes;
  final String title;

  String _name(String code) {
    final native = LocaleProvider.getDisplayName(Locale(code));
    return native == code ? options[code]! : native;
  }

  Widget field(BuildContext context, Key key, ValueChanged<String> onSelected) => ListTile(
    key: key,
    contentPadding: EdgeInsets.zero,
    title: Text(title),
    subtitle: Text(value.isEmpty ? context.l10n.selectLanguage : _name(value)),
    trailing: const Icon(Icons.expand_more),
    onTap: () async {
      final selected = await pick(context);
      if (context.mounted && selected != null) onSelected(selected);
    },
  );

  Future<String?> pick(BuildContext context) {
    var query = '';
    return Navigator.of(context).push<String>(
      MaterialPageRoute(
        builder: (context) => StatefulBuilder(
          builder: (context, refresh) {
            final l = context.l10n;
            final matches = codes.where(
              (code) => '$code ${options[code]} ${_name(code)}'.toLowerCase().contains(query),
            );
            final visible = matches.toList();
            return Scaffold(
              appBar: AppBar(title: Text(title)),
              body: SafeArea(
                child: Column(
                  children: [
                    Padding(
                      padding: const EdgeInsets.all(OmiSpacing.md),
                      child: TextField(
                        autofocus: true,
                        decoration: InputDecoration(
                          prefixIcon: const Icon(Icons.search),
                          hintText: l.searchLanguageHint,
                        ),
                        onChanged: (text) => refresh(() => query = text.trim().toLowerCase()),
                      ),
                    ),
                    Expanded(
                      child: visible.isEmpty
                          ? Center(child: Text(l.noResultsFound))
                          : ListView.builder(
                              keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
                              itemCount: visible.length,
                              itemBuilder: (context, i) {
                                final code = visible[i];
                                return ListTile(
                                  title: Text(_name(code)),
                                  subtitle: Text(code),
                                  trailing: value == code ? const Icon(Icons.check) : null,
                                  onTap: () => Navigator.pop(context, code),
                                );
                              },
                            ),
                    ),
                  ],
                ),
              ),
            );
          },
        ),
      ),
    );
  }
}
