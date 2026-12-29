import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:omi/backend/schema/conversation.dart';
import 'package:omi/backend/schema/person.dart';
import 'package:omi/l10n/app_localizations.dart';
import 'package:omi/local_next/paired_library.dart';
import 'package:omi/local_next/recording_page.dart';
import 'package:omi/local_next/voice_profiles_page.dart';
import 'package:omi/local_next/voice_index_page.dart';

const _id = '00000000-0000-4000-8000-000000000001';
const _part = '00000000-0000-4000-8000-000000000002';
const _key = 'AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA';

class _VoiceLibrary extends PairedLibrary {
  _VoiceLibrary() : super('100.64.0.1', _key);
  final samples = <String, int>{};
  final writes = <(String, List<String>, String)>[];
  var outdated = false;
  String indexState = 'idle';
  int starts = 0;

  @override
  Future<Map<String, dynamic>> voiceIndex({bool start = false}) async {
    if (start) {
      starts++;
      if (samples.isEmpty) throw VoiceProfileFailure.stale;
      indexState = 'running';
    }
    return {'status': indexState};
  }

  @override
  Future<List<Person>> readLocalPeople() async => [
    Person(id: 'p', name: 'Ada', createdAt: DateTime.utc(2026), updatedAt: DateTime.utc(2026)),
  ];

  @override
  Future<Map<String, int>> readVoiceProfiles() async => {...samples};

  @override
  Future<List<Map<String, Object?>>> readVoiceSamples(String target) async => [
    {'id': 'a' * 64, 'conversation_id': _id, 'segment_ids': [_part]},
    {'id': 'b' * 64},
  ];

  @override
  Future<void> removeVoiceSample(String target, String sample) async {
    samples[target] = (samples[target] ?? 1) - 1;
  }

  @override
  Future<void> removeVoiceProfile(String target) async {
    samples.remove(target);
  }

  @override
  Future<void> addVoiceSample(String target, String id, List<String> segments, String revision) async {
    writes.add((target, segments, revision));
    if (outdated) throw VoiceProfileFailure.stale;
    samples[target] = (samples[target] ?? 0) + 1;
  }

  @override
  Future<ServerConversation> detail(String id) async => ServerConversation.fromJson({
    'id': id,
    'created_at': '2026-01-01T09:00:00Z',
    'started_at': '2026-01-01T09:00:00Z',
    'finished_at': '2026-01-01T09:01:00Z',
    'structured': {'title': 'Conversation'},
    'external_data': {
      'local_transcript': {'voice_revision': outdated ? 'older' : 'current'},
    },
    'transcript_segments': [
      {'id': _part, 'text': 'Sample phrase', 'start': 1, 'end': 8, 'is_user': false},
    ],
  });

  @override
  Future<PairedArchivePage> list(
    int offset, {
    bool starredOnly = false,
    bool archivedOnly = false,
    String? folderId,
    String? localSpeaker,
  }) async => (rows: [await detail(_id)], more: false, partial: false, consumed: 1);
}

void main() {
  testWidgets('archive recognition recovers from unknown status and missing samples without restarting a scan', (tester) async {
    final library = _VoiceLibrary()..indexState = 'future-state';
    addTearDown(library.close);
    await tester.pumpWidget(MaterialApp(
      localizationsDelegates: AppLocalizations.localizationsDelegates,
      home: VoiceIndexPage(library: library),
    ));
    await tester.pumpAndSettle();
    expect(find.text('Start scan'), findsNothing);
    library.indexState = 'idle';
    await tester.tap(find.text('Refresh'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Start scan'));
    await tester.pumpAndSettle();
    expect(find.textContaining('Add a sample'), findsOneWidget);
    await tester.tap(find.text('Add voice samples'));
    await tester.pumpAndSettle();
    expect(find.text('My voice'), findsOneWidget);
    library.samples['self'] = 1;
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    await tester.tap(find.text('Start scan'));
    await tester.pumpAndSettle();
    expect(find.text('Running'), findsOneWidget);
    expect(find.text('Start scan'), findsNothing);
    library.indexState = 'completed';
    await tester.pump(const Duration(seconds: 5));
    await tester.pumpAndSettle();
    expect(library.starts, 2);
    expect(find.text('Start scan'), findsOneWidget);
  });

  testWidgets('review saved samples and identify unavailable legacy sources', (tester) async {
    final library = _VoiceLibrary()..samples['self'] = 2;
    addTearDown(library.close);
    await tester.pumpWidget(MaterialApp(
      localizationsDelegates: AppLocalizations.localizationsDelegates,
      home: VoiceProfilesPage(library: library),
    ));
    await tester.pumpAndSettle();
    await tester.tap(find.text('My voice'));
    await tester.pumpAndSettle();
    expect(find.text('Sample 1'), findsOneWidget);
    expect(find.text('Source unavailable for this saved sample'), findsOneWidget);
    await tester.tap(find.text('Sample 2'));
    await tester.pumpAndSettle();
    expect(find.textContaining('This sample is active for recognition'), findsOneWidget);
    await tester.tap(find.text('Sample 1'));
    await tester.pumpAndSettle();
    expect(find.text('Sample phrase'), findsOneWidget);
    expect(find.byTooltip('Listen to this turn'), findsOneWidget);
    await tester.tap(find.byTooltip('Delete sample').first);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Delete'));
    await tester.pumpAndSettle();
    expect(library.samples['self'], 1);
  });

  testWidgets('set up my voice from a transcript badge preselects only the tapped turn', (tester) async {
    final library = _VoiceLibrary()
      ..voiceProfilesAvailable = true
      ..speakerLabelsAvailable = true
      ..recordingEdits = true
      ..audioPlayback = true;
    addTearDown(library.close);
    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        home: RecordingPage(library: library, id: _id),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('Transcript'));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('recording-speakers')));
    await tester.pumpAndSettle();
    expect(find.textContaining('5–60 seconds'), findsOneWidget);
    expect(find.text('Recognize voices in this recording'), findsOneWidget);
    await tester.tap(find.text('Add voice samples'));
    await tester.pumpAndSettle();
    expect(find.text('My voice'), findsOneWidget);
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    final badge = find.byWidgetPredicate(
      (widget) => widget is Semantics && widget.properties.label == 'Identify speaker',
    );
    await tester.tap(badge.first);
    await tester.pumpAndSettle();
    expect(find.text('Add this person’s voice'), findsOneWidget);
    await tester.tap(find.text('Set up my voice'));
    await tester.pumpAndSettle();
    expect(tester.widget<CheckboxListTile>(find.byType(CheckboxListTile)).value, isTrue);
    expect(library.writes, isEmpty);
    await tester.tap(find.text('Save selected voice samples'));
    await tester.pumpAndSettle();
    expect(library.writes.single.$1, 'self');
    expect(library.writes.single.$2, [_part]);
  });
  testWidgets('enroll selected turns after stale revision and remove only the selected profile', (tester) async {
    final library = _VoiceLibrary()..outdated = true;
    addTearDown(library.close);
    final fixture = await library.detail(_id);
    expect(voiceRevision(fixture), 'older');
    expect(fixture.structured.title, 'Conversation');
    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        home: VoiceProfilesPage(library: library),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('My voice'), findsOneWidget);
    await tester.tap(find.text('Ada'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Conversation'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Sample phrase'));
    await tester.pump();
    await tester.tap(find.text('Save selected voice samples'));
    await tester.pumpAndSettle();
    expect(library.writes.single.$1, 'p');
    expect(library.writes.single.$2, [_part]);
    expect(library.writes.single.$3, 'older');
    expect(find.textContaining('recording changed'), findsOneWidget);
    library.outdated = false;
    await tester.tap(find.text('Refresh'));
    await tester.pumpAndSettle();
    expect(tester.widget<FilledButton>(find.byType(FilledButton)).onPressed, isNull);
    await tester.tap(find.text('Sample phrase'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Save selected voice samples'));
    await tester.pumpAndSettle();
    expect(library.writes.last.$3, 'current');
    expect(find.text('Samples saved: 1'), findsOneWidget);
    await tester.tap(find.byTooltip('Remove voice profile'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Delete'));
    await tester.pumpAndSettle();
    expect(library.samples, isEmpty);
    expect(find.text('Ada'), findsOneWidget);
  });
}
