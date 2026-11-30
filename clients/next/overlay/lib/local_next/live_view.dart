import 'dart:async';

import 'package:flutter/material.dart';
import 'package:omi/backend/schema/transcript_segment.dart';
import 'package:omi/models/stt_provider.dart';
import 'package:omi/ui/format/omi_duration.dart';
import 'package:omi/ui/omi_tokens.dart';
import 'package:omi/utils/l10n_extensions.dart';
import 'package:omi/widgets/transcript.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:omi/providers/locale_provider.dart';

import 'accents.dart';
import 'live_preview.dart';
import 'cv1_transport.dart';
import 'device_diagnostics_page.dart';
import 'server_connection_indicator.dart';
import 'live_tuning.dart';
import 'paired_library.dart';
import 'recording_page.dart';
import 'settings_labels.dart';

class LocalNextLiveButton extends StatefulWidget {
  const LocalNextLiveButton({
    super.key,
    required this.preview,
    required this.capture,
    required this.isRecording,
    this.isMuted,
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
  });

  final NextLivePreview preview;
  final Listenable capture;
  final bool Function() isRecording;
  final bool Function()? isMuted;
  final Future<void> Function() onStop;
  final String? Function(BuildContext)? inputNotice;
  final Widget? Function(BuildContext)? recordingTime;
  final List<Widget> Function(BuildContext)? captureControls;
  final WidgetBuilder? captureSettings;
  final int? Function()? silenceThreshold;
  final Listenable? silencePreference;
  final String serverLabel;
  final PairedLibrary? library;
  final Cv1Connection? cv1;

  @override
  State<LocalNextLiveButton> createState() => _LocalNextLiveButtonState();
}

class _LocalNextLiveButtonState extends State<LocalNextLiveButton> {
  MaterialPageRoute<void>? _route;
  bool _routeHadCapture = false;
  int _changes = 0;
  Future<void> _saving = Future.value();
  String get _key => 'next.live.translation.${widget.preview.owner}';

  @override
  void initState() {
    super.initState();
    widget.capture.addListener(_captureChanged);
    _restore();
  }

  Future<void> _restore() async {
    final preview = widget.preview;
    final key = _key;
    final changes = _changes;
    try {
      final settings = await SharedPreferences.getInstance();
      final values = settings.getStringList(key);
      if (!mounted || preview != widget.preview || changes != _changes || values == null || values.length != 2) return;
      final code = RegExp(r'^[a-z]{2,3}$');
      if (code.hasMatch(values.first) &&
          (values.last.isEmpty || (values.last != values.first && code.hasMatch(values.last)))) {
        preview.setTranslation(values.first, other: values.last);
      }
    } catch (_) {
      // An unreadable preference leaves translation off for this pairing.
    }
  }

  void _change(String target, String other) {
    _changes++;
    widget.preview.setTranslation(target, other: other);
    final key = _key;
    final messenger = ScaffoldMessenger.of(context);
    final label = context.l10n.failedToSaveCheckConnection;
    _saving = _saving
        .then((_) async {
          final prefs = await SharedPreferences.getInstance();
          if (!await prefs.setStringList(key, [target, other])) throw StateError('Translation settings unavailable');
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
      _restore();
    } else {
      _captureChanged();
    }
  }

  @override
  void dispose() {
    widget.capture.removeListener(_captureChanged);
    _endRoute();
    super.dispose();
  }

  Future<void> _open() async {
    if (_route != null) return;
    final view = widget;
    _routeHadCapture = view.isRecording();
    final route = _route = MaterialPageRoute<void>(
      builder: (_) => _LivePage(
        view: view,
        change: (target, other) {
          if (mounted && widget.preview == view.preview) _change(target, other);
        },
      ),
    );
    await Navigator.of(context).push(route);
    if (_route == route) _route = null;
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: Listenable.merge([widget.capture, widget.preview]),
    builder: (context, _) {
      final preview = widget.preview;
      final recording = widget.isRecording();
      final muted = recording && widget.isMuted?.call() == true;
      final status = _liveStatus(context, preview, recording: recording, muted: muted);
      final (accent, icon) = switch ((recording, muted, preview.phase)) {
        (_, true, _) => (NextAccent.slate, Icons.mic_off_outlined),
        (true, _, NextPreviewPhase.listening) => (NextAccent.teal, Icons.graphic_eq),
        (true, _, NextPreviewPhase.unavailable) => (NextAccent.coral, Icons.subtitles_off_outlined),
        (true, _, NextPreviewPhase.connecting) => (NextAccent.amber, Icons.hourglass_top),
        _ => (NextAccent.slate, Icons.subtitles_outlined),
      };
      final line = recording && !muted && preview.phase == NextPreviewPhase.listening && preview.lines.isNotEmpty
          ? preview.lines.last.text.replaceAll(RegExp(r'\s+'), ' ').trim()
          : '';
      final notice = recording ? widget.inputNotice?.call(context) : null;
      final waitingForInput = notice != null && preview.phase == NextPreviewPhase.idle;
      final secondary = waitingForInput ? null : notice ?? (line.isEmpty ? null : line);
      final theme = Theme.of(context).textTheme;
      return Padding(
        padding: const EdgeInsets.symmetric(horizontal: OmiSpacing.md),
        child: Card(
          margin: EdgeInsets.zero,
          color: OmiColors.surface1,
          elevation: 0,
          shape: const RoundedRectangleBorder(borderRadius: OmiRadius.mdAll),
          clipBehavior: Clip.antiAlias,
          child: InkWell(
            key: const ValueKey('next-live-strip'),
            onTap: _open,
            child: ConstrainedBox(
              constraints: const BoxConstraints(minHeight: 48),
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                child: Row(
                  spacing: 8,
                  children: [
                    if (!muted) Icon(icon, color: accent.of(context), size: 20),
                    Expanded(
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(context.l10n.liveTranscript, style: theme.titleSmall),
                          Text(waitingForInput ? notice : status, style: theme.bodySmall),
                          if (secondary != null)
                            Text(
                              secondary,
                              style: theme.bodySmall,
                              maxLines: notice == null ? 1 : 2,
                              overflow: TextOverflow.ellipsis,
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

String _liveStatus(BuildContext context, NextLivePreview preview, {required bool recording, required bool muted}) {
  final l = context.l10n;
  if (!recording) {
    return pairedSettingsLabel(context, preview.lines.isEmpty ? 'nextIdleTranscript' : 'nextLastTranscript');
  }
  if (muted) return l.muted;
  return switch (preview.phase) {
    NextPreviewPhase.idle => l.waitingForData,
    NextPreviewPhase.connecting => preview.reason == 'reconnecting' ? l.reconnecting : l.livePreviewStarting,
    NextPreviewPhase.listening when preview.withdrawnText != null => pairedSettingsLabel(context, 'nextLiveRevising'),
    NextPreviewPhase.listening => preview.lines.isEmpty ? l.saySomething : l.deviceOnboardingListening,
    NextPreviewPhase.unavailable when preview.reason == 'disabled' => pairedSettingsLabel(context, 'nextLiveDisabled'),
    NextPreviewPhase.unavailable when preview.reason == 'session_limit' => pairedSettingsLabel(
      context,
      'liveSessionLimit',
    ),
    NextPreviewPhase.unavailable => l.transcriptionUnavailableRecordingContinues,
  };
}

class _LivePage extends StatefulWidget {
  const _LivePage({required this.view, required this.change});
  final LocalNextLiveButton view;
  final void Function(String target, String other) change;
  @override
  State<_LivePage> createState() => _LivePageState();
}

class _LivePageState extends State<_LivePage> {
  bool _stopping = false;
  late Future<int?> _configuredSpeakers = _readSpeakerLimit();

  Future<int?> _readSpeakerLimit() async => (await widget.view.library?.readLiveTuning())?.speakers;

  Future<void> _openSpeakerSettings(BuildContext context, PairedLibrary library) async {
    await showModalBottomSheet<void>(
      context: context,
      builder: (_) => NextLiveTuningSheet(library: library),
    );
    if (!mounted) return;
    final configured = _readSpeakerLimit();
    setState(() {
      _configuredSpeakers = configured;
    });
  }

  Future<void> _stop() async {
    if (_stopping) return;
    setState(() => _stopping = true);
    try {
      await widget.view.onStop();
    } finally {
      if (mounted) setState(() => _stopping = false);
    }
  }

  Future<void> _openSettings(BuildContext context, LocalNextLiveButton view) => Navigator.of(context).push<void>(
    MaterialPageRoute(
      builder: (context) => Scaffold(
        appBar: AppBar(title: Text(context.l10n.settings)),
        body: SafeArea(
          child: Column(
            children: [
              if (view.library case final library?)
                ListTile(
                  leading: const Icon(Icons.groups_outlined),
                  title: Text(pairedSettingsLabel(context, 'liveSpeakerLimit')),
                  trailing: const Icon(Icons.chevron_right),
                  onTap: () => _openSpeakerSettings(context, library),
                ),
              if (view.captureSettings case final settings?) settings(context),
              Expanded(
                child: ListenableBuilder(
                  listenable: view.preview,
                  builder: (context, _) => _TranslationSettings(preview: view.preview, change: widget.change),
                ),
              ),
            ],
          ),
        ),
      ),
    ),
  );

  Future<void> _openTranslation(BuildContext context) => showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    builder: (_) => _TranslationSettings(preview: widget.view.preview, change: widget.change),
  );

  Future<void> _openSilence(BuildContext context, WidgetBuilder settings) => showModalBottomSheet<void>(
    context: context,
    builder: (context) => SafeArea(child: settings(context)),
  );

  Widget _limits(BuildContext context, LocalNextLiveButton view, {required bool recording}) {
    final seconds = view.silenceThreshold?.call();
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: OmiSpacing.md, vertical: OmiSpacing.xs),
      child: Row(
        spacing: OmiSpacing.md,
        crossAxisAlignment: CrossAxisAlignment.center,
        children: [
          Expanded(
            flex: 3,
            child: FutureBuilder<int?>(
              future: _configuredSpeakers,
              builder: (context, snapshot) {
                final status = recording ? view.preview.speakerStatus : null;
                final applied = status?.state == 'applied' ? status?.speakers : null;
                final speakers = applied ?? snapshot.data;
                final label = switch (status?.state) {
                  'failed' => 'liveSpeakerUnconfirmed',
                  'unsupported' => 'liveSpeakerUnavailable',
                  _ when speakers != null =>
                    recording && applied == null ? 'liveSpeakerConfigured' : 'liveSpeakerValue',
                  _ when snapshot.connectionState == ConnectionState.waiting => 'liveSpeakerLoading',
                  _ => 'liveSpeakerUnavailable',
                };
                final text = Text(
                  pairedSettingsLabel(context, label).replaceFirst('{count}', speakers?.toString() ?? ''),
                  style: Theme.of(context).textTheme.bodySmall,
                );
                final described = switch (status?.state) {
                  'failed' => Tooltip(message: pairedSettingsLabel(context, 'liveSpeakerApplyFailed'), child: text),
                  'unsupported' => Tooltip(
                    message: pairedSettingsLabel(context, 'liveSpeakerUnsupported'),
                    child: text,
                  ),
                  _ => text,
                };
                return InkWell(
                  key: const ValueKey('next-live-speaker-control'),
                  onTap: view.library == null ? null : () => _openSpeakerSettings(context, view.library!),
                  child: Padding(padding: const EdgeInsets.symmetric(vertical: 8), child: described),
                );
              },
            ),
          ),
          if (view.silenceThreshold != null)
            Expanded(
              flex: 2,
              child: InkWell(
                key: const ValueKey('next-live-silence-control'),
                onTap: view.captureSettings == null ? null : () => _openSilence(context, view.captureSettings!),
                child: Padding(
                  padding: const EdgeInsets.symmetric(vertical: 8),
                  child: Text(
                    seconds != null && seconds > 0
                        ? pairedSettingsLabel(
                            context,
                            'nextSplitAfterSilence',
                          ).replaceFirst('{seconds}', seconds.toString())
                        : pairedSettingsLabel(context, 'nextSplitAfterSilenceOff'),
                    style: Theme.of(context).textTheme.bodySmall,
                  ),
                ),
              ),
            ),
          Builder(
            builder: (context) {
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
            },
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final view = widget.view;
    final preview = view.preview;
    final l = context.l10n;
    return ListenableBuilder(
      listenable: Listenable.merge([view.capture, preview, view.silencePreference]),
      builder: (context, _) {
        final recording = view.isRecording();
        final status = _liveStatus(context, preview, recording: recording, muted: view.isMuted?.call() == true);
        return Scaffold(
          appBar: AppBar(
            title: Cv1HeaderTitle(title: l.liveTranscript, link: view.cv1),
            actions: [
              IconButton(
                icon: const Icon(Icons.tune),
                tooltip: l.settings,
                onPressed: () => _openSettings(context, view),
              ),
            ],
          ),
          body: SafeArea(
            child: Column(
              children: [
                _limits(context, view, recording: recording),
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: OmiSpacing.md, vertical: OmiSpacing.xs),
                  child: Align(
                    alignment: AlignmentDirectional.centerStart,
                    child: view.library != null
                        ? NextServerIndicator(library: view.library!, name: view.serverLabel)
                        : Text(view.serverLabel),
                  ),
                ),
                ListTile(
                  leading: Icon(
                    Icons.subtitles_outlined,
                    color: recording && preview.phase == NextPreviewPhase.listening
                        ? OmiColors.success
                        : OmiColors.textTertiary,
                  ),
                  title: Text(status, maxLines: 3, overflow: TextOverflow.ellipsis),
                  trailing: switch (view.recordingTime?.call(context)) {
                    final timer? => ConstrainedBox(
                      constraints: BoxConstraints(maxWidth: MediaQuery.sizeOf(context).width * 0.32),
                      child: timer,
                    ),
                    _ => null,
                  },
                  subtitle: switch (view.inputNotice?.call(context)) {
                    final String notice => Text(notice),
                    _ when !recording && preview.lines.isEmpty && preview.savedGroupId == null => Text(
                      pairedSettingsLabel(context, 'nextStartForText'),
                    ),
                    _ => null,
                  },
                ),
                if (preview.savedGroupId case final group?)
                  ListTile(
                    dense: true,
                    leading: const Icon(Icons.save_outlined),
                    title: Text(pairedSettingsLabel(context, 'nextLiveBoundarySaved')),
                    subtitle: Text(
                      '${pairedSettingsLabel(context, 'nextLiveBoundarySince')} '
                      '${OmiDuration.offset(preview.boundarySeconds)}',
                    ),
                    trailing: view.library == null ? null : const Icon(Icons.chevron_right),
                    onTap: view.library == null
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
                Expanded(
                  child: _Transcript(
                    lines: preview.lines,
                    contentVersion: preview.contentVersion,
                    withdrawn: preview.withdrawnText,
                  ),
                ),
                if (recording)
                  Padding(
                    padding: const EdgeInsets.symmetric(horizontal: OmiSpacing.sm),
                    child: Row(
                      key: const ValueKey('next-live-actions'),
                      mainAxisAlignment: MainAxisAlignment.end,
                      mainAxisSize: MainAxisSize.max,
                      children: [
                        ...?view.captureControls?.call(context),
                        IconButton(
                          key: const ValueKey('next-live-stop'),
                          tooltip: l.stopRecording,
                          onPressed: _stopping ? null : _stop,
                          icon: const Icon(Icons.stop),
                        ),
                      ],
                    ),
                  ),
              ],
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
  final ordinals = <String, int>{};

  @override
  Widget build(BuildContext context) {
    final lines = widget.lines;
    final withdrawn = widget.withdrawn;
    if (lines.isEmpty && withdrawn == null) return const SizedBox.shrink();
    final committed = <TranscriptSegment>[];
    final drafts = <NextPreviewLine>[];
    var unknownSpeaker = false;
    for (final line in lines) {
      if (line.isDraft) {
        drafts.add(line);
        continue;
      }
      final speaker = line.speaker ?? '';
      unknownSpeaker |= speaker.isEmpty;
      committed.add(
        TranscriptSegment(
          id: line.id,
          text: line.text,
          speaker: speaker,
          speakerId: speaker.isEmpty ? -1 : ordinals.putIfAbsent(speaker, () => ordinals.length),
          isUser: false,
          personId: null,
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
                      withdrawn == null ? context.l10n.preview : pairedSettingsLabel(context, 'nextLiveWithdrawn'),
                      style: OmiType.subhead.copyWith(color: accent.of(context)),
                    ),
                    if (withdrawn != null) Text(withdrawn, style: OmiType.body),
                    for (final line in drafts) ...[
                      Text(line.text, style: OmiType.body),
                      for (final translation in line.translations.values)
                        Text(translation, style: OmiType.subhead.copyWith(color: OmiColors.textSecondary)),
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
  const _TranslationSettings({required this.preview, required this.change});
  final NextLivePreview preview;
  final void Function(String target, String other) change;

  @override
  Widget build(BuildContext context) {
    final localeCode = Localizations.localeOf(context).languageCode;
    return SafeArea(
      child: ListenableBuilder(
        listenable: preview,
        builder: (context, _) {
          final target = preview.targetLanguage;
          final other = preview.otherLanguage;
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
          return SingleChildScrollView(
            padding: const EdgeInsets.all(OmiSpacing.md),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                if (target.isNotEmpty &&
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
                Text(pairedSettingsLabel(context, 'liveTranslationTargetLanguage'), style: OmiType.headline),
                _LanguageChoice(
                  key: const ValueKey('next-live-target'),
                  value: target,
                  options: options,
                  codes: codes,
                  title: pairedSettingsLabel(context, 'liveTranslationTargetLanguage'),
                  onSelected: (code) => change(code, code.isEmpty || code == other ? '' : other),
                ),
                if (target.isNotEmpty) ...[
                  Text(pairedSettingsLabel(context, 'liveTranslationBidirectional'), style: OmiType.headline),
                  Text(pairedSettingsLabel(context, 'liveTranslationPairHelp')),
                  _LanguageChoice(
                    key: const ValueKey('next-live-other'),
                    value: other,
                    options: options,
                    codes: codes.where((code) => code != target).toList(),
                    title: pairedSettingsLabel(context, 'liveTranslationBidirectional'),
                    onSelected: (code) => change(target, code),
                  ),
                ],
              ],
            ),
          );
        },
      ),
    );
  }
}

class _LanguageChoice extends StatelessWidget {
  const _LanguageChoice({
    super.key,
    required this.value,
    required this.options,
    required this.codes,
    required this.title,
    required this.onSelected,
  });
  final String value;
  final Map<String, String> options;
  final List<String> codes;
  final String title;
  final ValueChanged<String> onSelected;

  String _name(String code) {
    final native = LocaleProvider.getDisplayName(Locale(code));
    return native == code ? options[code]! : native;
  }

  @override
  Widget build(BuildContext context) => ListTile(
    contentPadding: EdgeInsets.zero,
    title: Text(value.isEmpty ? context.l10n.off : _name(value)),
    trailing: const Icon(Icons.expand_more),
    onTap: () async {
      var query = '';
      final selected = await Navigator.of(context).push<String>(
        MaterialPageRoute(
          builder: (context) => StatefulBuilder(
            builder: (context, refresh) {
              final l = context.l10n;
              final matches = codes.where(
                (code) => '$code ${options[code]} ${_name(code)}'.toLowerCase().contains(query),
              );
              final visible = [if (query.isEmpty || l.off.toLowerCase().contains(query)) '', ...matches];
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
                                    title: Text(code.isEmpty ? l.off : _name(code)),
                                    subtitle: code.isEmpty ? null : Text(code),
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
      if (context.mounted && selected != null) onSelected(selected);
    },
  );
}
