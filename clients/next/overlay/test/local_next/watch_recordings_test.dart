import 'dart:convert';
import 'dart:io';
import 'dart:typed_data' show BytesBuilder;

import 'package:crypto/crypto.dart';
import 'package:flutter/cupertino.dart' show CupertinoSlider;
import 'package:flutter/material.dart';
import 'package:flutter/semantics.dart' show SemanticsAction;
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:omi/l10n/app_localizations.dart';
import 'package:omi/local_next/paired_library.dart';
import 'package:omi/local_next/recording_player_bar.dart';
import 'package:omi/local_next/watch_recordings.dart';
import 'package:omi/local_next/watch_recordings_page.dart';
import 'package:omi/services/capture/local_audio_journal.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _Loopback extends HttpOverrides {}

const _id = '00000000-0000-4000-8000-000000000001';
const _result = '00000000-0000-4000-8000-000000000002';
const _channel = MethodChannel('org.omilocal.next/watch');
const _share = MethodChannel('dev.fluttercommunity.plus/share');
final _key = List.filled(43, 'A').join();
final _group = PairedLibrary.savedGroupResultsId(_id);

Map<String, dynamic> _row({String? owner, String path = 'audio.wav'}) => {
  'id': _id,
  'owner': owner,
  'startedMS': 1700000000123,
  'offset': 80,
  'samples': 960016,
  'bytes': 80 + 960016 * 2,
  'partSamples': 960000,
  'nextPart': 0,
  'path': path,
};

Map<String, dynamic> _conversation(String id, String status) => {
  'id': id,
  'source': 'apple_watch',
  'status': status,
  'created_at': '2025-01-01T12:00:00Z',
  'started_at': '2025-01-01T12:00:00Z',
  'finished_at': null,
  'structured': {'title': 'Memo', 'overview': ''},
};

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  setUp(() => SharedPreferences.setMockInitialValues({}));
  tearDown(() {
    messenger.setMockMethodCallHandler(_channel, null);
    messenger.setMockMethodCallHandler(_share, null);
  });

  test(
    'watch replays an unconfirmed minute, checks finish and links only its own transcript',
    () => HttpOverrides.runWithHttpOverrides(() async {
      final dir = await Directory.systemTemp.createTemp('watch-delivery');
      addTearDown(() => dir.delete(recursive: true));
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      final library = PairedLibrary('http://127.0.0.1:${server.port}', _key);
      addTearDown(library.close);
      final owner = library.audioOwnerId;
      final file = File('${dir.path}/audio.wav');
      final row = _row(owner: owner, path: file.path);
      final audio = Uint8List(row['bytes'] as int)
        ..fillRange(0, 80, 255)
        ..last = 42;
      await file.writeAsBytes(audio);
      String? transcript;
      final acks = <int>[];
      messenger.setMockMethodCallHandler(_channel, (call) async {
        final args = call.arguments as Map?;
        if (call.method == 'snapshot') {
          return {
            'pairing': 'unpaired',
            'items': [row],
          };
        }
        expect(args?['owner'], owner);
        expect(args?['id'], _id);
        switch (call.method) {
          case 'verify':
            break;
          case 'ack':
            expect(args?['index'], row['nextPart']);
            acks.add(args!['index'] as int);
            row['nextPart'] = acks.length;
          case 'transcript':
            expect(acks, [0, 1, 2]);
            transcript = args!['text'] as String;
            row['result'] = args['result'];
            row['textPath'] = 'transcript.txt';
          default:
            fail(call.method);
        }
        return null;
      });
      var enabled = false, matches = false;
      final sent = <int>[];
      final hashes = <int, String>{};
      server.listen((request) async {
        expect(request.headers.value(HttpHeaders.authorizationHeader), 'Bearer $_key');
        final response = request.response..headers.contentType = ContentType.json;
        switch (request.uri.path) {
          case '/v1/users/profile':
            response.write(
              jsonEncode({
                'uid': 'alice',
                'local_audio_delivery_version': 2,
                'local_conversation_group_version': 1,
                if (enabled) 'local_watch_recording_version': 1,
              }),
            );
          case '/v1/local/audio/parts':
            final builder = BytesBuilder(copy: false);
            await request.forEach(builder.add);
            final body = builder.takeBytes();
            final data = ByteData.sublistView(body);
            final start = 12 + data.getUint32(8);
            final header = jsonDecode(utf8.decode(body.sublist(12, start))) as Map;
            final index = header['index'] as int;
            sent.add(index);
            expect(LocalAudioJournal.isWatchPart(body), isTrue);
            expect(header['recording_id'], _id);
            expect(header['server_id'], owner);
            expect(header['silence_seconds'], 0);
            expect(header['codec'], 'pcm16');
            if (index < 2) {
              expect(header['first_sample'], index * 960000);
              var count = 0;
              for (var pos = start; pos < body.length;) {
                final size = data.getUint32(pos);
                expect(size, inInclusiveRange(2, 4096));
                count += size;
                pos += 4 + size;
              }
              expect(count, index == 0 ? 1920000 : 32);
              expect(body[start + 4], 0);
              expect(body.last, index == 0 ? 0 : 42);
            } else {
              expect(header['kind'], 'finish');
              expect(header['id'], _id);
              expect(start, body.length);
            }
            final hash = sha256.convert(body).toString();
            expect(hashes.putIfAbsent(index, () => hash), hash);
            // Lose the second part's receipt, then receive a stale finish receipt.
            response.write(
              jsonEncode({
                'stored': true,
                'id': sent.length == 4 ? _result : header['id'],
                'sha256': sent.length == 2 ? hashes[0] : hash,
              }),
            );
          case final path when path == '/v1/conversations/$_group':
            expect(request.uri.queryParameters['resolve_local_recording'], 'true');
            response.write(
              jsonEncode({
                ..._conversation(_group, 'processing'),
                'external_data': {
                  'local_recording': {
                    'group': true,
                    'status': 'published',
                    'results': [_conversation(_result, 'completed')],
                  },
                },
              }),
            );
          case '/v1/conversations/$_result':
            expect(request.uri.queryParameters['include_recording_results'], 'true');
            response.write(
              jsonEncode({
                ..._conversation(_result, 'completed'),
                'external_data': {
                  'local_transcript': {'recording_results_id': matches ? _group : _id},
                },
                'transcript_segments': [
                  {'text': 'Привет', 'is_user': true, 'start': 0, 'end': 1},
                  {'text': 'watch', 'is_user': true, 'start': 1, 'end': 2},
                ],
              }),
            );
          default:
            fail(request.uri.path);
        }
        await response.close();
      });
      final first = WatchRecordings();
      await first.bind(library);
      expect(first.issues[_id], WatchIssue.update);
      expect(sent, isEmpty);
      enabled = true;
      await first.refresh();
      expect(first.issues[_id], WatchIssue.receipt);
      expect(acks, [0]);
      first.dispose();
      final second = WatchRecordings();
      addTearDown(second.dispose);
      final other = PairedLibrary('http://127.0.0.1:${server.port}', List.filled(43, 'B').join());
      addTearDown(other.close);
      await second.bind(other);
      expect(sent, [0, 1]);
      await second.bind(library);
      expect(second.issues[_id], WatchIssue.receipt);
      expect(acks, [0, 1]);
      expect(second.items.single.stored, isFalse);
      await second.refresh();
      expect(second.items.single.stored, isTrue);
      expect(transcript, isNull);
      matches = true;
      await second.refresh();
      expect(sent, [0, 1, 1, 2, 2]);
      expect(second.items.single.result, _result);
      expect(transcript, 'Привет\nwatch');
      expect(await file.exists(), isTrue);
    }, _Loopback()),
  );

  test(
    'explicit refresh discovers Live while a stored no-speech recording has no transcript',
    () => HttpOverrides.runWithHttpOverrides(() async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      final library = PairedLibrary('http://127.0.0.1:${server.port}', _key);
      addTearDown(library.close);
      final inbox = WatchRecordings();
      addTearDown(inbox.dispose);
      final row = _row(owner: library.audioOwnerId)..['nextPart'] = 3;
      messenger.setMockMethodCallHandler(_channel, (call) async {
        expect(call.method, 'snapshot');
        return {
          'pairing': 'unpaired',
          'items': [row],
        };
      });
      var live = 'disabled';
      server.listen((request) async {
        expect(request.headers.value(HttpHeaders.authorizationHeader), 'Bearer $_key');
        final response = request.response..headers.contentType = ContentType.json;
        switch (request.uri.path) {
          case '/v1/users/profile':
            response.write(
              jsonEncode({
                'uid': 'alice',
                'local_audio_delivery_version': 2,
                'local_conversation_group_version': 1,
                'local_watch_recording_version': 1,
                'local_watch_live_version': 1,
                'local_transcription': {
                  'live': {'status': live},
                },
              }),
            );
          case final path when path == '/v1/conversations/$_group':
            response.write(
              jsonEncode({
                ..._conversation(_group, 'completed'),
                'external_data': {
                  'local_recording': {'group': true, 'status': 'no_speech'},
                },
              }),
            );
          default:
            fail(request.uri.path);
        }
        await response.close();
      });
      await inbox.bind(library);
      expect(library.watchLiveStatus, 'disabled');
      expect(inbox.issues[_id], WatchIssue.noSpeech);
      live = 'ready';
      await inbox.recheck();
      expect(library.watchLiveStatus, 'ready');
      expect(inbox.items.single.stored, isTrue);
      expect(inbox.items.single.result, isNull);
    }, _Loopback()),
  );

  test(
    'manual and automatic delivery wait for a compatible profile before binding local audio',
    () => HttpOverrides.runWithHttpOverrides(() async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      final library = PairedLibrary('http://127.0.0.1:${server.port}', _key);
      addTearDown(library.close);
      final inbox = WatchRecordings();
      addTearDown(inbox.dispose);
      var updated = false;
      server.listen((request) async {
        expect(request.uri.path, '/v1/users/profile');
        request.response.headers.contentType = ContentType.json;
        request.response.write(
          jsonEncode({
            'uid': 'alice',
            'local_audio_delivery_version': 2,
            'local_conversation_group_version': 1,
            if (updated) 'local_watch_recording_version': 1,
          }),
        );
        await request.response.close();
      });
      final writes = <String>[];
      messenger.setMockMethodCallHandler(_channel, (call) async {
        if (call.method == 'snapshot') {
          return {
            'pairing': 'unpaired',
            'items': [_row()],
          };
        }
        expect((call.arguments as Map)['owner'], library.audioOwnerId);
        writes.add(call.method);
        return null;
      });
      Future<void> tryBoth() async {
        await inbox.configure(automatic: library.audioOwnerId, returnText: true);
        await inbox.send(inbox.items.single);
      }

      await inbox.bind(library);
      await tryBoth();
      expect(writes, isEmpty);
      await inbox.recheck();
      expect(library.verified, isTrue);
      await tryBoth();
      expect(writes, isEmpty);
      updated = true;
      await inbox.recheck();
      await tryBoth();
      expect(writes, ['configure', 'bind']);
      await inbox.refresh();
    }, _Loopback()),
  );

  testWidgets('iOS playback exposes one adjustable time and commits VoiceOver, tap and drag seeks', (tester) async {
    final seeks = <Duration>[];
    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        theme: ThemeData(platform: TargetPlatform.iOS),
        home: Scaffold(
          body: RecordingPlayerBar(
            duration: const Duration(seconds: 60),
            position: const Duration(seconds: 30),
            playing: false,
            speed: 1,
            onToggle: () {},
            onSpeed: null,
            onSeek: seeks.add,
          ),
        ),
      ),
    );
    final slider = find.byType(CupertinoSlider);
    expect(slider, findsOneWidget);
    final position = find.semantics.byLabel('Playback position');
    final data = position.evaluate().single.getSemanticsData();
    expect(data.value, '0:30 / 1:00');
    expect(data.increasedValue, '0:36 / 1:00');
    expect(data.decreasedValue, '0:24 / 1:00');
    tester.semantics.increase(position);
    tester.semantics.decrease(position);
    expect(seeks, [const Duration(seconds: 36), const Duration(seconds: 24)]);
    await tester.tapAt(tester.getTopRight(slider) + const Offset(-3, 20));
    await tester.pump();
    expect(seeks.last, const Duration(minutes: 1));
    await tester.drag(slider, const Offset(-160, 0));
    await tester.pumpAndSettle();
    expect(seeks, hasLength(4));
    expect(seeks.last.inSeconds, inInclusiveRange(1, 29));
  });

  for (final language in ['en', 'ru']) {
    testWidgets('$language local watch inbox and WAV export are available without a server', (tester) async {
      final ru = language == 'ru';
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = Size(ru ? 320 : 390, 780);
      addTearDown(tester.view.reset);
      final inbox = WatchRecordings();
      final row = _row();
      addTearDown(inbox.dispose);
      messenger.setMockMethodCallHandler(_channel, (call) async {
        expect(call.method, 'snapshot');
        return {
          'items': [row],
          'pairing': 'installed',
          'sendText': true,
        };
      });
      await inbox.refresh();
      await tester.pumpWidget(
        MaterialApp(
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          locale: Locale(language),
          theme: (ru ? ThemeData.light() : ThemeData.dark()).copyWith(platform: TargetPlatform.iOS),
          builder: (context, child) => MediaQuery(
            data: MediaQuery.of(context).copyWith(textScaler: TextScaler.linear(ru ? 2 : 1)),
            child: child!,
          ),
          home: Builder(
            builder: (context) => Scaffold(
              body: WatchRecordingsShortcut(
                inbox: inbox,
                onPressed: () => Navigator.push(
                  context,
                  MaterialPageRoute<void>(
                    builder: (_) => WatchRecordingsPage(inbox: inbox, servers: const {'other': 'Studio'}),
                  ),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.textContaining(ru ? 'без сервера' : 'without a server'), findsOneWidget);
      await tester.tap(find.text('Apple Watch · 1'));
      await tester.pumpAndSettle();
      final card = find.byKey(const ValueKey(_id));
      await tester.scrollUntilVisible(card, 300);
      await tester.ensureVisible(card);
      await tester.pumpAndSettle();
      expect(find.text(ru ? 'На iPhone' : 'On iPhone'), findsOneWidget);
      await tester.tap(card);
      await tester.pumpAndSettle();
      final share = find.text(ru ? 'Поделиться WAV' : 'Share WAV');
      await tester.scrollUntilVisible(share, 180);
      expect(share, findsOneWidget);
      Map? payload;
      messenger.setMockMethodCallHandler(_share, (call) async {
        expect(call.method, 'share');
        payload = call.arguments as Map;
        return 'test';
      });
      await tester.ensureVisible(share);
      await tester.pumpAndSettle();
      await tester.tap(share);
      await tester.pumpAndSettle();
      expect(payload?['paths'], ['audio.wav']);
      expect(payload?['mimeTypes'], ['audio/wav']);
      expect(find.byIcon(Icons.delete_outline), findsNothing);
      expect(find.byIcon(Icons.cloud_upload_outlined), findsNothing);
      expect(tester.takeException(), isNull);
      await tester.tap(find.byType(BackButton));
      await tester.pumpAndSettle();
      expect(card, findsOneWidget);
      row.addAll({'owner': 'other', 'nextPart': 3});
      await inbox.refresh();
      await tester.pumpAndSettle();
      await tester.scrollUntilVisible(card, 200);
      expect(find.textContaining('Studio'), findsOneWidget);
      expect(find.textContaining(ru ? 'Аудио сохранено' : 'Audio saved'), findsOneWidget);
      await tester.ensureVisible(card);
      await tester.pumpAndSettle();
      await tester.tap(card);
      await tester.pumpAndSettle();
      expect(find.semantics.byLabel(ru ? 'Позиция воспроизведения' : 'Playback position'), findsOne);
      final dir = (await tester.runAsync(() => Directory.systemTemp.createTemp('watch-export')))!;
      addTearDown(() => dir.delete(recursive: true));
      final text = File('${dir.path}/memo.txt');
      await tester.runAsync(() => text.writeAsString('Watch memo'));
      row.addAll({'result': _result, 'textPath': text.path});
      await inbox.refresh();
      // Export controls must be usable even while the transcript file is loading.
      await tester.pump();
      final ready = find.text(ru ? 'Текст готов' : 'Transcript ready');
      await tester.ensureVisible(ready);
      await tester.pump();
      expect(tester.getSemantics(ready).getSemanticsData().flagsCollection.isLiveRegion, isTrue);
      final txt = find.text(ru ? 'Поделиться TXT' : 'Share TXT');
      final both = find.text(ru ? 'Поделиться аудио и текстом' : 'Share audio and text');
      for (final action in [share, txt, both]) {
        await tester.scrollUntilVisible(action, 90);
        await tester.ensureVisible(action);
        await tester.pump();
        final data = tester.getSemantics(action).getSemanticsData();
        expect(data.label, isNotEmpty);
        expect(data.hasAction(SemanticsAction.tap), isTrue);
      }
      await tester.tap(both);
      await tester.pump();
      expect(payload?['paths'], ['audio.wav', text.path]);
      expect(payload?['mimeTypes'], ['audio/wav', 'text/plain']);
      expect(tester.takeException(), isNull);
    });
  }
}
