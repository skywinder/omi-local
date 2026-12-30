import Foundation

// Measured on the recorder's own audio timeline, so pauses and wall clock
// adjustments do not count. This stays on the watch, outside WatchMemo.
struct WatchSessionStats: Codable, Equatable {
  let startCharge: Int?
  var endCharge: Int?
  var charged = false
  var dimmedSeconds = 0
}

struct WatchDisplayTime {
  private var completed = 0.0
  private var since: Double?

  mutating func update(visible: Bool, at sampleTime: Double) {
    if !visible {
      if since == nil { since = sampleTime }
    } else if let since {
      completed += max(0, sampleTime - since)
      self.since = nil
    }
  }

  func seconds(at sampleTime: Double) -> Int {
    Int(completed + max(0, sampleTime - (since ?? sampleTime)))
  }
}

// Parse against the draft on the watch at execution time. Commands can arrive
// after a different recording has started, or after a watch-only start.
enum WatchCommand: Equatable {
  case status, requestStart, pause, resume, stop, live(String), leave(String)

  init?(_ message: [String: Any], draft: WatchLibrary.Draft?) {
    guard let op = message["op"] as? String else { return nil }
    if op == "status" { self = .status; return }
    if op == "requestStart" { self = .requestStart; return }
    guard let draft, draft.id.uuidString.lowercased() == message["id"] as? String else { return nil }
    switch op {
    case "pause": self = .pause
    case "resume": self = .resume
    case "stop": self = .stop
    case "live", "leave":
      guard draft.autoSend, let token = message["token"] as? String, UUID(uuidString: token) != nil else { return nil }
      self = op == "live" ? .live(token) : .leave(token)
    default: return nil
    }
  }
}

// Read only PCM already written to the current draft. Never tail an old file
// or send the backlog after a slow link. The complete WAV follows separately.
struct WatchPreviewReader {
  private(set) var next: Int
  private var offset: Int?

  init(startingAt sample: Int) { next = sample }

  mutating func read(_ file: URL, recorded: Int) throws -> (first: Int, pcm: Data)? {
    guard recorded > next, next >= 0, recorded <= WatchMemo.maxSeconds * WatchMemo.rate else { return nil }
    let input = try FileHandle(forReadingFrom: file)
    defer { try? input.close() }
    if offset == nil { offset = try WatchMemo.layout(input).offset }
    guard let offset else { return nil }
    let end = min(recorded, (Int(try input.seekToEnd()) - offset) / 2)
    let first = max(next, end - WatchMemo.rate * 2)
    guard end > first else { return nil }
    try input.seek(toOffset: UInt64(offset + first * 2))
    let bytes = min(end - first, WatchMemo.rate) * 2
    guard let pcm = try input.read(upToCount: bytes), pcm.count == bytes else { return nil }
    next = first + bytes / 2
    return (first, pcm)
  }
}

struct WatchLibrary {
  enum Request { case send, retry, status }

  struct Draft: Codable {
    let id: UUID
    let startedMS: Int64
    let autoSend: Bool
  }

  struct Entry: Codable, Identifiable, Equatable {
    let memo: WatchMemo
    var requested: Bool
    var receipt: MemoReceipt?
    var retryID: UUID?
    var stats: WatchSessionStats?
    var id: UUID { memo.id }
    var pending: Bool { requested && receipt == nil }
    var primaryRequest: Request {
      if receipt != nil { return .status }
      return pending ? .retry : .send
    }

    var statusRequest: [String: String] {
      var request = ["request": memo.key, "sha256": memo.sha256]
      request["retry"] = retryID?.uuidString
      return request
    }

    func transferMetadata() throws -> [String: Any] {
      var metadata: [String: Any] = ["memo": try JSONEncoder().encode(memo)]
      metadata["retry"] = retryID?.uuidString
      return metadata
    }
  }

  let root: URL

  private func folder(_ id: UUID) -> URL {
    root.appendingPathComponent(id.uuidString.lowercased(), isDirectory: true)
  }
  private func manifest(_ id: UUID) -> URL { folder(id).appendingPathComponent("recording.json") }
  private func draftPath(_ id: UUID) -> URL { folder(id).appendingPathComponent("draft.json") }
  func audio(_ id: UUID) -> URL { MemoFiles.audio(folder(id)) }

  func begin(autoSend: Bool, now: Date = Date()) throws -> Draft {
    let draft = Draft(id: UUID(), startedMS: Int64(now.timeIntervalSince1970 * 1000), autoSend: autoSend)
    try MemoFiles.makeFolder(folder(draft.id))
    try MemoFiles.write(draft, to: draftPath(draft.id))
    return draft
  }

  func entry(_ id: UUID) throws -> Entry {
    let current = try MemoFiles.read(Entry.self, manifest(id))
    try current.memo.validate()
    guard current.id == id, current.receipt?.matches(current.memo) != false else { throw MemoError.invalid }
    return current
  }

  func seal(_ draft: Draft, interrupted: Bool, stats: WatchSessionStats? = nil) throws -> Entry {
    let file = audio(draft.id)
    try MemoFiles.sync(file)
    let memo = try WatchMemo.inspect(file, id: draft.id, startedMS: draft.startedMS,
                                     interrupted: interrupted, recover: interrupted)
    let value = Entry(memo: memo, requested: draft.autoSend, stats: stats)
    try MemoFiles.write(value, to: manifest(draft.id))
    try? MemoFiles.files.removeItem(at: draftPath(draft.id))
    return value
  }

  // A killed process leaves a draft and a WAV prefix. Retain malformed files
  // for recovery, and let every other recording continue to sync.
  func load(skipping active: UUID? = nil) throws -> (entries: [Entry], damaged: Int) {
    var entries = [Entry](), damaged = 0
    for path in try MemoFiles.folders(in: root) {
      guard let id = UUID(uuidString: path.lastPathComponent), id != active else { continue }
      do {
        if MemoFiles.files.fileExists(atPath: manifest(id).path) {
          entries.append(try entry(id))
        } else {
          let draft = try MemoFiles.read(Draft.self, draftPath(id))
          guard draft.id == id else { throw MemoError.conflict }
          entries.append(try seal(draft, interrupted: true))
        }
      } catch { damaged += 1 }
    }
    return (entries.sorted { $0.memo.startedMS > $1.memo.startedMS }, damaged)
  }

  func request(_ id: UUID, action: Request) throws -> Entry {
    var current = try entry(id)
    if action == .status || current.receipt?.stored == true { return current }
    // A phone receipt can be saved between rendering the button and handling
    // the tap. Persist a fresh challenge for the retry the user chose.
    if action == .retry {
      current.receipt = nil
      current.retryID = UUID()
    }
    current.requested = true
    try MemoFiles.write(current, to: manifest(id))
    return current
  }

  func apply(_ receipt: MemoReceipt) throws -> Entry {
    var current = try entry(receipt.id)
    guard receipt.matches(current.memo), current.requested else { throw MemoError.conflict }
    if let text = receipt.text {
      guard receipt.stored, !text.isEmpty, text.utf8.count <= MemoReceipt.maxBytes,
            text.count <= MemoReceipt.maxCharacters else { throw MemoError.conflict }
    }
    if let previous = current.receipt {
      if previous.stored && !receipt.stored { return current }
      if previous.text != nil && receipt.text == nil { return current }
    }
    guard receipt.stored || current.retryID == receipt.retryID else { throw MemoError.conflict }
    if receipt.stored { current.retryID = nil }
    current.receipt = receipt
    try MemoFiles.write(current, to: manifest(current.id))
    return current
  }

  func removeLocalCopy(_ id: UUID) throws {
    let current = try entry(id)
    guard current.receipt?.matches(current.memo) == true else { throw MemoError.notSaved }
    try MemoFiles.files.removeItem(at: folder(id))
  }
}
