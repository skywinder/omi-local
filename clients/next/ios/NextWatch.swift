import Flutter
import Foundation
import UIKit
import WatchConnectivity

final class NextWatch: NSObject, WCSessionDelegate {
  static let shared = NextWatch()
  private let queue = DispatchQueue(label: "org.omilocal.next.watch-inbox", qos: .utility)
  private var channel: FlutterMethodChannel?
  private var receiveIssue = false
  // Main queue only. Never persist the viewer token, PCM or an open control.
  private var viewer: (id: String, token: String)?

  func activate() {
    guard WCSession.isSupported() else { return }
    let session = WCSession.default
    session.delegate = self
    session.activate()
  }

  func attach(_ messenger: FlutterBinaryMessenger) {
    let channel = FlutterMethodChannel(name: "org.omilocal.next/watch", binaryMessenger: messenger)
    self.channel = channel
    channel.setMethodCallHandler { [weak self] call, reply in
      guard let self else { return reply(FlutterMethodNotImplemented) }
      if call.method == "reconnectWatch" {
        // Only an explicit refresh can retry an activation that never completed.
        if WCSession.isSupported(), WCSession.default.activationState == .notActivated {
          self.activate()
        }
        return reply(nil)
      }
      if call.method == "watchControl" {
        self.control(call.arguments as? [String: Any] ?? [:], reply: reply)
        return
      }
      self.queue.async {
        do {
          let result = try self.perform(call.method, call.arguments as? [String: Any] ?? [:])
          DispatchQueue.main.async { reply(result) }
        } catch {
          DispatchQueue.main.async { reply(FlutterError(code: "watch_storage", message: nil, details: nil)) }
        }
      }
    }
  }

  private func changed() {
    DispatchQueue.main.async { self.channel?.invokeMethod("changed", arguments: nil) }
  }

  private var active: WCSession? {
    guard WCSession.isSupported(), WCSession.default.activationState == .activated else { return nil }
    return WCSession.default
  }

  private func control(_ args: [String: Any], reply: @escaping FlutterResult) {
    let failure = FlutterError(code: "watch_link", message: nil, details: nil)
    guard let op = args["op"] as? String,
          ["status", "requestStart", "pause", "resume", "stop", "live", "leave"].contains(op)
    else { return reply(failure) }
    var request: [String: Any] = ["op": op]
    if op != "status" && op != "requestStart" {
      guard let id = args["id"] as? String, UUID(uuidString: id) != nil else { return reply(failure) }
      request["id"] = id
    }
    if op == "leave" {
      guard let token = args["token"] as? String, viewer?.token == token else { return reply(nil) }
      viewer = nil
      request["token"] = token
    }
    guard let session = active, session.isPaired, session.isWatchAppInstalled, session.isReachable,
          UIApplication.shared.applicationState == .active else { return reply(failure) }
    if op == "live" {
      guard let id = request["id"] as? String, let token = args["token"] as? String,
            UUID(uuidString: token) != nil else { return reply(failure) }
      request["token"] = token
      viewer = (id, token)
    }
    var pending = true
    func finish(_ result: [String: Any]?) {
      guard pending else { return }
      pending = false
      guard let result, session.activationState == .activated else {
        if op == "live", self.viewer?.token == request["token"] as? String { self.viewer = nil }
        reply(failure)
        return
      }
      reply(result)
    }
    session.sendMessage(request, replyHandler: { result in
      DispatchQueue.main.async { finish(result) }
    }, errorHandler: { _ in
      DispatchQueue.main.async { finish(nil) }
    })
    DispatchQueue.main.asyncAfter(deadline: .now() + 5) { finish(nil) }
  }

  func session(_ session: WCSession, didReceiveMessage message: [String: Any],
               replyHandler: @escaping ([String: Any]) -> Void) {
    DispatchQueue.main.async {
      guard let channel = self.channel, session.activationState == .activated, session.isPaired,
            session.isWatchAppInstalled, UIApplication.shared.applicationState == .active,
            let viewer = self.viewer, viewer.token == message["preview"] as? String,
            viewer.id == message["id"] as? String,
            let first = message["first"] as? Int, (0..<(WatchMemo.rate * WatchMemo.maxSeconds)).contains(first),
            let pcm = message["pcm"] as? Data, (2...32000).contains(pcm.count), pcm.count.isMultiple(of: 2)
      else { return replyHandler(["accepted": false]) }
      channel.invokeMethod("watchFrame", arguments: [
        "token": viewer.token, "id": viewer.id, "first": first, "pcm": FlutterStandardTypedData(bytes: pcm)
      ]) { result in
        replyHandler(["accepted": self.viewer?.token == viewer.token && result as? Bool == true])
      }
    }
  }

  func session(_ session: WCSession, didReceiveApplicationContext applicationContext: [String: Any]) {
    guard let state = applicationContext["watchState"] as? [String: Any] else { return }
    DispatchQueue.main.async {
      if session.activationState == .activated { self.channel?.invokeMethod("watchState", arguments: state) }
    }
  }

  func sessionReachabilityDidChange(_ session: WCSession) {
    DispatchQueue.main.async {
      self.channel?.invokeMethod("watchReachable", arguments: session.activationState == .activated && session.isReachable)
    }
  }

  // iOS provides a different directory for every paired watch. Keep this
  // random local token off the wire, so switching watches cannot leak text.
  private func peer(_ session: WCSession) throws -> UUID {
    guard session.activationState == .activated, session.isPaired, session.isWatchAppInstalled,
          let dir = session.watchDirectoryURL else { throw MemoError.invalid }
    let path = dir.appendingPathComponent("omi-peer.json")
    if MemoFiles.files.fileExists(atPath: path.path) { return try MemoFiles.read(UUID.self, path) }
    let id = UUID()
    try MemoFiles.write(id, to: path)
    return id
  }

  private func respond(_ item: WatchInbox.Item, inbox: WatchInbox, retry: String? = nil) {
    guard let session = active, let current = try? peer(session),
          let receipt = try? inbox.receipt(item, peer: current, retryID: retry.flatMap(UUID.init(uuidString:))),
          let data = try? JSONEncoder().encode(receipt),
          !session.outstandingUserInfoTransfers.contains(where: { ($0.userInfo["receipt"] as? Data) == data })
    else { return }
    session.transferUserInfo(["receipt": data])
  }

  private func perform(_ method: String, _ args: [String: Any]) throws -> Any? {
    let inbox = WatchInbox(root: try MemoFiles.root())
    let owner = args["owner"] as? String
    switch method {
    case "snapshot":
      let settings = try inbox.settings()
      let session = active
      let pairing = WatchPairing(supported: WCSession.isSupported(), paired: session?.isPaired,
                                 installed: session?.isWatchAppInstalled)
      let scan = try inbox.inventory()
      let rows = scan.items.map { item -> [String: Any] in
        let memo = item.memo
        var row: [String: Any] = [
          "id": memo.key, "startedMS": memo.startedMS, "samples": memo.samples, "bytes": memo.bytes,
          "offset": memo.offset, "interrupted": memo.interrupted, "nextPart": item.nextPart,
          "partSamples": WatchMemo.partSamples, "path": inbox.audio(item).path
        ]
        row["owner"] = item.owner
        row["result"] = item.resultID
        if item.resultID != nil { row["textPath"] = inbox.text(item).path }
        return row
      }
      var result: [String: Any] = [
        "pairing": pairing.rawValue,
        "reachable": session?.isReachable == true,
        "sendText": settings.sendText, "issue": receiveIssue, "damaged": scan.damaged, "items": rows
      ]
      result["watchState"] = session?.receivedApplicationContext["watchState"]
      result["autoOwner"] = settings.autoOwner
      return result
    case "configure":
      guard let sendText = args["sendText"] as? Bool else { throw MemoError.invalid }
      try inbox.configure(autoOwner: owner, sendText: sendText)
      if !sendText, let session = active {
        for transfer in session.outstandingUserInfoTransfers {
          guard let data = transfer.userInfo["receipt"] as? Data,
                let receipt = try? JSONDecoder().decode(MemoReceipt.self, from: data),
                receipt.text != nil else { continue }
          transfer.cancel()
          if let item = try? inbox.item(receipt.id) { respond(item, inbox: inbox) }
        }
      }
      return nil
    case "retains":
      guard let owner else { throw MemoError.invalid }
      return try inbox.retains(owner)
    default: break
    }
    guard let key = args["id"] as? String, let id = UUID(uuidString: key) else { throw MemoError.invalid }
    if method == "remove" {
      try inbox.removeLocalCopy(id)
      return nil
    }
    guard let owner else { throw MemoError.invalid }
    switch method {
    case "bind":
      _ = try inbox.bind(id, owner: owner)
    case "verify":
      let item = try inbox.item(id)
      guard item.owner == owner, !item.removed else { throw MemoError.conflict }
      try item.memo.verify(inbox.audio(item))
    case "ack":
      guard let index = args["index"] as? Int else { throw MemoError.invalid }
      let item = try inbox.acknowledge(id, owner: owner, index: index)
      if item.stored { respond(item, inbox: inbox) }
    case "transcript":
      guard let result = args["result"] as? String, let text = args["text"] as? String else {
        throw MemoError.invalid
      }
      let item = try inbox.finishText(id, owner: owner, result: result, text: text)
      respond(item, inbox: inbox)
    default: throw MemoError.invalid
    }
    return nil
  }

  func session(_ session: WCSession, didReceive file: WCSessionFile) {
    queue.sync {
      do {
        guard let raw = file.metadata?["memo"] as? Data, raw.count <= 4096 else { throw MemoError.invalid }
        let memo = try JSONDecoder().decode(WatchMemo.self, from: raw)
        let inbox = WatchInbox(root: try MemoFiles.root())
        let item = try inbox.receive(file.fileURL, memo: memo, peer: peer(session))
        receiveIssue = false
        respond(item, inbox: inbox, retry: file.metadata?["retry"] as? String)
      } catch {
        // No receipt on failure. The watch retains the original for retry.
        receiveIssue = true
      }
    }
    changed()
  }

  func session(_ session: WCSession, didReceiveUserInfo userInfo: [String: Any]) {
    guard let key = userInfo["request"] as? String, let id = UUID(uuidString: key) else { return }
    queue.async {
      guard let inbox = try? WatchInbox(root: MemoFiles.root()), let item = try? inbox.item(id),
            userInfo["sha256"] as? String == item.memo.sha256 else { return }
      self.respond(item, inbox: inbox, retry: userInfo["retry"] as? String)
      self.changed()
    }
  }

  func session(_ session: WCSession, activationDidCompleteWith activationState: WCSessionActivationState,
               error: Error?) { changed() }
  private func resetViewer() {
    DispatchQueue.main.async {
      self.viewer = nil
      self.channel?.invokeMethod("watchReset", arguments: nil)
      self.changed()
    }
  }

  func sessionWatchStateDidChange(_ session: WCSession) { resetViewer() }
  func sessionDidBecomeInactive(_ session: WCSession) { resetViewer() }
  func sessionDidDeactivate(_ session: WCSession) { session.activate() }
}
