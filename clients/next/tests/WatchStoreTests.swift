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
    precondition(WatchPairing(supported: true, paired: nil, installed: nil) == .checking)
    precondition(WatchPairing(supported: false, paired: nil, installed: nil) == .unsupported)
    precondition(WatchPairing(supported: true, paired: false, installed: false) == .unpaired)
    precondition(WatchPairing(supported: true, paired: true, installed: false) == .unconfirmed)
    precondition(WatchPairing(supported: true, paired: true, installed: true) == .installed)
    try MemoFiles.makeFolder(phone.root)
    let peer = UUID()
    let a = String(repeating: "a", count: 64)
    let b = String(repeating: "b", count: 64)
    let pcm = Data(repeating: 7, count: WatchMemo.partSamples * 2 + 2)
    let draft = try watch.begin(autoSend: false)
    let shared = WatchLibrary.Draft(id: draft.id, startedMS: draft.startedMS, autoSend: true)
    let key = draft.id.uuidString.lowercased(), token = UUID().uuidString
    let live = ["op": "live", "id": key, "token": token]
    precondition(WatchCommand(live, draft: draft) == nil && WatchCommand(live, draft: shared) == .live(token))
    precondition(WatchCommand(["op": "live", "id": key], draft: shared) == nil)
    precondition(WatchCommand(["op": "stop", "id": key], draft: draft) == .stop)
    precondition(WatchCommand(["op": "stop", "id": UUID().uuidString.lowercased()], draft: shared) == nil)
    precondition(WatchCommand(["op": "requestStart"], draft: nil) == .requestStart)
    precondition(WatchCommand(["op": "start"], draft: nil) == nil)
    try (wav(pcm, interrupted: true) + Data([99])).write(to: watch.audio(draft.id))
    var display = WatchDisplayTime()
    display.update(visible: false, at: 2.5)
    display.update(visible: false, at: 5)
    display.update(visible: true, at: 10)
    display.update(visible: false, at: 14)
    precondition(display.seconds(at: 15) == 8)
    // Live reads skip audio from before the user opened Live. Chunk padding,
    // stale RIFF sizes and an odd trailing byte must never be transmitted.
    let draftURL = watch.audio(draft.id)
    let original = try Data(contentsOf: draftURL)
    var reader = WatchPreviewReader(startingAt: 1000)
    let first = try reader.read(draftURL, recorded: 16500)
    precondition(first?.first == 1000 && first?.pcm == pcm.subdata(in: 2000..<33000))
    let unchanged = try reader.read(draftURL, recorded: 16500)
    precondition(unchanged == nil)
    let tail = try reader.read(draftURL, recorded: WatchMemo.partSamples + 10)
    precondition(tail?.first == pcm.count / 2 - 32000 && tail?.pcm.count == 32000)
    _ = try reader.read(draftURL, recorded: WatchMemo.partSamples + 10)
    let unmodified = try Data(contentsOf: draftURL)
    precondition(reader.next == pcm.count / 2 && unmodified == original)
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
    precondition(entry.primaryRequest == .send)
    let firstRequest = try watch.request(memo.id, action: entry.primaryRequest)
    let originalMetadata = try firstRequest.transferMetadata()
    precondition(firstRequest.statusRequest["retry"] == nil && originalMetadata["retry"] == nil)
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
    // The pending button is still on screen when a receipt reaches disk.
    let displayed = firstRequest.primaryRequest
    precondition(displayed == .retry)
    let acknowledged = try watch.apply(ack)
    precondition(acknowledged.primaryRequest == .status)
    let retried = try watch.request(memo.id, action: displayed)
    precondition(retried.pending && retried.retryID != nil)
    expectFailure { try watch.apply(ack) }
    expectFailure { try watch.removeLocalCopy(memo.id) }
    let fresh = try phone.receipt(item, peer: peer, retryID: retried.retryID)
    _ = try watch.apply(fresh)
    let checked = try watch.request(memo.id, action: acknowledged.primaryRequest)
    precondition(checked.receipt == fresh && !checked.pending)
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
    var delayed = fresh
    // A status request can arrive long after the initial WCSession transfer.
    // A matching manifest alone must never authorize deleting the original.
    for missing in [false, true] {
      let url = restart.audio(progress)
      if missing { try files.removeItem(at: url) } else { try bad.write(to: url) }
      expectFailure { try restart.receipt(restart.item(memo.id), peer: peer) }
      let retry = try watch.request(memo.id, action: .retry)
      precondition(retry.pending)
      let reopened = WatchLibrary(root: watch.root)
      let waiting = try reopened.entry(memo.id)
      let metadata = try waiting.transferMetadata()
      let challenge = waiting.statusRequest["retry"].flatMap(UUID.init(uuidString:))
      precondition(challenge != nil && challenge == retry.retryID && challenge != delayed.retryID)
      precondition(metadata["retry"] as? String == challenge?.uuidString)
      expectFailure { try reopened.apply(delayed) }
      expectFailure { try watch.removeLocalCopy(memo.id) }
      try bad.write(to: file)
      expectFailure { try restart.receive(file, memo: memo, peer: peer) }
      expectFailure { try reopened.apply(ack) }
      expectFailure { try reopened.removeLocalCopy(memo.id) }
      expectFailure { try restart.receipt(restart.item(memo.id), peer: peer) }
      try repaired.write(to: file)
      expectFailure { try restart.receive(file, memo: memo, peer: UUID()) }
      _ = try restart.receive(file, memo: memo, peer: peer)
      let restored = try restart.item(memo.id)
      let response = try restart.receipt(restored, peer: peer, retryID: challenge)
      let custody = try JSONDecoder().decode(MemoReceipt.self, from: JSONEncoder().encode(response))
      precondition(restored.nextPart == 1 && restored.owner == a && custody.matches(memo) && !custody.stored)
      try memo.verify(url)
      let accepted = try reopened.apply(custody)
      precondition(!accepted.pending && accepted.receipt == custody)
      delayed = custody
    }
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
    let awaitingRepair = try watch.request(memo.id, action: .retry)
    precondition(awaitingRepair.pending)
    let anotherRetry = try watch.request(memo.id, action: awaitingRepair.primaryRequest)
    precondition(anotherRetry.pending && anotherRetry.retryID != awaitingRepair.retryID)
    expectFailure { try watch.apply(MemoReceipt(memo, stored: false, retryID: awaitingRepair.retryID)) }
    _ = try watch.apply(receipt)
    let savedRetry = try watch.request(memo.id, action: anotherRetry.primaryRequest)
    precondition(savedRetry.receipt == receipt && !savedRetry.pending)
    let after = try watch.apply(ack)
    precondition(after.receipt == receipt)
    try restart.configure(autoOwner: b, sendText: false)
    let hidden = try restart.receipt(final, peer: peer)
    precondition(hidden.text == nil)
    try restart.removeLocalCopy(memo.id)
    let tombstone = try restart.receive(file, memo: memo, peer: peer)
    precondition(tombstone.removed && tombstone.stored && tombstone.owner == a)
    let saved = try restart.receipt(tombstone, peer: peer)
    precondition(saved.stored && saved.matches(memo))
    // Simulate an interruption between the tombstone and unlink.
    try repaired.write(to: restart.audio(tombstone))
    let deleted = try restart.inventory()
    precondition(deleted.items.isEmpty && !deleted.damaged && !files.fileExists(atPath: restart.audio(tombstone).path))
    try watch.removeLocalCopy(memo.id)
    let second = try watch.begin(autoSend: true)
    try repaired.write(to: watch.audio(second.id))
    let stats = WatchSessionStats(startCharge: 80, endCharge: 78, dimmedSeconds: 41)
    let normal = try watch.seal(second, interrupted: false, stats: stats)
    let reRead = try watch.entry(second.id)
    precondition(reRead.stats == stats && entry.stats == nil)
    let wire = try JSONSerialization.jsonObject(with: JSONEncoder().encode(normal.memo)) as! [String: Any]
    precondition(wire["stats"] == nil && wire["startCharge"] == nil)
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
      buffer.int16ChannelData![0].update(repeating: 0x0707, count: Int(buffer.frameLength))
      for _ in 0..<3 { try output.write(from: buffer) }
      var live = WatchPreviewReader(startingAt: 16000)
      let audio = try live.read(watch.audio(native.id), recorded: Int(output.length))
      precondition(audio?.first == 16000 && audio?.pcm == Data(repeating: 7, count: 32000))
    }
    let sealed = try watch.seal(native, interrupted: false)
    precondition(sealed.memo.samples == 48000)
    try sealed.memo.verify(watch.audio(native.id))
  }
}
