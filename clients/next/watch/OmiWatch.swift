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
  @AppStorage("autoSend") private var autoSend = true

  var body: some View {
    NavigationStack {
      ScrollView {
        VStack(spacing: 6) {
          switch recorder.phase {
          case .idle:
            HStack(spacing: 4) {
              Image(systemName: "waveform").foregroundStyle(accent)
              Text("Omi Next").fontWeight(.semibold)
            }
            .font(.caption).lineLimit(1).minimumScaleFactor(0.7)
            .frame(maxWidth: 84, minHeight: 24, alignment: .leading)
            .padding(.leading, 14).frame(maxWidth: .infinity, alignment: .leading)
            Button {
              recorder.start(link: link, autoSend: autoSend)
            } label: {
              VStack(spacing: 1) {
                Label("Record", systemImage: "mic.fill").font(.headline)
                if !autoSend { Text("Watch only").font(.caption2) }
              }.frame(maxWidth: .infinity, minHeight: 44)
            }
            .buttonStyle(.borderedProminent).tint(accent).foregroundStyle(.black)
            .disabled(!link.ready)
            if let last = link.entries.first {
              NavigationLink(value: LibraryRoute.memo(last.id)) {
                VStack(alignment: .leading, spacing: 4) {
                  HStack {
                    Text(last.memo.date, style: .time)
                    Spacer()
                    Text(last.memo.time).monospacedDigit()
                  }.font(.caption).foregroundStyle(.white)
                  DeliveryLabel(entry: last)
                }.padding(.horizontal, 3).frame(maxWidth: .infinity, alignment: .leading)
              }.tint(Color(white: 0.65)).accessibilityIdentifier("latest-memo")
              HStack(spacing: 6) {
                NavigationLink(value: LibraryRoute.history) {
                  Text("History").lineLimit(1).minimumScaleFactor(0.7).frame(maxWidth: .infinity)
                }
                NavigationLink(value: LibraryRoute.settings) {
                  Image(systemName: "gearshape").frame(width: 28)
                }.buttonBorderShape(.circle).frame(width: 44).accessibilityLabel(Text("Settings"))
              }.padding(.horizontal, 10)
            } else {
              NavigationLink(value: LibraryRoute.history) {
                Label("History", systemImage: "clock.arrow.circlepath").frame(maxWidth: .infinity, alignment: .leading)
              }
              NavigationLink(value: LibraryRoute.settings) {
                Label("Settings", systemImage: "gearshape").frame(maxWidth: .infinity, alignment: .leading)
              }
            }
            if link.damaged > 0 || !link.ready {
              if link.damaged > 0 {
                Text("A draft needs recovery. Its files are still here.").font(.footnote).foregroundStyle(.orange)
              }
              Button("Reload") { link.reload() }
            }
          case .requesting:
            ProgressView()
            Button("Cancel") { recorder.stop() }
          case .recording, .paused:
            RecordingControls()
          case .saving:
            ProgressView("Saving…")
          }
        }
      }
      .contentMargins(.top, 0, for: .scrollContent)
      .ignoresSafeArea(.container, edges: recorder.phase == .idle ? .top : [])
      .navigationTitle(title)
      .navigationBarTitleDisplayMode(.inline)
      .toolbar(recorder.phase == .idle ? .hidden : .visible, for: .navigationBar)
      .navigationDestination(for: LibraryRoute.self) { route in
        switch route {
        case .history: History()
        case .settings: SettingsView(autoSend: $autoSend)
        case .memo(let id): MemoDetail(id: id)
        }
      }
    }
  }

  private var title: LocalizedStringKey {
    switch recorder.phase {
    case .recording: "Recording"
    case .paused: "Paused"
    default: "Omi Next"
    }
  }
}

private struct RecordingControls: View {
  @EnvironmentObject var recorder: WatchRecorder
  private var paused: Bool { recorder.phase == .paused }

  var body: some View {
    VStack(spacing: 8) {
      Text(duration(recorder.elapsed)).font(.system(.title, design: .rounded, weight: .semibold))
        .monospacedDigit().lineLimit(1).minimumScaleFactor(0.7)
      HStack(spacing: 3) {
        ForEach(recorder.levels.indices, id: \.self) { index in
          Capsule().fill(paused ? Color.secondary : accent)
            .frame(maxWidth: 4).frame(height: 3 + recorder.levels[index] * 20)
        }
      }.frame(height: 24).accessibilityHidden(true)
      HStack(spacing: 8) {
        Button { recorder.togglePause() } label: {
          Image(systemName: paused ? "play.fill" : "pause.fill").frame(width: 30, height: 34)
        }
        .accessibilityLabel(paused ? Text("Resume") : Text("Pause"))
        .buttonBorderShape(.circle)
        Button { recorder.stop() } label: {
          Label("Stop", systemImage: "stop.fill").frame(maxWidth: .infinity, minHeight: 34)
        }.buttonStyle(.borderedProminent).tint(stopColor).foregroundStyle(.black)
      }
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
    Label(status.0, systemImage: status.1)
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
            Text(entry.memo.stamp).font(.headline)
            Text(entry.memo.time).monospacedDigit().font(.caption)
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
            Button { link.request(id) } label: {
              if entry.receipt != nil { Text("Check for text") }
              else if entry.pending { Text("Retry transfer") }
              else { Text("Send to iPhone") }
            }.disabled(link.sending.contains(id))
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
        Text("New recordings transfer after Stop. Turn off to send each one from History.")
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
