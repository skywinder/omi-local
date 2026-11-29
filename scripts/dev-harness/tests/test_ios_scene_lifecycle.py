"""UIScene tripwires, scene routing with doubles, and generated iOS manifests.

These guards catch the legacy startup regression; they do not prove an iPhone
launch. Contract: https://docs.flutter.dev/release/breaking-changes/uiscenedelegate
"""
import plistlib
import re
import shutil
import subprocess
import sys
from pathlib import Path

import pytest

ROOT = Path(__file__).resolve().parents[3]
APP = ROOT / 'app'


def swift_body(source, signature):
    """Select a whole Swift method, including its nested blocks."""
    start = source.index('{', source.index(signature)) + 1
    depth = 1
    for end in range(start, len(source)):
        depth += (source[end] == '{') - (source[end] == '}')
        if depth == 0:
            return source[start:end]
    raise AssertionError(f'Unclosed method: {signature}')


def assert_scene_manifest(info):
    manifest = info['UIApplicationSceneManifest']
    assert manifest['UIApplicationSupportsMultipleScenes'] is False
    scenes = manifest['UISceneConfigurations']['UIWindowSceneSessionRoleApplication']
    assert len(scenes) == 1
    assert scenes[0]['UISceneClassName'] == 'UIWindowScene'
    assert scenes[0]['UISceneDelegateClassName'] == '$(PRODUCT_MODULE_NAME).SceneDelegate'
    assert scenes[0]['UISceneStoryboardFile'] == 'Main'
    assert scenes[0]['UISceneConfigurationName'] == 'flutter'
    assert info['FlutterDeepLinkingEnabled'] is False


@pytest.mark.skipif(sys.platform != 'darwin', reason='host Swift/Foundation required')
def test_native_batch_respects_durable_omi_stop_before_flutter_attaches(tmp_path):
    main = tmp_path / 'main.swift'
    main.write_text(r'''import Foundation

final class OmiBleManager {
    static let shared = OmiBleManager()
    var flutterApi: OmiBleManager? { nil }
    func onBatchRecordingFinalized(fileName: String, completion: (Bool) -> Void) {}
}

let defaults = UserDefaults.standard
let writer = OmiBatchAudioWriter.shared
var config: [String: Any] = [
    "flutter.batchModeEnabled": true,
    "flutter.batchMuted": true,
    "flutter.batchAudioDir": CommandLine.arguments[1],
    "flutter.nativeBleStreamConfig": #"{"deviceId":"omi","serviceUuid":"s","characteristicUuid":"c"}"#
]
func receivesAudio() -> Bool {
    defaults.setVolatileDomain(config, forName: UserDefaults.argumentDomain)
    return writer.handle(peripheralUuid: "omi", serviceUuid: "s", characteristicUuid: "c", value: Data([0,0,0,1]))
}
precondition(receivesAudio())
config["flutter.localDeviceCaptureStopped"] = true
precondition(!receivesAudio())
config["flutter.localDeviceCaptureStopped"] = false
precondition(receivesAudio())
''')
    batch = APP / 'ios/Runner/Batch'
    executable = tmp_path / 'batch-stop'
    subprocess.run(['swiftc', '-module-cache-path', str(tmp_path / 'modules'), str(main),
                    str(batch / 'BaseBatchAudioWriter.swift'), str(batch / 'BatchAudioWriter.swift'),
                    '-o', str(executable)], check=True, timeout=90)
    subprocess.run([str(executable), str(tmp_path)], check=True, timeout=10)


def test_scene_manifest_and_all_app_target_membership():
    for name in ('Info.plist', 'Info-Dev.plist'):
        assert_scene_manifest(plistlib.loads((APP / 'ios/Runner' / name).read_bytes()))
    project = (APP / 'ios/Runner.xcodeproj/project.pbxproj').read_text()
    phases = re.findall(r'isa = PBXSourcesBuildPhase;.*?files = \((.*?)\);', project, re.S)
    app_phases = [phase for phase in phases if 'AppDelegate.swift in Sources' in phase]
    assert len(app_phases) == 2
    assert all(phase.count('SceneDelegate.swift in Sources') == 1 for phase in app_phases)
    assert 'path = SceneDelegate.swift;' in project


def test_static_tripwire_engine_owns_all_native_channel_registration():
    source = (APP / 'ios/Runner/AppDelegate.swift').read_text()
    launch = swift_body(source, 'didFinishLaunchingWithOptions launchOptions:')
    assert 'FlutterImplicitEngineDelegate' in source
    for forbidden in ('window', 'rootViewController', 'FlutterViewController',
                      'FlutterMethodChannel', 'controller!', 'AppLinks', 'setUp('):
        assert forbidden not in launch
    assert 'rootViewController' not in source
    assert 'GeneratedPluginRegistrant.register(with: self)' not in source
    engine = swift_body(source, 'func didInitializeImplicitFlutterEngine(')
    assert 'GeneratedPluginRegistrant.register(with: engineBridge.pluginRegistry)' in engine
    assert 'messenger: engineBridge.applicationRegistrar.messenger()' in engine
    assert 'registry: engineBridge.pluginRegistry' in engine
    channels = swift_body(source, 'private func configureFlutterChannels(')
    for api in ('BleHostApiSetup', 'PhoneMicHostApiSetup', 'WatchRecorderHostAPISetup',
                'RayBanMetaHostAPISetup'):
        assert f'{api}.setUp(binaryMessenger: messenger,' in channels
    for channel in ('com.friend.ios/notifyOnKill', 'com.omi.apple_reminders',
                    'com.omi.apple_health', 'com.omi.ios/speech', 'com.omi/environment',
                    'com.omi.ios/audioSession', 'com.omi.battery_widget'):
        assert f'name: "{channel}", binaryMessenger: messenger' in channels
    assert 'WifiNetworkPlugin(messenger: messenger)' in channels
    assert 'registry.registrar(forPlugin: "OmiPhoneCallsPlugin")' in channels
    assert 'takeLocalMacSettings' in channels
    assert 'localMacSettings = nil' in channels
    assert 'unsetenv("OMI_LOCAL_SERVER_PRESETS_B64")' in channels
    assert 'presets.utf8.count <= 65536' in channels
    assert '["server_presets_b64": presets]' in channels
    assert '["url": url, "key": key]' not in channels
    assert 'unsetenv("OMI_LOCAL_MAC_KEY")' in channels


def test_static_tripwire_process_setup_stays_before_launch_returns():
    source = (APP / 'ios/Runner/AppDelegate.swift').read_text()
    launch = swift_body(source, 'didFinishLaunchingWithOptions launchOptions:')
    assert 'setPluginRegistrantCallback' in launch
    assert 'registerAppRefreshForBackgroundLaunch()' in launch
    assert 'UNUserNotificationCenter.current().delegate = self' in launch
    assert 'super.application(application, didFinishLaunchingWithOptions: launchOptions)' in launch
    for retired in ('applicationDidEnterBackground(', 'applicationDidBecomeActive(',
                    'applicationWillEnterForeground('):
        assert retired not in source


def test_static_tripwire_scene_forwards_plugins_ble_and_cold_and_warm_links():
    source = (APP / 'ios/Runner/SceneDelegate.swift').read_text()
    assert 'class SceneDelegate: FlutterSceneDelegate' in source
    cold = swift_body(source, 'willConnectTo session:')
    assert 'super.scene(scene, willConnectTo: session, options: connectionOptions)' in cold
    assert 'connectionOptions.urlContexts' in cold and 'handleURL(context.url)' in cold
    assert 'connectionOptions.userActivities' in cold and 'handleUserActivity(activity)' in cold
    warm = swift_body(source, 'openURLContexts URLContexts:')
    assert 'handleURL($0.url)' in warm
    assert 'super.scene(scene, openURLContexts: unhandled)' in warm
    universal = swift_body(source, 'continue userActivity:')
    assert 'handleUserActivity(userActivity)' in universal
    assert 'super.scene(scene, continue: userActivity)' in universal
    assert 'delegate.handleRayBanMetaURL(url)' in source
    assert 'AppLinks.shared.handleLink(url: url)' in source
    background = swift_body(source, 'override func sceneDidEnterBackground(')
    assert background.index('super.sceneDidEnterBackground') < background.index('BGTaskScheduler.shared.cancel')
    assert 'markBackgroundTelemetryStart()' in background
    assert 'markBackgroundTelemetryEnd()' in swift_body(source, 'override func sceneDidBecomeActive(')
    assert 'reconnectStalePeripherals()' in swift_body(source, 'override func sceneWillEnterForeground(')


@pytest.mark.skipif(sys.platform != 'darwin', reason='production plist generator uses PlistBuddy')
@pytest.mark.parametrize('mode', ['standard', 'personal'])
def test_generated_plist_preserves_scene_lifecycle(tmp_path, mode):
    output = tmp_path / 'Info.plist'
    subprocess.run(['bash', str(APP / 'scripts/generate_ios_dev_info_plist.sh'),
                    str(APP / 'ios/Runner/Info.plist'), str(output), mode],
                   check=True, capture_output=True, text=True)
    info = plistlib.loads(output.read_bytes())
    assert_scene_manifest(info)
    if mode == 'personal':
        assert 'BGTaskSchedulerPermittedIdentifiers' not in info
        assert info['UIBackgroundModes'] == ['audio', 'bluetooth-central']


@pytest.mark.skipif(sys.platform != 'darwin', reason='host Swift/Foundation required')
def test_scene_routing_executes_production_delegate_with_framework_doubles(tmp_path):
    compiler = shutil.which('swiftc')
    assert compiler, 'Swift is required for the macOS native routing test'
    source = (APP / 'ios/Runner/SceneDelegate.swift').read_text()
    # Substitute only framework imports. Compile the production class unchanged.
    source = re.sub(r'^import (UIKit|Flutter|BackgroundTasks|app_links)\n', '', source, flags=re.M)
    delegate = tmp_path / 'SceneDelegate.swift'
    delegate.write_text('import Foundation\n' + source)
    executable = tmp_path / 'scene-routing-test'
    harness = Path(__file__).parent / 'fixtures/scene_lifecycle_harness.swift'
    compiled = subprocess.run([compiler, '-swift-version', '5', '-module-cache-path',
                               str(tmp_path / 'modules'), str(harness), str(delegate),
                               '-o', str(executable)], capture_output=True, text=True, timeout=90)
    assert compiled.returncode == 0, compiled.stderr
    result = subprocess.run([str(executable)], capture_output=True, text=True, timeout=10)
    assert result.returncode == 0, result.stderr
    assert '11 scene routing scenarios passed' in result.stdout


@pytest.mark.skipif(shutil.which('swiftc') is None, reason='Swift toolchain')
def test_legacy_ble_recovers_restored_discovery_and_replays_ready(tmp_path):
    """Run the production GATT transitions against a controllable radio and clock."""
    source = (APP / 'ios/Runner/Ble/OmiBleManager.swift').read_text()
    signatures = [
        'func connectPeripheral(uuid: String)',
        'private func resumeManagedPeripheral(_ key: String, replayReady: Bool = false)',
        'func disconnectPeripheral(uuid: String)',
        'func reconnectStalePeripherals()',
        'func centralManagerDidUpdateState(_ central: CBCentralManager)',
        'func centralManager(_ central: CBCentralManager, willRestoreState dict: [String: Any])',
        'private func canDiscover(_ peripheral: CBPeripheral) -> Bool',
        'private func resetDiscovery(_ key: String)',
        'private func hasRestoredCv1Capture(_ services: [CBService]) -> Bool',
        'private func beginDiscovery(_ peripheral: CBPeripheral, reuseCached: Bool = false)',
        'private func scheduleDiscoveryRetry(_ peripheral: CBPeripheral, remaining: Int)',
        'private func discoverCharacteristics(_ peripheral: CBPeripheral, services: [CBService], reuseCached: Bool = true)',
        'private func publishDiscovery(_ peripheral: CBPeripheral, services: [CBService])',
        'func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?)',
        'func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?)',
    ]
    methods = '\n'.join(sig + ' {' + swift_body(source, sig) + '}' for sig in signatures)
    main = tmp_path / 'main.swift'
    main.write_text(r'''
import Foundation

final class Timer {
    static var pending: [Timer] = []
    private let action: (Timer) -> Void
    private var active = true
    init(_ action: @escaping (Timer) -> Void) { self.action = action }
    static func scheduledTimer(withTimeInterval: TimeInterval, repeats: Bool, block: @escaping (Timer) -> Void) -> Timer {
        let timer = Timer(block)
        pending.append(timer)
        return timer
    }
    func invalidate() { active = false }
    static func tick() {
        let timers = pending
        pending.removeAll()
        for timer in timers where timer.active { timer.action(timer) }
    }
}

typealias CBUUID = String
struct Characteristic { let uuid: CBUUID }
final class CBService {
    let uuid: CBUUID
    var characteristics: [Characteristic]?
    init(_ uuid: String, _ chars: [String]? = nil) {
        self.uuid = uuid
        self.characteristics = chars?.map { Characteristic(uuid: $0) }
    }
}
final class CBPeripheral {
    enum State { case connected, connecting, disconnected }
    let identifier = UUID()
    var state = State.connected
    weak var delegate: Manager?
    var services: [CBService]?
    var discovery = 0
    var characteristicRequests: [String] = []
    var rssiReads = 0
    func discoverServices(_ uuids: [CBUUID]?) { discovery += 1 }
    func discoverCharacteristics(_ uuids: [CBUUID]?, for service: CBService) {
        characteristicRequests.append(service.uuid)
    }
    func readRSSI() { rssiReads += 1 }
}
final class CBCentralManager {
    enum State { case unknown, poweredOn }
    var state = State.unknown
    var connects = 0
    func connect(_ peer: CBPeripheral, options: [String: Any]?) { connects += 1 }
    func cancelPeripheralConnection(_ peer: CBPeripheral) {}
    func retrievePeripherals(withIdentifiers: [UUID]) -> [CBPeripheral] { [] }
}
let CBCentralManagerRestoredStatePeripheralsKey = "peers"
struct UIApplication {
    enum State { case active }
    static let shared = UIApplication()
    let applicationState = State.active
}
struct BleService: Equatable {
    let uuid: String
    let characteristicUuids: [String]
}
final class Flutter {
    var inventories: [[BleService]] = []
    func onDeviceReady(peripheralUuid: String, services: [BleService], _ reply: (Bool) -> Void) {
        inventories.append(services)
    }
    func onBluetoothStateChanged(state: String, _ reply: (Bool) -> Void) {}
    func onStateRestored(peripheralUuids: [String], _ reply: (Bool) -> Void) {}
}
final class LimitlessFlashDrainEngine {
    static let shared = LimitlessFlashDrainEngine()
    var ready = 0
    func onDeviceReady(_ key: String) { ready += 1 }
}
final class Manager {
    static let cv1AudioService = "audioService", cv1Audio = "audio", cv1Codec = "codec"
    static let cv1ButtonService = "buttonService", cv1Button = "button"
    let centralManager = CBCentralManager()
    let flutterApi: Flutter? = Flutter()
    var peripherals: [String: CBPeripheral] = [:]
    var readyServices: [String: [BleService]] = [:]
    var discoveredServices: [String: [CBService]] = [:]
    var awaitingBluetooth: Set<String> = []
    var discoveryTimers: [String: Timer] = [:]
    var pendingCharacteristics: [String: Set<ObjectIdentifier>] = [:]
    var manuallyDisconnected: Set<String> = []
    var everConnected: Set<String> = []
    var connectionStartTimes: [String: Int64] = [:]
    var pendingScan: (timeout: Int, serviceUuids: [String])?
    var diagnosticsRssiPeripheralUuid: String?
    func getBluetoothState() -> String { "fixture" }
    func fullUuidString(_ key: String) -> String { key }
    func peripheralUuidString(_ peer: CBPeripheral) -> String { peer.identifier.uuidString }
    func startScan(timeout: Int, serviceUuids: [String]) {}
    func markBackgroundTelemetryStart() {}
    func startRssiDiagnosticsPolling(for peer: CBPeripheral) {}
    func persistDisconnectEvent(uuid: String, reason: String, reasonCode: Int, isManual: Bool, eventType: String) {}
''' + methods + r'''
}
let manager = Manager(), peer = CBPeripheral(), stopped = CBPeripheral()
let central = manager.centralManager
let key = peer.identifier.uuidString
manager.centralManager(central, willRestoreState: ["peers": [peer, stopped]])
manager.disconnectPeripheral(uuid: stopped.identifier.uuidString)
precondition(peer.discovery == 0 && manager.flutterApi!.inventories.isEmpty)
central.state = .poweredOn
manager.centralManagerDidUpdateState(central)
precondition(peer.discovery == 1 && stopped.discovery == 0)
manager.connectPeripheral(uuid: key)
precondition(peer.discovery == 1)
Timer.tick()
precondition(peer.discovery == 2)
let audio = CBService("audioService"), buttons = CBService("buttonService"), optional = CBService("optional")
peer.services = [audio, buttons, optional]
manager.peripheral(peer, didDiscoverServices: nil)
audio.characteristics = [Characteristic(uuid: "audio"), Characteristic(uuid: "codec")]
manager.peripheral(peer, didDiscoverCharacteristicsFor: audio, error: nil)
precondition(manager.flutterApi!.inventories.isEmpty)
Timer.tick()
precondition(peer.characteristicRequests == ["audioService", "buttonService", "optional", "buttonService", "optional"])
buttons.characteristics = [Characteristic(uuid: "button")]
manager.peripheral(peer, didDiscoverCharacteristicsFor: buttons, error: nil)
precondition(manager.flutterApi!.inventories.count == 1)
manager.connectPeripheral(uuid: key)
precondition(manager.flutterApi!.inventories.count == 2 && peer.rssiReads == 1)
optional.characteristics = []
manager.peripheral(peer, didDiscoverCharacteristicsFor: optional, error: nil)
precondition(manager.flutterApi!.inventories.count == 3 && LimitlessFlashDrainEngine.shared.ready == 1)
Timer.tick()
precondition(peer.characteristicRequests.count == 5)
manager.disconnectPeripheral(uuid: key)
manager.peripheral(peer, didDiscoverServices: nil)
precondition(manager.flutterApi!.inventories.count == 3)

let cached = CBPeripheral()
cached.services = [audio, buttons, CBService("battery")]
manager.centralManager(central, willRestoreState: ["peers": [cached]])
precondition(cached.discovery == 0 && cached.characteristicRequests == ["battery"])
precondition(manager.flutterApi!.inventories.count == 4)
''')
    binary = tmp_path / 'legacy-ble'
    subprocess.run(['swiftc', '-module-cache-path', str(tmp_path / 'modules'), main, '-o', binary],
                   check=True, timeout=60)
    subprocess.run([binary], check=True, timeout=10)
