import 'dart:typed_data';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:omi/gen/pigeon_communicator.g.dart';
import 'package:omi/services/bridges/ble_bridge.dart';
import 'package:omi/services/devices/transports/native_ble_transport.dart';
import 'package:omi/services/devices/models.dart';

const _deviceId = 'omi-test-device';
const _serviceUuid = '23ba7924-0000-1000-7450-346eac492e92';
const _characteristicUuid = '23ba7925-0000-1000-7450-346eac492e92';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  final hostApiChannelNames = <String>{};

  void setHostApiHandler(String methodName, Future<Object?> Function(Object? message) handler) {
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    final channelName = 'dev.flutter.pigeon.omi_pigeon.BleHostApi.$methodName';
    hostApiChannelNames.add(channelName);
    messenger.setMockMessageHandler(channelName, (ByteData? message) async {
      final decoded = BleHostApi.pigeonChannelCodec.decodeMessage(message);
      final response = await handler(decoded);
      return BleHostApi.pigeonChannelCodec.encodeMessage(response);
    });
  }

  tearDown(() {
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    for (final channelName in hostApiChannelNames) {
      messenger.setMockMessageHandler(channelName, null);
    }
    hostApiChannelNames.clear();
  });

  testWidgets('foreground recovery replays only the original pending native handshake', (tester) async {
    final services = [
      BleService(uuid: omiServiceUuid, characteristicUuids: [audioDataStreamCharacteristicUuid]),
    ];
    var requests = 0;
    setHostApiHandler('getBluetoothState', (_) async => ['on']);
    setHostApiHandler('manageDevice', (_) async {
      requests++;
      if (requests == 2) BleBridge.instance.onDeviceReady(_deviceId, services);
      return <Object?>[];
    });
    final transport = NativeBleTransport(_deviceId, recoverForegroundReadiness: true);
    addTearDown(transport.dispose);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    final first = transport.connect();
    expect(transport.connect(), same(first));
    await tester.pump();
    expect(requests, 1);

    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
    await tester.pump(const Duration(seconds: 15));
    expect(requests, 1);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pump(const Duration(seconds: 3));
    await first;
    expect(requests, 2);

    await tester.pump(const Duration(seconds: 60));
    expect(requests, 2, reason: 'Readiness cancels all future retries');
  });

  testWidgets('foreground readiness recovery stops at the retry budget and disposal cancels the waiter', (
    tester,
  ) async {
    var requests = 0;
    setHostApiHandler('getBluetoothState', (_) async => ['on']);
    setHostApiHandler('manageDevice', (_) async {
      requests++;
      return <Object?>[];
    });
    final transport = NativeBleTransport(_deviceId, recoverForegroundReadiness: true);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    final done = expectLater(transport.connect(), throwsStateError);
    await tester.pump();
    for (final seconds in [3, 10, 30, 10]) {
      await tester.pump(Duration(seconds: seconds));
    }
    expect(requests, 4);
    await transport.dispose();
    await done;
    await tester.pump(const Duration(seconds: 60));
    expect(requests, 4);
  });

  test('each new Omi audio consumer renews notifications without reconnecting', () async {
    var requests = 0;
    var setups = 0;
    final services = [
      BleService(uuid: omiServiceUuid, characteristicUuids: [audioDataStreamCharacteristicUuid]),
    ];
    setHostApiHandler('getBluetoothState', (_) async => ['on']);
    setHostApiHandler('manageDevice', (_) async {
      setups++;
      BleBridge.instance.onDeviceReady(_deviceId, services);
      return <Object?>[];
    });
    setHostApiHandler('subscribeCharacteristic', (_) async {
      requests++;
      return <Object?>[];
    });
    final transport = NativeBleTransport(_deviceId);
    addTearDown(transport.dispose);
    await transport.connect();
    final audio = transport.getCharacteristicStream(omiServiceUuid, audioDataStreamCharacteristicUuid);
    final first = audio.listen((_) {});
    await Future<void>.delayed(Duration.zero);
    expect(requests, 1);
    final overlap = audio.listen((_) {});
    await Future<void>.delayed(Duration.zero);
    expect(requests, 1);
    await first.cancel();
    await overlap.cancel();
    final received = <List<int>>[];
    final second = audio.listen(received.add);
    await Future<void>.delayed(Duration.zero);
    expect(requests, 2);
    BleBridge.instance.onCharacteristicValueUpdated(
      _deviceId,
      omiServiceUuid,
      audioDataStreamCharacteristicUuid,
      Uint8List.fromList([1, 2, 3]),
    );
    await Future<void>.delayed(Duration.zero);
    expect(received, [
      [1, 2, 3],
    ]);
    expect(setups, 1);
    await second.cancel();
  });

  test('keeps button listener alive and resubscribes after reconnect', () async {
    final subscribeCalls = <List<Object?>>[];
    final services = [
      BleService(uuid: _serviceUuid, characteristicUuids: [_characteristicUuid]),
    ];

    setHostApiHandler('manageDevice', (message) async {
      BleBridge.instance.onDeviceReady(_deviceId, services);
      return <Object?>[];
    });
    setHostApiHandler('subscribeCharacteristic', (message) async {
      subscribeCalls.add((message! as List<Object?>).toList());
      return <Object?>[];
    });
    // NativeBleTransport.connect() gates on BluetoothReadiness.instance, which
    // queries the native adapter state through the pigeon BleHostApi channel.
    // The reply must be a List (pigeon wraps the scalar return value).
    setHostApiHandler('getBluetoothState', (message) async => ['on']);

    final transport = NativeBleTransport(_deviceId);
    addTearDown(transport.dispose);

    await transport.connect();
    final received = <List<int>>[];
    final subscription = transport.getCharacteristicStream(_serviceUuid, _characteristicUuid).listen(received.add);
    addTearDown(subscription.cancel);

    await Future<void>.delayed(Duration.zero);
    BleBridge.instance.onCharacteristicValueUpdated(
      _deviceId,
      _serviceUuid,
      _characteristicUuid,
      Uint8List.fromList([2, 0, 0, 0]),
    );
    await Future<void>.delayed(Duration.zero);

    BleBridge.instance.onPeripheralDisconnected(_deviceId, 'gatt_status_133');
    BleBridge.instance.onDeviceReady(_deviceId, services);
    await Future<void>.delayed(Duration.zero);
    BleBridge.instance.onCharacteristicValueUpdated(
      _deviceId,
      _serviceUuid,
      _characteristicUuid,
      Uint8List.fromList([2, 0, 0, 0]),
    );
    await Future<void>.delayed(Duration.zero);

    expect(subscribeCalls, hasLength(2));
    expect(received, [
      [2, 0, 0, 0],
      [2, 0, 0, 0],
    ]);
  });
}
