import 'dart:async';

import 'package:flutter/material.dart';

import 'package:omi/utils/l10n_extensions.dart';

import 'paired_library.dart';
import 'settings_labels.dart';
import 'voice_profiles_page.dart';

class VoiceIndexPage extends StatefulWidget {
  const VoiceIndexPage({super.key, required this.library});
  final PairedLibrary library;

  @override
  State<VoiceIndexPage> createState() => _VoiceIndexPageState();
}

class _VoiceIndexPageState extends State<VoiceIndexPage> {
  Map<String, dynamic>? status;
  bool busy = false;
  String? errorKey;
  Timer? timer;

  @override
  void initState() {
    super.initState();
    unawaited(refresh());
  }

  @override
  void dispose() {
    timer?.cancel();
    super.dispose();
  }

  Future<void> refresh({bool start = false}) async {
    if (busy) return;
    timer?.cancel();
    setState(() {
      busy = true;
      errorKey = null;
    });
    try {
      final result = await widget.library.voiceIndex(start: start);
      if (!mounted) return;
      if (!const {'idle', 'running', 'completed', 'failed'}.contains(result['status'])) {
        throw VoiceProfileFailure.unavailable;
      }
      setState(() => status = result);
      if (result['status'] == 'running') {
        timer = Timer(const Duration(seconds: 5), () => refresh());
      }
    } catch (error) {
      if (mounted) {
        setState(() {
          status = null;
          errorKey = start && error == VoiceProfileFailure.stale ? 'voiceNoProfiles' : 'voiceUnavailable';
        });
      }
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(title: Text(pairedSettingsLabel(context, 'voiceIndex'))),
    body: ListView(
      padding: const EdgeInsets.all(16),
      children: [
        if (errorKey case final key?) ...[
          Semantics(liveRegion: true, child: Text(pairedSettingsLabel(context, key))),
          if (key == 'voiceNoProfiles')
            FilledButton(
              onPressed: () async {
                await Navigator.of(
                  context,
                ).push<void>(MaterialPageRoute(builder: (_) => VoiceProfilesPage(library: widget.library)));
                if (mounted) await refresh();
              },
              child: Text(pairedSettingsLabel(context, 'voiceAddSamples')),
            ),
          OutlinedButton(onPressed: refresh, child: Text(context.l10n.refresh)),
        ],
        if (status != null) ...[
          for (final row in [
            ('voiceIndexStatus', 'status'),
            ('voiceIndexScanned', 'scanned'),
            ('voiceIndexCompleted', 'completed'),
            ('voiceIndexFailed', 'failed'),
          ])
            ListTile(
              title: Text(pairedSettingsLabel(context, row.$1)),
              trailing: Text(
                row.$2 == 'status'
                    ? pairedSettingsLabel(context, 'voiceIndexState_${status![row.$2]}')
                    : '${status![row.$2] ?? 0}',
              ),
            ),
        ],
        if (busy) const LinearProgressIndicator(),
        if (status != null && status!['status'] != 'running')
          FilledButton(
            onPressed: busy ? null : () => refresh(start: true),
            child: Text(pairedSettingsLabel(context, 'voiceIndexStart')),
          ),
      ],
    ),
  );
}
