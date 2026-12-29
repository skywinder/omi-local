import AVFoundation
import Foundation

@main
enum WatchStoreTests {
  static func expectFailure<T>(_ operation: () throws -> T) {
    do {
      _ = try operation()
      fatalError("Unexpected success")
    } catch {}
  }

  static func wav(_ pcm: Data, interrupted: Bool) -> Data {
    func word(_ n: Int) -> Data { withUnsafeBytes(of: UInt32(n).littleEndian) { Data($0) } }
    var result = Data("RIFF".utf8)
    result += word(interrupted ? 0 : 48 + pcm.count)
    result += Data("WAVEfmt ".utf8) + word(16) + Data([1, 0, 1, 0]) + word(16000)
    result += word(32000) + Data([2, 0, 16, 0])
    result += Data("JUNK".utf8) + word(3) + Data([1, 2, 3, 0])
    result += Data("data".utf8) + word(interrupted ? 0 : pcm.count) + pcm
    return result
  }

  static func main() throws {
    let files = FileManager.default
    let root = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? files.removeItem(at: root) }
    let watch = WatchLibrary(root: root.appendingPathComponent("watch"))
    let phone = WatchInbox(root: root.appendingPathComponent("phone"))
    try MemoFiles.makeFolder(phone.root)
    let peer = UUID()
    let a = String(repeating: "a", count: 64)
    let b = String(repeating: "b", count: 64)
    let pcm = Data(repeating: 7, count: WatchMemo.partSamples * 2 + 2)
    let draft = try watch.begin(autoSend: false)
    try (wav(pcm, interrupted: true) + Data([99])).write(to: watch.audio(draft.id))
    let beforeSeal = try watch.load(skipping: draft.id)
    precondition(beforeSeal.entries.isEmpty)
    let recovered = try watch.load()
    precondition(recovered.damaged == 0 && recovered.entries.count == 1)
    let entry = recovered.entries[0]
    let memo = entry.memo
    precondition(memo.interrupted && memo.offset == 56 && !entry.requested && memo.partCount == 2)
    let repaired = try Data(contentsOf: watch.audio(draft.id))
    precondition(repaired == wav(pcm, interrupted: false))
    expectFailure { try watch.removeLocalCopy(memo.id) }
    expectFailure { try watch.apply(MemoReceipt(memo, stored: true)) }
    _ = try watch.request(memo.id)
    let file = root.appendingPathComponent("file")
    var bad = repaired
    bad[60] ^= 1
    try bad.write(to: file)
    expectFailure { try phone.receive(file, memo: memo, peer: peer) }
    let empty = try phone.inventory().items
    precondition(empty.isEmpty)
    try repaired.write(to: file)
    let item = try phone.receive(file, memo: memo, peer: peer)
    precondition(item.owner == nil)
    precondition(phone.audio(item).deletingPathExtension() == phone.text(item).deletingPathExtension())
    precondition(phone.audio(item).lastPathComponent.hasPrefix("Watch-") &&
                 phone.audio(item).lastPathComponent.hasSuffix("Z.wav"))
    let ack = try phone.receipt(item, peer: peer)
    precondition(!ack.stored && ack.matches(memo))
    _ = try watch.apply(ack)
    expectFailure { try phone.removeLocalCopy(memo.id) }
    expectFailure { try phone.receipt(item, peer: UUID()) }
    try phone.configure(autoOwner: b, sendText: true)
    let replay = try phone.receive(file, memo: memo, peer: peer)
    precondition(replay.owner == nil)
    _ = try phone.bind(memo.id, owner: a)
    expectFailure { try phone.bind(memo.id, owner: b) }
    expectFailure { try phone.acknowledge(memo.id, owner: b, index: 0) }
    expectFailure { try phone.acknowledge(memo.id, owner: a, index: 1) }
    _ = try phone.acknowledge(memo.id, owner: a, index: 0)
    let restart = WatchInbox(root: phone.root)
    let pending = try restart.retains(a)
    let progress = try restart.item(memo.id)
    precondition(pending && progress.nextPart == 1)
    let last = try restart.acknowledge(memo.id, owner: a, index: 1)
    precondition(!last.stored)
    expectFailure { try restart.removeLocalCopy(memo.id) }
    let stored = try restart.acknowledge(memo.id, owner: a, index: 2)
    let held = try restart.retains(a)
    precondition(stored.stored && !held)
    let text = String(repeating: "Пример текста. ", count: 1000)
    let final = try restart.finishText(memo.id, owner: a, result: UUID().uuidString.lowercased(), text: text)
    let receipt = try restart.receipt(final, peer: peer)
    let full = try String(contentsOf: restart.text(final), encoding: .utf8)
    precondition(full == text && receipt.shortened && receipt.text == String(text.prefix(4000)))
    let joined = String(repeating: "👩🏽‍💻", count: 2000)
    var preview = MemoReceipt(memo, stored: true, transcript: joined)
    let visible = preview.text!
    precondition(preview.shortened && visible.utf8.count <= 16000 && joined.hasPrefix(visible))
    precondition(visible.count == 16000 / "👩🏽‍💻".utf8.count)
    preview.text = String(repeating: "a", count: 4001)
    expectFailure { try watch.apply(preview) }
    _ = try watch.apply(receipt)
    let after = try watch.apply(ack)
    precondition(after.receipt == receipt)
    try restart.configure(autoOwner: b, sendText: false)
    let hidden = try restart.receipt(final, peer: peer)
    precondition(hidden.text == nil)
    try restart.removeLocalCopy(memo.id)
    let tombstone = try restart.receive(file, memo: memo, peer: peer)
    precondition(tombstone.removed && tombstone.stored && tombstone.owner == a)
    // Simulate an interruption between the tombstone and unlink.
    try repaired.write(to: restart.audio(tombstone))
    let deleted = try restart.inventory()
    precondition(deleted.items.isEmpty && !deleted.damaged && !files.fileExists(atPath: restart.audio(tombstone).path))
    try watch.removeLocalCopy(memo.id)
    let second = try watch.begin(autoSend: true)
    try repaired.write(to: watch.audio(second.id))
    let normal = try watch.seal(second, interrupted: false)
    precondition(normal.pending)
    expectFailure { try watch.apply(ack) }
    try repaired.write(to: file)
    let automatic = try phone.receive(file, memo: normal.memo, peer: peer)
    precondition(automatic.owner == b)
    try phone.configure(autoOwner: nil, sendText: true)
    let retained = try phone.retains(b)
    precondition(retained)
    let broken = try watch.begin(autoSend: true)
    try Data([1, 2, 3]).write(to: watch.audio(broken.id))
    let reloaded = try watch.load()
    precondition(reloaded.damaged == 1 && reloaded.entries == [normal])
    let corrupt = phone.root.appendingPathComponent(UUID().uuidString.lowercased())
    try MemoFiles.makeFolder(corrupt)
    let scan = try phone.inventory()
    let heldUntilRepair = try phone.retains(a)
    precondition(scan.damaged && scan.items.count == 1 && scan.items.first?.memo == normal.memo && heldUntilRepair)

    // Exercise the Apple WAV writer's chunk layout as well as the torn fixture.
    let native = try watch.begin(autoSend: false)
    let format = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16000, channels: 1, interleaved: true)!
    do {
      let output = try AVAudioFile(forWriting: watch.audio(native.id), settings: format.settings,
                                   commonFormat: .pcmFormatInt16, interleaved: true)
      let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 16000)!
      buffer.frameLength = buffer.frameCapacity
      buffer.int16ChannelData![0].update(repeating: 0, count: Int(buffer.frameLength))
      try output.write(from: buffer)
    }
    let sealed = try watch.seal(native, interrupted: false)
    precondition(sealed.memo.samples == 16000)
    try sealed.memo.verify(watch.audio(native.id))
  }
}
