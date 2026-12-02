import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:omi/local_next/cv1_capture.dart';
import 'package:omi/local_next/cv1_transport.dart';
import 'package:omi/services/capture/local_audio_journal.dart';

class _Radio implements Cv1Transport {
  final stream = StreamController<Cv1TransportEvent>(sync: true);
  final commands = <(int, int, bool)>[];
  final enabling = Completer<void>();

  @override
  Stream<Cv1TransportEvent> get events => stream.stream;

  @override
  Future<void> setAudio(int generation, int subscription, bool enabled) async {
    commands.add((generation, subscription, enabled));
    if (commands.length == 1) await enabling.future;
  }

  @override
  Future<void> scan() async {}

  @override
  Future<void> connect(String id) async {}

  @override
  Future<void> disconnect() async {}

  @override
  Future<void> close() => stream.close();
}

class _MuteRadio extends _Radio implements Cv1MuteTransport {
  final confirmation = Completer<bool?>();
  @override
  Future<bool?> captureMute(int generation, bool? value) async {
    if (value == null || value == false) return false;
    return confirmation.future;
  }
}

class _StorageRadio extends _Radio implements Cv1StorageTransport, Cv1DiagnosticsTransport, Cv1ArchiveTransport {
  final read = Completer<Cv1ArchiveBatch>();
  Cv1ArchiveBatch Function(int start)? onRead;
  final reads = <Cv1StorageTarget>[];
  final wakeChanges = <bool>[];

  @override
  Future<void> setArchiveAwake(bool enabled) async => wakeChanges.add(enabled);

  @override
  Future<Cv1ArchiveBatch> readOldest(Cv1StorageTarget target, int expectedStart, int maxRecords, {int? ringId}) {
    reads.add(target);
    return onRead == null ? read.future : Future.value(onRead!(expectedStart));
  }

  final clears = <Cv1StorageTarget>[];
  var reply = Completer<bool>();
  void Function()? sample;
  @override
  Future<bool> clearStorage(Cv1StorageTarget target) {
    clears.add(target);
    return reply.future;
  }

  @override
  Future<void> sampleDiagnostics() async => sample?.call();
  @override
  Future<void> sampleSignal() async {}
  @override
  Future<void> writeSetting(int generation, String field, int value) async {}
}

class _ManualRetry extends Fake implements Timer {
  _ManualRetry(this.retry);
  final void Function() retry;
  bool cancelled = false;

  @override
  void cancel() => cancelled = true;

  void fire() {
    if (!cancelled) retry();
  }
}

class _AcknowledgedRadio extends _StorageRadio implements Cv1AcknowledgedArchiveTransport {
  final advanced = <int>[];
  @override
  Future<bool> advanceArchive(Cv1StorageTarget target, int end) async {
    advanced.add(end);
    return true;
  }
}

void main() {
  test('mute remains pending until the device reply and reports a mismatch', () async {
    final folder = await Directory.systemTemp.createTemp('next-mute-');
    final journal = LocalAudioJournal(directory: folder, upload: (body, owner) async => <String, dynamic>{});
    await journal.initialize();
    final capture = NextCv1Capture(journal, 'fixture', canStart: () => true);
    final radio = _MuteRadio()..enabling.complete();
    final connection = Cv1Connection(radio, capture);
    try {
      radio.stream.add(const Cv1TransportState(Cv1LinkPhase.ready, 1, codec: 20));
      await Future<void>.delayed(Duration.zero);
      capture.start();
      await Future<void>.delayed(Duration.zero);
      capture.toggleMute();
      expect(capture.hardwareMuteConfirmed, isNull);
      await Future<void>.delayed(Duration.zero);
      radio.confirmation.complete(false);
      await Future<void>.delayed(Duration.zero);
      expect(capture.hardwareMuteConfirmed, isFalse);
      expect(capture.wantsAudio, isFalse);
    } finally {
      await connection.close();
      await capture.close();
      connection.dispose();
      capture.dispose();
      journal.dispose();
      await folder.delete(recursive: true);
    }
  });

  test('receiver-acknowledged ring advances only after the phone flush succeeds', () async {
    final dir = await Directory.systemTemp.createTemp('receiver-ring');
    final journal = LocalAudioJournal(directory: dir, upload: (bytes, owner) async => {});
    final capture = NextCv1Capture(journal, 'fixture', canStart: () => true);
    final radio = _AcknowledgedRadio()..onRead = (start) => (start: start, complete: true, bytes: Uint8List(444));
    final link = Cv1Connection(radio, capture);
    try {
      radio.stream.add(const Cv1TransportState(Cv1LinkPhase.ready, 1, codec: 20, deviceId: 'fixture'));
      radio.stream.add(
        const Cv1DiagnosticsEvent(
          1,
          Cv1Diagnostics(
            ringId: 8,
            storage: (unreadBytes: 444, freeBytes: 4440, clockValid: true),
            storageInfo: (
              oldest: 3,
              unreadPackets: 1,
              overwrittenPackets: 0,
              protocol: Cv1StorageProtocol.receiverAcknowledgement,
            ),
          ),
        ),
      );
      final target = link.importTarget!;
      await expectLater(
        link.readArchive(
          target,
          windows: 1,
          shouldStop: () => false,
          persist: (_) async => throw const FileSystemException('full'),
        ),
        throwsA(isA<FileSystemException>()),
      );
      expect(radio.advanced, isEmpty);
      final flush = Completer<void>();
      final read = link.readArchive(target, windows: 1, shouldStop: () => false, persist: (_) => flush.future);
      await Future<void>.delayed(Duration.zero);
      expect(radio.advanced, isEmpty);
      flush.complete();
      await read;
      expect(radio.advanced, [4]);
    } finally {
      await link.close();
      link.dispose();
      await capture.close();
      capture.dispose();
      journal.dispose();
      await dir.delete(recursive: true);
    }
  });

  TestWidgetsFlutterBinding.ensureInitialized();

  test('Dart and the native bridge exchange generation and subscription on the same audio command', () async {
    const channel = MethodChannel('org.omilocal.next/cv1');
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    final received = <MethodCall>[];
    messenger.setMockMethodCallHandler(channel, (call) async {
      received.add(call);
      return null;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));

    debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    final transport = ChannelCv1Transport();
    await transport.scan();
    await transport.connect('example-device');
    await transport.setAudio(4, 7, true);
    await transport.setAudio(4, 7, false);
    await transport.disconnect();
    await transport.close();

    expect(received.map((call) => call.method), ['scan', 'connect', 'setAudio', 'setAudio', 'disconnect', 'close']);
    expect(received[1].arguments, {'id': 'example-device'});
    expect(received[2].arguments, {'generation': 4, 'subscription': 7, 'enabled': true});
    expect(received[3].arguments, {'generation': 4, 'subscription': 7, 'enabled': false});
  });

  test('raw bytes retain their CV1 header and retired audio cannot lack a subscription ID', () {
    final bytes = Uint8List.fromList([0xff, 0xff, 0, 0x08, 0]);
    final event = Cv1TransportEvent.fromMessage({'type': 'audio', 'generation': 4, 'subscription': 7, 'bytes': bytes});
    expect(event, isA<Cv1RawAudio>());
    final audio = event! as Cv1RawAudio;
    expect((audio.generation, audio.subscription, audio.bytes), (4, 7, bytes));
    expect(Cv1TransportEvent.fromMessage({'type': 'audio', 'generation': 4, 'bytes': bytes}), isNull);
    final rejected = Cv1TransportEvent.fromMessage({'type': 'state', 'phase': 'ready', 'generation': 5, 'codec': 1});
    expect((rejected! as Cv1TransportState).phase, Cv1LinkPhase.failed);
  });

  test('CV1 storage distinguishes unread ring bytes, an empty card and an unavailable measurement', () {
    Cv1StorageStatus? storage(List<int> words) {
      final wire = ByteData(words.length * 4);
      for (var i = 0; i < words.length; i++) {
        wire.setUint32(i * 4, words[i], Endian.little);
      }
      return Cv1Diagnostics.fromWire({'storageStatus': wire.buffer.asUint8List()}).storage;
    }

    expect(storage([4440, 10, 888, 1]), (unreadBytes: 4440, freeBytes: 888, clockValid: true));
    expect(storage([0, 0, 4440, 0]), (unreadBytes: 0, freeBytes: 4440, clockValid: false));
    expect(storage([444, 1, 0, 1]), (unreadBytes: 444, freeBytes: 0, clockValid: true));
    expect(storage([444, 1, 0, 2]), isNull);
    expect(storage([0, 0, 0, 0]), isNull);
    expect(storage([4440, 3]), isNull);
    expect(storage([4440, 3, 888, 1]), isNull);
  });

  test('ring inventory requires a complete advertised custody contract and a valid sequence range', () {
    Uint8List info(int length, {int caps = 13, int version = 1, int ringId = 1, int write = 12}) {
      final bytes = ByteData(length);
      bytes.setUint8(0, 2);
      bytes.setUint64(1, 10);
      bytes.setUint64(9, write);
      bytes.setUint32(17, 4);
      bytes.setUint64(21, 7);
      bytes.setUint16(29, 444);
      if (length == 41) {
        bytes.setUint8(31, caps);
        bytes.setUint8(32, version);
        bytes.setUint64(33, ringId);
      }
      return bytes.buffer.asUint8List();
    }

    Cv1StorageInfo? decode(Uint8List bytes) => Cv1Diagnostics.fromWire({'storageInfo': bytes}).storageInfo;
    expect(decode(info(31)), (
      oldest: 10,
      unreadPackets: 2,
      overwrittenPackets: 7,
      protocol: Cv1StorageProtocol.legacy,
    ));
    expect(decode(info(41)), (
      oldest: 10,
      unreadPackets: 2,
      overwrittenPackets: 7,
      protocol: Cv1StorageProtocol.receiverAcknowledgement,
    ));
    for (final bytes in [info(41, caps: 5), info(41, version: 2), info(41, ringId: 0)]) {
      expect(decode(bytes)?.protocol, Cv1StorageProtocol.unconfirmed);
    }
    for (final bytes in [info(33), info(31, write: 9), info(41, write: 15), info(31)..[0] = 3]) {
      expect(decode(bytes), isNull);
    }
    expect((unreadBytes: 99 * 444, freeBytes: 444, clockValid: true).almostFull, isTrue);
    expect((unreadBytes: 98 * 444, freeBytes: 2 * 444, clockValid: true).almostFull, isFalse);
  });

  test('CV1 diagnostics reject invalid measurements and retire with the link generation', () async {
    final folder = await Directory.systemTemp.createTemp('next-cv1-diagnostics-');
    final journal = LocalAudioJournal(directory: folder, upload: (body, owner) async => <String, dynamic>{});
    final capture = NextCv1Capture(journal, 'fixture-owner', canStart: () => true);
    final radio = _Radio();
    final connection = Cv1Connection(radio, capture);
    try {
      radio.stream.add(const Cv1TransportState(Cv1LinkPhase.ready, 1, codec: 20));
      final first = Cv1TransportEvent.fromMessage({
        'type': 'diagnostics',
        'generation': 1,
        'values': {'battery': 75, 'rssi': -63, 'firmware': 'fixture-fw', 'led': 30, 'ledWritable': true},
      })!;
      radio.stream.add(first);
      expect(connection.diagnostics?.battery, 75);
      expect(connection.diagnostics?.ledWritable, isTrue);
      expect(connection.rssiHistory.single.value, -63);
      expect(connection.connectedAt, isNotNull);
      radio.stream.add(const Cv1TransportState(Cv1LinkPhase.reconnecting, 2));
      expect(connection.connectedAt, isNull);
      expect(connection.diagnostics, isNull);
      radio.stream.add(const Cv1TransportState(Cv1LinkPhase.ready, 3, codec: 21));
      radio.stream.add(first);
      expect(connection.diagnostics, isNull);
      final fresh = Cv1TransportEvent.fromMessage({
        'type': 'diagnostics',
        'generation': 3,
        'values': {'battery': 101, 'rssi': -73, 'gain': '4'},
      })!;
      radio.stream.add(fresh);
      expect(connection.diagnostics?.battery, isNull);
      expect(connection.diagnostics?.gain, isNull);
      expect(connection.rssiHistory.map((sample) => sample.value), [-63, -73]);
      expect(connection.reconnections, 1);
    } finally {
      await connection.close();
      connection.dispose();
      await capture.close();
      capture.dispose();
      journal.dispose();
      await folder.delete(recursive: true);
    }
  });

  test('iOS admits one manual legacy read on the confirmed link and retains a partial reply', () async {
    debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    final folder = await Directory.systemTemp.createTemp('next-ios-archive-');
    final journal = LocalAudioJournal(directory: folder, upload: (body, owner) async => <String, dynamic>{});
    final capture = NextCv1Capture(journal, 'fixture-owner', canStart: () => true);
    final radio = _StorageRadio();
    final link = Cv1Connection(radio, capture);
    void report(Cv1StorageProtocol protocol) {
      radio.stream.add(
        Cv1DiagnosticsEvent(
          1,
          Cv1Diagnostics(
            storage: (unreadBytes: 888, freeBytes: 4440, clockValid: true),
            storageInfo: (oldest: 17, unreadPackets: 2, overwrittenPackets: 0, protocol: protocol),
          ),
        ),
      );
    }

    try {
      radio.stream.add(const Cv1TransportState(Cv1LinkPhase.ready, 1, codec: 20, deviceId: 'selected'));
      report(Cv1StorageProtocol.receiverAcknowledgement);
      expect(link.importTarget, isNull);
      report(Cv1StorageProtocol.legacy);
      final target = link.importTarget!;
      Cv1ArchiveBatch? received;
      Future<void> run() => link.readArchive(
        target,
        windows: 1,
        shouldStop: () => false,
        persist: (batch) async {
          received = batch;
        },
      );
      final operation = run();
      expect(link.importTarget, isNull);
      expect(await link.clearStorage(target), Cv1ClearResult.unavailable);
      radio.stream.add(const Cv1TransportState(Cv1LinkPhase.reconnecting, 2));
      // The old link can still return records already received into its own transfer.
      radio.read.complete((bytes: Uint8List(444), start: 17, complete: false));
      await operation;
      final result = received!;
      expect(result.bytes.length, 444);
      expect(result.complete, isFalse);
      await expectLater(run(), throwsA(isA<PlatformException>()));
      expect(radio.reads, [target]);
    } finally {
      await link.close();
      link.dispose();
      await capture.close();
      capture.dispose();
      journal.dispose();
      await folder.delete(recursive: true);
    }
  });

  test('series flushes the in-flight window on stop and rejects a moved cursor before another read', () async {
    final folder = await Directory.systemTemp.createTemp('next-archive-series-');
    final journal = LocalAudioJournal(directory: folder, upload: (body, owner) async => <String, dynamic>{});
    final capture = NextCv1Capture(journal, 'fixture-owner', canStart: () => true);
    final radio = _StorageRadio();
    final link = Cv1Connection(radio, capture);
    var cursor = 11;
    void report() => radio.stream.add(
      Cv1DiagnosticsEvent(
        1,
        Cv1Diagnostics(
          storage: (unreadBytes: 128 * 444, freeBytes: 444, clockValid: true),
          storageInfo: (oldest: cursor, unreadPackets: 128, overwrittenPackets: 0, protocol: Cv1StorageProtocol.legacy),
        ),
      ),
    );
    final starts = <int>[];
    radio.onRead = (start) {
      starts.add(start);
      return (start: start, complete: true, bytes: Uint8List(32 * 444));
    };
    try {
      radio.stream.add(const Cv1TransportState(Cv1LinkPhase.ready, 1, codec: 20, deviceId: 'fixture'));
      report();
      radio.sample = report;
      var stop = false;
      final target = link.importTarget!;
      await link.readArchive(
        target,
        windows: 32,
        shouldStop: () => stop,
        persist: (batch) async {
          cursor = batch.start + 32;
          stop = starts.length >= 2;
        },
      );
      expect(starts, [11, 43]);
      await expectLater(
        link.readArchive(
          target,
          windows: 32,
          shouldStop: () => false,
          persist: (batch) async {
            cursor = batch.start + 33;
          },
        ),
        throwsA(isA<PlatformException>().having((e) => e.code, 'code', 'cursor_changed')),
      );
      expect(starts, [11, 43, 75]);
    } finally {
      await link.close();
      link.dispose();
      await capture.close();
      capture.dispose();
      journal.dispose();
      await folder.delete(recursive: true);
    }
  });

  test('clearing requires the confirmed link, one firmware acknowledgement and a fresh empty inventory', () async {
    final folder = await Directory.systemTemp.createTemp('next-clear-fixture-');
    final journal = LocalAudioJournal(directory: folder, upload: (body, owner) async => <String, dynamic>{});
    final capture = NextCv1Capture(journal, 'fixture-owner', canStart: () => true);
    final radio = _StorageRadio();
    final link = Cv1Connection(radio, capture);
    void report(int generation, int bytes) => radio.stream.add(
      Cv1DiagnosticsEvent(
        generation,
        Cv1Diagnostics(
          storage: (unreadBytes: bytes, freeBytes: 4440 - bytes, clockValid: true),
          storageInfo: (
            oldest: 17,
            unreadPackets: bytes ~/ 444,
            overwrittenPackets: 0,
            protocol: Cv1StorageProtocol.legacy,
          ),
        ),
      ),
    );
    void ready(int generation, String id) {
      radio.stream.add(Cv1TransportState(Cv1LinkPhase.ready, generation, codec: 20, deviceId: id));
      report(generation, 444);
    }

    try {
      ready(1, 'first');
      final old = link.storageTarget!;
      ready(2, 'second');
      expect(await link.clearStorage(old), Cv1ClearResult.unavailable);
      expect(radio.clears, isEmpty);
      final current = link.storageTarget!;
      final pending = link.clearStorage(current);
      expect(await link.clearStorage(current), Cv1ClearResult.unavailable);
      radio.reply.complete(false);
      expect(await pending, Cv1ClearResult.unconfirmed);
      expect(radio.clears, [current]);
      radio.reply = Completer<bool>();
      radio.sample = () => report(2, 0);
      final clearing = link.clearStorage(current);
      radio.reply.complete(true);
      expect(await clearing, Cv1ClearResult.empty);
      expect(link.storageTarget, isNull);
    } finally {
      await link.close();
      link.dispose();
      await capture.close();
      capture.dispose();
      journal.dispose();
      await folder.delete(recursive: true);
    }
  });

  test('CV1 history retains real charge and link events across launches without retaining signal samples', () async {
    SharedPreferences.setMockInitialValues({});
    final prefs = await SharedPreferences.getInstance();
    var now = DateTime.utc(2026, 11, 25);
    final history = Cv1History(preferences: prefs, now: () => now);
    history.beginLink();
    history.measureBattery(80);
    history.measureSignal(-69);
    now = now.add(const Duration(seconds: 10));
    history.measureBattery(80);
    history.addEvent((
      at: now,
      phase: Cv1LinkPhase.reconnecting,
      reason: Cv1LinkReason.dropped,
      code: 8,
      battery: 80,
      rssi: -69,
      uptime: const Duration(seconds: 10),
      downtime: null,
    ));
    now = now.add(const Duration(seconds: 8));
    history.beginLink();
    history.measureBattery(80);
    await history.flush();

    final restored = Cv1History(preferences: prefs, now: () => now);
    expect(restored.battery.map((sample) => sample.value), [80, 80]);
    expect(restored.battery.map((sample) => sample.series).toSet(), hasLength(2));
    expect(restored.events.single.rssi, -69);
    expect(restored.events.single.code, 8);
    expect(restored.signal, isEmpty);
    expect(restored.exportLog(), contains('"reason": "dropped"'));
    now = now.add(const Duration(days: 8));
    final expired = Cv1History(preferences: prefs, now: () => now);
    expect(expired.battery, isEmpty);
    expect(expired.events, isEmpty);
  });

  test('a selected CV1 resumes the active recording with a fresh subscription after the radio restarts', () async {
    final folder = await Directory.systemTemp.createTemp('next-radio-restore-');
    final journal = LocalAudioJournal(directory: folder, upload: (body, owner) async => throw StateError('offline'));
    await journal.initialize();
    final capture = NextCv1Capture(journal, 'fixture', canStart: () => true);
    final radio = _Radio()..enabling.complete();
    final link = Cv1Connection(radio, capture);
    try {
      radio.stream.add(const Cv1TransportState(Cv1LinkPhase.ready, 1, codec: 21, deviceId: 'selected'));
      capture.start();
      await Future<void>.delayed(Duration.zero);
      final first = radio.commands.single.$2;
      radio.stream.add(const Cv1TransportState(Cv1LinkPhase.unavailable, 2, reason: Cv1LinkReason.radio));
      expect(link.linkedDeviceId, isNull);
      radio.stream.add(const Cv1TransportState(Cv1LinkPhase.ready, 1, codec: 21, deviceId: 'selected'));
      expect(link.phase, Cv1LinkPhase.unavailable);
      radio.stream.add(const Cv1TransportState(Cv1LinkPhase.ready, 3, codec: 21, deviceId: 'selected'));
      await Future<void>.delayed(Duration.zero);
      expect(link.linkedDeviceId, 'selected');
      expect(capture.wantsAudio, isTrue);
      expect(radio.commands.last.$1, 3);
      expect(radio.commands.last.$2, isNot(first));
      expect(radio.commands.last.$3, isTrue);
    } finally {
      await link.close();
      await capture.close();
      link.dispose();
      capture.dispose();
      await journal.drain();
      journal.dispose();
      await folder.delete(recursive: true);
    }
  });

  test('CV1 retries a failed notification subscription and respects Stop', () async {
    final journal = LocalAudioJournal(directory: Directory('unused'), upload: (bytes, owner) async => {});
    final capture = NextCv1Capture(journal, 'fixture', canStart: () => true);
    final radio = _Radio();
    final retries = <_ManualRetry>[];
    final link = Cv1Connection(
      radio,
      capture,
      makeAudioRetry: (delay, retry) {
        expect(delay, const Duration(seconds: 4));
        final timer = _ManualRetry(retry);
        retries.add(timer);
        return timer;
      },
    );
    try {
      radio.stream.add(const Cv1TransportState(Cv1LinkPhase.ready, 1, codec: 20));
      capture.start();
      await pumpEventQueue();
      final first = radio.commands.single.$2;
      radio.enabling.completeError(PlatformException(code: 'audio_subscription'));
      await pumpEventQueue();
      expect(link.audioFailed, isTrue);
      retries.single.fire();
      await pumpEventQueue();
      final second = radio.commands.last.$2;
      expect(second, greaterThan(first));
      expect(radio.commands, [(1, first, true), (1, first, false), (1, second, true)]);
      expect(link.audioFailed, isFalse);
      await capture.stop();
      await pumpEventQueue();
      expect(retries, hasLength(1));
      expect(radio.commands.last, (1, second, false));
      expect(radio.commands, hasLength(4));
    } finally {
      await link.close();
      await capture.close();
      link.dispose();
      capture.dispose();
      journal.dispose();
    }
  });

  test('Stop and Start while enabling supersede the subscription, even on the same link', () async {
    final folder = await Directory.systemTemp.createTemp('next-cv1-radio-');
    final journal = LocalAudioJournal(directory: folder, upload: (body, owner) async => throw StateError('offline'));
    await journal.initialize();
    final capture = NextCv1Capture(journal, 'fixture-owner', canStart: () => true);
    final radio = _Radio();
    final connection = Cv1Connection(radio, capture);
    try {
      radio.stream.add(const Cv1TransportState(Cv1LinkPhase.ready, 1, codec: 21));
      await Future<void>.sync(capture.start);
      await Future<void>.delayed(Duration.zero);
      final first = radio.commands.single.$2;
      await capture.stop();
      await Future<void>.sync(capture.start);
      radio.enabling.complete();
      await Future<void>.delayed(Duration.zero);
      final second = radio.commands.last.$2;
      expect(second, isNot(first));
      expect(radio.commands, [(1, first, true), (1, first, false), (1, second, true)]);

      // 0x08 is a 20 ms Opus packet type. A second counter-contiguous start
      // would normally confirm the first frame for the journal.
      final packet1 = Uint8List.fromList([0, 0, 0, 0x08, 0x11]);
      final packet2 = Uint8List.fromList([1, 0, 0, 0x08, 0x22]);
      radio.stream.add(Cv1RawAudio(1, first, packet1));
      radio.stream.add(Cv1RawAudio(1, first, packet2));
      await journal.flushPendingWrites();
      expect(capture.hasPersistedAudio, isFalse);

      radio.stream.add(Cv1RawAudio(1, second, packet1));
      radio.stream.add(Cv1RawAudio(1, second, packet2));
      await journal.flushPendingWrites();
      expect(capture.hasPersistedAudio, isTrue);
    } finally {
      await connection.close();
      await capture.close();
      connection.dispose();
      capture.dispose();
      await journal.drain();
      journal.dispose();
      await folder.delete(recursive: true);
    }
  });
}
