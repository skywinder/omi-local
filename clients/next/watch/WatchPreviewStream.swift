import Foundation
import WatchConnectivity

/// A short-lived foreground iPhone viewer. Only one message may be in flight.
/// Its reply controls flow, never file ownership or delivery receipts.
final class WatchPreviewStream {
  let token: String
  private let id: UUID
  private let file: URL
  private weak var recorder: WatchRecorder?
  private let queue = DispatchQueue(label: "org.omilocal.next.watch-preview", qos: .utility)
  private var reader: WatchPreviewReader
  private var timer: Timer?
  private var busy = false
  private var connected = false
  private var deadline: TimeInterval = 0
  private var update: ((Bool) -> Void)?

  init(recorder: WatchRecorder, id: UUID, file: URL, token: String) {
    self.recorder = recorder
    self.id = id
    self.file = file
    self.token = token
    reader = WatchPreviewReader(startingAt: recorder.recordedSamples)
  }

  func begin(update: @escaping (Bool) -> Void) {
    self.update = update
    deadline = ProcessInfo.processInfo.systemUptime + 10
    timer = Timer.scheduledTimer(withTimeInterval: 0.45, repeats: true) { [weak self] _ in self?.tick() }
  }

  func cancel() {
    timer?.invalidate()
    timer = nil
    update = nil
  }

  private func tick() {
    guard let recorder, recorder.phase == .recording, recorder.draft?.id == id,
          recorder.draft?.autoSend == true, ProcessInfo.processInfo.systemUptime < deadline,
          WCSession.default.activationState == .activated, WCSession.default.isReachable else {
      update?(false)
      return
    }
    guard !busy else { return }
    busy = true
    let recorded = recorder.recordedSamples
    queue.async {
      let chunk = try? self.reader.read(self.file, recorded: recorded)
      DispatchQueue.main.async {
        guard self.timer != nil else { return }
        guard let chunk else { self.busy = false; return }
        self.send(first: chunk.first, pcm: chunk.pcm)
      }
    }
  }

  private func send(first: Int, pcm: Data) {
    let message: [String: Any] = [
      "preview": token, "id": id.uuidString.lowercased(), "first": first, "pcm": pcm
    ]
    WCSession.default.sendMessage(message, replyHandler: { [weak self] reply in
      DispatchQueue.main.async {
        guard let self, self.timer != nil else { return }
        guard reply["accepted"] as? Bool == true else { self.update?(false); return }
        self.deadline = ProcessInfo.processInfo.systemUptime + 10
        self.busy = false
        if !self.connected { self.connected = true; self.update?(true) }
      }
    }, errorHandler: { [weak self] _ in
      DispatchQueue.main.async { self?.update?(false) }
    })
  }
}
