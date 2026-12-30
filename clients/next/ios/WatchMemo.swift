import CryptoKit
import Foundation

// Shared by the watch and its iPhone companion. A file transfer is not a receipt.
enum MemoError: Error { case invalid, conflict, notSaved, noSpace }

struct WatchMemo: Codable, Equatable {
  let id: UUID
  let startedMS: Int64
  let sha256: String
  let bytes: Int
  let offset: Int
  let samples: Int
  let interrupted: Bool

  var key: String { id.uuidString.lowercased() }
  static let rate = 16_000
  static let maxSeconds = 12 * 3600
  static let partSamples = rate * 60
  var partCount: Int { (samples + Self.partSamples - 1) / Self.partSamples }

  func validate() throws {
    guard startedMS > 0, startedMS < 4_102_444_800_000,
          (44...65536).contains(offset), (1...(Self.rate * (Self.maxSeconds + 1))).contains(samples),
          bytes >= offset + samples * 2, bytes <= Self.rate * 2 * (Self.maxSeconds + 1) + 65536,
          sha256.utf8.count == 64, sha256.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) })
    else { throw MemoError.invalid }
  }

  // AVAudioRecorder can insert JUNK, FLLR and other chunks before the samples.
  // Lengths are provisional until Stop. Live reads never repair the file.
  static func layout(_ input: FileHandle) throws -> (offset: Int, length: Int, riffSize: Int) {
    try input.seek(toOffset: 0)
    let header = try input.read(upToCount: 65536) ?? Data()
    func word(_ pos: Int, _ length: Int = 4) -> Int {
      Int(clamping: header[pos..<(pos + length)].reversed().reduce(UInt32(0)) { ($0 << 8) | UInt32($1) })
    }
    guard header.count >= 44, header.starts(with: "RIFF".utf8),
          header[8..<12].elementsEqual("WAVE".utf8) else { throw MemoError.invalid }
    var pos = 12, offset = 0, length = 0, formatOK = false
    while pos + 8 <= header.count {
      let tag = header[pos..<(pos + 4)]
      let count = word(pos + 4)
      pos += 8
      if tag.elementsEqual("fmt ".utf8) {
        guard count >= 16, count <= header.count - pos, word(pos, 2) == 1,
              word(pos + 2, 2) == 1, word(pos + 4) == rate, word(pos + 8) == rate * 2,
              word(pos + 12, 2) == 2, word(pos + 14, 2) == 16 else { throw MemoError.invalid }
        formatOK = true
      } else if tag.elementsEqual("data".utf8) {
        offset = pos
        length = count
        break
      }
      guard count <= header.count - pos else { throw MemoError.invalid }
      pos += count + count % 2
    }
    guard formatOK, offset > 0 else { throw MemoError.invalid }
    return (offset, length, word(4))
  }

  static func inspect(_ file: URL, id: UUID, startedMS: Int64,
                      interrupted: Bool, recover: Bool = false) throws -> WatchMemo {
    let input = try recover ? FileHandle(forUpdating: file) : FileHandle(forReadingFrom: file)
    defer { try? input.close() }
    let size = try input.seekToEnd()
    guard startedMS > 0, startedMS < 4_102_444_800_000, size > 44,
          size <= UInt64(rate * 2 * (maxSeconds + 1) + 65536) else { throw MemoError.invalid }
    let (offset, declaredLength, riffSize) = try layout(input)
    var length = declaredLength
    var bytes = Int(size)
    // Only a local interrupted draft may have stale RIFF lengths. A received
    // file must match the watch's immutable layout and checksum exactly.
    if recover && (length == 0 || riffSize != bytes - 8 || length > bytes - offset) {
      length = (bytes - offset) & ~1
      guard length > 0 else { throw MemoError.invalid }
      bytes = offset + length
      try input.truncate(atOffset: UInt64(bytes))
      for (position, value) in [(4, bytes - 8), (offset - 4, length)] {
        try input.seek(toOffset: UInt64(position))
        try input.write(contentsOf: withUnsafeBytes(of: UInt32(value).littleEndian) { Data($0) })
      }
      try input.synchronize()
    } else if riffSize != bytes - 8 {
      throw MemoError.invalid
    }
    guard length > 0, length % 2 == 0, length <= bytes - offset else { throw MemoError.invalid }
    try input.seek(toOffset: 0)
    var hash = SHA256()
    var total = 0
    while let chunk = try input.read(upToCount: 128 * 1024), !chunk.isEmpty {
      hash.update(data: chunk)
      total += chunk.count
    }
    guard total == bytes else { throw MemoError.invalid }
    let hex = hash.finalize().map { String(format: "%02x", $0) }.joined()
    return WatchMemo(id: id, startedMS: startedMS, sha256: hex, bytes: bytes, offset: offset,
                     samples: length / 2, interrupted: interrupted)
  }

  func verify(_ file: URL) throws {
    guard try Self.inspect(file, id: id, startedMS: startedMS, interrupted: interrupted) == self else {
      throw MemoError.conflict
    }
  }
}

struct MemoReceipt: Codable, Equatable {
  static let maxCharacters = 4000
  static let maxBytes = 16000
  let id: UUID
  let sha256: String
  let stored: Bool
  let retryID: UUID?
  var text: String?
  var shortened = false

  init(_ memo: WatchMemo, stored: Bool, transcript: String? = nil, retryID: UUID? = nil) {
    id = memo.id
    sha256 = memo.sha256
    self.stored = stored
    self.retryID = stored ? nil : retryID
    if stored, let transcript, !transcript.isEmpty {
      // Stop at a grapheme boundary even for joined emoji or combining marks.
      var end = transcript.startIndex
      var bytes = 0
      for _ in 0..<Self.maxCharacters {
        guard end < transcript.endIndex else { break }
        let next = transcript.index(after: end)
        bytes += transcript[end..<next].utf8.count
        guard bytes <= Self.maxBytes else { break }
        end = next
      }
      if end != transcript.startIndex { text = String(transcript[..<end]) }
      shortened = end != transcript.endIndex
    }
  }

  func matches(_ memo: WatchMemo) -> Bool { id == memo.id && sha256 == memo.sha256 }
}

enum MemoFiles {
  static let files = FileManager.default

  static func root() throws -> URL {
    let support = try files.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                appropriateFor: nil, create: true)
    var root = support.appendingPathComponent("WatchRecordings", isDirectory: true)
    try makeFolder(root)
    var values = URLResourceValues()
    values.isExcludedFromBackup = true
    try root.setResourceValues(values)
    return root
  }

  static func makeFolder(_ url: URL) throws {
    try files.createDirectory(at: url, withIntermediateDirectories: true, attributes: [
      .protectionKey: FileProtectionType.completeUntilFirstUserAuthentication
    ])
  }

  static func write<T: Encodable>(_ value: T, to url: URL) throws {
    try writeData(JSONEncoder().encode(value), to: url)
  }

  static func writeData(_ data: Data, to url: URL) throws {
    try data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    try sync(url)
  }

  static func sync(_ url: URL) throws {
    let handle = try FileHandle(forWritingTo: url)
    defer { try? handle.close() }
    try handle.synchronize()
  }

  static func read<T: Decodable>(_ type: T.Type, _ url: URL) throws -> T {
    try JSONDecoder().decode(type, from: Data(contentsOf: url))
  }

  static func folders(in root: URL) throws -> [URL] {
    try files.contentsOfDirectory(at: root, includingPropertiesForKeys: nil).filter {
      UUID(uuidString: $0.lastPathComponent) != nil
    }
  }

  static func audio(_ folder: URL) -> URL { folder.appendingPathComponent("audio.wav") }
}
