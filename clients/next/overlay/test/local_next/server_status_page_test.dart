import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:omi/l10n/app_localizations.dart';
import 'package:omi/local_next/paired_library.dart';
import 'package:omi/local_next/server_status_page.dart';
import 'package:omi/services/local_runtime_status_model.dart';

class _StatusPair extends PairedLibrary {
  _StatusPair({this.inheritsSummary = false}) : super('100.64.0.1', List.filled(43, 'A').join());

  final bool inheritsSummary;
  String sttName = 'Profile';
  int summaryRevision = 4;
  bool registryOffline = false;
  bool legacyParakeet = false;
  final pending = <Completer<LocalRuntimeStatus?>>[];

  @override
  Future<Map<String, dynamic>> readProcessing() async => registryOffline
      ? throw LibraryFailure.unavailable
      : {
          'revision': legacyParakeet ? 0 : 1,
          'profiles': [
            {'id': 'stt', 'stage': 'stt', 'name': 'Profile', 'kind': 'openai-compatible'},
            {'id': 'other', 'stage': 'stt', 'name': 'Another model', 'kind': 'openai-compatible'},
            {'id': 'summary', 'stage': 'summary', 'name': 'Summary', 'kind': 'openai-compatible'},
          ],
          'effective': {
            'live': legacyParakeet
                ? {'id': 'local-parakeet-live', 'stage': 'live', 'name': 'On this Mac', 'kind': 'parakeet-local'}
                : {'id': 'live', 'stage': 'live', 'name': 'Remote', 'kind': 'external', 'configuration_revision': 2},
            'stt': {
              'id': 'stt',
              'stage': 'stt',
              'name': sttName,
              'kind': 'openai-compatible',
              'configuration_revision': 4,
              'settings': {'model': 'speech-model'},
            },
            'summary': {
              'id': 'summary',
              'stage': 'summary',
              'name': 'Summary',
              'configuration_revision': summaryRevision,
              'kind': 'openai-compatible',
              'settings': {if (!inheritsSummary) 'model': 'text-model'},
            },
            'translation': {
              'id': inheritsSummary ? 'summary' : 'translation',
              'stage': 'translation',
              'name': inheritsSummary ? 'Summary' : 'Translator',
              'kind': 'openai-compatible',
              if (inheritsSummary) 'inherited_from': 'summary',
              if (inheritsSummary) 'configuration_revision': summaryRevision,
              'settings': {if (!inheritsSummary) 'model': 'separate-translator'},
            },
          },
        };

  @override
  Future<LocalRuntimeStatus?> readRuntimeStatus() {
    final response = Completer<LocalRuntimeStatus?>();
    pending.add(response);
    return response.future;
  }
}

const _active = LocalRuntimeStatus(
  captureState: LocalCaptureState.received,
  audioSeconds: 12,
  framesReceived: 20,
  liveTranscriptState: LocalLiveTranscriptState.streaming,
  transcriptUpdates: 4,
  diarizationState: LocalDiarizationState.labeled,
  labeledSegments: 3,
  stages: {'stt': LocalStageStatus(state: LocalStageState.ready)},
  stagesStale: true,
);

const _idle = LocalRuntimeStatus(
  captureState: LocalCaptureState.idle,
  audioSeconds: 0,
  framesReceived: 0,
  liveTranscriptState: LocalLiveTranscriptState.disabled,
  transcriptUpdates: 0,
  stages: {'summary': LocalStageStatus(state: LocalStageState.unavailable, name: 'Summary', configurationRevision: 4)},
);

void main() {
  testWidgets('server diagnostics poll on the visible foreground route and disregard background replies', (
    tester,
  ) async {
    final library = _StatusPair();
    final navigator = GlobalKey<NavigatorState>();
    addTearDown(library.close);
    await tester.pumpWidget(
      MaterialApp(
        navigatorKey: navigator,
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: NextServerStatusPage(library: library, serverName: 'Test server'),
      ),
    );
    expect(library.pending, hasLength(1));
    library.pending.single.complete(_active);
    await tester.pumpAndSettle();
    expect(find.text('Test server'), findsOneWidget);
    expect(find.text('12 seconds'), findsOneWidget);
    expect(find.text('Segments with speaker labels: 3'), findsOneWidget);
    expect(tester.widget<Text>(find.byKey(const ValueKey('next-server-stage-stt'))).data, 'speech-model');
    expect(tester.widget<Icon>(find.byKey(const ValueKey('next-server-status-stt'))).icon, Icons.help_outline);
    expect(tester.widget<Icon>(find.byKey(const ValueKey('next-server-status-live'))).icon, Icons.check_circle);
    expect(find.text('Model Ready'), findsNothing);

    await tester.pump(const Duration(seconds: 5));
    expect(library.pending, hasLength(2));
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
    library.pending[1].complete(_idle);
    await tester.pump(const Duration(seconds: 10));
    expect(library.pending, hasLength(2));
    expect(find.text('No active audio stream'), findsNothing);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pump();
    expect(library.pending, hasLength(3));
    library.pending[2].complete(_idle);
    await tester.pumpAndSettle();
    expect(find.text('No active audio stream'), findsOneWidget);
    expect(find.text('Segments with speaker labels: 0'), findsOneWidget);
    expect(tester.widget<Icon>(find.byKey(const ValueKey('next-server-status-summary'))).icon, Icons.error);
    expect(tester.widget<Icon>(find.byKey(const ValueKey('next-server-status-translation'))).icon, Icons.help_outline);
    expect(find.text('12 seconds'), findsNothing);

    unawaited(navigator.currentState!.push(MaterialPageRoute<void>(builder: (_) => const Scaffold())));
    await tester.pumpAndSettle();
    await tester.pump(const Duration(seconds: 10));
    expect(library.pending, hasLength(3));
    navigator.currentState!.pop();
    await tester.pump();
    expect(library.pending, hasLength(4));
    library.pending[3].complete(_idle);
    await tester.pumpAndSettle();
  });

  testWidgets('the default local Parakeet worker can be ready before the registry exists', (tester) async {
    final library = _StatusPair()..legacyParakeet = true;
    addTearDown(library.close);
    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: NextServerStatusPage(library: library, serverName: 'Test server'),
      ),
    );
    library.pending.single.complete(
      const LocalRuntimeStatus(
        captureState: LocalCaptureState.idle,
        audioSeconds: 0,
        framesReceived: 0,
        liveTranscriptState: LocalLiveTranscriptState.ready,
        transcriptUpdates: 0,
      ),
    );
    await tester.pumpAndSettle();
    expect(tester.widget<Icon>(find.byKey(const ValueKey('next-server-status-live'))).icon, Icons.check_circle);
  });

  testWidgets('an idle relay cannot certify an unavailable or unverified remote Live service', (tester) async {
    final library = _StatusPair();
    addTearDown(library.close);
    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: NextServerStatusPage(library: library, serverName: 'Test server'),
      ),
    );
    final first = DateTime(2026, 1, 1);
    for (final (state, revision, icon, offset) in [
      (LocalStageState.unavailable, null, Icons.help_outline, 0),
      // A later timestamp can still be a delayed observation of the previous URL.
      (LocalStageState.unavailable, null, Icons.help_outline, 60),
      (LocalStageState.ready, null, Icons.help_outline, 90),
      (LocalStageState.unavailable, 2, Icons.error, 120),
      (LocalStageState.ready, 1, Icons.help_outline, 180),
      (LocalStageState.available, 2, Icons.info_outline, 240),
      (LocalStageState.ready, 2, Icons.check_circle, 300),
    ]) {
      library.pending.last.complete(
        LocalRuntimeStatus(
          captureState: LocalCaptureState.idle,
          audioSeconds: 0,
          framesReceived: 0,
          liveTranscriptState: LocalLiveTranscriptState.ready,
          transcriptUpdates: 0,
          stagesCheckedAt: first.add(Duration(seconds: offset)),
          stages: {'live': LocalStageStatus(state: state, configurationRevision: revision, name: 'Remote')},
        ),
      );
      await tester.pumpAndSettle();
      expect(tester.widget<Icon>(find.byKey(const ValueKey('next-server-status-live'))).icon, icon);
      await tester.pump(const Duration(seconds: 5));
    }
  });

  testWidgets('an older server offers a manual retry without repeated requests', (tester) async {
    final library = _StatusPair();
    addTearDown(library.close);
    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: NextServerStatusPage(library: library, serverName: 'Test server'),
      ),
    );
    library.pending.single.complete(null);
    await tester.pumpAndSettle();
    expect(find.text('This server does not provide diagnostics.'), findsOneWidget);
    await tester.pump(const Duration(seconds: 15));
    expect(library.pending, hasLength(1));
    await tester.tap(find.byTooltip('Refresh'));
    expect(library.pending, hasLength(2));
    library.pending.last.complete(null);
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('next-server-service-stt')));
    await tester.pumpAndSettle();
    library.sttName = 'New provider';
    await tester.pageBack();
    await tester.pumpAndSettle();
    expect(library.pending, hasLength(3));
    library.pending.last.complete(_idle);
    await tester.pumpAndSettle();
    expect(find.text('New provider'), findsOneWidget);
    expect(find.text('No active audio stream'), findsOneWidget);
  });
  for (final inherited in [true, false]) {
    testWidgets('translation displays the applicable model and provider status (inherited: $inherited)', (
      tester,
    ) async {
      final library = _StatusPair(inheritsSummary: inherited);
      addTearDown(library.close);
      await tester.pumpWidget(
        MaterialApp(
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: NextServerStatusPage(library: library, serverName: 'Test server'),
        ),
      );
      library.pending.single.complete(
        const LocalRuntimeStatus(
          captureState: LocalCaptureState.idle,
          audioSeconds: 0,
          framesReceived: 0,
          liveTranscriptState: LocalLiveTranscriptState.ready,
          transcriptUpdates: 0,
          stages: {
            'summary': LocalStageStatus(
              state: LocalStageState.ready,
              name: 'observed-text-model',
              configurationRevision: 4,
            ),
          },
        ),
      );
      await tester.pumpAndSettle();
      final model = find.byKey(const ValueKey('next-server-stage-translation'));
      final status = find.byKey(const ValueKey('next-server-status-translation'));
      expect(tester.widget<Text>(model).data, inherited ? 'observed-text-model' : 'separate-translator');
      expect(tester.widget<Icon>(status).icon, inherited ? Icons.check_circle : Icons.help_outline);
      await tester.pump(const Duration(seconds: 5));
      library.pending.last.complete(_idle);
      await tester.pumpAndSettle();
      expect(tester.widget<Icon>(status).icon, inherited ? Icons.error : Icons.help_outline);
    });
  }

  testWidgets('an old automatic summary cannot certify a new summary or its inherited translation', (tester) async {
    final library = _StatusPair(inheritsSummary: true)..summaryRevision = 5;
    addTearDown(library.close);
    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: NextServerStatusPage(library: library, serverName: 'Test server'),
      ),
    );
    library.pending.single.complete(
      const LocalRuntimeStatus(
        captureState: LocalCaptureState.idle,
        audioSeconds: 0,
        framesReceived: 0,
        liveTranscriptState: LocalLiveTranscriptState.ready,
        transcriptUpdates: 0,
        stages: {'summary': LocalStageStatus(state: LocalStageState.ready, name: 'previous-auto-model')},
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('previous-auto-model'), findsNothing);
    await tester.pump(const Duration(seconds: 5));
    library.pending.last.complete(
      const LocalRuntimeStatus(
        captureState: LocalCaptureState.idle,
        audioSeconds: 0,
        framesReceived: 0,
        liveTranscriptState: LocalLiveTranscriptState.ready,
        transcriptUpdates: 0,
        stages: {'summary': LocalStageStatus(state: LocalStageState.ready, name: 'Summary')},
      ),
    );
    await tester.pumpAndSettle();
    for (final stage in ['summary', 'translation']) {
      expect(tester.widget<Icon>(find.byKey(ValueKey('next-server-status-$stage'))).icon, Icons.help_outline);
    }
  });

  testWidgets('fresh observations remain visible while active profile lookup fails', (tester) async {
    final library = _StatusPair()..registryOffline = true;
    addTearDown(library.close);
    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: NextServerStatusPage(library: library, serverName: 'Test server'),
      ),
    );
    library.pending.single.complete(
      const LocalRuntimeStatus(
        captureState: LocalCaptureState.idle,
        audioSeconds: 0,
        framesReceived: 0,
        liveTranscriptState: LocalLiveTranscriptState.ready,
        transcriptUpdates: 0,
        stages: {'stt': LocalStageStatus(state: LocalStageState.unavailable, name: 'Reported recognizer')},
      ),
    );
    await tester.pumpAndSettle();
    expect(find.textContaining('Could not load the active profiles'), findsOneWidget);
    expect(find.text('Reported recognizer'), findsOneWidget);
    expect(tester.widget<Icon>(find.byKey(const ValueKey('next-server-status-stt'))).icon, Icons.error);
  });

  testWidgets('an idle Live report cannot confirm the provider while the registry is unavailable', (tester) async {
    final library = _StatusPair()..registryOffline = true;
    addTearDown(library.close);
    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: NextServerStatusPage(library: library, serverName: 'Test server'),
      ),
    );
    for (final (revision, icon) in [(null, Icons.help_outline), (2, Icons.help_outline), (2, Icons.check_circle)]) {
      library.pending.last.complete(
        LocalRuntimeStatus(
          captureState: LocalCaptureState.idle,
          audioSeconds: 0,
          framesReceived: 0,
          liveTranscriptState: LocalLiveTranscriptState.ready,
          transcriptUpdates: 0,
          stages: {
            'live': LocalStageStatus(state: LocalStageState.ready, name: 'Remote', configurationRevision: revision),
          },
        ),
      );
      await tester.pumpAndSettle();
      expect(tester.widget<Icon>(find.byKey(const ValueKey('next-server-status-live'))).icon, icon);
      if (revision != null) library.registryOffline = false;
      await tester.pump(const Duration(seconds: 5));
    }
  });

  testWidgets('a different profile or earlier revision cannot make the current model look ready', (tester) async {
    final library = _StatusPair();
    addTearDown(library.close);
    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: NextServerStatusPage(library: library, serverName: 'Test server'),
      ),
    );
    for (final (name, revision, state, icon) in [
      ('Previous', 4, LocalStageState.ready, Icons.help_outline),
      ('Profile', 3, LocalStageState.ready, Icons.help_outline),
      ('Profile', 4, LocalStageState.available, Icons.info_outline),
      ('Profile', 4, LocalStageState.ready, Icons.check_circle),
    ]) {
      library.pending.last.complete(
        LocalRuntimeStatus(
          captureState: LocalCaptureState.idle,
          audioSeconds: 0,
          framesReceived: 0,
          liveTranscriptState: LocalLiveTranscriptState.ready,
          transcriptUpdates: 0,
          stagesCheckedAt: DateTime.now(),
          stages: {'stt': LocalStageStatus(state: state, name: name, configurationRevision: revision)},
        ),
      );
      await tester.pumpAndSettle();
      expect(find.textContaining('Provider check'), findsOneWidget);
      expect(tester.widget<Icon>(find.byKey(const ValueKey('next-server-status-stt'))).icon, icon);
      await tester.pump(const Duration(seconds: 5));
    }
  });

  testWidgets('tapping a service opens its own processing settings', (tester) async {
    final library = _StatusPair();
    addTearDown(library.close);
    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: NextServerStatusPage(library: library, serverName: 'Test server'),
      ),
    );
    library.pending.single.complete(_active);
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('next-server-service-stt')));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('next-stt-active')), findsOneWidget);
    expect(find.byKey(const ValueKey('next-summary-active')), findsNothing);
    final busy = ValueNotifier(false);
    addTearDown(busy.dispose);
    library.ownerChange.attachCapture(() => busy.value, changes: busy);
    await tester.tap(find.text('Another model'));
    await tester.pumpAndSettle();
    final apply = find.byKey(const ValueKey('next-stt-confirm'));
    expect(tester.widget<FilledButton>(apply).onPressed, isNotNull);
    busy.value = true;
    await tester.pump();
    expect(tester.widget<FilledButton>(apply).onPressed, isNull);
    busy.value = false;
    await tester.pump();
    expect(tester.widget<FilledButton>(apply).onPressed, isNotNull);
    await tester.pageBack();
    await tester.pumpAndSettle();
    expect(library.pending, hasLength(2));
  });
}
