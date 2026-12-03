import 'dart:async';

import 'package:flutter/material.dart';

import 'paired_library.dart';
import 'settings_labels.dart';

class VoiceIndexPage extends StatefulWidget {
  const VoiceIndexPage({super.key, required this.library});
  final PairedLibrary library;

  @override
  State<VoiceIndexPage> createState() => _VoiceIndexPageState();
}

class _VoiceIndexPageState extends State<VoiceIndexPage> {
  Map<String, dynamic>? status;
  bool busy = false;
  bool failed = false;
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
    setState(() { busy = true; failed = false; });
    try {
      final result = await widget.library.voiceIndex(start: start);
      if (!mounted) return;
      setState(() => status = result);
      timer?.cancel();
      if (result['status'] == 'running') {
        timer = Timer(const Duration(seconds: 5), () => refresh());
      }
    } catch (_) {
      if (mounted) setState(() => failed = true);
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
        if (failed) Text(pairedSettingsLabel(context, 'voiceUnavailable')),
        if (status != null) ...[
          for (final row in [
            ('voiceIndexStatus', 'status'),
            ('voiceIndexScanned', 'scanned'),
            ('voiceIndexCompleted', 'completed'),
            ('voiceIndexFailed', 'failed'),
          ])
            ListTile(title: Text(pairedSettingsLabel(context, row.$1)), trailing: Text(row.$2 == 'status' ? pairedSettingsLabel(context, 'voiceIndexState_${status![row.$2]}') : '${status![row.$2] ?? 0}')),
        ],
        if (busy) const LinearProgressIndicator(),
        FilledButton(
          onPressed: busy ? null : () => refresh(start: true),
          child: Text(pairedSettingsLabel(context, 'voiceIndexStart')),
        ),
      ],
    ),
  );
}
