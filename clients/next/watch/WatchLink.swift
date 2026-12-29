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
  @Published var warning: String?

  private let disk = DispatchQueue(label: "org.omilocal.next.watch-library", qos: .utility)
  private var tasks = Set<WKWatchConnectivityRefreshBackgroundTask>()
  private var observer: NSKeyValueObservation?
  private var retry: DispatchWorkItem?
  private var loading = false

  static func library() throws -> WatchLibrary { WatchLibrary(root: try MemoFiles.root()) }

  func applicationDidFinishLaunching() {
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
        }
      } catch {
        DispatchQueue.main.async {
          self.loading = false
          self.warning = String(localized: "Cannot open the watch library.")
        }
      }
    }
  }

  func seal(_ draft: WatchLibrary.Draft, interrupted: Bool, completion: @escaping () -> Void) {
    disk.async {
      do {
        let entry = try Self.library().seal(draft, interrupted: interrupted)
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
        DispatchQueue.main.async { self.entries.removeAll { $0.id == id } }
      } catch { self.reportFailure() }
    }
  }

  func request(_ id: UUID) {
    disk.async {
      do {
        let entry = try Self.library().request(id)
        DispatchQueue.main.async {
          self.put(entry)
          if entry.receipt != nil { self.askForStatus(entry.memo) } else { self.sync(force: id) }
        }
      } catch { self.reportFailure() }
    }
  }

  private func reportFailure() {
    DispatchQueue.main.async {
      self.warning = String(localized: "Check watch storage and try again.")
    }
  }

  private func askForStatus(_ memo: WatchMemo) {
    guard companion, WCSession.default.activationState == .activated else { return }
    let session = WCSession.default
    guard !session.outstandingUserInfoTransfers.contains(where: { $0.userInfo["request"] as? String == memo.key })
    else { return }
    session.transferUserInfo(["request": memo.key, "sha256": memo.sha256])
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
        askForStatus(memo)
        scheduleRetry()
        continue
      }
      guard let data = try? JSONEncoder().encode(memo), let url = try? Self.library().audio(memo.id),
            MemoFiles.files.fileExists(atPath: url.path) else { reportFailure(); continue }
      session.transferFile(url, metadata: ["memo": data])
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
      self.completeTasks()
    }
  }

  func sessionCompanionAppInstalledDidChange(_ session: WCSession) {
    DispatchQueue.main.async { self.sync() }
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
