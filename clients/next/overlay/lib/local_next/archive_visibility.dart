import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:omi/backend/schema/conversation.dart';
import 'package:omi/utils/l10n_extensions.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'recording_page.dart' show recordingPhone;
import 'settings_labels.dart';

class ArchiveVisibility {
  const ArchiveVisibility({
    this.minimumSeconds = 0,
    this.hideWithoutAudio = false,
    this.hideNoSpeech = false,
    this.device,
  });

  final int minimumSeconds;
  final bool hideWithoutAudio;
  final bool hideNoSpeech;
  // Null selects all devices. An empty label selects recordings without device metadata.
  final String? device;
  bool get active => minimumSeconds > 0 || hideWithoutAudio || hideNoSpeech || device != null;

  bool includes(ServerConversation row, {bool cachedAudioFile = false}) {
    if (device != null && recordingPhone(row) != device) return false;
    final local = row.externalIntegration?.localRecording;
    final transcript = row.externalIntegration?.localTranscript;
    final duration = local?['duration_seconds'];
    final hasDuration = duration is num && duration.isFinite && duration >= 0;
    final start = row.startedAt;
    final end = row.finishedAt;
    final seconds = hasDuration
        ? duration
        : start != null && end != null
        ? end.difference(start).inMicroseconds / Duration.microsecondsPerSecond
        : row.transcriptSegments.isEmpty
        ? null
        : row.getDurationInSeconds();
    if (minimumSeconds > 0 && seconds != null && seconds >= 0 && seconds < minimumSeconds) return false;
    if (hideNoSpeech && local?['status'] == 'no_speech') return false;
    final hasAudio =
        transcript != null ||
        row.hasAudio() ||
        cachedAudioFile ||
        (local != null && local['group'] != true && local['results'] == null && local['status'] != 'waiting_for_parts');
    return !hideWithoutAudio || hasAudio;
  }

  static Future<ArchiveVisibility> read(String owner) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final values = prefs.getStringList('next.archive.visibility.$owner');
      if (values != null && (values.length == 3 || values.length == 4)) {
        final seconds = int.tryParse(values.first);
        if (seconds != null && seconds >= 0) {
          return ArchiveVisibility(
            minimumSeconds: seconds,
            hideWithoutAudio: values[1] == '1',
            hideNoSpeech: values[2] == '1',
            device: values.length == 4 ? values[3] : null,
          );
        }
      }
    } on Exception {
      // The library is still usable if device preferences are unavailable.
    }
    return const ArchiveVisibility();
  }

  Future<bool> save(String owner) async =>
      (await SharedPreferences.getInstance()).setStringList('next.archive.visibility.$owner', [
        minimumSeconds.toString(),
        hideWithoutAudio ? '1' : '0',
        hideNoSpeech ? '1' : '0',
        if (device case final selected?) selected,
      ]);
}

class ArchiveVisibilityDialog extends StatefulWidget {
  const ArchiveVisibilityDialog(this.initial, {super.key, required this.devices});
  final ArchiveVisibility initial;
  final List<String> devices;

  @override
  State<ArchiveVisibilityDialog> createState() => _ArchiveVisibilityDialogState();
}

class _ArchiveVisibilityDialogState extends State<ArchiveVisibilityDialog> {
  late final seconds = TextEditingController(text: widget.initial.minimumSeconds.toString());

  @override
  void dispose() {
    seconds.dispose();
    super.dispose();
  }

  late bool noAudio = widget.initial.hideWithoutAudio;
  late bool noSpeech = widget.initial.hideNoSpeech;
  late String? device = widget.initial.device;

  @override
  Widget build(BuildContext context) {
    final labelStyle = Theme.of(context).textTheme.bodySmall?.copyWith(fontWeight: FontWeight.w600);
    final durationLabel = pairedSettingsLabel(context, 'archiveMinimumSeconds');
    final deviceLabel = pairedSettingsLabel(context, 'archiveDevice');
    return AlertDialog(
      insetPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 24),
      actionsPadding: const EdgeInsets.fromLTRB(16, 0, 20, 16),
      title: Text(pairedSettingsLabel(context, 'archiveVisibility')),
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            ExcludeSemantics(child: Text(durationLabel, style: labelStyle)),
            const SizedBox(height: 6),
            Semantics(
              label: durationLabel,
              child: TextField(
                controller: seconds,
                keyboardType: TextInputType.number,
                inputFormatters: [FilteringTextInputFormatter.digitsOnly],
                decoration: const InputDecoration(counterText: ''),
                maxLength: 9,
              ),
            ),
            if (widget.devices.isNotEmpty) ...[
              const SizedBox(height: 16),
              ExcludeSemantics(child: Text(deviceLabel, style: labelStyle)),
              const SizedBox(height: 6),
              Semantics(
                label: deviceLabel,
                child: DropdownButtonFormField<String>(
                  key: const ValueKey('archive-device-filter'),
                  initialValue: device,
                  isExpanded: true,
                  icon: const Icon(Icons.expand_more),
                  itemHeight: null,
                  isDense: false,
                  decoration: const InputDecoration(contentPadding: EdgeInsets.symmetric(horizontal: 14, vertical: 3)),
                  items: [
                    DropdownMenuItem(child: Text(pairedSettingsLabel(context, 'archiveAllDevices'))),
                    for (final label in widget.devices)
                      DropdownMenuItem(
                        value: label,
                        child: Text(
                          label.isEmpty ? pairedSettingsLabel(context, 'archiveUnknownDevice') : label,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                  ],
                  onChanged: (value) => device = value,
                ),
              ),
            ],
            const SizedBox(height: 8),
            SwitchListTile(
              contentPadding: EdgeInsets.zero,
              title: Text(pairedSettingsLabel(context, 'archiveHideWithoutAudio')),
              value: noAudio,
              onChanged: (value) => setState(() => noAudio = value),
            ),
            SwitchListTile(
              contentPadding: EdgeInsets.zero,
              title: Text(pairedSettingsLabel(context, 'archiveHideNoSpeech')),
              value: noSpeech,
              onChanged: (value) => setState(() => noSpeech = value),
            ),
          ],
        ),
      ),
      actions: [
        TextButton(onPressed: () => Navigator.pop(context), child: Text(context.l10n.cancel)),
        FilledButton(
          onPressed: () => Navigator.pop(
            context,
            ArchiveVisibility(
              minimumSeconds: int.tryParse(seconds.text) ?? 0,
              hideWithoutAudio: noAudio,
              hideNoSpeech: noSpeech,
              device: device,
            ),
          ),
          child: Text(context.l10n.save),
        ),
      ],
    );
  }
}
