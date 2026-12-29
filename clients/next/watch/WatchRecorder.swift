import AVFoundation
import Foundation
import SwiftUI
import WatchKit

final class WatchRecorder: NSObject, ObservableObject, AVAudioRecorderDelegate, AVAudioPlayerDelegate {
  enum Phase { case idle, requesting, recording, paused, saving }
  @Published private(set) var phase = Phase.idle
  @Published private(set) var elapsed = 0
  @Published private(set) var levels = Array(repeating: 0.0, count: 23)
  @Published private(set) var playing: UUID?
  @Published var notice: String?

  private var draft: WatchLibrary.Draft?
  private var recorder: AVAudioRecorder?
  private var player: AVAudioPlayer?
  private var timer: Timer?
  private var permissionRequest: UUID?
  private var storageCheck = 0
  private weak var link: WatchLink?
  private let session = AVAudioSession.sharedInstance()

  override init() {
    super.init()
    NotificationCenter.default.addObserver(self, selector: #selector(interruption(_:)),
                                           name: AVAudioSession.interruptionNotification, object: session)
    NotificationCenter.default.addObserver(self, selector: #selector(reset),
                                           name: AVAudioSession.mediaServicesWereResetNotification, object: session)
  }

  func start(link: WatchLink, autoSend: Bool) {
    guard phase == .idle, link.ready else { return }
    stopPlaying()
    phase = .requesting
    let request = UUID()
    permissionRequest = request
    self.link = link
    notice = nil
    AVAudioApplication.requestRecordPermission { [weak self] granted in
      DispatchQueue.main.async {
        guard let self, self.phase == .requesting, self.permissionRequest == request else { return }
        self.permissionRequest = nil
        guard granted else {
          self.phase = .idle
          self.notice = String(localized: "Allow microphone access in watch Settings.")
          return
        }
        self.begin(autoSend: autoSend)
      }
    }
  }

  private func begin(autoSend: Bool) {
    do {
      let library = try WatchLink.library()
      if let available = try library.root.resourceValues(forKeys: [.volumeAvailableCapacityKey]).volumeAvailableCapacity,
         available < 8 * 1024 * 1024 { throw MemoError.noSpace }
      try session.setCategory(.record, mode: .default)
      try session.setActive(true)
      let draft = try library.begin(autoSend: autoSend)
      self.draft = draft
      let settings: [String: Any] = [
        AVFormatIDKey: kAudioFormatLinearPCM, AVNumberOfChannelsKey: 1, AVSampleRateKey: Double(WatchMemo.rate),
        AVLinearPCMBitDepthKey: 16, AVLinearPCMIsBigEndianKey: false, AVLinearPCMIsFloatKey: false
      ]
      let recorder = try AVAudioRecorder(url: library.audio(draft.id), settings: settings)
      recorder.delegate = self
      recorder.isMeteringEnabled = true
      guard recorder.prepareToRecord(), recorder.record(forDuration: Double(WatchMemo.maxSeconds)) else {
        throw MemoError.notSaved
      }
      self.recorder = recorder
      elapsed = 0
      storageCheck = 15
      levels = Array(repeating: 0, count: 23)
      phase = .recording
      timer = Timer.scheduledTimer(withTimeInterval: 0.16, repeats: true) { [weak self] _ in self?.meter() }
    } catch {
      if let draft, let library = try? WatchLink.library() {
        // Only an empty failed start is safe to discard.
        let url = library.audio(draft.id)
        if !MemoFiles.files.fileExists(atPath: url.path) ||
          (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) == 0 {
          try? MemoFiles.files.removeItem(at: url.deletingLastPathComponent())
        }
      }
      self.draft = nil
      try? session.setActive(false)
      phase = .idle
      notice = error as? MemoError == .noSpace ? String(localized: "Free up storage on this watch.") :
        String(localized: "Could not start recording. Check the microphone and storage.")
    }
  }

  private func meter() {
    guard phase == .recording, let recorder else { return }
    if !recorder.isRecording { stop(interrupted: true); return }
    elapsed = Int(recorder.currentTime)
    if elapsed >= storageCheck {
      storageCheck = elapsed + 15
      if let free = try? recorder.url.resourceValues(forKeys: [.volumeAvailableCapacityKey]).volumeAvailableCapacity,
         free < 4 * 1024 * 1024 {
        stop(interrupted: true, message: String(localized: "Recording stopped. Free up watch storage."))
        return
      }
    }
    recorder.updateMeters()
    let db = Double(recorder.averagePower(forChannel: 0))
    levels = Array(levels.dropFirst()) + [min(1, max(0, (db + 55) / 50))]
  }

  func togglePause() {
    guard let recorder else { return }
    if phase == .recording {
      recorder.pause()
      elapsed = Int(recorder.currentTime)
      phase = .paused
    } else if phase == .paused {
      let remaining = Double(WatchMemo.maxSeconds) - recorder.currentTime
      if remaining > 0 && recorder.record(forDuration: remaining) { phase = .recording }
      else { stop(interrupted: true) }
    }
  }

  func stop(interrupted: Bool = false, message: String? = nil) {
    if phase == .requesting { permissionRequest = nil; phase = .idle; return }
    guard let draft, let recorder, let link, phase == .recording || phase == .paused else { return }
    phase = .saving
    timer?.invalidate()
    timer = nil
    self.recorder = nil
    self.draft = nil
    recorder.delegate = nil
    recorder.stop()
    try? session.setActive(false, options: .notifyOthersOnDeactivation)
    link.seal(draft, interrupted: interrupted) { [weak self] in
      self?.phase = .idle
      if interrupted {
        self?.notice = message ?? String(localized: "Recording stopped after an interruption. Check History.")
      }
    }
  }

  @objc private func interruption(_ note: Notification) {
    guard let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
          AVAudioSession.InterruptionType(rawValue: raw) == .began else { return }
    reset()
  }

  @objc private func reset() {
    DispatchQueue.main.async {
      self.stopPlaying()
      self.stop(interrupted: true)
    }
  }

  func audioRecorderDidFinishRecording(_ recorder: AVAudioRecorder, successfully flag: Bool) {
    DispatchQueue.main.async {
      guard self.recorder === recorder else { return }
      self.stop(interrupted: !flag)
      if flag { self.notice = String(localized: "Reached the recording limit. Start a new recording to continue.") }
    }
  }

  func audioRecorderEncodeErrorDidOccur(_ recorder: AVAudioRecorder, error: Error?) {
    DispatchQueue.main.async { if self.recorder === recorder { self.stop(interrupted: true) } }
  }

  func play(_ id: UUID) {
    let resume = playing != id
    stopPlaying()
    guard resume, phase == .idle else { return }
    do {
      try session.setCategory(.playback, mode: .default)
      try session.setActive(true)
      let player = try AVAudioPlayer(contentsOf: WatchLink.library().audio(id))
      player.delegate = self
      guard player.play() else { throw MemoError.invalid }
      self.player = player
      playing = id
    } catch {
      try? session.setActive(false)
      notice = String(localized: "Cannot play this recording. Check audio output.")
    }
  }

  func stopPlaying() {
    guard player != nil else { return }
    player?.stop()
    player = nil
    playing = nil
    try? session.setActive(false, options: .notifyOthersOnDeactivation)
  }

  func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
    DispatchQueue.main.async { if self.player === player { self.stopPlaying() } }
  }
}
