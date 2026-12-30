import Foundation
import SwiftUI
import WatchConnectivity
import WatchKit

final class WatchLink: NSObject, WKApplicationDelegate, WCSessionDelegate, ObservableObject {
  @Published private(set) var entries = [WatchLibrary.Entry]()
  @Published private(set) var ready = false
  @Published private(set) var damaged = 0
  @Published private(set) var sending = Set<UUID>()
  @Published private(set) var companion = false
  @Published var startRequested = false {
    didSet { if startRequested != oldValue { recorderChanged() } }
  }
  @Published private(set) var live = false
  @Published var warning: String?

  weak var recorder: WatchRecorder?
  private var stream: WatchPreviewStream?
  static var battery: Int? {
    let level = WKInterfaceDevice.current().batteryLevel
    return (0...1).contains(level) ? Int((level * 100).rounded()) : nil
  }
  static var charging: Bool { WKInterfaceDevice.current().batteryState == .charging }

  private let disk = DispatchQueue(label: "org.omilocal.next.watch-library", qos: .utility)
  private var tasks = Set<WKWatchConnectivityRefreshBackgroundTask>()
  private var observer: NSKeyValueObservation?
  private var retry: DispatchWorkItem?
  private var loading = false
  private let statusSession = UUID().uuidString
  private var statusSequence = 0

  static func library() throws -> WatchLibrary { WatchLibrary(root: try MemoFiles.root()) }

  func applicationDidFinishLaunching() {
    WKInterfaceDevice.current().isBatteryMonitoringEnabled = true
    reload()
    guard WCSession.isSupported() else { return }
    let session = WCSession.default
    session.delegate = self
    observer = session.observe(\.hasContentPending, options: [.new]) { [weak self] _, _ in
      DispatchQueue.main.async { self?.completeTasks() }
    }
    session.activate()
  }

  func reload() {
    guard !loading else { return }
    loading = true
    ready = false
    disk.async {
      do {
        let data = try Self.library().load()
        DispatchQueue.main.async {
          self.entries = data.entries
          self.damaged = data.damaged
          self.loading = false
          self.ready = true
          self.sync()
          self.recorderChanged()
        }
      } catch {
        DispatchQueue.main.async {
          self.loading = false
          self.warning = String(localized: "Cannot open the watch library.")
        }
      }
    }
  }

  func seal(_ draft: WatchLibrary.Draft, interrupted: Bool, stats: WatchSessionStats?, completion: @escaping () -> Void) {
    disk.async {
      do {
        let entry = try Self.library().seal(draft, interrupted: interrupted, stats: stats)
        DispatchQueue.main.async {
          self.put(entry)
          self.sync()
          completion()
        }
      } catch {
        DispatchQueue.main.async {
          self.warning = String(localized: "Could not finish saving. The draft is still on this watch.")
          self.damaged += 1
          completion()
        }
      }
    }
  }

  private func put(_ entry: WatchLibrary.Entry) {
    defer { recorderChanged() }
    if let index = entries.firstIndex(where: { $0.id == entry.id }) {
      entries[index] = entry
    } else {
      entries.insert(entry, at: 0)
    }
  }

  func remove(_ id: UUID) {
    disk.async {
      do {
        try Self.library().removeLocalCopy(id)
        DispatchQueue.main.async {
          self.entries.removeAll { $0.id == id }
          self.recorderChanged()
        }
      } catch { self.reportFailure() }
    }
  }

  func request(_ id: UUID, action: WatchLibrary.Request) {
    disk.async {
      do {
        let entry = try Self.library().request(id, action: action)
        DispatchQueue.main.async {
          self.put(entry)
          if action == .status || entry.receipt != nil { self.askForStatus(entry) } else { self.sync(force: id) }
        }
      } catch { self.reportFailure() }
    }
  }

  private func reportFailure() {
    DispatchQueue.main.async {
      self.warning = String(localized: "Check watch storage and try again.")
    }
  }

  private func askForStatus(_ entry: WatchLibrary.Entry) {
    guard companion, WCSession.default.activationState == .activated else { return }
    let session = WCSession.default
    let request = entry.statusRequest
    guard !session.outstandingUserInfoTransfers.contains(where: { ($0.userInfo as? [String: String]) == request })
    else { return }
    session.transferUserInfo(request)
  }

  func sync(force: UUID? = nil) {
    guard ready, WCSession.isSupported() else { return }
    let session = WCSession.default
    guard session.activationState == .activated else {
      if force != nil { session.activate() }
      return
    }
    companion = session.isCompanionAppInstalled
    guard companion else { return }
    let queued = session.outstandingFileTransfers.compactMap { transfer -> UUID? in
      guard let data = transfer.file.metadata?["memo"] as? Data else { return nil }
      return try? JSONDecoder().decode(WatchMemo.self, from: data).id
    }
    sending = Set(queued)
    for entry in entries where entry.pending && !sending.contains(entry.id) {
      let memo = entry.memo
      let last = UserDefaults.standard.double(forKey: memo.key)
      let elapsed = Date().timeIntervalSince1970 - last
      if force != entry.id && elapsed >= 0 && elapsed < 600 {
        askForStatus(entry)
        scheduleRetry()
        continue
      }
      guard let metadata = try? entry.transferMetadata(), let url = try? Self.library().audio(memo.id),
            MemoFiles.files.fileExists(atPath: url.path) else { reportFailure(); continue }
      session.transferFile(url, metadata: metadata)
      UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: memo.key)
      sending.insert(memo.id)
    }
  }

  private func scheduleRetry() {
    guard retry == nil else { return }
    let item = DispatchWorkItem { [weak self] in
      self?.retry = nil
      self?.sync()
    }
    retry = item
    DispatchQueue.main.asyncAfter(deadline: .now() + 600, execute: item)
  }

  func session(_ session: WCSession, activationDidCompleteWith activationState: WCSessionActivationState,
               error: Error?) {
    DispatchQueue.main.async {
      self.sync()
      self.recorderChanged()
      self.completeTasks()
    }
  }

  func sessionCompanionAppInstalledDidChange(_ session: WCSession) {
    DispatchQueue.main.async {
      self.endPreview()
      self.sync()
      self.recorderChanged()
    }
  }

  private func status() -> [String: Any] {
    // Context and direct replies share the main queue. Wall time is for display.
    statusSequence += 1
    var state: [String: Any] = [
      "version": 1, "timestamp": Int64(Date().timeIntervalSince1970 * 1000),
      "session": statusSession, "sequence": statusSequence,
      "files": entries.count, "pending": entries.filter(\.pending).count,
      "bytes": entries.reduce(Int64(0)) { $0 + Int64($1.memo.bytes) },
      "charging": Self.charging, "phase": "idle", "canStart": false, "requestPending": startRequested
    ]
    state["battery"] = Self.battery
    guard let recorder else { return state }
    state["canStart"] = ready && recorder.visible && recorder.phase == .idle
    switch recorder.phase {
    case .recording, .paused:
      state["phase"] = recorder.phase == .recording ? "recording" : "paused"
      state["id"] = recorder.draft?.id.uuidString.lowercased()
      state["samples"] = recorder.recordedSamples
      state["allowLive"] = recorder.draft?.autoSend == true
      state["startBattery"] = recorder.startCharge
      state["dimmed"] = recorder.dimmedSeconds
    case .requesting: state["phase"] = "requesting"
    case .saving: state["phase"] = "saving"
    case .idle: break
    }
    return state
  }

  func recorderChanged() {
    if recorder?.phase != .recording { endPreview() }
    guard WCSession.isSupported(), WCSession.default.activationState == .activated,
          WCSession.default.isCompanionAppInstalled else { return }
    // Only a replaceable snapshot travels in the context. Never queue live audio.
    try? WCSession.default.updateApplicationContext(["watchState": status()])
  }

  private func endPreview() {
    stream?.cancel()
    stream = nil
    if live { live = false }
  }

  private func control(_ message: [String: Any]) -> Bool {
    guard let recorder, let operation = WatchCommand(message, draft: recorder.draft) else { return false }
    switch operation {
    case .status: return true
    case .requestStart:
      guard ready, recorder.visible, recorder.phase == .idle, !startRequested else { return false }
      startRequested = true
    case .pause where recorder.phase == .recording, .resume where recorder.phase == .paused:
      recorder.togglePause()
    case .stop where recorder.phase == .paused || recorder.phase == .recording:
      recorder.stop()
    case .live(let token):
      guard let draft = recorder.draft, recorder.phase == .recording, let file = recorder.activeFile else { return false }
      if stream?.token != token {
        endPreview()
        let sender = WatchPreviewStream(recorder: recorder, id: draft.id, file: file, token: token)
        stream = sender
        sender.begin { [weak self, weak sender] connected in
          guard let self, let sender, self.stream === sender else { return }
          if connected { self.live = true } else { self.endPreview() }
        }
      }
    case .leave(let token) where stream?.token == token:
      endPreview()
    default: return false
    }
    return true
  }

  func session(_ session: WCSession, didReceiveMessage message: [String: Any],
               replyHandler: @escaping ([String: Any]) -> Void) {
    DispatchQueue.main.async {
      let accepted = self.control(message)
      replyHandler(["accepted": accepted, "watchState": self.status()])
    }
  }

  func session(_ session: WCSession, didFinish fileTransfer: WCSessionFileTransfer, error: Error?) {
    guard let data = fileTransfer.file.metadata?["memo"] as? Data,
          let memo = try? JSONDecoder().decode(WatchMemo.self, from: data) else { return }
    DispatchQueue.main.async {
      self.sending.remove(memo.id)
      if self.entries.contains(where: { $0.id == memo.id && $0.pending }) {
        self.scheduleRetry()
        if error != nil {
          self.warning = String(localized: "Transfer paused. Audio is safe on this watch.")
        }
      }
    }
  }

  func session(_ session: WCSession, didReceiveUserInfo userInfo: [String: Any]) {
    guard let data = userInfo["receipt"] as? Data, data.count <= 65536,
          let receipt = try? JSONDecoder().decode(MemoReceipt.self, from: data) else { return }
    // Complete the disk write before yielding the connectivity background task.
    disk.sync {
      guard let entry = try? Self.library().apply(receipt) else { return }
      UserDefaults.standard.removeObject(forKey: entry.memo.key)
      DispatchQueue.main.async {
        self.put(entry)
        self.sending.remove(entry.id)
      }
    }
  }

  func handle(_ backgroundTasks: Set<WKRefreshBackgroundTask>) {
    for task in backgroundTasks {
      if let transfer = task as? WKWatchConnectivityRefreshBackgroundTask {
        tasks.insert(transfer)
        transfer.expirationHandler = { [weak self, weak transfer] in
          DispatchQueue.main.async {
            if let transfer, self?.tasks.remove(transfer) != nil { transfer.setTaskCompletedWithSnapshot(false) }
          }
        }
      } else if let snapshot = task as? WKSnapshotRefreshBackgroundTask {
        snapshot.setTaskCompleted(restoredDefaultState: true, estimatedSnapshotExpiration: .distantFuture, userInfo: nil)
      } else {
        task.setTaskCompletedWithSnapshot(false)
      }
    }
    completeTasks()
  }

  private func completeTasks() {
    guard WCSession.default.activationState == .activated, !WCSession.default.hasContentPending else { return }
    for task in tasks { task.setTaskCompletedWithSnapshot(false) }
    tasks.removeAll()
  }
}
