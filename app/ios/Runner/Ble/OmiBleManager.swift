import CoreBluetooth
import Flutter
import UIKit

/// Native CoreBluetooth manager that handles BLE lifecycle, state restoration,
/// reconnection, service discovery, and audio batching.
///
/// Replaces flutter_blue_plus on iOS for better battery efficiency and background reliability.
final class OmiBleManager: NSObject {
    static let shared = OmiBleManager()

    static let restoreIdentifier = "com.omi.ble.restore"

    // MARK: - Properties

    private var centralManager: CBCentralManager!
    private(set) var flutterApi: BleFlutterApi?

    /// Connected/connecting peripherals keyed by UUID string.
    private var peripherals: [String: CBPeripheral] = [:]

    /// Discovered services per peripheral, keyed by peripheral UUID.
    private var discoveredServices: [String: [CBService]] = [:]
    private var readyServices: [String: [BleService]] = [:]
    private var awaitingBluetooth: Set<String> = []
    private var discoveryTimers: [String: Timer] = [:]
    private var pendingCharacteristics: [String: Set<ObjectIdentifier>] = [:]

    private static let cv1AudioService = CBUUID(string: "19B10000-E8F2-537E-4F6C-D104768A1214")
    private static let cv1Audio = CBUUID(string: "19B10001-E8F2-537E-4F6C-D104768A1214")
    private static let cv1Codec = CBUUID(string: "19B10002-E8F2-537E-4F6C-D104768A1214")
    private static let cv1ButtonService = CBUUID(string: "23BA7924-0000-1000-7450-346EAC492E92")
    private static let cv1Button = CBUUID(string: "23BA7925-0000-1000-7450-346EAC492E92")

    /// Pending read completions keyed by "peripheralUuid:serviceUuid:charUuid".
    private var readCompletions: [String: (Result<FlutterStandardTypedData, Error>) -> Void] = [:]

    /// Pending write completions keyed by "peripheralUuid:serviceUuid:charUuid".
    private var writeCompletions: [String: (Result<Void, Error>) -> Void] = [:]

    /// Whether the user explicitly disconnected (suppress auto-reconnect).
    private var manuallyDisconnected: Set<String> = []

    /// RSSI timer used only while the diagnostics screen is visible.
    private var rssiTimer: Timer?
    private var rssiTimerPeripheralUuid: String?

    /// Peripheral whose live RSSI graph is currently subscribed by Flutter.
    private var diagnosticsRssiPeripheralUuid: String?
    /// Whether the diagnostics UI currently has an RSSI subscription.
    /// The UUID above remains the authoritative per-peripheral gate.
    var isRssiStreamingEnabled = false

    /// Connection start time per peripheral UUID.
    private var connectionStartTimes: [String: Int64] = [:]

    /// Tracks peripherals that have connected at least once (for reconnection counting).
    private var everConnected: Set<String> = []

    /// Most recent RSSI sample per peripheral, captured in didReadRSSI. Used to
    /// annotate disconnect events so we can tell range/interference-driven drops
    /// apart from disconnects with healthy signal.
    private var lastRssi: [String: Int64] = [:]

    /// Sliding window of recent (timestamp_ms, rssi) samples per peripheral, used
    /// to classify the trajectory before a disconnect (fading vs. sudden vs. gap).
    /// Capped at rssiHistoryLimit — beyond that we drop the oldest.
    private var rssiHistory: [String: [(ts: Int64, rssi: Int64)]] = [:]

    /// Timestamp of the most recently persisted unexpected disconnect per peripheral.
    /// On the next successful didConnect we backfill `timeToReconnectMs` on that event.
    private var pendingReconnectForEvent: [String: Int64] = [:]

    /// Scanning state.
    private var isScanning = false
    private var scanTimer: Timer?
    /// Queued scan request if Bluetooth wasn't ready when startScan was called.
    private var pendingScan: (timeout: Int, serviceUuids: [String])?

    /// Last battery point written during this process, used to avoid rewriting
    /// the complete UserDefaults history for every notification.
    private var lastPersistedBatteryLevel: [String: Int] = [:]
    private var lastPersistedBatteryTimestampMs: [String: Int64] = [:]
    /// UUIDs whose persisted battery history has already been consulted in
    /// this process. This keeps relaunch rehydration to one read per device
    /// without putting UserDefaults on the hot notification path.
    private var batteryBaselineRehydrated: Set<String> = []

    /// Native batch/flash-drain traffic during the current background window.
    /// These packets do not cross Pigeon, so Dart counters cannot observe them.
    private var nativeBackgroundBytesConsumed: [String: Int64] = [:]
    private var nativeBackgroundPacketsConsumed: [String: Int64] = [:]
    private var isBackgroundTelemetryWindowActive = false

    // MARK: - Initialization

    private override init() {
        super.init()
        NSLog("[OmiBle] Initializing OmiBleManager with restore ID: \(OmiBleManager.restoreIdentifier)")
        centralManager = CBCentralManager(
            delegate: self,
            queue: nil,
            options: [
                CBCentralManagerOptionRestoreIdentifierKey: OmiBleManager.restoreIdentifier,
                CBCentralManagerOptionShowPowerAlertKey: true,
            ]
        )
        NSLog("[OmiBle] CBCentralManager created")
    }

    func markBackgroundTelemetryStart() {
        guard !isBackgroundTelemetryWindowActive else { return }
        nativeBackgroundBytesConsumed.removeAll()
        nativeBackgroundPacketsConsumed.removeAll()
        isBackgroundTelemetryWindowActive = true
    }

    func markBackgroundTelemetryEnd() {
        isBackgroundTelemetryWindowActive = false
    }

    private func recordNativeBackgroundPacket(uuid: String, bytes: Int) {
        guard isBackgroundTelemetryWindowActive else { return }
        nativeBackgroundBytesConsumed[uuid, default: 0] += Int64(bytes)
        nativeBackgroundPacketsConsumed[uuid, default: 0] += 1
    }

    func setFlutterApi(_ api: BleFlutterApi) {
        flutterApi = api
    }

    // MARK: - Scanning

    func startScan(timeout: Int, serviceUuids: [String]) {
        NSLog("[OmiBle] startScan called, state=\(getBluetoothState()), timeout=\(timeout), serviceUuids=\(serviceUuids)")

        // Queue the scan if Bluetooth isn't ready yet — it will fire once poweredOn
        guard centralManager.state == .poweredOn else {
            NSLog("[OmiBle] BT not ready, queuing scan")
            pendingScan = (timeout: timeout, serviceUuids: serviceUuids)
            return
        }

        pendingScan = nil
        let cbuuids: [CBUUID]? = serviceUuids.isEmpty ? nil : serviceUuids.map { CBUUID(string: $0) }
        isScanning = true
        NSLog("[OmiBle] Starting BLE scan with services=\(String(describing: cbuuids))")
        centralManager.scanForPeripherals(withServices: cbuuids, options: [
            CBCentralManagerScanOptionAllowDuplicatesKey: false,
        ])

        scanTimer?.invalidate()
        if timeout > 0 {
            scanTimer = Timer.scheduledTimer(withTimeInterval: TimeInterval(timeout), repeats: false) { [weak self] _ in
                self?.stopScan()
            }
        }
    }

    func stopScan() {
        pendingScan = nil
        guard isScanning else { return }
        isScanning = false
        scanTimer?.invalidate()
        scanTimer = nil
        centralManager.stopScan()
    }

    // MARK: - Connection

    func connectPeripheral(uuid: String) {
        guard let id = UUID(uuidString: uuid) else { return }
        let key = id.uuidString
        manuallyDisconnected.remove(key)
        resumeManagedPeripheral(key, replayReady: true)
    }

    private func resumeManagedPeripheral(_ key: String, replayReady: Bool = false) {
        guard !manuallyDisconnected.contains(key), let id = UUID(uuidString: key) else { return }
        guard centralManager.state == .poweredOn else {
            awaitingBluetooth.insert(key)
            return
        }
        awaitingBluetooth.remove(key)
        guard let peripheral = peripherals[key] ?? centralManager.retrievePeripherals(withIdentifiers: [id]).first else { return }
        peripherals[key] = peripheral
        peripheral.delegate = self
        if peripheral.state == .connected {
            if let services = readyServices[key] {
                if replayReady { flutterApi?.onDeviceReady(peripheralUuid: key, services: services) { _ in } }
            } else {
                if connectionStartTimes[key] == nil {
                    connectionStartTimes[key] = Int64(Date().timeIntervalSince1970 * 1000)
                }
                beginDiscovery(peripheral, reuseCached: true)
            }
        } else {
            centralManager.connect(peripheral, options: nil)
        }
    }

    func disconnectPeripheral(uuid: String) {
        let key = UUID(uuidString: uuid)?.uuidString ?? uuid
        manuallyDisconnected.insert(key)
        awaitingBluetooth.remove(key)
        resetDiscovery(key)
        persistDisconnectEvent(uuid: key, reason: "manual", reasonCode: 0, isManual: true, eventType: "disconnect")
        guard let peripheral = peripherals[key] else { return }
        centralManager.cancelPeripheralConnection(peripheral)
    }

    func disconnectAllPeripherals() {
        manuallyDisconnected.formUnion(awaitingBluetooth)
        awaitingBluetooth.removeAll()
        for (uuid, peripheral) in peripherals {
            manuallyDisconnected.insert(uuid)
            resetDiscovery(uuid)
            centralManager.cancelPeripheralConnection(peripheral)
        }
    }

    func isPeripheralConnected(uuid: String) -> Bool {
        return peripherals[uuid]?.state == .connected
    }

    /// Resume managed peripherals after radio-on or foreground entry. This can
    /// continue a pending connect or resume discovery on a restored live link.
    func reconnectStalePeripherals() {
        guard centralManager.state == .poweredOn else { return }
        for uuid in awaitingBluetooth.union(everConnected) {
            resumeManagedPeripheral(uuid)
        }
    }

    // MARK: - Characteristic Operations

    func readCharacteristic(
        peripheralUuid: String,
        serviceUuid: String,
        characteristicUuid: String,
        completion: @escaping (Result<FlutterStandardTypedData, Error>) -> Void
    ) {
        guard let characteristic = findCharacteristic(peripheralUuid: peripheralUuid, serviceUuid: serviceUuid, characteristicUuid: characteristicUuid) else {
            completion(.failure(PigeonError(code: "NOT_FOUND", message: "Characteristic not found", details: nil)))
            return
        }

        let key = "\(peripheralUuid):\(serviceUuid):\(characteristicUuid)".lowercased()
        readCompletions[key] = completion

        peripherals[peripheralUuid]?.readValue(for: characteristic)
    }

    func writeCharacteristic(
        peripheralUuid: String,
        serviceUuid: String,
        characteristicUuid: String,
        data: FlutterStandardTypedData,
        completion: @escaping (Result<Void, Error>) -> Void
    ) {
        guard let characteristic = findCharacteristic(peripheralUuid: peripheralUuid, serviceUuid: serviceUuid, characteristicUuid: characteristicUuid) else {
            completion(.failure(PigeonError(code: "NOT_FOUND", message: "Characteristic not found", details: nil)))
            return
        }

        let key = "\(peripheralUuid):\(serviceUuid):\(characteristicUuid)".lowercased()
        let writeType: CBCharacteristicWriteType = characteristic.properties.contains(.write) ? .withResponse : .withoutResponse

        if writeType == .withResponse {
            writeCompletions[key] = completion
        }

        peripherals[peripheralUuid]?.writeValue(data.data, for: characteristic, type: writeType)

        if writeType == .withoutResponse {
            completion(.success(()))
        }
    }

    func subscribeCharacteristic(peripheralUuid: String, serviceUuid: String, characteristicUuid: String) {
        guard let characteristic = findCharacteristic(peripheralUuid: peripheralUuid, serviceUuid: serviceUuid, characteristicUuid: characteristicUuid) else { return }
        peripherals[peripheralUuid]?.setNotifyValue(true, for: characteristic)
    }

    func unsubscribeCharacteristic(peripheralUuid: String, serviceUuid: String, characteristicUuid: String) {
        guard let characteristic = findCharacteristic(peripheralUuid: peripheralUuid, serviceUuid: serviceUuid, characteristicUuid: characteristicUuid) else { return }
        peripherals[peripheralUuid]?.setNotifyValue(false, for: characteristic)
    }

    // MARK: - Bluetooth State

    func getBluetoothState() -> String {
        switch centralManager.state {
        case .poweredOn: return "on"
        case .poweredOff: return "off"
        case .unauthorized: return "unauthorized"
        case .unsupported: return "unsupported"
        case .resetting: return "resetting"
        case .unknown: return "unknown"
        @unknown default: return "unknown"
        }
    }

    // MARK: - RSSI Diagnostics

    func setRssiStreamingEnabled(_ enabled: Bool, uuid: String) {
        isRssiStreamingEnabled = enabled
        if enabled {
            diagnosticsRssiPeripheralUuid = uuid
            guard let peripheral = peripherals[uuid],
                  OmiBleEnergyPolicy.shouldPollRssi(
                    diagnosticsEnabled: true,
                    peripheralConnected: peripheral.state == .connected
                  ) else {
                stopRssiDiagnosticsPolling()
                return
            }
            peripheral.readRSSI()
            startRssiDiagnosticsPolling(for: peripheral)
            return
        }

        if diagnosticsRssiPeripheralUuid == uuid {
            diagnosticsRssiPeripheralUuid = nil
            isRssiStreamingEnabled = false
            stopRssiDiagnosticsPolling()
        }
    }

    private func startRssiDiagnosticsPolling(for peripheral: CBPeripheral) {
        stopRssiDiagnosticsPolling()
        rssiTimerPeripheralUuid = peripheralUuidString(peripheral)
        rssiTimer = Timer.scheduledTimer(withTimeInterval: 3.0, repeats: true) { [weak self, weak peripheral] _ in
            guard let self, let peripheral else { return }
            let uuid = self.peripheralUuidString(peripheral)
            guard OmiBleEnergyPolicy.shouldPollRssi(
                diagnosticsEnabled: self.diagnosticsRssiPeripheralUuid == uuid,
                peripheralConnected: peripheral.state == .connected
            ) else {
                self.stopRssiDiagnosticsPolling()
                return
            }
            peripheral.readRSSI()
        }
    }

    private func stopRssiDiagnosticsPolling() {
        rssiTimer?.invalidate()
        rssiTimer = nil
        rssiTimerPeripheralUuid = nil
    }

    // MARK: - Private Helpers

    private func findCharacteristic(peripheralUuid: String, serviceUuid: String, characteristicUuid: String) -> CBCharacteristic? {
        guard let services = discoveredServices[peripheralUuid] else { return nil }
        let sUuid = CBUUID(string: serviceUuid)
        let cUuid = CBUUID(string: characteristicUuid)

        guard let service = services.first(where: { $0.uuid == sUuid }) else { return nil }
        return service.characteristics?.first(where: { $0.uuid == cUuid })
    }

    private func peripheralUuidString(_ peripheral: CBPeripheral) -> String {
        return peripheral.identifier.uuidString
    }

    /// Normalize a CBUUID to its full 128-bit string representation.
    /// CoreBluetooth returns "180A" for standard 16-bit UUIDs but Dart sends
    /// "0000180a-0000-1000-8000-00805f9b34fb". This ensures consistent keys.
    private func fullUuidString(_ uuid: CBUUID) -> String {
        if uuid.data.count == 2 {
            // 16-bit UUID → expand to 128-bit Bluetooth Base UUID
            let short = uuid.uuidString // e.g. "180A"
            return "0000\(short)-0000-1000-8000-00805F9B34FB".lowercased()
        } else if uuid.data.count == 4 {
            // 32-bit UUID → expand
            let short = uuid.uuidString
            return "\(short)-0000-1000-8000-00805F9B34FB".lowercased()
        }
        return uuid.uuidString.lowercased()
    }

    // MARK: - Diagnostics Persistence

    private static let batteryHistoryKeyPrefix = "battery_history_"
    private static let maxBatteryHistoryEntries = 2000
    private static let batteryHistoryRetentionMs: Int64 = 7 * 24 * 3600 * 1000

    private static let batteryLevelCharUuid = CBUUID(string: "2A19")

    private static let diagnosticsKeyPrefix = "ble_diagnostics_disconnect_history_"
    private static let reconnectCountKeyPrefix = "ble_diagnostics_reconnect_count_"
    private static let failToConnectCountKeyPrefix = "ble_diagnostics_fail_to_connect_count_"
    private static let maxDisconnectHistory = 20
    private static let rssiHistoryLimit = 10
    private static let rssiTrendWindowMs: Int64 = 15_000
    private static let rssiTrendFadingDropDb: Int64 = 10

    /// Classify the RSSI trajectory in the window before `nowMs`. See `rssiTrend`
    /// on BleDisconnectEvent for the semantics of each label.
    private static func classifyRssiTrend(samples: [(ts: Int64, rssi: Int64)], nowMs: Int64) -> String {
        let windowStart = nowMs - rssiTrendWindowMs
        let recent = samples.filter { $0.ts >= windowStart }
        // No recent samples — keep-alive wasn't running, so we can't say.
        if recent.isEmpty { return "gap" }
        if recent.count < 3 { return "unknown" }
        // Compare the average of the oldest third to the newest third. A drop of
        // ≥rssiTrendFadingDropDb dB indicates a fading signal (walk-away).
        let third = max(1, recent.count / 3)
        let oldestAvg = recent.prefix(third).map { $0.rssi }.reduce(0, +) / Int64(third)
        let newestAvg = recent.suffix(third).map { $0.rssi }.reduce(0, +) / Int64(third)
        let dropDb = oldestAvg - newestAvg // RSSI is negative; larger drop = more negative newer value
        if dropDb >= rssiTrendFadingDropDb { return "fading" }
        return "sudden"
    }

    private static func historyKey(_ uuid: String) -> String { "\(diagnosticsKeyPrefix)\(uuid)" }
    private static func reconnectKey(_ uuid: String) -> String { "\(reconnectCountKeyPrefix)\(uuid)" }
    private static func failToConnectKey(_ uuid: String) -> String { "\(failToConnectCountKeyPrefix)\(uuid)" }

    /// Sample the UIApplication state from whatever thread we're on. The BLE
    /// callbacks run on the main queue already (centralManager was created with
    /// queue: nil) so this is safe, but we guard anyway for restoration paths.
    private func currentAppState() -> String {
        let state: UIApplication.State
        if Thread.isMainThread {
            state = UIApplication.shared.applicationState
        } else {
            state = DispatchQueue.main.sync { UIApplication.shared.applicationState }
        }
        switch state {
        case .active: return "foreground"
        case .inactive: return "inactive"
        case .background: return "background"
        @unknown default: return ""
        }
    }

    private static func bleReasonString(from error: Error?) -> String {
        guard let cbError = error as? CBError else { return "clean_disconnect" }
        switch cbError.code {
        case .connectionTimeout: return "connection_timeout"
        case .peripheralDisconnected: return "remote_device_terminated"
        case .connectionFailed: return "connection_failed_instant_passed"
        case .peerRemovedPairingInformation: return "pairing_lost"
        default: return "gatt_error_\(cbError.code.rawValue)"
        }
    }

    /// Append a disconnect/fail event to the per-device history ring buffer.
    /// `eventType` is "disconnect" for an established link lost, or "fail_to_connect"
    /// for a connect attempt that never reached didConnect.
    private func persistDisconnectEvent(
        uuid: String,
        reason: String?,
        reasonCode: Int,
        isManual: Bool,
        eventType: String
    ) {
        let defaults = UserDefaults.standard
        let key = OmiBleManager.historyKey(uuid)
        var history = defaults.array(forKey: key) as? [[String: Any]] ?? []

        let now = Int64(Date().timeIntervalSince1970 * 1000)
        let startedAt = connectionStartTimes[uuid] ?? 0
        let durationMs: Int64 = (eventType == "disconnect" && startedAt > 0) ? (now - startedAt) : 0

        let trend = OmiBleManager.classifyRssiTrend(samples: rssiHistory[uuid] ?? [], nowMs: now)
        let event: [String: Any] = [
            "timestamp": now,
            "reason": isManual ? "manual" : (reason ?? "unknown"),
            "reasonCode": reasonCode,
            "isManual": isManual,
            "eventType": eventType,
            "lastRssi": lastRssi[uuid] ?? 0,
            "connectionDurationMs": durationMs,
            "appState": currentAppState(),
            "timeToReconnectMs": 0,
            "rssiTrend": trend,
        ]
        history.append(event)

        if history.count > OmiBleManager.maxDisconnectHistory {
            history = Array(history.suffix(OmiBleManager.maxDisconnectHistory))
        }

        defaults.set(history, forKey: key)

        // Remember this event's timestamp so the next successful didConnect can
        // backfill timeToReconnectMs. Only track unexpected (non-manual) events.
        if !isManual {
            pendingReconnectForEvent[uuid] = now
        }
    }

    /// On successful didConnect, find the most recent unexpected event for this
    /// peripheral and write the reconnect-latency value into it.
    private func backfillTimeToReconnect(uuid: String) {
        guard let markerTs = pendingReconnectForEvent.removeValue(forKey: uuid) else { return }
        let defaults = UserDefaults.standard
        let key = OmiBleManager.historyKey(uuid)
        guard var history = defaults.array(forKey: key) as? [[String: Any]] else { return }

        // Walk backwards for the matching timestamp. History is small (≤20).
        let now = Int64(Date().timeIntervalSince1970 * 1000)
        for i in stride(from: history.count - 1, through: 0, by: -1) {
            if let ts = history[i]["timestamp"] as? Int64, ts == markerTs {
                var event = history[i]
                event["timeToReconnectMs"] = max(Int64(0), now - markerTs)
                history[i] = event
                defaults.set(history, forKey: key)
                return
            }
        }
    }

    private func incrementReconnectionCount(uuid: String) {
        let defaults = UserDefaults.standard
        let key = OmiBleManager.reconnectKey(uuid)
        let count = defaults.integer(forKey: key)
        defaults.set(count + 1, forKey: key)
    }

    private func incrementFailToConnectCount(uuid: String) {
        let defaults = UserDefaults.standard
        let key = OmiBleManager.failToConnectKey(uuid)
        let count = defaults.integer(forKey: key)
        defaults.set(count + 1, forKey: key)
    }

    func getDeviceDiagnostics(uuid: String) -> BleDeviceDiagnostics {
        let defaults = UserDefaults.standard
        let history = defaults.array(forKey: OmiBleManager.historyKey(uuid)) as? [[String: Any]] ?? []
        let reconnectCount = defaults.integer(forKey: OmiBleManager.reconnectKey(uuid))
        let failToConnectCount = defaults.integer(forKey: OmiBleManager.failToConnectKey(uuid))

        let events = history.map { obj -> BleDisconnectEvent in
            BleDisconnectEvent(
                timestamp: obj["timestamp"] as? Int64 ?? 0,
                reason: obj["reason"] as? String ?? "unknown",
                reasonCode: Int64(obj["reasonCode"] as? Int ?? -1),
                isManual: obj["isManual"] as? Bool ?? false,
                eventType: obj["eventType"] as? String ?? "disconnect",
                lastRssi: obj["lastRssi"] as? Int64 ?? 0,
                connectionDurationMs: obj["connectionDurationMs"] as? Int64 ?? 0,
                appState: obj["appState"] as? String ?? "",
                timeToReconnectMs: obj["timeToReconnectMs"] as? Int64 ?? 0,
                rssiTrend: obj["rssiTrend"] as? String ?? ""
            )
        }

        let connectedAt = connectionStartTimes[uuid] ?? 0

        return BleDeviceDiagnostics(
            disconnectHistory: events,
            reconnectionCount: Int64(reconnectCount),
            connectedAt: connectedAt,
            failToConnectCount: Int64(failToConnectCount),
            nativeBackgroundBytesConsumed: nativeBackgroundBytesConsumed[uuid] ?? 0,
            nativeBackgroundPacketsConsumed: nativeBackgroundPacketsConsumed[uuid] ?? 0
        )
    }

    // MARK: - Battery History

    private static func batteryHistoryKey(_ uuid: String) -> String { "\(batteryHistoryKeyPrefix)\(uuid)" }

    /// The in-memory throttle baseline is lost on process restart; restore it
    /// from the newest persisted history entry before evaluating the first
    /// notification. Without this, a relaunch can rewrite the entire history
    /// ring even when the battery level has not meaningfully changed.
    private func rehydrateBatteryBaselineIfNeeded(uuid: String) {
        guard batteryBaselineRehydrated.insert(uuid).inserted else { return }
        guard let history = UserDefaults.standard.array(forKey: OmiBleManager.batteryHistoryKey(uuid)) as? [[String: Any]],
              let last = history.last,
              let ts = last["ts"] as? Int64,
              let level = last["level"] as? Int
        else { return }
        lastPersistedBatteryLevel[uuid] = level
        lastPersistedBatteryTimestampMs[uuid] = ts
    }

    private func persistBatteryReading(uuid: String, level: Int) {
        let now = Int64(Date().timeIntervalSince1970 * 1000)
        rehydrateBatteryBaselineIfNeeded(uuid: uuid)
        guard OmiBleEnergyPolicy.shouldPersistBatteryReading(
            previousLevel: lastPersistedBatteryLevel[uuid],
            previousTimestampMs: lastPersistedBatteryTimestampMs[uuid],
            level: level,
            nowMs: now
        ) else { return }

        let defaults = UserDefaults.standard
        let key = OmiBleManager.batteryHistoryKey(uuid)
        var history = defaults.array(forKey: key) as? [[String: Any]] ?? []

        let cutoff = now - OmiBleManager.batteryHistoryRetentionMs
        history.removeAll { ($0["ts"] as? Int64 ?? 0) < cutoff }

        history.append(["ts": now, "level": level])

        if history.count > OmiBleManager.maxBatteryHistoryEntries {
            history = Array(history.suffix(OmiBleManager.maxBatteryHistoryEntries))
        }

        defaults.set(history, forKey: key)
        lastPersistedBatteryLevel[uuid] = level
        lastPersistedBatteryTimestampMs[uuid] = now
    }

    func getBatteryHistory(uuid: String) -> [BleBatteryPoint] {
        let defaults = UserDefaults.standard
        let key = OmiBleManager.batteryHistoryKey(uuid)
        let history = defaults.array(forKey: key) as? [[String: Any]] ?? []

        let now = Int64(Date().timeIntervalSince1970 * 1000)
        let cutoff = now - OmiBleManager.batteryHistoryRetentionMs

        return history.compactMap { obj in
            guard let ts = obj["ts"] as? Int64, let level = obj["level"] as? Int, ts >= cutoff else { return nil }
            return BleBatteryPoint(timestamp: ts, level: Int64(level))
        }
    }

    // MARK: - Audio Batch Helpers

    private func cleanupPeripheral(_ peripheralUuid: String) {
        if rssiTimerPeripheralUuid == peripheralUuid {
            stopRssiDiagnosticsPolling()
        }
        if diagnosticsRssiPeripheralUuid == peripheralUuid {
            diagnosticsRssiPeripheralUuid = nil
            isRssiStreamingEnabled = false
        }
        resetDiscovery(peripheralUuid)

        // Clean up pending completions
        let completionKeys = readCompletions.keys.filter { $0.hasPrefix(peripheralUuid.lowercased()) }
        for key in completionKeys {
            readCompletions[key]?(.failure(PigeonError(code: "DISCONNECTED", message: "Peripheral disconnected", details: nil)))
            readCompletions.removeValue(forKey: key)
        }
        let writeKeys = writeCompletions.keys.filter { $0.hasPrefix(peripheralUuid.lowercased()) }
        for key in writeKeys {
            writeCompletions[key]?(.failure(PigeonError(code: "DISCONNECTED", message: "Peripheral disconnected", details: nil)))
            writeCompletions.removeValue(forKey: key)
        }
    }
}

// MARK: - CBCentralManagerDelegate

extension OmiBleManager: CBCentralManagerDelegate {

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        let state = getBluetoothState()
        NSLog("[OmiBle] centralManagerDidUpdateState: \(state), flutterApi=\(flutterApi != nil)")
        flutterApi?.onBluetoothStateChanged(state: state) { _ in }

        if central.state == .poweredOn {
            reconnectStalePeripherals()
        } else {
            for key in Array(peripherals.keys) { resetDiscovery(key) }
        }

        // Execute queued scan if Bluetooth just became ready
        if central.state == .poweredOn, let pending = pendingScan {
            NSLog("[OmiBle] Executing queued scan (timeout=\(pending.timeout))")
            startScan(timeout: pending.timeout, serviceUuids: pending.serviceUuids)
        }
    }

    func centralManager(_ central: CBCentralManager, willRestoreState dict: [String: Any]) {
        // CoreBluetooth can relaunch the process directly into the background;
        // applicationDidEnterBackground is not delivered for that lifecycle.
        // Start the native accounting window here so restored notifications are
        // represented in diagnostics instead of silently dropped.
        if UIApplication.shared.applicationState != .active {
            markBackgroundTelemetryStart()
        }

        // Restore previously connected peripherals after app relaunch
        if let restoredPeripherals = dict[CBCentralManagerRestoredStatePeripheralsKey] as? [CBPeripheral] {
            var uuids: [String] = []
            for peripheral in restoredPeripherals {
                let uuid = peripheralUuidString(peripheral)
                peripheral.delegate = self
                peripherals[uuid] = peripheral
                // State-restored peripherals have already connected in a prior
                // process lifetime; count a later connection as a reconnect.
                everConnected.insert(uuid)
                uuids.append(uuid)

                resumeManagedPeripheral(uuid)
            }
            flutterApi?.onStateRestored(peripheralUuids: uuids) { _ in }
        }
    }

    func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral, advertisementData: [String: Any], rssi RSSI: NSNumber) {
        let uuid = peripheralUuidString(peripheral)
        peripheral.delegate = self
        peripherals[uuid] = peripheral

        let serviceUuids = (advertisementData[CBAdvertisementDataServiceUUIDsKey] as? [CBUUID])?.map { $0.uuidString } ?? []

        let blePeripheral = BlePeripheral(
            uuid: uuid,
            name: peripheral.name ?? "",
            rssi: Int64(RSSI.intValue),
            serviceUuids: serviceUuids
        )

        flutterApi?.onPeripheralDiscovered(peripheral: blePeripheral) { _ in }
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        let uuid = peripheralUuidString(peripheral)
        guard canDiscover(peripheral), discoveryTimers[uuid] == nil, readyServices[uuid] == nil else { return }
        NSLog("[OmiBle] didConnect: \(peripheral.name ?? "<nil>"), uuid=\(uuid)")

        // Track reconnections (not first connect)
        if everConnected.contains(uuid) {
            incrementReconnectionCount(uuid: uuid)
            // Backfill the prior unexpected event with how long it took to recover.
            backfillTimeToReconnect(uuid: uuid)
        }
        everConnected.insert(uuid)
        connectionStartTimes[uuid] = Int64(Date().timeIntervalSince1970 * 1000)

        peripheral.delegate = self
        beginDiscovery(peripheral)
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        let uuid = peripheralUuidString(peripheral)
        let isManual = manuallyDisconnected.contains(uuid)
        let pairingLost = (error as? CBError)?.code == .peerRemovedPairingInformation
        NSLog("[OmiBle] didFailToConnect: \(peripheral.name ?? "<nil>"), uuid=\(uuid), error=\(error?.localizedDescription ?? "nil")")
        cleanupPeripheral(uuid)
        if pairingLost { manuallyDisconnected.insert(uuid) }

        if !isManual {
            let reason = Self.bleReasonString(from: error)
            let code = (error as? CBError)?.code.rawValue ?? -1
            persistDisconnectEvent(
                uuid: uuid,
                reason: reason,
                reasonCode: Int(code),
                isManual: false,
                eventType: "fail_to_connect"
            )
            incrementFailToConnectCount(uuid: uuid)
        }

        flutterApi?.onPeripheralDisconnected(peripheralUuid: uuid, error: pairingLost ? "pairing_lost" : error?.localizedDescription) { _ in }

        // Retry previously-connected peripherals — otherwise a failed connect silently
        // drops the user. iOS queues this at the chipset level; it's free while waiting.
        if !isManual, !pairingLost, everConnected.contains(uuid) {
            DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(200)) { [weak self] in
                self?.resumeManagedPeripheral(uuid)
            }
        }
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        let uuid = peripheralUuidString(peripheral)
        let isManual = manuallyDisconnected.contains(uuid)
        let pairingLost = (error as? CBError)?.code == .peerRemovedPairingInformation
        NSLog("[OmiBle] didDisconnect: \(peripheral.name ?? "<nil>"), uuid=\(uuid), error=\(error?.localizedDescription ?? "nil")")
        cleanupPeripheral(uuid)
        if pairingLost { manuallyDisconnected.insert(uuid) }

        // Finalize the in-progress batch recording so it's saved + ingestable right away
        // (a plain BLE disconnect never delivers another packet to trigger the gap finalize).
        OmiBatchAudioWriter.shared.stop("disconnected")
        LimitlessFlashDrainEngine.shared.onDeviceDisconnected(uuid)

        if !isManual {
            let reason = Self.bleReasonString(from: error)
            let code = (error as? CBError)?.code.rawValue ?? -1
            // Persist BEFORE clearing connectionStartTimes — the persist step reads
            // it to compute connection_duration_ms.
            persistDisconnectEvent(
                uuid: uuid,
                reason: reason,
                reasonCode: Int(code),
                isManual: false,
                eventType: "disconnect"
            )
        }
        connectionStartTimes.removeValue(forKey: uuid)

        flutterApi?.onPeripheralDisconnected(peripheralUuid: uuid, error: pairingLost ? "pairing_lost" : error?.localizedDescription) { _ in }

        // Auto-reconnect unless manually disconnected
        if !isManual, !pairingLost {
            DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(200)) { [weak self] in
                self?.resumeManagedPeripheral(uuid)
            }
        }
    }
}

// MARK: - CBPeripheralDelegate

extension OmiBleManager: CBPeripheralDelegate {

    private func canDiscover(_ peripheral: CBPeripheral) -> Bool {
        let key = peripheralUuidString(peripheral)
        return centralManager.state == .poweredOn && peripheral.state == .connected
            && peripherals[key] === peripheral && !manuallyDisconnected.contains(key)
    }

    private func resetDiscovery(_ key: String) {
        discoveryTimers.removeValue(forKey: key)?.invalidate()
        pendingCharacteristics.removeValue(forKey: key)
        discoveredServices.removeValue(forKey: key)
        readyServices.removeValue(forKey: key)
    }

    private func hasRestoredCv1Capture(_ services: [CBService]) -> Bool {
        let audio = services.first { $0.uuid == Self.cv1AudioService }?.characteristics ?? []
        let buttons = services.first { $0.uuid == Self.cv1ButtonService }?.characteristics ?? []
        return audio.contains { $0.uuid == Self.cv1Audio } && audio.contains { $0.uuid == Self.cv1Codec }
            && buttons.contains { $0.uuid == Self.cv1Button }
    }

    private func beginDiscovery(_ peripheral: CBPeripheral, reuseCached: Bool = false) {
        let key = peripheralUuidString(peripheral)
        guard canDiscover(peripheral), discoveryTimers[key] == nil else { return }
        scheduleDiscoveryRetry(peripheral, remaining: 2)
        // Only reuse a cache with the full CV1 capture path. Other peripherals
        // retain ordinary discovery, even when iOS restores part of their cache.
        if reuseCached, let services = peripheral.services, hasRestoredCv1Capture(services) {
            discoverCharacteristics(peripheral, services: services)
        } else {
            pendingCharacteristics.removeValue(forKey: key)
            peripheral.discoverServices(nil)
        }
    }

    private func scheduleDiscoveryRetry(_ peripheral: CBPeripheral, remaining: Int) {
        let key = peripheralUuidString(peripheral)
        discoveryTimers[key] = Timer.scheduledTimer(withTimeInterval: 8, repeats: false) {
            [weak self, weak peripheral] timer in
            guard let self, let peripheral, self.discoveryTimers[key] === timer else { return }
            self.discoveryTimers.removeValue(forKey: key)
            guard self.canDiscover(peripheral), remaining > 0 else { return }
            self.scheduleDiscoveryRetry(peripheral, remaining: remaining - 1)
            if let pending = self.pendingCharacteristics[key], let services = self.discoveredServices[key] {
                for service in services where pending.contains(ObjectIdentifier(service)) {
                    peripheral.discoverCharacteristics(nil, for: service)
                }
            } else {
                peripheral.discoverServices(nil)
            }
        }
    }

    private func discoverCharacteristics(_ peripheral: CBPeripheral, services: [CBService], reuseCached: Bool = true) {
        let key = peripheralUuidString(peripheral)
        discoveredServices[key] = services
        let missing = services.filter { !reuseCached || $0.characteristics == nil }
        pendingCharacteristics[key] = Set(missing.map(ObjectIdentifier.init))
        for service in missing { peripheral.discoverCharacteristics(nil, for: service) }
        publishDiscovery(peripheral, services: services)
    }

    private func publishDiscovery(_ peripheral: CBPeripheral, services: [CBService]) {
        let key = peripheralUuidString(peripheral)
        let complete = pendingCharacteristics[key]?.isEmpty == true
        let confirmed = services.filter { pendingCharacteristics[key]?.contains(ObjectIdentifier($0)) == false }
        guard !services.isEmpty, complete || hasRestoredCv1Capture(confirmed) else { return }
        if complete { discoveryTimers.removeValue(forKey: key)?.invalidate() }
        let inventory = confirmed.compactMap { service -> BleService? in
            guard let characteristics = service.characteristics else { return nil }
            return BleService(uuid: fullUuidString(service.uuid),
                              characteristicUuids: characteristics.map { fullUuidString($0.uuid) })
        }
        let previous = readyServices.updateValue(inventory, forKey: key)
        guard previous != inventory else { return }
        flutterApi?.onDeviceReady(peripheralUuid: key, services: inventory) { _ in }
        guard previous == nil else { return }
        LimitlessFlashDrainEngine.shared.onDeviceReady(key)
        peripheral.readRSSI()
        if diagnosticsRssiPeripheralUuid == key { startRssiDiagnosticsPolling(for: peripheral) }
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        let key = peripheralUuidString(peripheral)
        guard error == nil, canDiscover(peripheral), pendingCharacteristics[key] == nil,
              let services = peripheral.services, !services.isEmpty else { return }
        discoverCharacteristics(peripheral, services: services, reuseCached: false)
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        let key = peripheralUuidString(peripheral)
        guard error == nil, canDiscover(peripheral), service.characteristics != nil,
              let services = discoveredServices[key],
              pendingCharacteristics[key]?.remove(ObjectIdentifier(service)) != nil else { return }
        publishDiscovery(peripheral, services: services)
    }

    func peripheral(_ peripheral: CBPeripheral, didReadRSSI RSSI: NSNumber, error: Error?) {
        guard error == nil else { return }
        let uuid = peripheralUuidString(peripheral)
        let value = Int64(RSSI.intValue)
        // Always remember the latest sample — used to annotate disconnect events
        // so we can tell signal-driven drops apart from drops with healthy RSSI.
        lastRssi[uuid] = value

        // Append to the trajectory window used by rssiTrend classification.
        let now = Int64(Date().timeIntervalSince1970 * 1000)
        var samples = rssiHistory[uuid] ?? []
        samples.append((ts: now, rssi: value))
        if samples.count > OmiBleManager.rssiHistoryLimit {
            samples.removeFirst(samples.count - OmiBleManager.rssiHistoryLimit)
        }
        rssiHistory[uuid] = samples

        // Forward to Flutter only while the diagnostics screen has subscribed.
        if isRssiStreamingEnabled, diagnosticsRssiPeripheralUuid == uuid {
            flutterApi?.onRssiUpdate(peripheralUuid: uuid, rssi: value) { _ in }
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        let uuid = peripheralUuidString(peripheral)
        guard let service = characteristic.service else { return }

        let serviceUuid = fullUuidString(service.uuid)
        let charUuid = fullUuidString(characteristic.uuid)
        let key = "\(uuid):\(serviceUuid):\(charUuid)".lowercased()

        // Handle pending read completion
        if let completion = readCompletions[key] {
            readCompletions.removeValue(forKey: key)
            if let error = error {
                completion(.failure(error))
            } else {
                let data = characteristic.value ?? Data()
                completion(.success(FlutterStandardTypedData(bytes: data)))
            }
            return
        }

        // Handle notification
        guard let data = characteristic.value, !data.isEmpty else { return }

        if characteristic.uuid == OmiBleManager.batteryLevelCharUuid, let firstByte = data.first {
            persistBatteryReading(uuid: uuid, level: Int(firstByte))
        }

        // Limitless Transcribe Later: while batch mode targets this pendant's RX
        // characteristic, the flash-drain engine consumes the packet natively.
        if LimitlessFlashDrainEngine.shared.handle(
            peripheralUuid: uuid,
            serviceUuid: serviceUuid,
            characteristicUuid: charUuid,
            value: data
        ) {
            recordNativeBackgroundPacket(uuid: uuid, bytes: data.count)
            return
        }

        // Batch (offline) mode: store audio natively and skip the Dart forward so the
        // Flutter engine stays idle. Returns true only for the configured audio
        // characteristic while batch mode is on; everything else falls through.
        if OmiBatchAudioWriter.shared.handle(
            peripheralUuid: uuid,
            serviceUuid: serviceUuid,
            characteristicUuid: charUuid,
            value: data
        ) {
            recordNativeBackgroundPacket(uuid: uuid, bytes: data.count)
            return
        }

        let typedData = FlutterStandardTypedData(bytes: data)
        flutterApi?.onCharacteristicValueUpdated(
            peripheralUuid: uuid,
            serviceUuid: serviceUuid,
            characteristicUuid: charUuid,
            value: typedData
        ) { _ in }
    }

    func peripheral(_ peripheral: CBPeripheral, didWriteValueFor characteristic: CBCharacteristic, error: Error?) {
        let uuid = peripheralUuidString(peripheral)
        guard let service = characteristic.service else { return }

        let key = "\(uuid):\(fullUuidString(service.uuid)):\(fullUuidString(characteristic.uuid))".lowercased()

        if let completion = writeCompletions[key] {
            writeCompletions.removeValue(forKey: key)
            if let error = error {
                completion(.failure(error))
            } else {
                completion(.success(()))
            }
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateNotificationStateFor characteristic: CBCharacteristic, error: Error?) {
        let uuid = peripheralUuidString(peripheral)
        let charUuid = fullUuidString(characteristic.uuid)
        if let error = error {
            NSLog("[OmiBle] Failed to update notification state for \(charUuid): \(error.localizedDescription)")
        } else {
            NSLog("[OmiBle] Notification state updated for \(charUuid): isNotifying=\(characteristic.isNotifying)")
        }
    }
}
