import Foundation

struct WatchLibrary {
  struct Draft: Codable {
    let id: UUID
    let startedMS: Int64
    let autoSend: Bool
  }

  struct Entry: Codable, Identifiable, Equatable {
    let memo: WatchMemo
    var requested: Bool
    var receipt: MemoReceipt?
    var id: UUID { memo.id }
    var pending: Bool { requested && receipt == nil }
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

  func seal(_ draft: Draft, interrupted: Bool) throws -> Entry {
    let file = audio(draft.id)
    try MemoFiles.sync(file)
    let memo = try WatchMemo.inspect(file, id: draft.id, startedMS: draft.startedMS,
                                     interrupted: interrupted, recover: interrupted)
    let value = Entry(memo: memo, requested: draft.autoSend)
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

  func request(_ id: UUID) throws -> Entry {
    var current = try entry(id)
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
