import SwiftUI
import UniformTypeIdentifiers

/// "Aufnahme" – like Voice Memos / Camera: an almost empty screen, timer, source menu and the big
/// red button. Recent recordings and their upload state live in a sheet.
struct RecordView: View {
    @State private var recorder = RecorderModel.shared
    @State private var broadcast = BroadcastMonitor.shared
    @State private var queue = UploadQueue.shared
    @State private var app = AppModel.shared
    @AppStorage("recordSource") private var source: RecordSource = .mic
    @State private var confirmDiscard = false
    @State private var importing = false
    @State private var showQueue = false
    @State private var levels: [Double] = Array(repeating: 0, count: 48)
    @FocusState private var titleFocused: Bool

    private var busy: Bool { recorder.isActive || broadcast.isLive }

    var body: some View {
        @Bindable var recorder = recorder
        NavigationStack {
            VStack(spacing: 0) {
                Button { showQueue = true } label: { ServerBadge() }
                    .buttonStyle(.plain)
                    .padding(.top, 8)
                    .accessibilityHint("Zeigt die letzten Aufnahmen")
                Spacer()
                Text(Format.clock(broadcast.isLive ? (broadcast.state?.elapsed ?? 0) : recorder.elapsed))
                    .font(.system(size: 64, weight: .thin, design: .rounded))
                    .monospacedDigit()
                    .contentTransition(.numericText())
                    .foregroundStyle(busy && recorder.state != .paused ? .primary : .secondary)
                    .accessibilityLabel("Dauer \(Format.duration(recorder.elapsed))")
                Group {
                    if busy {
                        LevelMeter(levels: broadcast.isLive ? levels : recorder.levels, active: recorder.state == .recording || broadcast.isLive)
                            .frame(height: 36)
                            .padding(.horizontal, 40)
                            .padding(.top, 12)
                        Text(statusText).font(.footnote).foregroundStyle(recorder.interrupted ? .orange : .secondary)
                            .multilineTextAlignment(.center).padding(.top, 8).padding(.horizontal, 32)
                        TextField("Titel hinzufügen", text: $recorder.title)
                            .multilineTextAlignment(.center)
                            .focused($titleFocused)
                            .submitLabel(.done)
                            .padding(.top, 16).padding(.horizontal, 40)
                    } else {
                        Menu {
                            Picker("Quelle", selection: $source) {
                                ForEach(RecordSource.allCases) { s in Label(s.title, systemImage: s.symbol).tag(s) }
                            }
                        } label: {
                            HStack(spacing: 4) {
                                Text(source.title)
                                Image(systemName: "chevron.up.chevron.down").font(.caption2.weight(.semibold))
                            }
                            .font(.subheadline)
                        }
                        .padding(.top, 10)
                        .accessibilityLabel("Quelle: \(source.title)")
                        if source != .mic {
                            Text(sourceHint).font(.footnote).foregroundStyle(.secondary)
                                .multilineTextAlignment(.center).padding(.top, 8).padding(.horizontal, 40)
                        }
                    }
                }
                if let message = recorder.errorMessage ?? broadcast.state?.error {
                    Text(message).font(.footnote).foregroundStyle(.red).multilineTextAlignment(.center)
                        .padding(.top, 12).padding(.horizontal, 32)
                }
                Spacer()
                controls.padding(.bottom, 28)
            }
            .frame(maxWidth: .infinity)
            .background(Color(.systemBackground))
            .contentShape(.rect)
            .onTapGesture { titleFocused = false }
            .navigationTitle("Aufnahme")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button { importing = true } label: { Image(systemName: "square.and.arrow.down") }
                        .accessibilityLabel("Audiodatei importieren")
                        .disabled(busy)
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button { showQueue = true } label: { Image(systemName: "list.bullet") }
                        .accessibilityLabel("Letzte Aufnahmen")
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button { app.showSettings = true } label: { Image(systemName: "gearshape") }
                        .accessibilityLabel("Einstellungen")
                }
            }
            .sheet(isPresented: $showQueue) { QueueSheet() }
            .fileImporter(isPresented: $importing, allowedContentTypes: [.audio, .mpeg4Audio], allowsMultipleSelection: true) { result in
                guard case .success(let urls) = result else { return }
                Task {
                    for url in urls {
                        let access = url.startAccessingSecurityScopedResource()
                        await queue.importFile(url, move: false)
                        if access { url.stopAccessingSecurityScopedResource() }
                    }
                }
            }
            .confirmationDialog("Aufnahme verwerfen?", isPresented: $confirmDiscard, titleVisibility: .visible) {
                Button("Verwerfen", role: .destructive) { recorder.discard() }
                Button("Weiter aufnehmen", role: .cancel) {}
            } message: {
                Text("Die Aufnahme wird gelöscht und nicht hochgeladen.")
            }
            .onChange(of: broadcast.state) { _, s in
                guard let s, broadcast.isLive else { return }
                levels.removeFirst(); levels.append(s.level)
            }
            .animation(.spring(duration: 0.35), value: busy)
            .animation(.spring(duration: 0.35), value: recorder.state)
        }
    }

    private var sourceHint: String {
        switch source {
        case .mic: ""
        case .system: "Nimmt den Ton anderer Apps auf, z. B. Zoom oder Teams. iOS startet dafür eine Bildschirmübertragung – gespeichert wird nur der Ton."
        case .both: "Ton anderer Apps plus deine Stimme. Schalte im Systemdialog das Mikrofon ein."
        }
    }

    private var controls: some View {
        HStack(spacing: 44) {
            Button { confirmDiscard = true } label: {
                Image(systemName: "trash").font(.title3).frame(width: 52, height: 52)
            }
            .buttonStyle(.glass)
            .buttonBorderShape(.circle)
            .opacity(recorder.isActive ? 1 : 0)
            .disabled(!recorder.isActive)
            .accessibilityLabel("Verwerfen")

            RecordButton(state: recorder.state, live: broadcast.isLive) { mainAction() }
                .background { BroadcastPickerHost().frame(width: 1, height: 1).allowsHitTesting(false) }

            Button { recorder.stop() } label: {
                Image(systemName: "checkmark").font(.title3.weight(.semibold)).frame(width: 52, height: 52)
            }
            .buttonStyle(.glassProminent)
            .buttonBorderShape(.circle)
            .opacity(recorder.isActive ? 1 : 0)
            .disabled(!recorder.isActive)
            .accessibilityLabel("Fertig – sichern und hochladen")
        }
    }

    private var statusText: String {
        if broadcast.isLive {
            let s = broadcast.state
            return s?.mode == "both" ? (s?.micActive == true ? "Systemton + Mikrofon" : "Systemton – Mikrofon ist aus") : "Systemton wird aufgenommen"
        }
        switch recorder.state {
        case .idle: return ""
        case .recording: return "Läuft auch bei gesperrtem Bildschirm weiter"
        case .paused: return recorder.interrupted ? "Unterbrochen – tippe zum Fortsetzen" : "Pausiert"
        }
    }

    private func mainAction() {
        titleFocused = false
        if broadcast.isLive { broadcast.openPicker(); return }
        switch recorder.state {
        case .idle:
            if source == .mic { Task { await recorder.start() } }
            else { broadcast.start(mode: source, title: recorder.title) }
        case .recording: recorder.pause()
        case .paused: recorder.resume()
        }
    }
}

/// Recent recordings with their upload / processing state.
struct QueueSheet: View {
    @State private var queue = UploadQueue.shared
    @State private var library = LibraryStore.shared
    @State private var app = AppModel.shared
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                if queue.items.isEmpty {
                    ContentUnavailableView("Noch keine Aufnahmen", systemImage: "waveform",
                                           description: Text("Was du aufnimmst, wird zuerst auf dem iPhone gesichert und dann auf deinen Heimserver geladen."))
                }
                ForEach(queue.items.prefix(30)) { item in
                    Button { open(item) } label: { QueueRow(item: item) }
                        .buttonStyle(.plain)
                        .swipeActions {
                            if item.state != .uploaded {
                                Button("Löschen", systemImage: "trash", role: .destructive) { queue.remove(item.id) }.tint(.red)
                            }
                        }
                }
            }
            .listStyle(.plain)
            .navigationTitle("Letzte Aufnahmen")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    if !queue.pending.isEmpty { Button("Jetzt hochladen") { queue.retryNow() } }
                }
                ToolbarItem(placement: .confirmationAction) { Button("Fertig") { dismiss() } }
            }
            .safeAreaInset(edge: .bottom) { ServerBadge().padding(.bottom, 8) }
        }
        .presentationDetents([.medium, .large])
    }

    private func open(_ item: LocalRecording) {
        dismiss()
        app.tab = .library
        app.libraryPath = NavigationPath()
        if let base = item.base, library.recording(base) != nil { app.libraryPath.append(LibraryRoute.hub(base)) }
        else { app.libraryPath.append(LibraryRoute.local(item.id)) }
    }
}

/// Big red record button (Voice Memos style).
struct RecordButton: View {
    let state: RecorderModel.State
    var live = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            ZStack {
                Circle().strokeBorder(Color.primary.opacity(0.18), lineWidth: 4).frame(width: 76, height: 76)
                Group {
                    if live {
                        RoundedRectangle(cornerRadius: 7, style: .continuous).fill(.red).frame(width: 30, height: 30)
                    } else {
                        switch state {
                        case .idle: Circle().fill(.red).frame(width: 62, height: 62)
                        case .recording:
                            Circle().fill(.red).frame(width: 62, height: 62)
                                .overlay(Image(systemName: "pause.fill").font(.title2).foregroundStyle(.white))
                        case .paused:
                            Circle().fill(.red).frame(width: 62, height: 62)
                                .overlay(Image(systemName: "mic.fill").font(.title2).foregroundStyle(.white))
                        }
                    }
                }
                .animation(.spring(duration: 0.3), value: state)
            }
            .contentShape(.circle)
        }
        .buttonStyle(.plain)
        .sensoryFeedback(.impact(weight: .medium), trigger: state)
        .accessibilityLabel(live ? "Systemton-Aufnahme beenden" : state == .idle ? "Aufnahme starten" : state == .recording ? "Pause" : "Fortsetzen")
    }
}

/// Live level bars (newest on the right).
struct LevelMeter: View {
    let levels: [Double]
    let active: Bool

    var body: some View {
        GeometryReader { geo in
            let count = levels.count
            let gap: CGFloat = 3
            let width = max(2, (geo.size.width - gap * CGFloat(count - 1)) / CGFloat(count))
            HStack(alignment: .center, spacing: gap) {
                ForEach(Array(levels.enumerated()), id: \.offset) { _, level in
                    Capsule()
                        .fill(active ? AnyShapeStyle(Color.red.opacity(0.85)) : AnyShapeStyle(Color.secondary.opacity(0.3)))
                        .frame(width: width, height: max(3, geo.size.height * level))
                }
            }
            .frame(width: geo.size.width, height: geo.size.height)
            .animation(.linear(duration: 0.08), value: levels)
        }
        .accessibilityHidden(true)
    }
}

/// A local recording with its upload / processing state.
struct QueueRow: View {
    let item: LocalRecording
    @State private var queue = UploadQueue.shared
    @State private var library = LibraryStore.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title).font(.headline).lineLimit(1)
            Text("\(Format.dayAndTime(item.createdDate)) · \(Format.short(item.duration)) · \(stageText)")
                .font(.subheadline).foregroundStyle(.secondary).monospacedDigit().lineLimit(1)
            if let error = item.lastError, item.state == .local {
                Text(error).font(.footnote).foregroundStyle(.red).lineLimit(2)
            }
        }
        .padding(.vertical, 4)
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(.rect)
    }

    private var title: String {
        if let base = item.base, let rec = library.recording(base) { return rec.title }
        return item.title
    }

    private var stageText: String {
        if let base = item.base, let rec = library.recording(base) { return rec.stage.label }
        if item.state == .uploading, let p = queue.progress[item.id] { return "lädt hoch · \(Int(p * 100)) %" }
        return queue.stage(item).label
    }
}
