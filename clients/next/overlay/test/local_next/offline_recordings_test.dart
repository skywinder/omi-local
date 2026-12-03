import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:omi/backend/schema/conversation.dart';
import 'package:omi/l10n/app_localizations.dart';
import 'package:omi/local_next/offline_downloads.dart';
import 'package:omi/local_next/offline_recordings.dart';
import 'package:omi/local_next/offline_recordings_page.dart';
import 'package:omi/local_next/paired_library.dart';
import 'package:shared_preferences/shared_preferences.dart';

const _id = '7bbadf12-0000-4000-8100-000000000001';
const _otherId = '7bbadf12-0000-4000-8100-000000000002';
const _firstOwner = 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa';
const _secondOwner = 'bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb';

Map<String, dynamic> _recording(String id, {String created = '2026-01-02T11:00:00Z'}) => {
  'id': id,
  'created_at': created,
  'started_at': '2026-01-02T11:00:00Z',
  'finished_at': '2026-01-02T11:00:20Z',
  'status': 'completed',
  'source': 'phone',
  'structured': {'title': 'Download fixture', 'overview': 'Offline summary'},
  'transcript_segments': [
    {'id': 'line', 'text': 'Saved text with a timestamp', 'start': 7, 'end': 14, 'is_user': false},
  ],
  'external_data': {
    'local_transcript': {'recording_results_id': _otherId, 'private_provider_setting': 'never saved'},
  },
};

ServerConversation _conversation(String id) => ServerConversation.fromJson(_recording(id));

Future<int> _audio(File file, int remaining) async {
  const length = 900;
  if (remaining < length) throw OfflineRecordingFailure.limit;
  await file.writeAsBytes(List.filled(length, 0));
  return length;
}

class _OfflineLibrary extends PairedLibrary {
  _OfflineLibrary(this._records, [String origin = '100.64.1.2']) : super(origin, 'A' * 43);
  final NextOfflineRecordings _records;
  @override
  NextOfflineRecordings get offlineRecordings => _records;
}

class _DisconnectedLibrary extends _OfflineLibrary {
  _DisconnectedLibrary(super.records);
  int detailRequests = 0;

  @override
  Future<ServerConversation> detail(String id) async {
    detailRequests++;
    throw LibraryFailure.unavailable;
  }
}

class _LoopbackHttpOverrides extends HttpOverrides {}

void main() {
  late Directory directory;
  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    directory = await Directory.systemTemp.createTemp('next-offline-test-');
  });
  tearDown(() => directory.delete(recursive: true));
  NextOfflineRecordings store(String owner, {int limit = NextOfflineRecordings.byteLimit}) =>
      NextOfflineRecordings(owner, directory: () async => directory, limit: limit);

  test('a partial download and revocation leave no readable copy; the device limit spans owners', () async {
    final one = store(_firstOwner, limit: 2500);
    final two = store(_secondOwner, limit: 2500);
    await expectLater(
      one.save(
        _id,
        load: () async => _conversation(_id),
        canPublish: () => true,
        download: (target, _) async {
          await target.writeAsBytes([1, 2, 3]);
          throw const SocketException('fixture disconnected');
        },
      ),
      throwsA(isA<SocketException>()),
    );
    expect(await one.read(_id), isNull);
    expect(await one.list(), isEmpty);

    var permitted = true;
    await expectLater(
      one.save(
        _id,
        load: () async => _conversation(_id),
        canPublish: () => permitted,
        download: (target, _) async {
          final bytes = await _audio(target, 900);
          permitted = false;
          return bytes;
        },
      ),
      throwsA(OfflineRecordingFailure.unavailable),
    );
    expect(await one.list(), isEmpty);

    final begin = Completer<void>();
    final publish = Completer<void>();
    final first = one.save(
      _id,
      load: () async => _conversation(_id),
      canPublish: () => true,
      download: (target, budget) async {
        begin.complete();
        await publish.future;
        return _audio(target, budget);
      },
    );
    await begin.future;
    expect(await one.list(), isEmpty); // Both files are still in a staging directory.
    final second = two.save(
      _otherId,
      load: () async => _conversation(_otherId),
      canPublish: () => true,
      download: _audio,
    );
    final rejected = expectLater(second, throwsA(OfflineRecordingFailure.limit));
    publish.complete();
    await first;
    await rejected;
    expect(await two.read(_id), isNull);
    final saved = (await store(_firstOwner).list()).single;
    expect((await saved.readDetail()).transcriptSegments.single.start, 7);
    expect((await saved.readDetail()).externalIntegration?.localTranscript, isEmpty);
    await one.remove(_id);
    await two.save(_otherId, load: () async => _conversation(_otherId), canPublish: () => true, download: _audio);
    await one.clear();
    expect(await two.list(), hasLength(1));
  });

  test(
    'automatic download persists, retries, skips old and removed copies, and respects bulk removal',
    () => HttpOverrides.runWithHttpOverrides(() async {
      final records = store(_firstOwner);
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      final library = _OfflineLibrary(records, 'http://127.0.0.1:${server.port}')
        ..verified = true
        ..audioPlayback = true;
      addTearDown(library.close);
      var now = DateTime.utc(2026, 1, 2, 10);
      var available = false;
      var foreground = true;
      final requests = <Uri>[];
      final newer = _recording(_id);
      final older = _recording(_otherId, created: '2026-01-02T09:00:00Z');
      final wav = [...ascii.encode('RIFF'), 0, 0, 0, 0, ...ascii.encode('WAVE'), 1, 2, 3, 4];
      server.listen((request) async {
        requests.add(request.uri);
        expect(request.headers.value(HttpHeaders.authorizationHeader), 'Bearer ${'A' * 43}');
        final response = request.response;
        if (request.uri.path == '/v1/conversations') {
          final first = request.uri.queryParameters['offset'] == '0';
          response.headers.set('x-omi-has-more', '$first');
          response.write(jsonEncode(first ? [older] : [newer]));
        } else if (request.uri.path == '/v1/conversations/$_id') {
          response.write(jsonEncode(newer));
        } else if (available && request.uri.path == '/v1/local/conversations/$_id/audio') {
          response.headers.contentType = ContentType('audio', 'wav');
          response.contentLength = wav.length;
          response.add(wav);
        } else {
          response.statusCode = 503;
        }
        await response.close();
      });

      final first = NextOfflineDownloads(library, isForeground: () => foreground, now: () => now);
      await first.sync();
      expect(first.enabled, isFalse);
      expect(requests, isEmpty);
      await first.setEnabled(true);
      await first.sync();
      expect(await records.list(), isEmpty);
      expect(requests.first.queryParameters, {
        'limit': '30',
        'offset': '0',
        'statuses': 'completed',
        'include_discarded': 'true',
        'start_date': '2026-01-02T10:00:00.000Z',
        'list_fields_only': 'true',
      });
      expect(requests[1].queryParameters['offset'], '1');
      first.dispose();

      available = true;
      final restored = NextOfflineDownloads(library, isForeground: () => foreground, now: () => now);
      addTearDown(restored.dispose);
      foreground = false;
      requests.clear();
      await restored.sync();
      expect(restored.enabled, isTrue);
      expect(requests, isEmpty);
      foreground = true;
      await restored.sync();
      expect(await (await records.list()).single.audio.readAsBytes(), wav);
      expect(await records.bytesUsed(), greaterThan(wav.length));

      await records.remove(_id);
      restored.copyRemoved();
      await restored.sync();
      expect(await records.list(), isEmpty);
      expect(await library.saveOfflineRecording(_id), isTrue);
      now = DateTime.utc(2026, 1, 2, 12);
      final otherServer = store(_secondOwner);
      await otherServer.save(
        _otherId,
        load: () async => _conversation(_otherId),
        canPublish: () => true,
        download: _audio,
      );
      await restored.clearAll();
      await restored.sync();
      expect(restored.enabled, isTrue);
      expect(await records.list(), isEmpty);
      expect(await otherServer.list(), isEmpty);
      expect(await records.bytesUsed(), 0);
    }, _LoopbackHttpOverrides()),
  );

  testWidgets('offline settings show storage and clear local copies after confirming', (tester) async {
    final records = store(_firstOwner);
    final library = _DisconnectedLibrary(records);
    final downloads = NextOfflineDownloads(library, isForeground: () => true);
    addTearDown(downloads.dispose);
    addTearDown(library.close);
    await tester.runAsync(
      () => records.save(_id, load: () async => _conversation(_id), download: _audio, canPublish: () => true),
    );
    await tester.runAsync(() async {
      await downloads.ready;
      await tester.pumpWidget(
        MaterialApp(
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: OfflineRecordingsPage(library: library, downloads: downloads),
        ),
      );
    });
    for (var i = 0; i < 10 && find.text('Download fixture').evaluate().isEmpty; i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 15)));
      await tester.pump();
    }
    expect(find.text('<0.1 MiB of 1 GiB used across all paired servers'), findsOneWidget);
    final toggle = find.widgetWithText(SwitchListTile, 'Automatically download recordings');
    expect(tester.widget<SwitchListTile>(toggle).value, isFalse);
    expect(tester.widget<SwitchListTile>(toggle).onChanged, isNotNull);
    await tester.runAsync(() async {
      await tester.tap(toggle);
      await tester.pump();
    });
    await tester.pumpAndSettle();
    expect(tester.widget<SwitchListTile>(toggle).value, isTrue);
    await tester.runAsync(() async {
      await tester.tap(find.text('Download fixture'));
      await tester.pump();
    });
    for (var i = 0; i < 10 && find.text('Offline copy').evaluate().isEmpty; i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 15)));
      await tester.pump();
    }
    expect(find.text('Offline copy'), findsOneWidget);
    await tester.pumpAndSettle();
    expect(find.byTooltip('Play'), findsOneWidget);
    await tester.tap(find.text('Transcript'));
    await tester.pumpAndSettle();
    expect(find.textContaining('Saved text with a timestamp', findRichText: true), findsOneWidget);
    expect(library.detailRequests, 0);

    await tester.pageBack();
    await tester.pumpAndSettle();
    final clear = find.widgetWithText(ListTile, 'Remove all downloads from this phone');
    await tester.tap(clear);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    expect(find.text('Download fixture'), findsOneWidget);
    final cleared = find.text('0.0 MiB of 1 GiB used across all paired servers');
    await tester.runAsync(() async {
      await tester.tap(clear);
      await tester.pumpAndSettle();
      await tester.tap(find.text('Delete'));
      await tester.pump();
    });
    for (var i = 0; i < 10 && cleared.evaluate().isEmpty; i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 15)));
      await tester.pump();
    }
    await tester.pumpAndSettle();
    expect(cleared, findsOneWidget);
    expect(find.text('Download fixture'), findsNothing);
    expect(library.detailRequests, 0);
    await tester.pumpWidget(const SizedBox());
  });
}
