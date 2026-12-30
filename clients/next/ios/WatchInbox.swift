import Foundation

// A missing active session says nothing about the user's pairing. In particular,
// do not read isPaired or isWatchAppInstalled while the system is activating.
enum WatchPairing: String {
  case checking, unsupported, unpaired, unconfirmed, installed

  init(supported: Bool, paired: Bool?, installed: Bool?) {
    guard supported else { self = .unsupported; return }
    guard let paired else { self = .checking; return }
    guard paired else { self = .unpaired; return }
    self = installed == true ? .installed : .unconfirmed
  }
}

// All access goes through NextWatch's serial queue, including delivery when the
// Flutter engine has not started yet. Never bind old files to a newly selected key.
struct WatchInbox {
  struct Settings: Codable {
    var autoOwner: String?
    var sendText = true
  }

  struct Item: Codable {
    let memo: WatchMemo
    let peer: UUID
    var owner: String?
    var nextPart = 0
    var resultID: String?
    var removed = false
    var stored: Bool { nextPart == memo.partCount + 1 }
  }

  let root: URL
  private var settingsURL: URL { root.appendingPathComponent("settings.json") }
  private func folder(_ id: UUID) -> URL { root.appendingPathComponent(id.uuidString.lowercased(), isDirectory: true) }
  private func manifest(_ url: URL) -> URL { url.appendingPathComponent("item.json") }
  // iOS shares the actual files. UTC keeps the paths stable through travel,
  // and matching basenames keep WAV and TXT together in Files or AirDrop.
  private static let timestamp = ISO8601DateFormatter()
  private func filename(_ memo: WatchMemo, _ ext: String) -> String {
    let date = Date(timeIntervalSince1970: Double(memo.startedMS) / 1000)
    let stamp = Self.timestamp.string(from: date).replacingOccurrences(of: ":", with: "-")
    return "Watch-" + stamp + "." + ext
  }
  func audio(_ item: Item) -> URL { folder(item.memo.id).appendingPathComponent(filename(item.memo, "wav")) }
  func text(_ item: Item) -> URL { folder(item.memo.id).appendingPathComponent(filename(item.memo, "txt")) }

  func settings() throws -> Settings {
    if !MemoFiles.files.fileExists(atPath: settingsURL.path) { return Settings() }
    let value = try MemoFiles.read(Settings.self, settingsURL)
    if let owner = value.autoOwner { try validateOwner(owner) }
    return value
  }

  func configure(autoOwner: String?, sendText: Bool) throws {
    if let autoOwner { try validateOwner(autoOwner) }
    try MemoFiles.write(Settings(autoOwner: autoOwner, sendText: sendText), to: settingsURL)
  }

  func item(_ id: UUID) throws -> Item {
    let value = try MemoFiles.read(Item.self, manifest(folder(id)))
    try value.memo.validate()
    guard value.memo.id == id, (0...value.memo.partCount + 1).contains(value.nextPart),
          value.resultID == nil || (value.stored && value.resultID.flatMap(UUID.init(uuidString:)) != nil),
          !value.removed || value.stored, value.owner != nil || value.nextPart == 0 else { throw MemoError.invalid }
    if let owner = value.owner { try validateOwner(owner) }
    return value
  }

  // A damaged manifest must not hide unrelated recordings. An owner change
  // still needs a complete scan because the damaged item might belong to it.
  func inventory() throws -> (items: [Item], damaged: Bool) {
    var rows = [Item](), damaged = false
    for path in try MemoFiles.folders(in: root) {
      guard let id = UUID(uuidString: path.lastPathComponent) else { continue }
      do {
        let value = try item(id)
        if value.removed { try discardFiles(value) }
        else { rows.append(value) }
      } catch { damaged = true }
    }
    return (rows.sorted { $0.memo.startedMS > $1.memo.startedMS }, damaged)
  }

  func retains(_ owner: String) throws -> Bool {
    if try settings().autoOwner == owner { return true }
    let scan = try inventory()
    return scan.damaged || scan.items.contains { $0.owner == owner && !$0.stored }
  }

  // WCSession removes its temporary URL on return. Move into a private staging
  // directory, validate the actual bytes and publish both files before replying.
  func receive(_ incoming: URL, memo: WatchMemo, peer: UUID) throws -> Item {
    try memo.validate()
    let destination = folder(memo.id)
    var repair: Item?
    if MemoFiles.files.fileExists(atPath: destination.path) {
      let old = try item(memo.id)
      guard old.memo == memo, old.peer == peer else { throw MemoError.conflict }
      if old.stored { return old }
      do {
        try memo.verify(audio(old))
        return old
      } catch {
        repair = old
      }
    }
    let staging = root.appendingPathComponent(".incoming-" + memo.key, isDirectory: true)
    if MemoFiles.files.fileExists(atPath: staging.path) { try MemoFiles.files.removeItem(at: staging) }
    try MemoFiles.makeFolder(staging)
    defer { try? MemoFiles.files.removeItem(at: staging) }
    let file = staging.appendingPathComponent(filename(memo, "wav"))
    try MemoFiles.files.moveItem(at: incoming, to: file)
    try MemoFiles.files.setAttributes([.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
                                      ofItemAtPath: file.path)
    try memo.verify(file)
    try MemoFiles.sync(file)
    if let repair {
      // Replace only the WAV atomically. The original pairing and upload
      // cursor stay in the manifest even if the app exits during repair.
      guard rename(file.path, audio(repair).path) == 0 else { throw MemoError.notSaved }
      return repair
    }
    let value = Item(memo: memo, peer: peer, owner: try settings().autoOwner)
    try MemoFiles.write(value, to: manifest(staging))
    try MemoFiles.files.moveItem(at: staging, to: destination)
    return value
  }

  private func validateOwner(_ owner: String) throws {
    guard owner.utf8.count == 64, owner.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) })
    else { throw MemoError.invalid }
  }

  private func save(_ item: Item) throws -> Item {
    try MemoFiles.write(item, to: manifest(folder(item.memo.id)))
    return item
  }

  func bind(_ id: UUID, owner: String) throws -> Item {
    try validateOwner(owner)
    var value = try item(id)
    guard !value.removed, value.owner == nil || value.owner == owner else { throw MemoError.conflict }
    value.owner = owner
    return try save(value)
  }

  // Advance one immutable part at a time. Flutter checks the exact server
  // receipt (including finish) before calling this method.
  func acknowledge(_ id: UUID, owner: String, index: Int) throws -> Item {
    var value = try item(id)
    guard value.owner == owner, !value.removed, !value.stored, index == value.nextPart else {
      throw MemoError.conflict
    }
    value.nextPart += 1
    return try save(value)
  }

  func finishText(_ id: UUID, owner: String, result: String, text: String) throws -> Item {
    var value = try item(id)
    guard value.owner == owner, !value.removed, value.stored, UUID(uuidString: result) != nil, !text.isEmpty,
          text.utf8.count <= 24 * 1024 * 1024 else { throw MemoError.invalid }
    try MemoFiles.writeData(Data(text.utf8), to: self.text(value))
    value.resultID = result
    return try save(value)
  }

  func receipt(_ item: Item, peer: UUID, retryID: UUID? = nil) throws -> MemoReceipt {
    guard item.peer == peer else { throw MemoError.conflict }
    if !item.stored { try item.memo.verify(audio(item)) }
    var transcript: String?
    if !item.removed, item.resultID != nil, try settings().sendText {
      transcript = try String(contentsOf: text(item), encoding: .utf8)
    }
    return MemoReceipt(item.memo, stored: item.stored, transcript: transcript, retryID: retryID)
  }

  // Keep a compact tombstone. A delayed WatchConnectivity retry cannot
  // resurrect a removed copy or bind it to a different server.
  func removeLocalCopy(_ id: UUID) throws {
    var value = try item(id)
    guard value.stored else { throw MemoError.notSaved }
    value.removed = true
    _ = try save(value)
    try discardFiles(value)
  }

  private func discardFiles(_ value: Item) throws {
    for path in [audio(value), text(value)] where MemoFiles.files.fileExists(atPath: path.path) {
      try MemoFiles.files.removeItem(at: path)
    }
  }
}
