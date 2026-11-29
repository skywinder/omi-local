import 'dart:async';
import 'dart:typed_data';

import 'package:flutter/widgets.dart';

import 'package:omi/gen/pigeon_communicator.g.dart';
import 'package:omi/services/bridges/ble_bridge.dart';
import 'package:omi/services/devices/bluetooth_readiness.dart';
import 'package:omi/services/devices/models.dart';
import 'package:omi/utils/logger.dart';

import 'device_transport.dart';

/// Allow one notification retry while a consumer waits for its first audio packet.
const _captureAudioLivenessWindow = Duration(seconds: 4);
const _captureAudioSilenceResubscribeLimit = 1;

/// BLE transport backed by native platform APIs via Pigeon.
/// Uses the intent-based manageDevice/unmanageDevice API.
/// Native owns the connection lifecycle (retry, reconnect, bonding).
/// This transport is long-lived
class NativeBleTransport extends DeviceTransport with WidgetsBindingObserver {
  final String _peripheralUuid;
  final bool requiresBond;
  final bool recoverForegroundReadiness;
  static const _readinessDelays = [Duration(seconds: 3), Duration(seconds: 10), Duration(seconds: 30)];
  Future<void>? _connecting;
  Timer? _readinessRetry;
  int _readinessAttempt = 0;
  bool _observingReadiness = false;
  bool _disposed = false;
  final BleHostApi _hostApi;
  final StreamController<DeviceTransportState> _connectionStateController =
      StreamController<DeviceTransportState>.broadcast();

  /// Characteristic notification streams, keyed by "serviceUuid:charUuid" (lowercased).
  final Map<String, StreamController<List<int>>> _streamControllers = {};

  /// Discovered services from native.
  List<BleService> _services = [];

  Completer<void>? _deviceReadyCompleter;

  DeviceTransportState _state = DeviceTransportState.disconnected;
  BluetoothAdapterState? _adapterState;
  void Function()? _removeAdapterListener;
  Timer? _audioLivenessTimer;
  int _audioSilenceResubscribes = 0;

  NativeBleTransport(
    this._peripheralUuid, {
    this.requiresBond = false,
    this.recoverForegroundReadiness = false,
    BleHostApi? hostApi,
  }) : _hostApi = hostApi ?? BleHostApi() {
    BleBridge.instance.registerPeripheral(
      peripheralUuid: _peripheralUuid,
      onConnectionState: _handleConnectionState,
      onDeviceReady: _handleDeviceReady,
      onCharacteristicValue: _handleCharacteristicValue,
    );
    _observeAdapter();
  }

  void _observeAdapter() {
    _removeAdapterListener ??= BleBridge.instance.addBluetoothStateListener((value) {
      _adapterState = BluetoothReadiness.parse(value);
      if (_adapterState != BluetoothAdapterState.on) {
        _handleConnectionState(false, 'bluetooth_adapter_unavailable');
      }
    });
  }

  @override
  String get deviceId => _peripheralUuid;

  @override
  Stream<DeviceTransportState> get connectionStateStream => _connectionStateController.stream;

  // MARK: - Connection

  @override
  Future<void> connect() => _connecting ??= _connect().whenComplete(() => _connecting = null);

  Future<void> _connect() async {
    if (_disposed) throw StateError('BLE transport disposed');
    _observeAdapter();
    if (_state == DeviceTransportState.connected) return;

    _updateState(DeviceTransportState.connecting);
    final ready = Completer<void>();
    _deviceReadyCompleter = ready;
    // Start the native request without awaiting its acknowledgement. Ready and
    // disconnect callbacks can arrive before that acknowledgement.
    unawaited(_requestInitialReadiness(ready));
    try {
      await ready.future.timeout(const Duration(seconds: 60));
      if (!identical(_deviceReadyCompleter, ready) || _state != DeviceTransportState.connecting) {
        throw StateError('BLE link changed before readiness');
      }
      _updateState(DeviceTransportState.connected);
      _armAudioLivenessWatch();
    } catch (_) {
      if (_state == DeviceTransportState.connecting) _updateState(DeviceTransportState.disconnected);
      rethrow;
    } finally {
      if (identical(_deviceReadyCompleter, ready)) _deviceReadyCompleter = null;
      _stopReadinessRetry();
    }
  }

  Future<void> _requestInitialReadiness(Completer<void> ready) async {
    try {
      final available = await BluetoothReadiness.instance.ensureReady(BluetoothUse.connection);
      if (!identical(_deviceReadyCompleter, ready) || ready.isCompleted) return;
      if (!available) throw BluetoothAdapterUnavailableException(BluetoothReadiness.instance.state);
      _adapterState = BluetoothAdapterState.on;
      if (recoverForegroundReadiness) {
        _readinessAttempt = 0;
        _observingReadiness = true;
        WidgetsBinding.instance.addObserver(this);
        _scheduleReadinessRetry();
      }
      await _hostApi.manageDevice(_peripheralUuid, requiresBond);
    } catch (error, stack) {
      if (!ready.isCompleted) ready.completeError(error, stack);
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      _scheduleReadinessRetry();
    } else {
      _readinessRetry?.cancel();
      _readinessRetry = null;
    }
  }

  void _scheduleReadinessRetry() {
    final ready = _deviceReadyCompleter;
    if (!_observingReadiness ||
        ready == null ||
        ready.isCompleted ||
        _readinessRetry != null ||
        _readinessAttempt >= _readinessDelays.length ||
        WidgetsBinding.instance.lifecycleState != AppLifecycleState.resumed) {
      return;
    }
    _readinessRetry = Timer(_readinessDelays[_readinessAttempt], () {
      _readinessRetry = null;
      if (!identical(_deviceReadyCompleter, ready) ||
          ready.isCompleted ||
          WidgetsBinding.instance.lifecycleState != AppLifecycleState.resumed) {
        return;
      }
      _readinessAttempt++;
      // Replay the request through the original transport while DeviceService
      // awaits this same handshake. Do not call connect or acquire its mutex.
      unawaited(
        _hostApi.manageDevice(_peripheralUuid, requiresBond).catchError((Object error) {
          Logger.debug('[NativeBleTransport] Readiness replay failed: ${error.runtimeType}');
        }),
      );
      _scheduleReadinessRetry();
    });
  }

  void _stopReadinessRetry() {
    _readinessRetry?.cancel();
    _readinessRetry = null;
    if (_observingReadiness) WidgetsBinding.instance.removeObserver(this);
    _observingReadiness = false;
  }

  void _cancelPendingReadiness() {
    _stopReadinessRetry();
    final ready = _deviceReadyCompleter;
    _deviceReadyCompleter = null;
    if (ready != null && !ready.isCompleted) ready.completeError(StateError('BLE link closed before readiness'));
  }

  @override
  Future<void> disconnect() async {
    _cancelPendingReadiness();
    _removeAdapterListener?.call();
    _removeAdapterListener = null;
    if (_state == DeviceTransportState.disconnected && _streamControllers.isEmpty) return;

    // A liveness watch pending from a prior connection must not fire into a
    // subsequent one and force a spurious CCCD re-subscribe.
    _audioLivenessTimer?.cancel();
    _audioSilenceResubscribes = 0;

    _updateState(DeviceTransportState.disconnecting);

    // Unsubscribe all active streams
    for (final key in _activeSubscriptionKeys.toList()) {
      final parts = key.split(':');
      if (parts.length == 2) {
        try {
          _hostApi.unsubscribeCharacteristic(_peripheralUuid, parts[0], parts[1]);
        } catch (_) {}
      }
    }

    _activeSubscriptionKeys.clear();
    _subscribedSubscriptionKeys.clear();
    _closeAllStreams();
    _services = [];

    try {
      _hostApi.unmanageDevice(_peripheralUuid);
    } catch (e) {
      Logger.debug('[NativeBleTransport] unmanageDevice failed: $e');
    }

    _updateState(DeviceTransportState.disconnected);
  }

  @override
  Future<bool> isConnected() async {
    try {
      return await _hostApi.isPeripheralConnected(_peripheralUuid);
    } catch (e) {
      return false;
    }
  }

  @override
  Future<bool> ping() async {
    try {
      return await _hostApi.isPeripheralConnected(_peripheralUuid);
    } catch (e) {
      return false;
    }
  }

  @override
  Future<bool> requestBond() async {
    try {
      return await _hostApi.requestBond(_peripheralUuid);
    } catch (e) {
      Logger.debug('[NativeBleTransport] requestBond failed: $e');
      return false;
    }
  }

  // MARK: - Characteristic Streams

  @override
  Stream<List<int>> getCharacteristicStream(String serviceUuid, String characteristicUuid) {
    final key = '${serviceUuid.toLowerCase()}:${characteristicUuid.toLowerCase()}';

    if (_streamControllers[key]?.isClosed != false) {
      final omiAudio = characteristicUuid.toLowerCase() == audioDataStreamCharacteristicUuid;
      _streamControllers[key] = StreamController<List<int>>.broadcast(
        onListen: omiAudio
            ? () {
                _audioSilenceResubscribes = 0;
                if (_hasCharacteristic(serviceUuid, characteristicUuid)) {
                  unawaited(_subscribeCharacteristic(serviceUuid, characteristicUuid, force: true));
                }
                _armAudioLivenessWatch();
              }
            : null,
        onCancel: omiAudio ? () => _audioLivenessTimer?.cancel() : null,
      );
      _activeSubscriptionKeys.add(key);
      if (!omiAudio && _hasCharacteristic(serviceUuid, characteristicUuid)) {
        unawaited(_subscribeCharacteristic(serviceUuid, characteristicUuid));
      }
    }

    return _streamControllers[key]!.stream;
  }

  Future<void> _subscribeCharacteristic(String serviceUuid, String characteristicUuid, {bool force = false}) async {
    final key = '${serviceUuid.toLowerCase()}:${characteristicUuid.toLowerCase()}';
    if (!force && _subscribedSubscriptionKeys.contains(key)) return;
    _subscribedSubscriptionKeys.add(key);
    try {
      await _hostApi.subscribeCharacteristic(_peripheralUuid, serviceUuid, characteristicUuid);
    } catch (e) {
      _subscribedSubscriptionKeys.remove(key);
      Logger.debug('[NativeBleTransport] Failed to subscribe $serviceUuid:$characteristicUuid: $e');
    }
  }

  bool _hasCharacteristic(String serviceUuid, String characteristicUuid) {
    final sUuid = serviceUuid.toLowerCase();
    final cUuid = characteristicUuid.toLowerCase();
    for (final service in _services) {
      if (service.uuid.toLowerCase() == sUuid) {
        return service.characteristicUuids.any((c) => c.toLowerCase() == cUuid);
      }
    }
    return false;
  }

  @override
  Future<List<int>> readCharacteristic(String serviceUuid, String characteristicUuid) async {
    if (!_hasCharacteristic(serviceUuid, characteristicUuid)) return [];
    try {
      final data = await _hostApi.readCharacteristic(_peripheralUuid, serviceUuid, characteristicUuid);
      return data.toList();
    } catch (e) {
      Logger.debug('[NativeBleTransport] Failed to read $serviceUuid:$characteristicUuid: $e');
      return [];
    }
  }

  @override
  Future<void> writeCharacteristic(String serviceUuid, String characteristicUuid, List<int> data) async {
    if (!_hasCharacteristic(serviceUuid, characteristicUuid)) {
      Logger.debug('[NativeBleTransport] writeCharacteristic skipped: $characteristicUuid not available');
      return;
    }
    try {
      await _hostApi.writeCharacteristic(_peripheralUuid, serviceUuid, characteristicUuid, Uint8List.fromList(data));
    } catch (e) {
      Logger.debug('[NativeBleTransport] Failed to write characteristic: $e');
      rethrow;
    }
  }

  // MARK: - Dispose

  @override
  Future<void> dispose() async {
    _disposed = true;
    _cancelPendingReadiness();
    _removeAdapterListener?.call();
    _removeAdapterListener = null;
    _audioLivenessTimer?.cancel();
    BleBridge.instance.unregisterPeripheral(_peripheralUuid);
    _activeSubscriptionKeys.clear();
    _subscribedSubscriptionKeys.clear();
    _closeAllStreams();
    await _connectionStateController.close();
  }

  // MARK: - Private Helpers

  void _updateState(DeviceTransportState newState) {
    if (_state != newState) {
      _state = newState;
      _connectionStateController.add(_state);
    }
  }

  void _closeAllStreams() {
    for (final controller in _streamControllers.values) {
      controller.close();
    }
    _streamControllers.clear();
  }

  void _addToStream(String serviceUuid, String characteristicUuid, List<int> data) {
    final key = '${serviceUuid.toLowerCase()}:${characteristicUuid.toLowerCase()}';
    final controller = _streamControllers[key];
    if (controller != null && !controller.isClosed) {
      controller.add(data);
    }
  }

  // MARK: - Native Callbacks

  /// Track which characteristics were subscribed so we can re-subscribe on reconnect.
  final Set<String> _activeSubscriptionKeys = {};
  final Set<String> _subscribedSubscriptionKeys = {};

  void _handleConnectionState(bool connected, String? error) {
    if (!connected) {
      // Guard against double-fire (didDisconnect + didFailToConnect both invoke this).
      // On the 2nd call _streamControllers is already empty; overwriting _activeSubscriptionKeys
      // with {} would prevent re-subscription on the next reconnect.
      if (_streamControllers.isNotEmpty) {
        _activeSubscriptionKeys.addAll(_streamControllers.keys);
      } else {
        _activeSubscriptionKeys.clear();
      }

      _subscribedSubscriptionKeys.clear();
      _stopReadinessRetry();
      _audioLivenessTimer?.cancel();
      _audioSilenceResubscribes = 0;
      _services = [];
      _updateState(DeviceTransportState.disconnected);

      // Fail pending completer
      if (_deviceReadyCompleter != null && !_deviceReadyCompleter!.isCompleted) {
        _deviceReadyCompleter!.completeError(error ?? 'Disconnected before ready');
      }
    }
  }

  void _handleDeviceReady(List<BleService> services) {
    // A queued discovery callback cannot resurrect a link while its radio is off.
    if (_disposed ||
        _state == DeviceTransportState.disconnecting ||
        (_adapterState != null && _adapterState != BluetoothAdapterState.on)) {
      return;
    }
    final pending = _deviceReadyCompleter;
    if (pending != null) {
      if (_state != DeviceTransportState.connecting) return;
      // Initial connection
      _services = services;
      if (!pending.isCompleted) pending.complete();
      _subscribeActiveCharacteristics();
    } else {
      // Auto-reconnect from native — re-subscribe to characteristics
      _resubscribeAfterReconnect(services);
    }
  }

  bool _isResubscribing = false;

  void _subscribeActiveCharacteristics() {
    for (final key in _activeSubscriptionKeys) {
      final parts = key.split(':');
      if (parts.length == 2 && _hasCharacteristic(parts[0], parts[1])) {
        unawaited(_subscribeCharacteristic(parts[0], parts[1]));
      }
    }
  }

  void _resubscribeAfterReconnect(List<BleService> services) {
    if (_isResubscribing) return;
    _isResubscribing = true;

    try {
      _services = services;

      // Native re-emits ready for a link that is already up, so keep live controllers.
      for (final key in _activeSubscriptionKeys) {
        final parts = key.split(':');
        if (parts.length == 2) {
          final controller = _streamControllers[key];
          if (controller == null || controller.isClosed) {
            getCharacteristicStream(parts[0], parts[1]);
          }
          if (_hasCharacteristic(parts[0], parts[1])) {
            unawaited(_subscribeCharacteristic(parts[0], parts[1]));
          }
        }
      }

      _updateState(DeviceTransportState.connected);
      _audioSilenceResubscribes = 0;
      _armAudioLivenessWatch();
    } catch (e) {
      Logger.debug('[NativeBleTransport] Failed to re-subscribe after reconnect: $e');
      _updateState(DeviceTransportState.disconnected);
    } finally {
      _isResubscribing = false;
    }
  }

  void _handleCharacteristicValue(String serviceUuid, String characteristicUuid, Uint8List value) {
    if (isBleAudioCharacteristicUuid(characteristicUuid) && value.isNotEmpty) {
      _audioSilenceResubscribes = 0;
      _audioLivenessTimer?.cancel();
    }
    _addToStream(serviceUuid, characteristicUuid, value);
  }

  bool get _hasAudioSubscription {
    return _activeSubscriptionKeys.any((key) {
      final parts = key.split(':');
      return parts.length == 2 &&
          isBleAudioCharacteristicUuid(parts[1]) &&
          (parts[1] != audioDataStreamCharacteristicUuid || (_streamControllers[key]?.hasListener ?? false));
    });
  }

  void _armAudioLivenessWatch() {
    _audioLivenessTimer?.cancel();
    if (_state != DeviceTransportState.connected || !_hasAudioSubscription) {
      return;
    }
    _audioLivenessTimer = Timer(_captureAudioLivenessWindow, _onAudioLivenessTimeout);
  }

  void _onAudioLivenessTimeout() {
    if (_state != DeviceTransportState.connected) return;
    if (_audioSilenceResubscribes < _captureAudioSilenceResubscribeLimit) {
      _audioSilenceResubscribes++;
      Logger.debug('[NativeBleTransport] no audio after reconnect, retrying CCCD subscribe once');
      for (final key in _activeSubscriptionKeys) {
        final parts = key.split(':');
        if (parts.length == 2 && isBleAudioCharacteristicUuid(parts[1]) && _hasCharacteristic(parts[0], parts[1])) {
          unawaited(_subscribeCharacteristic(parts[0], parts[1], force: true));
        }
      }
      _armAudioLivenessWatch();
      return;
    }
    Logger.debug('[NativeBleTransport] audio path silent after reconnect — GATT connected is not capturing');
  }
}
