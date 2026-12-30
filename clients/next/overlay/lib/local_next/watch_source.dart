import 'package:flutter/material.dart';
import 'package:omi/ui/format/omi_duration.dart';
import 'package:omi/utils/l10n_extensions.dart';

import 'accents.dart';
import 'live_view.dart';
import 'next_panel.dart';
import 'paired_library.dart';
import 'settings_labels.dart';
import 'watch_device.dart';
import 'watch_recordings.dart';

/// The archive uses a compact source row. The Watch inbox adds controls and
/// local storage statistics without requiring a library or a server key.
class WatchSource extends StatelessWidget {
  const WatchSource({super.key, required this.inbox, required this.serverName, this.openInbox, this.picker = false});

  final WatchRecordings inbox;
  final String serverName;
  final VoidCallback? openInbox;
  final bool picker;
  WatchDevice get device => inbox.device;

  String _status(BuildContext context, WatchState? state) {
    String label(String key) => pairedSettingsLabel(context, key);
    switch (inbox.pairing) {
      case WatchPairing.checking:
        return label('watchConnecting');
      case WatchPairing.unsupported:
        return label('watchUnsupported');
      case WatchPairing.unpaired:
        return label('watchPair');
      case WatchPairing.unconfirmed:
        return label('watchInstall');
      case WatchPairing.installed:
        break;
    }
    if (device.failed && !device.confirmed) return label('watchControlsFailed');
    if (!device.reachable) return label('watchOpenApp');
    if (device.linkIssue) return label('watchLinkIssue');
    if (!device.ready || state == null) return label('watchChecking');
    if (device.requested || state.phase == WatchPhase.requesting) return label('watchStartPending');
    if (state.recording) {
      final action = label(state.paused ? 'watchPausedNow' : 'watchRecordingNow');
      return '$action · ${OmiDuration.offset(device.seconds)}';
    }
    return label(state.phase == WatchPhase.saving ? 'watchSavingNow' : 'watchAvailable');
  }

  String _lastSeen(BuildContext context, WatchState state) {
    final stamp = DateTime.fromMillisecondsSinceEpoch(state.timestamp);
    final date = MaterialLocalizations.of(context).formatMediumDate(stamp);
    final time = TimeOfDay.fromDateTime(stamp).format(context);
    return "${pairedSettingsLabel(context, 'watchLastSeen')} · $date · $time";
  }

  String? _liveHint(BuildContext context, WatchState current) {
    String label(String key) => pairedSettingsLabel(context, key);
    final library = inbox.library;
    if (!current.allowLive) return label('watchLiveOnly');
    if (library == null) return label('watchConnect');
    if (!library.verified ||
        !library.ownerChange.permitsCapture ||
        library.connection.value == NextServerConnection.invalid ||
        library.connection.value == NextServerConnection.rejected) {
      return label('watchVerify').replaceAll('{server}', serverName);
    }
    if (!library.watchLive) return label('watchLiveUpgrade');
    if (library.watchLiveStatus == 'disabled') return label('watchLiveEnable');
    if (current.paused) return label('watchLiveResume');
    return null;
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: Listenable.merge([inbox, device]),
    builder: (context, _) {
      final compact = openInbox != null;
      final showSource = switch (inbox.pairing) {
        WatchPairing.installed || WatchPairing.unconfirmed => true,
        WatchPairing.checking => inbox.items.isNotEmpty,
        WatchPairing.unpaired || WatchPairing.unsupported => false,
      };
      if (compact && !showSource) return const SizedBox.shrink();
      String label(String key) => pairedSettingsLabel(context, key);
      final state = device.state;
      final active = state != null && state.recording && device.ready;
      final accent = active && !state.paused
          ? NextAccent.red
          : device.ready
          ? NextAccent.teal
          : NextAccent.slate;
      final hint = active ? _liveHint(context, state) : null;
      final library = inbox.library;
      final showLive =
          !picker &&
          state != null &&
          state.recording &&
          library != null &&
          device.preview != null &&
          (active && hint == null || device.viewing);
      final style = Theme.of(context).textTheme;
      final status = _status(context, state);
      final charge = state?.battery;
      final narrow = MediaQuery.sizeOf(context).width < MediaQuery.textScalerOf(context).scale(345);
      final title = Wrap(
        spacing: 8,
        crossAxisAlignment: WrapCrossAlignment.center,
        children: [
          Text('Apple Watch', style: style.titleSmall),
          if (charge != null && device.ready)
            Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(
                  state!.charging ? Icons.battery_charging_full : Icons.battery_std,
                  size: 14,
                  semanticLabel: state.charging ? label('watchCharging') : null,
                ),
                Text('$charge%', style: style.bodySmall),
              ],
            ),
        ],
      );
      Widget header([Widget? live]) => InkWell(
        key: const ValueKey('watch-source'),
        onTap: openInbox,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
          child: Row(
            spacing: 10,
            children: [
              DecoratedBox(
                decoration: BoxDecoration(color: accent.tint(context), borderRadius: BorderRadius.circular(10)),
                child: Padding(
                  padding: const EdgeInsets.all(8),
                  child: Icon(Icons.watch_outlined, color: accent.of(context), size: 20),
                ),
              ),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    title,
                    Text(
                      status,
                      style: style.bodySmall?.copyWith(
                        color: accent.of(context),
                        fontFeatures: const [FontFeature.tabularFigures()],
                      ),
                    ),
                  ],
                ),
              ),
              if (live != null && !narrow) live,
              if (compact) const Icon(Icons.chevron_right, size: 18),
            ],
          ),
        ),
      );
      if (picker) return header();
      if (compact) {
        // Keep the Live route owner mounted when the button wraps below the
        // title in Split View or at larger accessibility text sizes.
        Widget card([Widget? live]) => Padding(
          padding: const EdgeInsets.fromLTRB(16, 8, 16, 0),
          child: NextPanel(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                header(live),
                if (live != null && narrow) Padding(padding: const EdgeInsets.fromLTRB(12, 0, 12, 10), child: live),
              ],
            ),
          ),
        );
        return showLive ? _live(library, state, wrap: card) : card();
      }
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          header(),
          if (inbox.pairing == WatchPairing.installed)
            Padding(
              padding: const EdgeInsets.fromLTRB(14, 0, 14, 12),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                spacing: 8,
                children: [
                  if (active || showLive)
                    Wrap(
                      spacing: 8,
                      runSpacing: 6,
                      crossAxisAlignment: WrapCrossAlignment.center,
                      children: [
                        _pause(context, state.id!),
                        if (showLive) _live(library, state),
                        OutlinedButton.icon(
                          key: const ValueKey('watch-stop'),
                          style: OutlinedButton.styleFrom(foregroundColor: NextAccent.red.of(context)),
                          onPressed: device.busy || !device.ready
                              ? null
                              : () => device.control('stop', recording: state.id),
                          icon: const Icon(Icons.stop),
                          label: Text(context.l10n.stop),
                        ),
                      ],
                    )
                  else if (device.ready && state?.canStart == true)
                    FilledButton.icon(
                      key: const ValueKey('watch-request'),
                      onPressed: device.busy || device.requested ? null : () => device.control('requestStart'),
                      icon: const Icon(Icons.mic_outlined),
                      label: Text(label('watchStart')),
                    ),
                  if (state != null)
                    Text(
                      [
                        if (!device.ready) _lastSeen(context, state),
                        if (active && state.startBattery != null)
                          label('watchBatteryAtStart').replaceAll('{charge}', '${state.startBattery}%'),
                        if (active && state.dimmed > 0)
                          label('watchDimmed').replaceAll('{time}', OmiDuration.offset(state.dimmed)),
                        label(
                          'watchLibraryStats',
                        ).replaceAll('{count}', '${state.files}').replaceAll('{size}', _size(state.bytes)),
                        if (state.pending != 0) label('watchPendingStats').replaceAll('{count}', '${state.pending}'),
                        label('watchPhoneStats').replaceAll('{count}', '${inbox.items.length}'),
                      ].join('\n'),
                      style: style.bodySmall,
                    )
                  else
                    Text(label('watchIntro'), style: style.bodySmall),
                  if (device.failed && device.confirmed) Text(label('watchControlsFailed'), style: style.bodySmall),
                  if (hint != null && !device.viewing)
                    Text(hint, style: style.bodySmall)
                  else if (active && !device.viewing && library?.watchLiveStatus == 'busy')
                    Text(label('watchLiveBusy'), style: style.bodySmall)
                  else if (active && !device.viewing && library?.watchLiveStatus == 'unavailable')
                    Text(label('watchLiveOffline'), style: style.bodySmall),
                ],
              ),
            ),
        ],
      );
    },
  );

  String _size(int bytes) =>
      bytes < 1000000 ? '${(bytes / 1000).ceil()} KB' : '${(bytes / 1000000).toStringAsFixed(1)} MB';

  Widget _pause(BuildContext context, String recording) {
    final paused = device.state?.paused == true;
    return IconButton.outlined(
      key: const ValueKey('watch-pause'),
      tooltip: paused ? context.l10n.resume : context.l10n.pause,
      onPressed: device.busy || !device.ready
          ? null
          : () => device.control(paused ? 'resume' : 'pause', recording: recording),
      icon: Icon(paused ? Icons.play_arrow : Icons.pause),
    );
  }

  Widget _live(PairedLibrary library, WatchState state, {Widget Function(Widget)? wrap}) => LocalNextLiveButton(
    preview: device.preview!,
    capture: device,
    library: library,
    serverLabel: serverName,
    isRecording: () => device.viewing,
    canStop: () => device.ready && !device.busy && device.state?.id == state.id,
    inputNotice: (context) {
      if (device.failed) return pairedSettingsLabel(context, 'watchControlsFailed');
      if (!device.ready && !device.receiving) return pairedSettingsLabel(context, 'watchLiveRejoin');
      if (device.state?.paused == true) return pairedSettingsLabel(context, 'watchLiveResume');
      if (!device.receiving) return pairedSettingsLabel(context, 'watchLiveWait');
      return null;
    },
    recordingTime: (context) =>
        Text('Apple Watch · ${OmiDuration.offset(device.seconds)}', style: Theme.of(context).textTheme.bodySmall),
    captureControls: (context) => [_pause(context, state.id!)],
    onStop: () => device.control('stop', recording: state.id),
    launcher: (context, open) {
      final button = FilledButton(
        key: const ValueKey('watch-live'),
        onPressed: device.viewing
            ? null
            : () async {
                String label(String key) => pairedSettingsLabel(context, key);
                final consent = await showDialog<bool>(
                  context: context,
                  builder: (context) => AlertDialog(
                    title: Text(label('watchLiveTitle')),
                    content: SingleChildScrollView(
                      child: Text(label('watchLiveConsent').replaceAll('{server}', serverName)),
                    ),
                    actions: [
                      TextButton(onPressed: () => Navigator.pop(context, false), child: Text(context.l10n.cancel)),
                      FilledButton(onPressed: () => Navigator.pop(context, true), child: Text(label('watchLive'))),
                    ],
                  ),
                );
                if (consent != true || !context.mounted) return;
                if (!device.view(state.id!, library)) {
                  ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(label('watchLiveStale'))));
                  return;
                }
                try {
                  await open();
                } finally {
                  device.leave();
                }
              },
        child: Text(openInbox == null ? pairedSettingsLabel(context, 'watchLive') : 'Live'),
      );
      return wrap?.call(button) ?? button;
    },
  );
}
