import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:omi/l10n/app_localizations.dart';
import 'package:omi/local_next/live_preview.dart';
import 'package:omi/local_next/paired_library.dart';
import 'package:omi/local_next/processing.dart';
import 'package:omi/local_next/watch_device.dart';
import 'package:omi/local_next/watch_recordings.dart';
import 'package:omi/local_next/watch_recordings_page.dart';
import 'package:omi/local_next/watch_source.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _Loopback extends HttpOverrides {}

const _id = '00000000-0000-4000-8000-000000000001';
const _other = '00000000-0000-4000-8000-000000000002';
const _channel = MethodChannel('org.omilocal.next/watch');
final _key = List.filled(43, 'A').join();
final _messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

class _Companion {
  String phase = 'recording', id = _id;
  String pairing = 'installed';
  int reconnects = 0;
  int revision = 100, samples = 16000 * 62;
  String? session;
  int sequence = 0;
  bool pending = false, allowLive = true, reachable = true, refuse = false;
  final commands = <Map>[];

  Map<String, Object> get state => {
    'version': 1,
    'timestamp': ++revision,
    if (session != null) 'session': session!,
    if (session != null) 'sequence': ++sequence,
    'phase': phase,
    if (phase == 'recording' || phase == 'paused') 'id': id,
    'requestPending': pending,
    'canStart': phase == 'idle',
    'allowLive': allowLive,
    'samples': samples,
    'battery': 78,
    'startBattery': 80,
    'dimmed': 42,
    'files': 3,
    'pending': 1,
    'bytes': 4512000,
  };

  Future<Object?> handle(MethodCall call) async {
    if (call.method == 'reconnectWatch') {
      reconnects++;
      return null;
    }
    if (call.method == 'snapshot') {
      return {'items': [], 'pairing': pairing, 'reachable': reachable, 'watchState': state};
    }
    expect(call.method, 'watchControl');
    final message = call.arguments as Map;
    commands.add(message);
    if (refuse) return {'accepted': false, 'watchState': state};
    switch (message['op']) {
      case 'requestStart':
        pending = true;
      case 'pause':
        phase = 'paused';
      case 'resume':
        phase = 'recording';
      case 'stop':
        phase = 'idle';
    }
    return {'accepted': true, 'watchState': state};
  }
}

Future<dynamic> _event(String method, Object arguments) async {
  const codec = StandardMethodCodec();
  final reply = Completer<Object?>();
  await _messenger.handlePlatformMessage(
    _channel.name,
    codec.encodeMethodCall(MethodCall(method, arguments)),
    (data) => reply.complete(data == null ? null : codec.decodeEnvelope(data)),
  );
  return reply.future;
}

Future<void> _until(Listenable source, bool Function() predicate) {
  if (predicate()) return Future.value();
  final result = Completer<void>();
  void onChange() {
    if (!result.isCompleted && predicate()) result.complete();
  }

  source.addListener(onChange);
  return result.future.timeout(const Duration(seconds: 5)).whenComplete(() => source.removeListener(onChange));
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late _Companion watch;
  late WatchRecordings inbox;
  setUp(() {
    SharedPreferences.setMockInitialValues({});
    watch = _Companion();
    _messenger.setMockMethodCallHandler(_channel, watch.handle);
    inbox = WatchRecordings();
  });
  tearDown(() {
    inbox.dispose();
    _messenger.setMockMethodCallHandler(_channel, null);
  });

  testWidgets('activation delay never instructs the user to pair again or enables stale controls', (tester) async {
    watch.pairing = 'checking';
    await inbox.refresh();
    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        locale: const Locale('en'),
        home: Scaffold(
          body: WatchSource(inbox: inbox, serverName: 'Studio'),
        ),
      ),
    );
    expect(find.textContaining('Waiting for Apple Watch'), findsOneWidget);
    expect(find.textContaining('Pair an Apple Watch'), findsNothing);
    await _event('watchReachable', true);
    await _event('watchState', watch.state);
    await tester.pump();
    expect(inbox.device.state, isNull);
    expect(watch.commands, isEmpty);
    expect(watch.reconnects, 0);

    watch.pairing = 'unpaired';
    await inbox.recheck();
    await tester.pump();
    expect(watch.reconnects, 1);
    expect(find.textContaining('Pair an Apple Watch'), findsOneWidget);
    watch.pairing = 'unconfirmed';
    await inbox.recheck();
    await tester.pump();
    expect(watch.reconnects, 1);
    expect(find.textContaining('Open Omi Next on your watch'), findsOneWidget);
    expect(find.byKey(const ValueKey('watch-stop')), findsNothing);
    watch.pairing = 'installed';
    await _event('watchReachable', true);
    await tester.pumpAndSettle();
    expect(inbox.device.ready, isTrue);
    expect(find.byKey(const ValueKey('watch-stop')), findsOneWidget);
    await _event('watchReset', false);
    await tester.pump();
    expect(find.textContaining('Waiting for Apple Watch'), findsOneWidget);
    expect(find.byKey(const ValueKey('watch-stop')), findsNothing);
  });

  test('unconfirmed context cannot control a watch, and cancellation clears the start request', () async {
    watch.reachable = false;
    await inbox.refresh();
    final device = inbox.device;
    expect(device.state!.seconds, 62);
    expect(device.ready, isFalse);
    await device.control('stop', recording: _id);
    expect(watch.commands, isEmpty);
    for (final changes in [
      {'version': 2},
      {'id': 'invalid'},
      {'samples': -1},
      {'pending': 4},
      {'battery': 101},
      {'phase': 'other'},
      {'session': _id},
      {'sequence': 1},
      {'session': _id, 'sequence': 0},
      {'session': 'invalid', 'sequence': 1},
    ]) {
      expect(WatchState.parse({...watch.state, ...changes}), isNull);
    }
    watch.phase = 'idle';
    await _event('watchReachable', true);
    await _until(device, () => device.ready);
    await device.control('requestStart');
    expect(device.requested, isTrue);
    await device.control('requestStart');
    expect(watch.commands.where((m) => m['op'] == 'requestStart'), hasLength(1));
    expect(watch.commands.last.containsKey('id'), isFalse);
    watch.pending = false;
    await device.refresh();
    expect(device.requested, isFalse);
    watch.phase = 'recording';
    await device.refresh();
    await device.control('stop', recording: _other);
    expect(watch.commands.last['op'], 'status');
    await device.control('pause', recording: _id);
    expect(device.state!.paused, isTrue);
    await device.control('pause', recording: _id);
    expect(watch.commands.where((m) => m['op'] == 'pause'), hasLength(1));
    await device.control('resume', recording: _id);
    await device.control('stop', recording: _id);
    expect(watch.commands.skip(watch.commands.length - 3).map((m) => (m['op'], m['id'])), [
      ('pause', _id),
      ('resume', _id),
      ('stop', _id),
    ]);
    device.update({...watch.state, 'phase': 'recording', 'id': _other, 'timestamp': 1});
    expect(device.state!.phase, WatchPhase.idle);
    await _event('watchReset', false);
    expect(device.ready, isFalse);
    expect(device.state, isNull);
  });

  test('watch controls survive clock rollback and ignore delayed context across restarts', () async {
    watch.session = _id;
    final device = inbox.device;
    await inbox.refresh();
    await _until(device, () => device.ready);
    final before = watch.state;
    watch.revision = 50;
    await device.control('pause', recording: _id);
    expect(device.state!.paused, isTrue);
    device.update(before);
    expect(device.state!.paused, isTrue);
    watch.revision = 40;
    await device.control('stop', recording: _id);
    expect(device.state!.phase, WatchPhase.idle);
    watch.revision = 30;
    await device.refresh();
    expect(device.state!.timestamp, 31);
    final oldSession = watch.state;
    watch
      ..session = _other
      ..sequence = 0
      ..revision = 10
      ..phase = 'recording';
    await device.refresh();
    device.update(oldSession);
    expect(device.ready, isTrue);
    expect(device.state!.recording, isTrue);
    expect(device.state!.timestamp, 11);
  });

  test('a direct refresh resolves a failed control without retrying it', () async {
    final device = inbox.device;
    await inbox.refresh();
    await _until(device, () => device.ready);
    watch.refuse = true;
    await device.control('stop', recording: _id);
    expect(device.failed, isTrue);
    expect(device.state!.recording, isTrue);
    device.update(watch.state);
    expect(device.failed, isTrue);
    watch.refuse = false;
    await device.refresh();
    expect(device.failed, isFalse);
    expect(device.state!.recording, isTrue);
    expect(watch.commands.where((m) => m['op'] == 'stop'), hasLength(1));
  });

  test(
    'one foreground viewer forwards only matching saved watch PCM and receives translated live captions',
    () => HttpOverrides.runWithHttpOverrides(() async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      final library = PairedLibrary('http://127.0.0.1:${server.port}', _key);
      addTearDown(library.close);
      final packets = <int>[];
      final allSent = Completer<void>();
      final connected = Completer<WebSocket>();
      final translation = Completer<Map>();
      final pcm = Uint8List.fromList(List.generate(32000, (index) => index % 251));
      var supported = false;
      server.listen((request) async {
        expect(request.headers.value(HttpHeaders.authorizationHeader), 'Bearer $_key');
        if (request.uri.path == '/v1/users/profile') {
          request.response
            ..headers.contentType = ContentType.json
            ..write(
              jsonEncode({
                'uid': 'alice',
                'local_audio_delivery_version': 2,
                'local_conversation_group_version': 1,
                'local_watch_recording_version': 1,
                if (supported) 'local_watch_live_version': 1,
                'local_transcription': {
                  'live': {'status': 'ready'},
                },
              }),
            );
          await request.response.close();
          return;
        }
        expect(request.uri.path, '/v4/listen');
        expect(request.uri.queryParameters, containsPair('source', 'apple_watch'));
        expect(request.uri.queryParameters, containsPair('codec', 'pcm16'));
        expect(request.uri.queryParameters, containsPair('sample_rate', '16000'));
        expect(request.uri.queryParameters, containsPair('channels', '1'));
        expect(request.headers.value('X-Omi-Local-Audio-Outbox'), '1');
        expect(request.headers.value('X-Omi-Local-Recording-Group'), isNull);
        expect(request.headers.value('X-Omi-Local-Group-Silence'), isNull);
        final socket = await WebSocketTransformer.upgrade(request, compression: CompressionOptions.compressionOff);
        socket.listen((event) {
          if (event is String) {
            final control = jsonDecode(event) as Map;
            if (control['type'] == 'translation') translation.complete(control);
          } else {
            final chunk = event as List<int>;
            expect(chunk.length, inInclusiveRange(2, 4096));
            packets.addAll(chunk);
            if (packets.length == pcm.length) allSent.complete();
          }
        });
        connected.complete(socket);
        socket.add(jsonEncode({'type': 'service_status', 'provider': 'local_live_preview', 'status': 'ready'}));
      });
      await library.verify();
      await inbox.bind(library);
      final device = inbox.device;
      await _until(device, () => device.ready);
      expect(device.view(_id, library), isFalse);
      supported = true;
      await inbox.recheck();
      expect(library.watchLive, isTrue);
      watch.allowLive = false;
      await device.refresh();
      expect(device.view(_id, library), isFalse);
      watch.allowLive = true;
      await device.refresh();
      expect(device.view(_other, library), isFalse);
      expect(watch.commands.every((m) => m['op'] == 'status'), isTrue);
      final preview = device.preview!;
      preview.setTranslation('ru');
      final phone = ValueNotifier(false);
      addTearDown(phone.dispose);
      bool phoneBusy() => phone.value;
      library.ownerChange.attachCapture(phoneBusy, changes: phone);
      final busy = <bool>[];
      library.ownerChange.addListener(() => busy.add(library.ownerChange.captureBusy));
      expect(library.ownerChange.captureBusy, isFalse);
      expect(device.view(_id, library), isTrue);
      expect(busy, [true]);
      await expectLater(library.activateProcessing({}), throwsA(NextProcessingFailure.conflict));
      expect(device.viewing, isTrue);
      final peer = await connected.future.timeout(const Duration(seconds: 5));
      addTearDown(peer.close);
      await _until(preview, () => preview.phase == NextPreviewPhase.listening);
      expect(await translation.future.timeout(const Duration(seconds: 5)), {
        'type': 'translation',
        'language': 'ru',
        'revision': 1,
      });
      final token = watch.commands.singleWhere((m) => m['op'] == 'live')['token'];
      final frame = {'id': _id, 'token': token, 'first': watch.samples, 'pcm': pcm};
      for (final invalid in [
        {'token': _other},
        {'id': _other},
        {'pcm': Uint8List(3)},
        {'pcm': Uint8List(32002)},
        {'first': -1},
        {'first': watch.samples - 1600},
      ]) {
        expect(await _event('watchFrame', {...frame, ...invalid}), isFalse);
      }
      expect(await _event('watchFrame', frame), isTrue);
      expect(await _event('watchFrame', frame), isFalse);
      await allSent.future.timeout(const Duration(seconds: 5));
      expect(packets, orderedEquals(pcm));
      expect(device.seconds, 63);
      peer.add(
        jsonEncode({
          'type': 'local_transcript_snapshot',
          'preview_id': 'draft',
          'revision': 1,
          'translation_revision': 1,
          'segments': [
            {
              'id': 'line',
              'start': 0,
              'end': 1,
              'text': 'A test',
              'is_draft': true,
              'translations': [
                {'lang': 'ru', 'text': 'Проверка'},
              ],
            },
          ],
        }),
      );
      await _until(preview, () => preview.visibleLines.isNotEmpty);
      final line = preview.visibleLines.single;
      expect((line.start, line.end, line.text, line.translations['ru']), (62.0, 63.0, 'A test', 'Проверка'));
      expect(inbox.items, isEmpty);
      watch.revision = 10;
      await device.control('pause', recording: _id);
      expect(preview.phase, NextPreviewPhase.idle);
      expect(await _event('watchFrame', {...frame, 'first': 16000 * 63}), isFalse);
      expect(busy, [true, false]);
      phone.value = true;
      expect(library.ownerChange.tryHold(), isFalse);
      phone.value = false;
      library.ownerChange.detachCapture(phoneBusy);
      expect(library.ownerChange.tryHold(), isTrue);
      expect(device.viewing, isFalse);
      expect(watch.commands.last['op'], 'leave');
      library.ownerChange.release();
      await inbox.bind(null);
      expect(device.preview, isNull);
    }, _Loopback()),
  );

  for (final ru in [false, true]) {
    testWidgets('watch in the device list and inbox at ${ru ? 'large Russian' : 'English'} type', (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = Size(ru ? 320 : 390, 844);
      addTearDown(tester.view.reset);
      final library = PairedLibrary('http://127.0.0.1:48151', _key)
        ..verified = true
        ..audioDelivery = true
        ..watchRecordings = true
        ..watchLive = true
        ..watchLiveStatus = 'ready';
      addTearDown(library.close);
      await inbox.bind(library);
      await tester.pumpWidget(
        MaterialApp(
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          locale: Locale(ru ? 'ru' : 'en'),
          theme: ThemeData.dark().copyWith(platform: TargetPlatform.iOS),
          builder: (context, child) => MediaQuery(
            data: MediaQuery.of(context).copyWith(textScaler: TextScaler.linear(ru ? 2 : 1)),
            child: child!,
          ),
          home: Builder(
            builder: (context) => Scaffold(
              body: SafeArea(
                child: SingleChildScrollView(
                  child: WatchSource(
                    inbox: inbox,
                    serverName: 'Studio',
                    openInbox: () => Navigator.push(
                      context,
                      MaterialPageRoute<void>(
                        builder: (_) => WatchRecordingsPage(inbox: inbox, servers: {library.audioOwnerId: 'Studio'}),
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('78%'), findsOneWidget);
      expect(find.textContaining('1:02'), findsOneWidget);
      final live = find.byKey(const ValueKey('watch-live'));
      await tester.tap(live);
      await tester.pumpAndSettle();
      expect(find.textContaining('Studio'), findsOneWidget);
      await tester.tap(find.descendant(of: find.byType(AlertDialog), matching: find.byType(TextButton)));
      await tester.pumpAndSettle();
      expect(watch.commands.any((m) => m['op'] == 'live'), isFalse);
      // The compact action changes position when the width or text size changes.
      await tester.tap(live);
      await tester.pumpAndSettle();
      await tester.tap(find.descendant(of: find.byType(AlertDialog), matching: find.byType(FilledButton)));
      await tester.pumpAndSettle();
      final originalSize = tester.view.physicalSize;
      tester.view.physicalSize = Size(ru ? 740 : 320, 844);
      await tester.pumpAndSettle();
      expect(inbox.device.viewing, isTrue);
      expect(find.byKey(const ValueKey('next-live-stop')), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('next-live-translation-control')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('next-live-translation-enabled')), findsOneWidget);
      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      expect(inbox.device.viewing, isTrue);
      expect(find.byKey(const ValueKey('next-live-translation-enabled')), findsNothing);
      await tester.tap(find.byType(BackButton));
      await tester.pumpAndSettle();
      expect(inbox.device.viewing, isFalse);
      expect(watch.commands.last['op'], 'leave');
      tester.view.physicalSize = originalSize;
      await tester.pumpAndSettle();
      await tester.tap(find.text('Apple Watch'));
      await tester.pumpAndSettle();
      expect(find.textContaining(ru ? 'Ждут передачи' : 'waiting for iPhone'), findsOneWidget);
      final pause = find.byKey(const ValueKey('watch-pause'));
      expect(tester.getCenter(pause).dy, lessThan(700));
      await tester.tap(pause);
      await tester.pumpAndSettle();
      expect(find.textContaining(ru ? 'На паузе' : 'Paused'), findsOneWidget);
      await tester.tap(pause);
      await tester.pumpAndSettle();
      expect(live, findsOneWidget);
      expect(tester.getCenter(live).dy, lessThan(700));
      await tester.tap(live);
      await tester.pumpAndSettle();
      await tester.tap(find.descendant(of: find.byType(AlertDialog), matching: find.byType(FilledButton)));
      await tester.pumpAndSettle();
      expect(inbox.device.viewing, isTrue);
      expect(find.textContaining('Apple Watch · 1:02'), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('watch-pause')));
      await tester.pumpAndSettle();
      expect(inbox.device.viewing, isTrue);
      inbox.device.connection(false);
      await tester.pumpAndSettle();
      expect(inbox.device.viewing, isTrue);
      await tester.tap(find.byIcon(Icons.tune));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('next-live-speaker-control')), findsOneWidget);
      inbox.device.foreground(false);
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('next-live-speaker-control')), findsNothing);
      expect(find.byKey(const ValueKey('watch-source')), findsOneWidget);
      expect(find.byKey(const ValueKey('next-live-stop')), findsNothing);
      expect(inbox.device.viewing, isFalse);
      expect(watch.commands.last['op'], 'leave');
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox.shrink());
    });
  }
}
