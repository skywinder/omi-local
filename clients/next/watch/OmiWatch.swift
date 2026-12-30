import SwiftUI
import WatchKit

private let accent = Color(red: 0.25, green: 0.85, blue: 0.75)
private let stopColor = Color(red: 1, green: 0.33, blue: 0.3)

private enum LibraryRoute: Hashable { case history, settings, memo(UUID) }

private func duration(_ seconds: Int) -> String {
  if seconds >= 3600 { return String(format: "%d:%02d:%02d", seconds / 3600, (seconds / 60) % 60, seconds % 60) }
  return String(format: "%02d:%02d", seconds / 60, seconds % 60)
}

private extension WatchMemo {
  var date: Date { Date(timeIntervalSince1970: Double(startedMS) / 1000) }
  var time: String { duration(max(1, Int((Double(samples) / Double(Self.rate)).rounded()))) }
  var stamp: String {
    let style = Date.FormatStyle.dateTime.day().month(.abbreviated).hour().minute()
    return date.formatted(Calendar.current.isDate(date, equalTo: Date(), toGranularity: .year)
                            ? style : style.year(.twoDigits))
  }
}

@main
struct OmiWatchApp: App {
  @WKApplicationDelegateAdaptor(WatchLink.self) private var link
  @StateObject private var recorder = WatchRecorder()
  @Environment(\.scenePhase) private var scenePhase

  var body: some Scene {
    WindowGroup {
      RecorderHome()
        .environmentObject(link)
        .environmentObject(recorder)
        .tint(accent)
        .onChange(of: scenePhase) { _, phase in
          if phase == .active { link.sync() }
        }
        .alert("Omi Next", isPresented: Binding(
          get: { recorder.notice != nil || link.warning != nil },
          set: { if !$0 { recorder.notice = nil; link.warning = nil } }
        )) {
          Button("OK") {}
        } message: {
          Text(recorder.notice ?? link.warning ?? "")
        }
    }
  }
}

private struct RecorderHome: View {
  @EnvironmentObject var link: WatchLink
  @EnvironmentObject var recorder: WatchRecorder
  @Environment(\.scenePhase) private var scene
  @Environment(\.isLuminanceReduced) private var dim
  @AppStorage("autoSend") private var autoSend = true
  @State private var path = [LibraryRoute]()
  private var roomy: Bool { WKInterfaceDevice.current().screenBounds.width >= 190 }

  var body: some View {
    NavigationStack(path: $path) {
      ScrollView {
        VStack(spacing: roomy ? 8 : 6) {
          heading
          switch recorder.phase {
          case .idle: actions
          case .requesting:
            ProgressView()
            Button("Cancel") { recorder.stop() }
          case .recording, .paused:
            RecordingControls()
          case .saving:
            ProgressView("Saving…")
          }
        }
        .padding(.horizontal, roomy ? 6 : 4)
      }
      .contentMargins(.top, 0, for: .scrollContent)
      .ignoresSafeArea(.container, edges: .top)
      .navigationTitle(title)
      .navigationBarTitleDisplayMode(.inline)
      .toolbar(.hidden, for: .navigationBar)
      .navigationDestination(for: LibraryRoute.self) { route in
        switch route {
        case .history: History()
        case .settings: SettingsView(autoSend: $autoSend)
        case .memo(let id): MemoDetail(id: id)
        }
      }
    }
    .onChange(of: scene == .active && !dim, initial: true) { _, visible in
      link.recorder = recorder
      recorder.setDisplay(visible: visible)
      if !visible { link.startRequested = false }
      link.recorderChanged()
    }
    .confirmationDialog("Start recording on this watch?", isPresented: $link.startRequested, titleVisibility: .visible) {
      Button("Record") {
        path = []
        recorder.start(link: link, autoSend: autoSend)
      }
      Button("Cancel", role: .cancel) {}
    }
  }

  private var title: LocalizedStringKey {
    switch recorder.phase {
    case .recording: "Recording"
    case .paused: "Paused"
    default: "Omi Next"
    }
  }

  private var heading: some View {
    HStack(spacing: 5) {
      if recorder.phase == .recording || recorder.phase == .paused {
        Circle().fill(recorder.phase == .paused ? Color.secondary : stopColor).frame(width: 8, height: 8)
      } else {
        Image(systemName: "waveform").foregroundStyle(accent)
      }
      Text(title).lineLimit(1).minimumScaleFactor(0.8)
      Spacer(minLength: 0)
    }
    .font(.caption.weight(.semibold))
    .padding(.leading, roomy ? 8 : 6)
    .padding(.trailing, roomy ? 54 : 44)
    .frame(maxWidth: .infinity, minHeight: roomy ? 40 : 26)
    .padding(.top, roomy ? 8 : 2)
  }

  @ViewBuilder private var actions: some View {
    Button {
      recorder.start(link: link, autoSend: autoSend)
    } label: {
      VStack(spacing: 1) {
        Label("Record", systemImage: "mic.fill").font(.headline)
        if !autoSend { Text("Watch only").font(.caption2) }
      }.frame(maxWidth: .infinity, minHeight: roomy ? 56 : 46)
        .background(accent, in: Capsule())
    }
    .buttonStyle(.plain).foregroundStyle(.black)
    .disabled(!link.ready)
    if let last = link.entries.first {
      NavigationLink(value: LibraryRoute.memo(last.id)) {
        VStack(alignment: .leading, spacing: 4) {
          MemoTimes(memo: last.memo)
          DeliveryLabel(entry: last)
        }
        .padding(.horizontal, 10).padding(.vertical, roomy ? 11 : 6)
        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
        .background(Color(white: 0.15), in: RoundedRectangle(cornerRadius: 16))
      }.buttonStyle(.plain).accessibilityIdentifier("latest-memo")
      HStack(spacing: 8) {
        NavigationLink(value: LibraryRoute.history) {
          HStack(spacing: 5) {
            if roomy { Image(systemName: "clock.arrow.circlepath") }
            Text("History").lineLimit(1).minimumScaleFactor(0.8)
          }.frame(maxWidth: .infinity, minHeight: 44)
            .background(accent.opacity(0.18), in: Capsule())
        }
        NavigationLink(value: LibraryRoute.settings) {
          Image(systemName: "gearshape").frame(width: 44, height: 44)
            .background(accent.opacity(0.18), in: Circle())
        }.accessibilityLabel(Text("Settings"))
      }.buttonStyle(.plain).foregroundStyle(accent)
    } else {
      destination(.history, "History", "clock.arrow.circlepath")
      destination(.settings, "Settings", "gearshape")
    }
    if link.damaged > 0 || !link.ready {
      if link.damaged > 0 {
        Text("A draft needs recovery. Its files are still here.").font(.footnote).foregroundStyle(.orange)
      }
      Button("Reload") { link.reload() }
    }
  }

  private func destination(_ route: LibraryRoute, _ title: LocalizedStringKey, _ icon: String) -> some View {
    NavigationLink(value: route) {
      HStack(spacing: 8) {
        Image(systemName: icon).frame(width: 20)
        Text(title).fixedSize(horizontal: false, vertical: true)
        Spacer(minLength: 0)
      }.padding(.horizontal, 12)
        .frame(maxWidth: .infinity, minHeight: roomy ? 52 : 44)
        .background(accent.opacity(0.18), in: RoundedRectangle(cornerRadius: 16))
    }.buttonStyle(.plain).foregroundStyle(accent)
  }
}

private struct MemoTimes: View {
  let memo: WatchMemo
  var dated = false

  var body: some View {
    ViewThatFits(in: .horizontal) {
      HStack(spacing: 6) {
        date.fixedSize()
        Spacer(minLength: 0)
        Text(memo.time).fixedSize()
      }
      VStack(alignment: .leading, spacing: 2) {
        date
        Text(memo.time)
      }
    }.font(.caption.weight(.medium)).monospacedDigit().foregroundStyle(.white)
  }

  @ViewBuilder private var date: some View {
    if dated { Text(memo.stamp) } else { Text(memo.date, style: .time) }
  }
}

private struct RecordingControls: View {
  @EnvironmentObject var recorder: WatchRecorder
  @EnvironmentObject var link: WatchLink
  private var paused: Bool { recorder.phase == .paused }
  private var buttonHeight: CGFloat { WKInterfaceDevice.current().screenBounds.width >= 190 ? 52 : 44 }

  var body: some View {
    VStack(spacing: 8) {
      Text(duration(recorder.elapsed)).font(.system(.largeTitle, design: .rounded, weight: .semibold))
        .monospacedDigit().lineLimit(1).minimumScaleFactor(0.7)
      HStack(spacing: 3) {
        ForEach(recorder.levels.indices, id: \.self) { index in
          Capsule().fill(paused ? Color.secondary : accent)
            .frame(maxWidth: 4).frame(height: 3 + recorder.levels[index] * 20)
        }
      }.frame(height: 24).accessibilityHidden(true)
      // Keep the buttons under the same fingers if Live pauses or the link drops.
      Group {
        if link.live {
          Label("Live on iPhone", systemImage: "iphone")
        } else if recorder.draft?.autoSend == true {
          Label("Send after Stop", systemImage: "iphone")
        } else {
          Label("Watch only", systemImage: "applewatch")
        }
      }
      .font(.caption2).lineLimit(1).minimumScaleFactor(0.75)
      .foregroundStyle(link.live ? accent : Color.secondary)
      .frame(minHeight: 18)
      HStack(spacing: 8) {
        Button { recorder.togglePause() } label: {
          Image(systemName: paused ? "play.fill" : "pause.fill")
            .frame(width: buttonHeight, height: buttonHeight)
            .foregroundStyle(accent).background(accent.opacity(0.2), in: Circle())
        }
        .accessibilityLabel(paused ? Text("Resume") : Text("Pause"))
        Button { recorder.stop() } label: {
          Label("Stop", systemImage: "stop.fill").lineLimit(1).minimumScaleFactor(0.8)
            .frame(maxWidth: .infinity, minHeight: buttonHeight)
            .foregroundStyle(.black).background(stopColor, in: Capsule())
        }
      }.buttonStyle(.plain).font(.headline)
    }
  }
}

private struct DeliveryLabel: View {
  @EnvironmentObject var link: WatchLink
  let entry: WatchLibrary.Entry

  private var status: (LocalizedStringKey, String) {
    if entry.receipt?.text != nil { return ("Transcript ready", "text.alignleft") }
    if entry.receipt?.stored == true { return ("On server", "checkmark.icloud") }
    if entry.receipt != nil { return ("On iPhone", "iphone") }
    if link.sending.contains(entry.id) { return ("Sending", "arrow.up.circle") }
    if entry.pending { return ("Waiting for iPhone", "clock") }
    return ("On watch", "applewatch")
  }

  var body: some View {
    HStack(alignment: .firstTextBaseline, spacing: 5) {
      Image(systemName: status.1).frame(width: 15).accessibilityHidden(true)
      Text(status.0)
    }
    .font(.footnote).foregroundStyle(entry.receipt != nil ? accent : Color.secondary)
    .multilineTextAlignment(.leading).fixedSize(horizontal: false, vertical: true)
  }
}

private struct History: View {
  @EnvironmentObject var link: WatchLink
  var body: some View {
    List {
      if link.entries.isEmpty { Text("No recordings yet.").foregroundStyle(.secondary) }
      ForEach(link.entries) { entry in
        NavigationLink(value: LibraryRoute.memo(entry.id)) {
          VStack(alignment: .leading, spacing: 4) {
            MemoTimes(memo: entry.memo, dated: true)
            DeliveryLabel(entry: entry)
          }
        }
      }
    }.navigationTitle("History").navigationBarTitleDisplayMode(.inline)
  }
}

private struct MemoDetail: View {
  @EnvironmentObject var link: WatchLink
  @EnvironmentObject var recorder: WatchRecorder
  @Environment(\.dismiss) private var dismiss
  @State private var removing = false
  let id: UUID

  var body: some View {
    ScrollView {
      if let entry = link.entries.first(where: { $0.id == id }) {
        VStack(alignment: .leading, spacing: 8) {
          HStack(spacing: 7) {
            Button { recorder.play(id) } label: {
              Image(systemName: recorder.playing == id ? "stop.fill" : "play.fill")
            }
            .buttonBorderShape(.circle).frame(width: 44)
            .accessibilityLabel(recorder.playing == id ? Text("Stop playback") : Text("Play"))
            VStack(alignment: .leading, spacing: 3) {
              Text(entry.memo.time).monospacedDigit().font(.headline)
              Text(entry.memo.stamp).font(.caption2).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            }
          }
          if entry.memo.interrupted {
            Label("Interrupted", systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
          }
          if let text = entry.receipt?.text {
            Text("Transcript").font(.footnote.weight(.semibold)).foregroundStyle(accent)
            Text(text).privacySensitive().fixedSize(horizontal: false, vertical: true)
            if entry.receipt?.shortened == true {
              Text("Read the rest on iPhone.").font(.footnote).foregroundStyle(.secondary)
            }
          } else {
            DeliveryLabel(entry: entry)
            if entry.receipt != nil {
              Text("Open Omi Next on iPhone to send to your server and get text.").font(.footnote)
            } else if !link.companion {
              Text("Install Omi Next on the paired iPhone.").font(.footnote)
            }
            let action = entry.primaryRequest
            Button { link.request(id, action: action) } label: {
              switch action {
              case .status: Text("Check for text")
              case .retry: Text("Retry transfer")
              case .send: Text("Send to iPhone")
              }
            }.disabled(link.sending.contains(id))
            if entry.receipt?.stored == false {
              Button("Retry transfer") { link.request(id, action: .retry) }
                .disabled(link.sending.contains(id))
            }
          }
          if let stats = entry.stats {
            Divider()
            Group {
              if let start = stats.startCharge, let end = stats.endCharge {
                Text("Battery").foregroundStyle(.secondary)
                Text(verbatim: "\(start)% → \(end)%").monospacedDigit()
                if stats.charged { Text("Charged during recording").foregroundStyle(.secondary) }
              }
              Text("Screen dimmed or inactive").foregroundStyle(.secondary)
              Text(duration(stats.dimmedSeconds)).monospacedDigit()
            }.font(.footnote)
          }
          if entry.receipt != nil {
            Button("Remove from watch", role: .destructive) { removing = true }.tint(.red)
              .confirmationDialog("Remove this watch copy? The iPhone or server copy stays.", isPresented: $removing,
                                  titleVisibility: .visible) {
                Button("Remove", role: .destructive) { recorder.stopPlaying(); link.remove(id); dismiss() }
              }
          }
        }.frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 8)
      }
    }
    .navigationTitle("Recording")
    .navigationBarTitleDisplayMode(.inline)
    .onDisappear { recorder.stopPlaying() }
  }
}

private struct SettingsView: View {
  @EnvironmentObject var link: WatchLink
  @Binding var autoSend: Bool

  var body: some View {
    List {
      Section {
        Toggle("Send to iPhone", isOn: $autoSend).tint(accent)
      } footer: {
        Text("Send after Stop and allow Live when you open it on iPhone. Turn off to keep audio on the watch until you send it from History.")
      }
      Section("Watch storage") {
        Text(ByteCountFormatter.string(fromByteCount: link.entries.reduce(Int64(0)) { $0 + Int64($1.memo.bytes) },
                                       countStyle: .file))
        Text("WAV · 16 kHz · 115 MB/h").font(.footnote).foregroundStyle(.secondary)
        Text("Up to 12 hours per recording, subject to battery and free space.").font(.footnote)
      }
      Section {
        Text("Open Apple Watch in Omi Next on iPhone to choose a server, export audio or get transcripts.")
          .font(.footnote)
      }
    }.navigationTitle("Settings").navigationBarTitleDisplayMode(.inline)
  }
}
