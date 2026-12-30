import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:omi/l10n/app_localizations.dart';
import 'package:omi/local_next/processing.dart';
import 'package:omi/local_next/processing_page.dart';

Map<String, dynamic> _profile(String id, String stage, String name, int configurationRevision) => {
  'id': id,
  'stage': stage,
  'name': name,
  'kind': 'external',
  'configuration_revision': configurationRevision,
};

Map<String, dynamic> _state({int revision = 7, bool switched = false, bool textStages = true}) {
  final live = _profile('live-primary', 'live', 'Live primary', 2);
  final second = _profile('live-second', 'live', 'Live secondary', 1);
  final stt = _profile('stt', 'stt', 'Final engine', 1);
  final summary = _profile('text', 'summary', 'Text engine', 1);
  return {
    'revision': revision,
    'profiles': [live, second, stt, if (textStages) summary],
    'effective': {
      'live': switched ? second : {...live, 'configuration_revision': 1},
      'stt': stt,
      'diarization': null,
      if (textStages) 'summary': summary,
      if (textStages) 'translation': {...summary, 'stage': 'translation', 'inherited_from': 'summary'},
    },
  };
}

Future<void> _open(WidgetTester tester, NextProcessingClient client, ValueNotifier<bool> recording) async {
  await tester.pumpWidget(
    MaterialApp(
      localizationsDelegates: AppLocalizations.localizationsDelegates,
      supportedLocales: AppLocalizations.supportedLocales,
      home: LocalNextProcessingPage(
        client: client,
        serverLabel: 'fixture.local',
        capture: recording,
        isRecording: () => recording.value,
      ),
    ),
  );
  await tester.pumpAndSettle();
}

Future<void> _selectLive(WidgetTester tester) async {
  await tester.tap(find.text('Live secondary').last);
  await tester.pumpAndSettle();
}

void main() {
  testWidgets('checks inactive cards without selecting or saving, expires evidence and applies Off and back', (
    tester,
  ) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(390, 844);
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final recording = ValueNotifier(true);
    addTearDown(recording.dispose);
    final primary = {..._profile('a', 'live', 'Current', 1), 'can_probe_saved': true};
    final other = {..._profile('b', 'live', 'Candidate', 2), 'can_probe_saved': true};
    final legacy = {
      ..._profile('c', 'live', 'Editable', 3),
      'can_edit': true,
      'settings': {'url': 'wss://test.example/asr'},
      'has_key': true,
    };
    final cards = [primary, other, legacy];
    var revision = 5;
    String? applied = 'a';
    final checks = <Map<String, dynamic>>[];
    final changes = <String?>[];
    Map<String, dynamic> read() => {
      'profiles': cards,
      'revision': revision,
      'effective': {'live': cards.where((p) => p['id'] == applied).firstOrNull},
    };
    final client = NextProcessingClient(
      read: () async => read(),
      activatePrepared: (body) async {
        expect(body['revision'], revision++);
        changes.add(applied = body['id'] as String?);
        return read();
      },
      draftRequest: (op, body, id) async {
        expect(op, NextDraftOperation.probe);
        checks.add(body);
        return {
          'state': body.containsKey('profile') ? 'unavailable' : 'ready',
          'latency_ms': 14,
          'message': 'internal response must stay private',
        };
      },
    );
    await _open(tester, client, recording);
    Future<void> tap(Finder target) async {
      await tester.ensureVisible(target);
      await tester.tap(target);
      await tester.pumpAndSettle();
    }

    final apply = find.byKey(const ValueKey('next-live-confirm'));
    await tap(find.byKey(const ValueKey('next-probe-b')));
    expect(checks.single, {'id': 'b', 'revision': 5});
    expect(find.textContaining('Ready · 14 ms'), findsOneWidget);
    expect(apply, findsNothing);
    await tap(find.byKey(const ValueKey('next-probe-c')));
    expect(checks.last.keys, ['profile']);
    expect(checks.last['profile']['id'], 'c');
    expect(find.textContaining('Server unavailable'), findsOneWidget);
    expect(find.textContaining('private'), findsNothing);
    expect(find.text('Active · Current'), findsOneWidget);
    expect(changes, isEmpty);
    await tester.pump(const Duration(minutes: 3));
    expect(find.textContaining('14 ms'), findsNothing);
    await tap(find.text('Candidate'));
    expect(find.textContaining('locked during capture'), findsOneWidget);
    expect(tester.widget<FilledButton>(apply).onPressed, isNull);
    recording.value = false;
    await tester.pumpAndSettle();
    await tap(apply);
    expect(find.text('Active · Candidate'), findsOneWidget);
    await tap(find.text('Off'));
    expect(find.textContaining('Live text will stop'), findsOneWidget);
    await tap(apply);
    expect(find.text('Active · Off'), findsOneWidget);
    await tap(find.text('Current'));
    await tap(apply);
    expect(find.text('Active · Current'), findsOneWidget);
    expect(changes, ['b', null, 'a']);
  });

  testWidgets('long Russian choices remain reachable at double text size and stale checks require refresh', (
    tester,
  ) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(320, 640);
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final profile = {
      ..._profile('test', 'live', 'Распознавание русской речи с разделением голосов участников', 1),
      'can_probe_saved': true,
    };
    final client = NextProcessingClient(
      read: () async => {
        'profiles': [profile],
        'revision': 4,
        'effective': {'live': null},
      },
      activatePrepared: (_) => throw StateError('Unexpected write'),
      draftRequest: (operation, body, id) async => throw NextProcessingFailure.conflict,
    );
    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData.dark(),
        locale: const Locale('ru'),
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        builder: (context, child) => MediaQuery(
          data: MediaQuery.of(context).copyWith(textScaler: const TextScaler.linear(2)),
          child: child!,
        ),
        home: LocalNextProcessingPage(client: client, serverLabel: 'Тестовый сервер', isRecording: () => false),
      ),
    );
    await tester.pumpAndSettle();
    final check = find.text('Проверить');
    await tester.scrollUntilVisible(check.hitTestable(), 220);
    await tester.pumpAndSettle();
    expect(check.hitTestable(), findsOneWidget);
    await tester.tap(check);
    await tester.pumpAndSettle();
    expect(find.textContaining('Настройки изменились'), findsOneWidget);
    expect(check, findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('shared summary templates can be created with an explicit default and saved against their revision', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(900, 1100);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final recording = ValueNotifier(false);
    addTearDown(recording.dispose);
    final writes = <Map<String, dynamic>>[];
    final client = NextProcessingClient(
      read: () async => _state(),
      activatePrepared: (_) async => throw StateError('Unexpected provider change'),
      summaryTemplatesRequest: (body) async {
        if (body != null) {
          writes.add(body);
          if (writes.length == 1) throw NextProcessingFailure.conflict;
          return {...body, 'revision': 11};
        }
        return {
          'revision': writes.isEmpty ? 9 : 10,
          'default_template_id': 'standard',
          'templates': [
            {'id': 'standard', 'name': 'Standard recap', 'prompt': 'Summarize accurately.'},
          ],
        };
      },
    );
    await _open(tester, client, recording);
    final link = find.text('Summary Template');
    await tester.tap(link);
    await tester.pumpAndSettle();
    expect(find.widgetWithText(ListTile, 'Standard recap'), findsOneWidget);
    final fields = find.byType(TextField);
    final save = find.widgetWithText(FilledButton, 'Save Changes');
    Future<void> enterDraft() async {
      await tester.tap(find.text('Add'));
      await tester.pumpAndSettle();
      await tester.enterText(fields.first, 'Decisions');
      await tester.enterText(fields.last, 'List decisions and owners.');
      await tester.ensureVisible(find.byType(SwitchListTile));
      await tester.tap(find.byType(SwitchListTile));
      await tester.pumpAndSettle();
      await tester.ensureVisible(save);
    }

    await enterDraft();
    expect(writes, isEmpty);
    await tester.tap(save);
    await tester.pumpAndSettle();
    expect(writes.single['revision'], 9);
    expect(tester.widget<FilledButton>(save).onPressed, isNull);
    await tester.tap(find.byTooltip('Refresh'));
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.text('Add'));
    await enterDraft();
    await tester.tap(save);
    await tester.pumpAndSettle();
    final saved = writes.last;
    expect(saved['revision'], 10);
    final row = (saved['templates'] as List).last as Map;
    expect(row['name'], 'Decisions');
    expect(row['prompt'], 'List decisions and owners.');
    expect(saved['default_template_id'], row['id']);
  });

  testWidgets('the first saved edit of an imported profile can be applied', (tester) async {
    final recording = ValueNotifier(false);
    addTearDown(recording.dispose);
    final original = _profile('current-live', 'live', 'Imported', 0)..remove('configuration_revision');
    final saved = {...original, 'configuration_revision': 1, 'name': 'Edited'};
    Map<String, dynamic> read(bool applied) => {
      'revision': applied ? 2 : 1,
      'profiles': [saved],
      'effective': {'live': applied ? saved : original},
    };
    final client = NextProcessingClient(
      read: () async => read(false),
      activatePrepared: (body) async {
        expect(body, {'revision': 1, 'id': 'current-live', 'stage': 'live'});
        return read(true);
      },
    );
    await _open(tester, client, recording);
    expect(find.text('Active · Imported'), findsOneWidget);
    final apply = find.byKey(const ValueKey('next-live-confirm'));
    await tester.tap(apply);
    await tester.pumpAndSettle();
    expect(find.text('Active · Edited'), findsOneWidget);
    expect(apply, findsNothing);
  });

  testWidgets('an in-flight Apply cannot be mistaken for a recording', (tester) async {
    final recording = ValueNotifier(false);
    addTearDown(recording.dispose);
    var held = false;
    final pending = Completer<Map<String, dynamic>>();
    final client = NextProcessingClient(
      read: () async => _state(),
      permitsActivation: () => !held,
      activatePrepared: (_) {
        held = true;
        return pending.future;
      },
    );
    await _open(tester, client, recording);
    await _selectLive(tester);
    await tester.tap(find.byKey(const ValueKey('next-live-confirm')));
    await tester.pump();
    expect(held, isTrue);
    expect(find.textContaining('locked during capture'), findsNothing);
    held = false;
    pending.complete(_state(revision: 8, switched: true));
    await tester.pumpAndSettle();
    expect(find.text('Active · Live secondary'), findsOneWidget);
  });

  testWidgets('prepared selection remains a draft until recording stops and the owner explicitly confirms', (
    tester,
  ) async {
    final recording = ValueNotifier(false);
    addTearDown(recording.dispose);
    final writes = <Map<String, dynamic>>[];
    final client = NextProcessingClient(
      read: () async => _state(),
      activatePrepared: (body) async {
        writes.add(body);
        return _state(revision: 8, switched: true);
      },
    );
    await _open(tester, client, recording);
    expect(find.text('Active · Live primary'), findsOneWidget);
    expect(find.textContaining('Saved changes are not active'), findsOneWidget);
    await _selectLive(tester);
    expect(writes, isEmpty);
    expect(find.text('Active · Live primary'), findsOneWidget);
    final apply = find.byKey(const ValueKey('next-live-confirm'));
    recording.value = true;
    await tester.pump();
    expect(tester.widget<FilledButton>(apply).onPressed, isNull);
    recording.value = false;
    await tester.pump();
    await tester.tap(apply);
    await tester.pumpAndSettle();
    expect(writes, [
      {'revision': 7, 'stage': 'live', 'id': 'live-second'},
    ]);
    expect(find.text('Active · Live secondary'), findsOneWidget);
    final translation = find.byKey(const ValueKey('next-translation-active'));
    await tester.scrollUntilVisible(translation, 360);
    expect(find.text('Default · Summary'), findsOneWidget);
    expect(find.byKey(const ValueKey('next-summary-confirm')), findsNothing);
    expect(find.byKey(const ValueKey('next-translation-confirm')), findsNothing);
  });

  testWidgets('an unsupported server can be refreshed and an uncertain change requires a new read', (tester) async {
    final recording = ValueNotifier(false);
    addTearDown(recording.dispose);
    var reads = 0;
    var writes = 0;
    final client = NextProcessingClient(
      read: () async {
        reads++;
        if (reads == 1) throw NextProcessingFailure.unsupported;
        return _state(revision: reads > 2 ? 8 : 7, switched: reads > 2, textStages: false);
      },
      activatePrepared: (_) async {
        writes++;
        throw NextProcessingFailure.indeterminate;
      },
    );
    await _open(tester, client, recording);
    expect(find.textContaining('Update the paired server'), findsOneWidget);
    await tester.tap(find.byTooltip('Refresh'));
    await tester.pumpAndSettle();
    await _selectLive(tester);
    await tester.tap(find.byKey(const ValueKey('next-live-confirm')));
    await tester.pumpAndSettle();
    expect(find.textContaining('may have applied the change'), findsOneWidget);
    expect(find.byKey(const ValueKey('next-live-confirm')), findsNothing);
    expect(reads, 2);
    expect(writes, 1);
    await tester.tap(find.byTooltip('Refresh'));
    await tester.pumpAndSettle();
    expect(find.text('Active · Live secondary'), findsOneWidget);
    expect(reads, 3);
    expect(writes, 1);
  });
}
