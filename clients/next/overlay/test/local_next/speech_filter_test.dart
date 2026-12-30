import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:omi/local_next/speech_filter.dart';
import 'package:omi/services/capture/local_audio_journal.dart';

class _Scorer implements NextSpeechScorer {
  @override
  Future<double> score(Uint8List packet) async => packet.first / 255;
  @override
  Future<double> finish() async => 0;
  @override
  Future<void> close() async {}
}

void main() {
  test('silent drafts stay offline; uncertainty survives a restart and speech needs an exact receipt', () async {
    final dir = await Directory.systemTemp.createTemp('speech-outbox');
    addTearDown(() => dir.delete(recursive: true));
    bool uncertain = false, accept = false;
    final sent = <String>[];
    LocalAudioJournal journal() => LocalAudioJournal(
      directory: dir,
      speechMode: () => true,
      groupSilence: () => 15,
      filterSpeech: (codec, packets, preroll, pause) async {
        if (uncertain) throw StateError('Model unavailable');
        return SpeechActivity.intervals(codec, packets, preroll, pause, open: (_) async => _Scorer());
      },
      upload: (body, _) async {
        final size = ByteData.sublistView(body, 8, 12).getUint32(0);
        final header = jsonDecode(utf8.decode(body.sublist(12, 12 + size)));
        expect(header.containsKey('speech_review'), isFalse);
        sent.add(header['id'] as String);
        return {'stored': true, 'id': header['id'], 'sha256': accept ? sha256.convert(body).toString() : ''};
      },
    );
    var outbox = journal();
    await outbox.initialize();
    Future<void> record(int value) async {
      final capture = outbox.beginForServer(source: 'phone', codec: 'pcm16', serverId: 'owner');
      await capture.add(Uint8List(2048)..[0] = value);
      await capture.stop();
      await outbox.drain();
    }

    await record(0);
    expect(sent, isEmpty);
    expect(outbox.pendingParts, 0);
    uncertain = true;
    await record(200);
    expect(outbox.deliveryIssues, contains(LocalDeliveryIssue.speechReview));
    expect(outbox.pendingParts, 1);
    expect(sent, isEmpty);
    outbox.dispose();
    outbox = journal();
    await outbox.initialize();
    uncertain = false;
    await outbox.drain();
    expect(sent, isNotEmpty);
    expect(outbox.pendingParts, 1);
    expect(outbox.deliveryIssues, contains(LocalDeliveryIssue.receipt));
    accept = true;
    await outbox.drain();
    expect(sent.toSet(), hasLength(1));
    expect(outbox.pendingParts, 0);
    outbox.dispose();
  });

  test('a retry preserves conflicting current and legacy drafts with one identity', () async {
    final dir = await Directory.systemTemp.createTemp('held-speech');
    addTearDown(() => dir.delete(recursive: true));
    var uploads = 0;
    final journal = LocalAudioJournal(
      directory: dir,
      speechMode: () => true,
      filterSpeech: (_, __, ___, ____) async => throw StateError('Detector unavailable'),
      upload: (bytes, owner) async {
        uploads++;
        return {};
      },
    );
    addTearDown(journal.dispose);
    await journal.initialize();
    final recording = journal.beginForServer(source: 'phone', codec: 'pcm16', serverId: 'owner');
    await recording.add([1, 2]);
    await recording.stop();
    await journal.drain();
    final draft = dir.listSync().whereType<File>().single;
    final original = await draft.readAsBytes();
    final held = File(draft.path.replaceFirst(RegExp(r'\.vad$'), '.held'));
    final second = Uint8List.fromList(original)..last = 3;
    await held.writeAsBytes(second);
    await journal.drain();
    expect(uploads, 0);
    expect(await draft.readAsBytes(), original);
    expect(await held.readAsBytes(), second);
    expect(journal.deliveryIssues, contains(LocalDeliveryIssue.localFile));
    expect(journal.speechDrafts, 2);
    expect(journal.readyParts, 0);
  });

  for (final legacy in [false, true]) {
    test('ambiguous audio uploads with a durable receipt (legacy: $legacy)', () async {
      final dir = await Directory.systemTemp.createTemp('ambiguous-outbox');
      addTearDown(() => dir.delete(recursive: true));
      var accept = false;
      var review = false;
      final bodies = <Uint8List>[];
      final journal = LocalAudioJournal(
        directory: dir,
        speechMode: () => true,
        filterSpeech: (_, __, ___, ____) async {
          if (!review) throw StateError('Detector unavailable');
          throw const LocalSpeechUncertain();
        },
        upload: (body, owner) async {
          expect(owner, 'original-server');
          final size = ByteData.sublistView(body, 8, 12).getUint32(0);
          final header = jsonDecode(utf8.decode(body.sublist(12, 12 + size)));
          expect(header.containsKey('speech_review'), isFalse);
          expect(body.sublist(16 + size), Uint8List(2048)..[0] = 51);
          bodies.add(body);
          return {'stored': true, 'id': header['id'], 'sha256': accept ? sha256.convert(body).toString() : ''};
        },
      );
      addTearDown(journal.dispose);
      await journal.initialize();
      final capture = journal.beginForServer(source: 'phone', codec: 'pcm16', serverId: 'original-server');
      await capture.add(Uint8List(2048)..[0] = 51);
      await capture.stop();
      await journal.drain();
      expect(bodies, isEmpty);
      if (legacy) {
        final draft = dir.listSync().whereType<File>().single;
        await draft.rename(draft.path.replaceFirst(RegExp(r'\.vad$'), '.held'));
      } else {
        review = true;
      }
      await journal.drain();
      expect(journal.pendingParts, 1);
      expect(journal.deliveryIssues, {LocalDeliveryIssue.receipt});
      accept = true;
      await journal.drain();
      expect(bodies.length, greaterThanOrEqualTo(2));
      expect(bodies.every((body) => sha256.convert(body) == sha256.convert(bodies.first)), isTrue);
      expect(journal.pendingParts, 0);
    });
  }

  test('Live opens on speech, includes onset and tail, then stops forwarding silence', () async {
    final emitted = <double>[];
    final boundary = Completer<void>();
    final gate = SpeechPreviewGate(
      'pcm16',
      2,
      (f) => emitted.add(f.start),
      () {},
      boundary.complete,
      (_) async => _Scorer(),
    );
    for (var i = 0; i < 40; i++) {
      gate.add((bytes: Uint8List(3200)..[0] = i == 10 ? 230 : 0, start: i / 10, elapsed: i / 10));
    }
    await boundary.future;
    expect(emitted.first, .7);
    expect(emitted, contains(1.0));
    expect(emitted.last, lessThan(1.7));
    gate.close();
  });
}
