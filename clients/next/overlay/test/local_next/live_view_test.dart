import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:omi/local_next/speech_filter.dart';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:omi/backend/schema/conversation.dart';
import 'package:omi/l10n/app_localizations.dart';
import 'package:omi/local_next/live_preview.dart';
import 'package:omi/local_next/live_view.dart';
import 'package:omi/local_next/paired_library.dart';
import 'package:omi/local_next/processing.dart';
import 'package:omi/widgets/transcript.dart';
import 'package:omi/ui/omi_tokens.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _Speech implements NextSpeechScorer {
  @override
  Future<double> score(Uint8List packet) async => packet.first / 255;
  @override
  Future<double> finish() async => 0;
  @override
  Future<void> close() async {}
}

class _DelayedSpeech extends _Speech {
  final scoreResult = Completer<double>();

  @override
  Future<double> score(Uint8List packet) => packet.first == 254 ? scoreResult.future : super.score(packet);
}

class _Socket extends Fake implements WebSocket {
  _Socket({this.outgoingReady});

  final Future<void>? outgoingReady;
  final incoming = StreamController<dynamic>(sync: true);
  final sent = <dynamic>[];

  @override
  StreamSubscription<dynamic> listen(
    void Function(dynamic)? onData, {
    Function? onError,
    void Function()? onDone,
    bool? cancelOnError,
  }) => incoming.stream.listen(onData, onError: onError, onDone: onDone, cancelOnError: cancelOnError);

  @override
  Future<void> addStream(Stream<dynamic> data) async {
    if (outgoingReady != null) await outgoingReady;
    await data.forEach(sent.add);
  }

  @override
  int? get closeCode => 1000;
  @override
  Future<void> close([int? code, String? reason]) => incoming.close();
  void send(Map<String, dynamic> message) => incoming.add(jsonEncode(message));

  void snapshot(int revision, String text, {String? translation, bool draft = false}) => send({
    'type': 'local_transcript_snapshot',
    'preview_id': 'preview-fixture',
    'revision': revision,
    'segments': [
      {
        'id': 'line',
        'text': text,
        'start': 1,
        'end': 10,
        'speaker': 'SPEAKER_00',
        if (translation != null)
          'translations': [
            {'lang': 'ru', 'text': translation},
          ],
      },
      if (draft)
        {
          'id': 'draft',
          'text': 'Unfinished sentence',
          'start': 11,
          'end': 12,
          'is_draft': true,
          'translations': [
            {'lang': 'ru', 'text': 'Черновой перевод'},
          ],
        },
    ],
  });
}

class _TuningPair extends PairedLibrary {
  _TuningPair() : super('100.64.0.1', 'AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA');

  var revision = 4, speakers = 2;
  var buffer = 1.5;
  var drafts = true;
  final writes = <(int, int, double, bool)>[];

  @override
  Future<NextLiveTuning?> readLiveTuning() async => (
    revision: revision,
    speakers: speakers,
    bufferSeconds: buffer,
    includeDrafts: drafts,
    supportsLiveUpdates: true,
    activeStreams: 1,
  );

  @override
  Future<NextLiveTuning> saveLiveTuning(
    NextLiveTuning current, {
    required int speakers,
    required double bufferSeconds,
    required bool includeDrafts,
  }) async {
    writes.add((current.revision, speakers, bufferSeconds, includeDrafts));
    expect(current.revision, revision);
    revision++;
    this.speakers = speakers;
    buffer = bufferSeconds;
    drafts = includeDrafts;
    if (writes.length == 1) throw NextProcessingFailure.indeterminate;
    return (await readLiveTuning())!;
  }
}

class _SavedGroupPair extends _TuningPair {
  String? opened;

  @override
  Future<ServerConversation> refreshSavedRecording(String id) async {
    opened = id;
    return ServerConversation.fromJson({
      'id': id,
      'created_at': '2026-11-26T06:00:00Z',
      'status': 'completed',
      'structured': {'title': 'Saved session fixture'},
    });
  }
}

void main() {
  testWidgets('paired server stays connected on the idle Live screen', (tester) async {
    SharedPreferences.setMockInitialValues({});
    final library = _TuningPair();
    final preview = NextLivePreview('fixture', (owner, source, codec, {silence}) => throw StateError('no recording'));
    final capture = ValueNotifier(false);
    addTearDown(library.close);
    addTearDown(preview.dispose);
    addTearDown(capture.dispose);
    library.connection.value = NextServerConnection.connected;
    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: Scaffold(
          body: LocalNextLiveButton(
            preview: preview,
            capture: capture,
            isRecording: () => false,
            onStop: () async {},
            serverLabel: 'Test Server',
            library: library,
          ),
        ),
      ),
    );
    await tester.tap(find.text('Live Transcript'));
    await tester.pumpAndSettle();
    expect(find.text('Test Server · Connected'), findsNothing);
    expect(find.text('No active recording'), findsOneWidget);
    await tester.tap(find.byTooltip('Settings'));
    await tester.pumpAndSettle();
    expect(find.text('Test Server · Connected'), findsOneWidget);
    expect(find.text('Speaker limit: 2'), findsOneWidget);
    expect(find.text('Off'), findsNothing);
    library.connection.value = NextServerConnection.unreachable;
    await tester.pump();
    expect(find.text('Test Server · Unreachable'), findsOneWidget);
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(find.text('No active recording'), findsOneWidget);
  });

  testWidgets('a saved conversation clears only older Live text and leaves Stop available', (tester) async {
    SharedPreferences.setMockInitialValues({});
    final socket = _Socket();
    final preview = NextLivePreview('fixture-owner', (owner, source, codec, {silence}) async => socket);
    final capture = ValueNotifier(true);
    final library = _SavedGroupPair();
    addTearDown(preview.dispose);
    addTearDown(capture.dispose);
    addTearDown(library.close);
    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: Scaffold(
          body: LocalNextLiveButton(
            preview: preview,
            capture: capture,
            isRecording: () => capture.value,
            onStop: () async => capture.value = false,
            serverLabel: 'fixture.local',
            library: library,
          ),
        ),
      ),
    );
    const recording = '00000000-0000-4000-8000-000000000017';
    preview.begin(recording, 'phone', 'pcm16');
    await tester.pump();
    socket.snapshot(1, 'Saved conversation text', draft: true);
    await tester.pump();
    await tester.tap(find.byKey(const ValueKey('next-live-strip')));
    await tester.pumpAndSettle();
    expect(find.text('Saved conversation text', findRichText: true), findsOneWidget);
    preview.confirmConversationBoundary(recording, 10 * 16000);
    await tester.pumpAndSettle();
    expect(find.text('Saved conversation text', findRichText: true), findsNothing);
    expect(find.text('Unfinished sentence', findRichText: true), findsOneWidget);
    final drafts = find.byKey(const ValueKey('next-live-drafts'));
    expect(find.descendant(of: drafts, matching: find.text('Unfinished sentence')), findsOneWidget);
    socket.send({
      'type': 'local_transcript_snapshot',
      'preview_id': 'preview-fixture',
      'revision': 2,
      'segments': [
        {'id': 'line', 'text': 'Saved conversation text. Unfinished sentence.', 'start': 1, 'end': 12},
      ],
    });
    await tester.pumpAndSettle();
    expect(drafts, findsNothing);
    expect(find.text('Saved conversation text. Unfinished sentence.', findRichText: true), findsOneWidget);
    socket.send({
      'type': 'local_transcript_snapshot',
      'preview_id': 'preview-fixture',
      'revision': 3,
      'segments': [],
      'withdrawn': {'text': 'Unfinished sentence', 'end': 12},
    });
    await tester.pumpAndSettle();
    expect(find.text('Previous wording · unconfirmed'), findsOneWidget);
    expect(find.text('Unfinished sentence'), findsOneWidget);
    expect(tester.widget<TranscriptWidget>(find.byType(TranscriptWidget)).segments, isEmpty);
    socket.snapshot(4, 'Old text');
    await tester.pumpAndSettle();
    expect(find.text('Previous wording · unconfirmed'), findsNothing);
    expect(find.text('Conversation audio saved'), findsOneWidget);
    expect(find.byKey(const ValueKey('next-live-stop')), findsOneWidget);
    expect(capture.value, isTrue);
    await tester.tap(find.text('Conversation audio saved'));
    await tester.pumpAndSettle();
    expect(library.opened, 'ad07c88e-e147-5d43-a41e-48099e2aa947');
    expect(capture.value, isTrue);
  });

  testWidgets('quiet Live keeps the last original and translation without changing the status height', (tester) async {
    SharedPreferences.setMockInitialValues({
      'next.live.translation.fixture': <String>['ru', ''],
    });
    final socket = _Socket();
    final preview = NextLivePreview('fixture', (owner, source, codec, {silence}) async => socket);
    final capture = ValueNotifier(true);
    addTearDown(preview.dispose);
    addTearDown(capture.dispose);
    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        home: Scaffold(
          body: LocalNextLiveButton(
            preview: preview,
            capture: capture,
            isRecording: () => capture.value,
            onStop: () async {},
            serverLabel: 'Hidden server',
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    preview.begin('active', 'phone', 'pcm16');
    await tester.tap(find.byKey(const ValueKey('next-live-strip')));
    await tester.pumpAndSettle();
    final status = find.byKey(const ValueKey('live-status'));
    final initial = tester.getRect(status);
    socket.snapshot(1, 'สวัสดี', translation: 'Здравствуйте');
    await tester.pumpAndSettle();
    expect(tester.getRect(status), initial);
    preview.confirmConversationBoundary('active', 10 * 16000);
    await tester.pumpAndSettle();
    expect(preview.lines, isEmpty);
    expect(find.text('สวัสดี', findRichText: true), findsOneWidget);
    expect(find.text('RU · Здравствуйте'), findsOneWidget);
    socket.snapshot(2, 'Updated phrase', translation: 'Исправлено');
    await tester.pumpAndSettle();
    expect(find.text('สวัสดี', findRichText: true), findsNothing);
    expect(find.text('RU · Исправлено'), findsOneWidget);
    preview.end('active');
    await tester.pumpAndSettle();
    expect(find.text('Updated phrase', findRichText: true), findsOneWidget);
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(find.text('Updated phrase'), findsOneWidget);
    preview.begin('different', 'phone', 'pcm16');
    await tester.pump();
    expect(preview.visibleLines, isEmpty);
    preview.end('different');
  });

  testWidgets('filtered pauses keep the same speaker session and restore skipped time', (tester) async {
    final socket = _Socket();
    var connections = 0;
    final preview = NextLivePreview(
      'owner',
      (owner, source, codec, {silence}) async {
        connections++;
        return socket;
      },
      speechMode: (_) => true,
      openSpeechScorer: (_) async => _Speech(),
    );
    preview.begin('session', 'phone', 'pcm16', silenceSeconds: 60);
    void frame(int i, int volume) =>
        preview.addPersisted('session', 'phone', 'pcm16', Uint8List(3200)..[0] = volume, startSeconds: i / 10);
    frame(0, 255);
    for (var i = 1; i < 30; i++) {
      frame(i, 0);
    }
    await tester.pump();
    socket.snapshot(1, 'First turn', draft: true);
    await tester.pump(const Duration(seconds: 3));
    frame(30, 255);
    await tester.pump();
    expect(connections, 1);
    // The gate sent [0, .6) and resumed at 2.7 with the lead-in.
    socket.send({
      'type': 'local_transcript_snapshot',
      'preview_id': 'preview-fixture',
      'revision': 2,
      'segments': [
        {'id': 'line', 'start': 0, 'end': .6, 'speaker': 'SPEAKER_00', 'text': 'First turn'},
        {'id': 'new', 'start': .6, 'end': 1, 'speaker': 'SPEAKER_01', 'text': 'Second turn'},
      ],
    });
    expect(preview.labeledSegments, 2);
    expect(preview.lines.map((line) => line.speaker), ['SPEAKER_00', 'SPEAKER_01']);
    expect(preview.lines.any((line) => line.isDraft), isFalse);
    expect(preview.lines.first.end, closeTo(.6, .00001));
    expect(preview.lines.last.start, closeTo(2.7, .00001));
    expect(preview.lines.last.end, closeTo(3.1, .00001));
    preview.dispose();
  });

  testWidgets('a short filtered pause keeps the socket, then Stop drains the last scored packet', (tester) async {
    final socket = _Socket();
    final preview = NextLivePreview(
      'owner',
      (owner, source, codec, {silence}) async => socket,
      speechMode: (_) => true,
      openSpeechScorer: (_) async => _Speech(),
    );
    preview.begin('session', 'phone', 'pcm16');
    void frame(int i, int volume) =>
        preview.addPersisted('session', 'phone', 'pcm16', Uint8List(3200)..[0] = volume, startSeconds: i / 10);
    frame(0, 255);
    for (var i = 1; i < 9; i++) {
      frame(i, 0);
    }
    await tester.pump();
    socket.send({
      'type': 'service_status',
      'provider': 'local_live_preview',
      'status': 'ready',
      'supports_finish': true,
    });
    socket.snapshot(1, 'First', draft: true);
    final packets = socket.sent.whereType<Uint8List>().length;
    await tester.pump(const Duration(seconds: 45));
    expect(socket.sent.whereType<Uint8List>(), hasLength(packets));
    expect(socket.sent.whereType<String>().map((s) => jsonDecode(s)['type']), everyElement('local_preview_keepalive'));
    expect(socket.sent.whereType<String>(), hasLength(1));
    frame(460, 255);
    preview.end('session');
    await tester.pump();
    expect(socket.sent[socket.sent.length - 2], isA<Uint8List>());
    expect(socket.sent.whereType<Uint8List>().length, greaterThan(packets));
    expect(jsonDecode(socket.sent.last as String)['type'], 'local_preview_finish');
    socket.snapshot(2, 'Final');
    socket.send({'type': 'service_status', 'provider': 'local_live_preview', 'status': 'finished'});
    await tester.pump();
    expect(preview.lines.single.text, 'Final');
    expect(socket.incoming.isClosed, isTrue);
    preview.dispose();
  });

  testWidgets('filtered silence releases the Live worker after a minute with no selected cutoff', (tester) async {
    final socket = _Socket();
    final preview = NextLivePreview(
      'owner',
      (owner, source, codec, {silence}) async => socket,
      speechMode: (_) => true,
      openSpeechScorer: (_) async => _Speech(),
    );
    preview.begin('session', 'phone', 'pcm16');
    for (var i = 0; i < 9; i++) {
      preview.addPersisted('session', 'phone', 'pcm16', Uint8List(3200)..[0] = i == 0 ? 255 : 0, startSeconds: i / 10);
    }
    await tester.pump();
    const status = {'type': 'service_status', 'provider': 'local_live_preview'};
    socket.send({...status, 'status': 'ready', 'supports_finish': true});
    await tester.pump(const Duration(seconds: 59));
    expect(socket.incoming.isClosed, isFalse);
    expect(socket.sent.whereType<String>().map((s) => jsonDecode(s)['type']), ['local_preview_keepalive']);
    await tester.pump(const Duration(seconds: 1));
    expect(jsonDecode(socket.sent.last as String)['type'], 'local_preview_finish');
    socket.send({...status, 'status': 'finished'});
    await tester.pump();
    expect(socket.incoming.isClosed, isTrue);
    expect(preview.phase, NextPreviewPhase.idle);
    preview.dispose();
  });

  testWidgets('draft-only Live remains visible after reconnect and Stop without confirming a turn', (tester) async {
    final sockets = <_Socket>[];
    final preview = NextLivePreview('owner', (owner, source, codec, {silence}) async {
      final socket = _Socket();
      sockets.add(socket);
      return socket;
    });
    const status = {'type': 'service_status', 'provider': 'local_live_preview'};
    void draft(String stream, int revision, String text) => sockets.last.send({
      'type': 'local_transcript_snapshot',
      'preview_id': stream,
      'revision': revision,
      'segments': [
        {'id': 'draft', 'start': 0, 'end': 1, 'text': text, 'is_draft': true},
      ],
    });
    preview.begin('session', 'phone', 'pcm16');
    await tester.pump();
    draft('first', 1, 'Before reconnect');
    unawaited(sockets.last.close());
    await tester.pump();
    expect(preview.visibleLines.single.text, 'Before reconnect');
    expect(preview.lines, isEmpty);
    expect(preview.showingSavedLines, isFalse);
    await tester.pump(const Duration(seconds: 1));
    expect(sockets, hasLength(2));
    sockets.last.send({...status, 'status': 'ready', 'supports_finish': true});
    draft('second', 1, 'After reconnect');
    preview.end('session');
    draft('second', 2, 'Final draft');
    sockets.last.send({...status, 'status': 'finished'});
    await tester.pump();
    expect(preview.visibleLines.single.text, 'Final draft');
    expect(preview.visibleLines.single.isDraft, isTrue);
    expect(preview.labeledSegments, 0);
    preview.begin('another recording', 'phone', 'pcm16');
    await tester.pump();
    expect(preview.visibleLines, isEmpty);
    preview.dispose();
  });

  testWidgets('speech and Stop during a draining silence cut finish on the next socket in order', (tester) async {
    final sockets = <_Socket>[];
    final outgoingReady = Completer<void>();
    final preview = NextLivePreview(
      'owner',
      (owner, source, codec, {silence}) async {
        final socket = _Socket(outgoingReady: sockets.isEmpty ? null : outgoingReady.future);
        sockets.add(socket);
        return socket;
      },
      speechMode: (_) => true,
      openSpeechScorer: (_) async => _Speech(),
    );
    void frame(int i, int volume) =>
        preview.addPersisted('session', 'phone', 'pcm16', Uint8List(3200)..[0] = volume, startSeconds: i / 10);
    const status = {'type': 'service_status', 'provider': 'local_live_preview'};
    const ready = {...status, 'status': 'ready', 'supports_finish': true};
    const done = {...status, 'status': 'finished'};
    preview.begin('session', 'phone', 'pcm16', silenceSeconds: 15);
    frame(0, 255);
    for (var i = 1; i < 9; i++) {
      frame(i, 0);
    }
    await tester.pump();
    sockets.single.send(ready);
    sockets.single.snapshot(1, 'Pending', draft: true);
    await tester.pump(const Duration(seconds: 16));
    for (var i = 0; i < 320; i++) {
      preview.addPersisted('session', 'phone', 'pcm16', Uint8List(640)..[0] = 255, startSeconds: 17 + i / 50);
      if (i % 80 == 79) await tester.pump(const Duration(seconds: 1));
    }
    preview.end('session');
    await tester.pump();
    expect(jsonDecode(sockets.single.sent.last as String)['type'], 'local_preview_finish');
    sockets.single.snapshot(2, 'First');
    sockets.single.send(done);
    await tester.pump();
    expect(sockets, hasLength(2));
    sockets.last.send(ready);
    expect(sockets.last.incoming.isClosed, isFalse);
    outgoingReady.complete();
    await tester.pump();
    expect(sockets.last.sent.whereType<Uint8List>(), hasLength(320));
    expect(jsonDecode(sockets.last.sent.last as String)['type'], 'local_preview_finish');
    sockets.last.send({
      'type': 'local_transcript_snapshot',
      'preview_id': 'new',
      'revision': 1,
      'segments': [
        {'id': 'a', 'start': 0, 'end': .1, 'text': 'Second'},
      ],
    });
    sockets.last.send(done);
    await tester.pump();
    expect(preview.lines.map((line) => line.text), ['First', 'Second']);
    expect(preview.lines.last.start, 17);
    expect(preview.phase, NextPreviewPhase.idle);
    preview.dispose();
  });

  testWidgets('Stop lets the scorer finish after the previous socket drains early', (tester) async {
    final scorer = _DelayedSpeech();
    final sockets = <_Socket>[];
    final preview = NextLivePreview(
      'owner',
      (owner, source, codec, {silence}) async {
        final socket = _Socket();
        sockets.add(socket);
        return socket;
      },
      speechMode: (_) => true,
      openSpeechScorer: (_) async => scorer,
    );
    void frame(int sample, int volume) =>
        preview.addPersisted('session', 'phone', 'pcm16', Uint8List(3200)..[0] = volume, startSeconds: sample / 10);
    const status = {'type': 'service_status', 'provider': 'local_live_preview'};
    const ready = {...status, 'status': 'ready', 'supports_finish': true};
    const done = {...status, 'status': 'finished'};
    preview.begin('session', 'phone', 'pcm16', silenceSeconds: 15);
    for (var i = 0; i < 9; i++) {
      frame(i, i == 0 ? 255 : 0);
    }
    await tester.pump();
    sockets.single.send(ready);
    await tester.pump(const Duration(seconds: 15));
    frame(170, 254);
    await tester.pump();
    preview.end('session');
    sockets.single.send(done);
    await tester.pump();
    expect(sockets, hasLength(1));
    scorer.scoreResult.complete(1);
    await tester.pump();
    expect(sockets, hasLength(2));
    sockets.last.send(ready);
    expect(sockets.last.sent.first, isA<Uint8List>());
    expect(jsonDecode(sockets.last.sent.last as String)['type'], 'local_preview_finish');
    sockets.last.send(done);
    await tester.pump();
    preview.dispose();
  });

  testWidgets('quiet reached during drain closes the next stream at the selected cutoff', (tester) async {
    final sockets = <_Socket>[];
    final preview = NextLivePreview(
      'owner',
      (owner, source, codec, {silence}) async {
        final socket = _Socket();
        sockets.add(socket);
        return socket;
      },
      speechMode: (_) => true,
      openSpeechScorer: (_) async => _Speech(),
    );
    void frame(int sample, int volume) =>
        preview.addPersisted('session', 'phone', 'pcm16', Uint8List(3200)..[0] = volume, startSeconds: sample / 10);
    const status = {'type': 'service_status', 'provider': 'local_live_preview'};
    const ready = {...status, 'status': 'ready', 'supports_finish': true};
    const done = {...status, 'status': 'finished'};
    preview.begin('session', 'phone', 'pcm16', silenceSeconds: 15);
    for (final onset in [0, 170]) {
      for (var i = 0; i < 9; i++) {
        frame(onset + i, i == 0 ? 255 : 0);
      }
      await tester.pump();
      if (onset == 0) {
        sockets.single.send(ready);
        await tester.pump(const Duration(seconds: 15));
      }
    }
    await tester.pump(const Duration(seconds: 5));
    sockets.single.send(done);
    await tester.pump();
    expect(sockets, hasLength(2));
    sockets.last.send(ready);
    await tester.pump(const Duration(seconds: 10));
    expect(jsonDecode(sockets.last.sent.last as String)['type'], 'local_preview_finish');
    sockets.last.send(done);
    await tester.pump();
    preview.dispose();
  });

  testWidgets('missing finish acknowledgement times out and leaves only confirmed rows', (tester) async {
    final socket = _Socket();
    final preview = NextLivePreview('owner', (owner, source, codec, {silence}) async => socket);
    preview.begin('session', 'phone', 'pcm16');
    await tester.pump();
    socket.send({
      'type': 'service_status',
      'provider': 'local_live_preview',
      'status': 'ready',
      'supports_finish': true,
    });
    socket.snapshot(1, 'Confirmed', draft: true);
    preview.end('session');
    await tester.pump(const Duration(seconds: 16));
    expect(preview.lines.single.text, 'Confirmed');
    expect(preview.phase, NextPreviewPhase.idle);
    expect(socket.incoming.isClosed, isTrue);
    preview.dispose();
  });

  testWidgets('a selected silence cut retires only the draft before the next speaker', (tester) async {
    final sockets = <_Socket>[];
    final preview = NextLivePreview(
      'owner',
      (owner, source, codec, {silence}) async {
        final socket = _Socket();
        sockets.add(socket);
        return socket;
      },
      speechMode: (_) => true,
      openSpeechScorer: (_) async => _Speech(),
    );
    preview.begin('session', 'phone', 'pcm16', silenceSeconds: 15);
    void frame(int i, int volume) =>
        preview.addPersisted('session', 'phone', 'pcm16', Uint8List(3200)..[0] = volume, startSeconds: i / 10);
    frame(0, 255);
    for (var i = 1; i < 9; i++) {
      frame(i, 0);
    }
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    sockets.single.send({'type': 'service_status', 'provider': 'local_live_preview', 'status': 'ready'});
    sockets.single.snapshot(1, 'First window', draft: true);
    expect(preview.lines.last.text, 'Unfinished sentence');
    await tester.pump(const Duration(seconds: 15));
    expect(preview.phase, NextPreviewPhase.idle);
    expect(preview.visibleLines.first.text, 'First window');
    frame(170, 255);
    await tester.pump();
    expect(sockets, hasLength(2));
    sockets.last.send({
      'type': 'local_transcript_snapshot',
      'preview_id': 'second',
      'revision': 1,
      'segments': [
        {'id': 'new', 'start': 0, 'end': 1, 'text': 'Second window'},
      ],
    });
    expect(preview.lines.map((line) => line.text), ['First window', 'Second window']);
    expect(preview.labeledSegments, 1);
    expect(preview.lines.last.text, 'Second window');
    preview.dispose();
  });

  testWidgets('a full live server explains the missing transcript while Stop stays available', (tester) async {
    SharedPreferences.setMockInitialValues({});
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(320, 650);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.view.resetPhysicalSize);
    final socket = _Socket();
    final preview = NextLivePreview('fixture-owner', (owner, source, codec, {silence}) async => socket);
    final recording = ValueNotifier(true);
    final interrupted = ValueNotifier(false);
    final library = _TuningPair();
    addTearDown(preview.dispose);
    addTearDown(recording.dispose);
    addTearDown(interrupted.dispose);
    addTearDown(library.close);
    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        locale: const Locale('en'),
        builder: (context, child) => MediaQuery(
          data: MediaQuery.of(context).copyWith(textScaler: const TextScaler.linear(1.5)),
          child: child!,
        ),
        home: Scaffold(
          body: LocalNextLiveButton(
            preview: preview,
            capture: Listenable.merge([recording, interrupted]),
            isRecording: () => recording.value,
            inputNotice: (_) => interrupted.value ? 'Microphone interrupted' : null,
            recordingTime: (_) => const Text('CV1 · 02:00', maxLines: 1, overflow: TextOverflow.ellipsis),
            serverLabel: 'fixture.local',
            library: library,
            onStop: () async {
              recording.value = false;
            },
          ),
        ),
      ),
    );
    preview.begin('fixture', 'phone', 'pcm16');
    await tester.pump();
    socket.send({
      'type': 'service_status',
      'provider': 'local_live_preview',
      'status': 'stt_failed',
      'reason': 'session_limit',
    });
    await tester.pump();
    const warning = 'All live transcription slots are in use. Audio is still recording.';
    expect(find.text(warning), findsOneWidget);
    final card = find.byKey(const ValueKey('next-live-strip'));
    expect(find.text('CV1 · 02:00'), findsNothing);
    expect(tester.getRect(card).bottom, greaterThanOrEqualTo(tester.getRect(find.text(warning)).bottom));
    expect(recording.value, isTrue);
    await tester.tap(find.byKey(const ValueKey('next-live-strip')));
    await tester.pumpAndSettle();
    expect(find.text(warning), findsOneWidget);
    final elapsed = find.text('CV1 · 02:00');
    expect(tester.getRect(elapsed).bottom, lessThanOrEqualTo(tester.getRect(find.text(warning)).top));
    final stop = find.byKey(const ValueKey('next-live-stop'));
    expect(stop.hitTestable(), findsOneWidget);
    expect(tester.getSize(stop).height, greaterThanOrEqualTo(48));
    interrupted.value = true;
    await tester.pump();
    expect(find.text('Microphone interrupted'), findsOneWidget);
    expect(find.text(warning), findsNothing);
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(find.text('Microphone interrupted'), findsOneWidget);
  });

  testWidgets('live speaker colors remain distinct and stable across revisions', (tester) async {
    SharedPreferences.setMockInitialValues({});
    var socket = _Socket();
    final preview = NextLivePreview('colors', (owner, source, codec, {silence}) async => socket);
    final recording = ValueNotifier(true);
    addTearDown(preview.dispose);
    addTearDown(recording.dispose);
    addTearDown(() => OmiColors.active = OmiPalette.light);
    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: Scaffold(
          body: LocalNextLiveButton(
            preview: preview,
            capture: recording,
            isRecording: () => recording.value,
            serverLabel: 'fixture',
            onStop: () async {},
          ),
        ),
      ),
    );
    preview.begin('recording', 'phone', 'pcm16');
    await tester.tap(find.byKey(const ValueKey('next-live-strip')));
    await tester.pumpAndSettle();
    void snapshot(int revision, List<Map<String, Object>> segments) => socket.send({
      'type': 'local_transcript_snapshot',
      'preview_id': 'preview-fixture',
      'revision': revision,
      'segments': segments,
    });
    Map<String, Object> segment(String id, String? speaker, int start) => {
      'id': id,
      'text': id,
      'start': start,
      'end': start + 1,
      if (speaker != null) 'speaker': speaker,
    };
    Color bubble(String text) {
      final containers = tester.widgetList<Container>(
        find.ancestor(of: find.text(text, findRichText: true), matching: find.byType(Container)),
      );
      return containers
          .map((container) => container.decoration)
          .whereType<BoxDecoration>()
          .firstWhere((decoration) => decoration.borderRadius != null)
          .color!;
    }

    snapshot(1, [segment('first', 'SPEAKER_00', 0), segment('second', 'SPEAKER_01', 1), segment('unknown', null, 2)]);
    await tester.pumpAndSettle();
    final first = bubble('first');
    final second = bubble('second');
    expect(first, isNot(second));
    expect(bubble('unknown'), OmiColors.surface2);
    snapshot(2, [segment('second', 'SPEAKER_01', 1), segment('unknown', null, 2)]);
    await tester.pumpAndSettle();
    expect(bubble('second'), second);
    OmiColors.active = OmiPalette.dark;
    snapshot(3, [segment('first', 'SPEAKER_00', 0), segment('second', 'SPEAKER_01', 1), segment('unknown', null, 2)]);
    await tester.pumpAndSettle();
    expect(bubble('first'), isNot(bubble('second')));
    expect(bubble('unknown'), OmiColors.surface3);
    snapshot(4, [
      {...segment('first', 'SPEAKER_00', 0), 'is_user': true, 'speaker_label_source': 'auto'},
      {...segment('second', 'SPEAKER_01', 1), 'person_id': 'ada', 'person_name': 'Ada', 'speaker_label_source': 'auto'},
    ]);
    await tester.pumpAndSettle();
    expect(find.text('You'), findsOneWidget);
    expect(find.text('Ada'), findsOneWidget);
    snapshot(5, [segment('first', 'SPEAKER_00', 0), segment('second', 'SPEAKER_01', 1)]);
    await tester.pumpAndSettle();
    expect(find.text('You'), findsNothing);
    expect(find.text('Ada'), findsNothing);
    final oldSocket = socket;
    socket = _Socket();
    unawaited(oldSocket.close());
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    socket.send({
      'type': 'local_transcript_snapshot',
      'preview_id': 'preview-after-reconnect',
      'revision': 1,
      'segments': [segment('third', 'SPEAKER_00', 3)],
    });
    await tester.pumpAndSettle();
    expect(bubble('third'), isNot(bubble('first')));
  });

  testWidgets('saving a speaker limit requires confirmation and leaves the current stream status intact', (
    tester,
  ) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(390, 844);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.view.resetPhysicalSize);
    SharedPreferences.setMockInitialValues({});
    final socket = _Socket();
    final library = _TuningPair();
    final preview = NextLivePreview('fixture-owner', (owner, source, codec, {silence}) async => socket);
    final recording = ValueNotifier(true);
    addTearDown(preview.dispose);
    addTearDown(recording.dispose);
    addTearDown(library.close);
    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: Scaffold(
          body: LocalNextLiveButton(
            preview: preview,
            capture: recording,
            isRecording: () => recording.value,
            silenceThreshold: () => 120,
            serverLabel: 'fixture.local',
            library: library,
            onStop: () async {
              preview.end('fixture');
              recording.value = false;
            },
          ),
        ),
      ),
    );
    preview.begin('fixture', 'phone', 'pcm16');
    await tester.tap(find.byKey(const ValueKey('next-live-strip')));
    await tester.pumpAndSettle();
    expect(find.textContaining('Speaker limit'), findsNothing);
    await tester.tap(find.byTooltip('Settings'));
    await tester.pumpAndSettle();
    expect(find.text('Speaker limit: 2 (configured)'), findsOneWidget);
    socket.snapshot(1, 'Labeled', draft: true);
    await tester.pump();
    expect(find.text('Segments with speaker labels: 1'), findsOneWidget);
    socket.send({
      'type': 'service_status',
      'provider': 'local_live_tuning',
      'status': 'applied',
      'revision': 4,
      'max_speakers': 2,
    });
    socket.send({
      'type': 'service_status',
      'provider': 'local_live_tuning',
      'status': 'failed',
      'revision': 3,
      'max_speakers': 1,
    });
    await tester.pump();
    final speaker = find.text('Speaker limit: 2');
    final cutoff = find.text('Silence cutoff: 120 s');
    expect(speaker, findsOneWidget);
    expect(cutoff, findsOneWidget);
    expect(find.textContaining('fixture.local'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('next-live-speaker-control')));
    await tester.pumpAndSettle();

    Future<void> select(String value) async {
      await tester.tap(find.byKey(const ValueKey('next-live-speakers')));
      await tester.pumpAndSettle();
      await tester.tap(find.text(value).last);
      await tester.pumpAndSettle();
    }

    final save = find.widgetWithText(FilledButton, 'Save Changes');
    await select('3');
    await tester.tap(save);
    await tester.pumpAndSettle();
    expect(library.writes, [(4, 3, 1.5, true)]);
    expect(tester.widget<FilledButton>(save).onPressed, isNull);
    await tester.tap(find.text('Refresh'));
    await tester.pumpAndSettle();
    await select('4');
    final buffer = find.byKey(const ValueKey('next-live-buffer'));
    final drafts = find.byKey(const ValueKey('next-live-drafts-visible'));
    expect(tester.widget<Slider>(buffer).value, 1.5);
    expect(tester.widget<SwitchListTile>(drafts).value, isTrue);
    await tester.tapAt(tester.getCenter(buffer));
    await tester.tap(drafts);
    await tester.pumpAndSettle();
    final editedBuffer = tester.widget<Slider>(buffer).value;
    expect(editedBuffer, isNot(1.5));
    await tester.tap(save);
    await tester.pumpAndSettle();
    expect(library.writes, [(4, 3, 1.5, true), (5, 4, editedBuffer, false)]);
    expect(find.text('Saved. Waiting for the current stream to confirm…'), findsOneWidget);
    socket.send({
      'type': 'service_status',
      'provider': 'local_live_tuning',
      'status': 'applied',
      'revision': 6,
      'max_speakers': 4,
    });
    await tester.pump();
    expect(find.text('Applied to this stream.'), findsOneWidget);
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(find.text('Speaker limit: 4'), findsOneWidget);
    preview.end('fixture');
    await tester.pump();
    expect(find.text('Speaker limit: 4 (configured)'), findsOneWidget);
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('next-live-stop')));
    await tester.pumpAndSettle();
    expect(find.text('Speaker limit: 2'), findsNothing);
    await tester.tap(find.text('Live Transcript'));
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('Settings'));
    await tester.pumpAndSettle();
    expect(find.text('Speaker limit: 4'), findsOneWidget);
  });

  testWidgets('paired live transcript keeps a translation through a correction and Stop remains available', (
    tester,
  ) async {
    SharedPreferences.setMockInitialValues({
      'next.live.translation.fixture-owner': <String>['ru', ''],
    });
    final socket = _Socket();
    final preview = NextLivePreview('fixture-owner', (owner, source, codec, {silence}) async => socket);
    final recording = ValueNotifier(true);
    final muted = ValueNotifier(false);
    var stops = 0;
    addTearDown(preview.dispose);
    addTearDown(recording.dispose);
    addTearDown(muted.dispose);
    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: Scaffold(
          body: LocalNextLiveButton(
            preview: preview,
            capture: Listenable.merge([recording, muted]),
            isRecording: () => recording.value,
            muteState: () => muted.value ? LiveMuteState.confirmed : LiveMuteState.unmuted,
            serverLabel: 'fixture.local',
            onStop: () async {
              stops++;
              recording.value = false;
              preview.end('recording-fixture');
            },
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(preview.targetLanguage, 'ru');
    preview.begin('recording-fixture', 'phone', 'pcm16');
    await tester.tap(find.byKey(const ValueKey('next-live-strip')));
    await tester.pumpAndSettle();
    expect(find.text('fixture.local'), findsNothing);
    expect(find.byKey(const ValueKey('next-live-stop')), findsOneWidget);
    expect(find.byTooltip('Translation enabled, waiting'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('next-live-translation-control')));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('next-live-target')), findsOneWidget);
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    muted.value = true;
    await tester.pump();
    expect(find.text('Muted'), findsOneWidget);
    expect(find.byKey(const ValueKey('next-live-stop')), findsOneWidget);
    muted.value = false;
    socket.send({'type': 'service_status', 'provider': 'local_live_translation', 'status': 'ready'});
    await tester.pump();
    expect(find.byTooltip('Translation ready'), findsOneWidget);
    socket.snapshot(1, 'Old sentence', translation: 'Первый перевод', draft: true);
    await tester.pumpAndSettle();
    expect(tester.widget<TranscriptWidget>(find.byType(TranscriptWidget)).followLatest, isTrue);
    expect(find.text('RU · Первый перевод', findRichText: true), findsOneWidget);
    expect(find.text('Unfinished sentence', findRichText: true), findsOneWidget);
    expect(find.text('RU · Черновой перевод', findRichText: true), findsOneWidget);
    expect(find.text('translated by Omi'), findsNothing);
    socket.snapshot(2, 'Corrected sentence');
    await tester.pumpAndSettle();
    expect(find.text('Corrected sentence', findRichText: true), findsOneWidget);
    expect(find.text('RU · Первый перевод', findRichText: true), findsOneWidget);
    expect(find.text('Unfinished sentence', findRichText: true), findsNothing);
    socket.snapshot(3, 'Corrected sentence', translation: 'Исправленный перевод');
    socket.send({'type': 'service_status', 'provider': 'local_live_translation', 'status': 'unconfigured'});
    await tester.pumpAndSettle();
    expect(find.text('RU · Исправленный перевод', findRichText: true), findsOneWidget);
    expect(find.text('RU · Первый перевод', findRichText: true), findsNothing);
    expect(find.textContaining('No translation model is configured'), findsNothing);
    expect(find.byTooltip('Translation unavailable'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('next-live-translation-control')));
    await tester.pumpAndSettle();
    expect(find.textContaining('No translation model is configured'), findsOneWidget);
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();

    void longSnapshot(int revision, int count, {String? tail}) => socket.send({
      'type': 'local_transcript_snapshot',
      'preview_id': 'preview-fixture',
      'revision': revision,
      'segments': List.generate(
        count,
        (i) => {
          'id': 'line-$i',
          'text': i == count - 1 && tail != null ? tail : 'Sentence $i',
          'start': i,
          'end': i + 1,
        },
      ),
    });
    longSnapshot(4, 45);
    await tester.pumpAndSettle();
    final bar = tester.widget<Scrollbar>(
      find.descendant(of: find.byType(TranscriptWidget), matching: find.byType(Scrollbar)),
    );
    expect(bar.thumbVisibility, true);
    expect(bar.interactive, true);
    final controller = bar.controller!;
    await tester.drag(find.byType(TranscriptWidget), const Offset(0, 400));
    await tester.pumpAndSettle();
    final offset = controller.offset;
    expect(controller.position.extentAfter, greaterThan(150));
    longSnapshot(5, 46);
    await tester.pumpAndSettle();
    expect(controller.offset, closeTo(offset, 2));
    await tester.tap(find.byKey(const ValueKey('transcript_jump_to_latest')));
    await tester.pumpAndSettle();
    expect(controller.position.extentAfter, lessThan(2));

    final beforeCorrection = tester.widget<TranscriptWidget>(find.byType(TranscriptWidget)).contentVersion;
    final extended = List.filled(30, 'Same turn continues.').join(' ');
    longSnapshot(6, 46, tail: extended);
    await tester.pumpAndSettle();
    expect(
      tester.widget<TranscriptWidget>(find.byType(TranscriptWidget)).contentVersion,
      greaterThan(beforeCorrection),
    );
    expect(find.text(extended, findRichText: true), findsOneWidget);
    expect(controller.position.extentAfter, lessThan(2));
    longSnapshot(7, 46);
    await tester.pumpAndSettle();
    await tester.pageBack();
    await tester.pumpAndSettle();
    expect(stops, 0);
    expect(find.text('Sentence 45'), findsOneWidget);
    final latest = tester.widget<Text>(find.text('Sentence 45'));
    expect(latest.maxLines, 1);
    expect(latest.overflow, TextOverflow.ellipsis);
    await tester.tap(find.byKey(const ValueKey('next-live-strip')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('next-live-stop')));
    await tester.pumpAndSettle();
    expect(stops, 1);
    expect(find.byKey(const ValueKey('next-live-stop')), findsNothing);
    expect(find.text('fixture.local'), findsNothing);
    await tester.tap(find.text('Live Transcript'));
    await tester.pumpAndSettle();
    expect(find.text('fixture.local'), findsNothing);
    await tester.tap(find.byTooltip('Settings'));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('next-live-target')));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField), 'рус');
    await tester.pump();
    expect(find.text('Русский (Russian)'), findsOneWidget);
    expect(find.text('English'), findsNothing);
    await tester.enterText(find.byType(TextField), 'no-such-language');
    await tester.pump();
    expect(find.text('No results found'), findsOneWidget);
    await tester.enterText(find.byType(TextField), 'fr');
    await tester.pump();
    await tester.tap(find.text('Français (French)'));
    await tester.pumpAndSettle();
    expect(preview.targetLanguage, 'fr');
    await tester.tap(find.byKey(const ValueKey('next-live-other')));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField), 'eng');
    await tester.pump();
    await tester.tap(find.text('English'));
    await tester.pumpAndSettle();
    final enabled = find.byKey(const ValueKey('next-live-translation-enabled'));
    final twoWay = find.byKey(const ValueKey('next-live-translation-two-way'));
    Future<void> flip(Finder toggle) async {
      await tester.ensureVisible(toggle);
      await tester.tap(toggle);
      await tester.pumpAndSettle();
    }

    expect(preview.otherLanguage, isEmpty);
    await flip(twoWay);
    expect(preview.otherLanguage, 'en');
    await flip(twoWay);
    expect(preview.otherLanguage, isEmpty);
    await flip(twoWay);
    expect(preview.otherLanguage, 'en');
    await flip(enabled);
    expect(preview.targetLanguage, isEmpty);
    expect(preview.otherLanguage, isEmpty);
    expect(
      find.descendant(of: find.byKey(const ValueKey('next-live-target')), matching: find.text('Français (French)')),
      findsOneWidget,
    );
    expect(
      find.descendant(of: find.byKey(const ValueKey('next-live-other')), matching: find.text('English')),
      findsOneWidget,
    );
    await tester.pageBack();
    await tester.pumpAndSettle();
    expect(find.byTooltip('Translation off'), findsOneWidget);
    expect((await SharedPreferences.getInstance()).getStringList('next.live.translation.fixture-owner'), [
      'fr',
      'en',
      '0',
      '1',
    ]);

    final app = tester.widget<MaterialApp>(find.byType(MaterialApp));
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pumpAndSettle();
    await tester.pumpWidget(app);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Live Transcript'));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('next-live-translation-control')));
    await tester.pumpAndSettle();
    expect(tester.widget<SwitchListTile>(enabled).value, isFalse);
    expect(tester.widget<SwitchListTile>(twoWay).value, isTrue);
    await flip(enabled);
    expect(preview.targetLanguage, 'fr');
    expect(preview.otherLanguage, 'en');
  });
}
