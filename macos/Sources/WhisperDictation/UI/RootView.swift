import SwiftUI
import UniformTypeIdentifiers

enum SidebarItem: Hashable, Identifiable {
    case dictate, recordings, tasks, assistant, history
    case folder(String)

    static let main: [SidebarItem] = [.dictate, .recordings, .tasks, .assistant, .history]

    var id: String {
        switch self {
        case .folder(let path): "folder:" + path
        default: title
        }
    }

    var title: String {
        switch self {
        case .dictate: "Diktieren"
        case .recordings: "Aufnahmen"
        case .tasks: "Aufgaben"
        case .assistant: "Assistent"
        case .history: "Verlauf"
        case .folder(let path): path.split(separator: "/").last.map(String.init) ?? path
        }
    }

    var symbol: String {
        switch self {
        case .dictate: "mic"
        case .recordings: "waveform"
        case .tasks: "checklist"
        case .assistant: "sparkles"
        case .history: "clock.arrow.circlepath"
        case .folder: "folder"
        }
    }

    var folderPath: String? { if case .folder(let p) = self { p } else { nil } }
    var isRecordingsPage: Bool { self == .recordings || folderPath != nil }
}

/// Folder tree node for the sidebar.
struct FolderNode: Identifiable, Hashable {
    let path: String
    var name: String { path.split(separator: "/").last.map(String.init) ?? path }
    var children: [FolderNode]?
    var id: String { path }

    static func tree(_ folders: [String]) -> [FolderNode] {
        func build(_ prefix: String?) -> [FolderNode] {
            folders.filter { f in
                if let prefix { return f.hasPrefix(prefix + "/") && !f.dropFirst(prefix.count + 1).contains("/") }
                return !f.contains("/")
            }.map { f in
                let kids = build(f)
                return FolderNode(path: f, children: kids.isEmpty ? nil : kids)
            }
        }
        return build(nil)
    }
}

struct RootView: View {
    @Environment(DictationController.self) private var controller
    @Environment(AppState.self) private var appState
    @Environment(RecorderController.self) private var recorder
    @State private var newFolder = false
    @State private var dropTargeted = false

    var body: some View {
        @Bindable var appState = appState
        NavigationSplitView {
            List(selection: Binding(get: { appState.selection }, set: { if let v = $0 { appState.select(v) } })) {
                ForEach(SidebarItem.main) { item in
                    Label(item.title, systemImage: item.symbol)
                        .badge(badge(item))
                        .tag(item)
                }
                Section {
                    if recorder.library.folders.isEmpty {
                        Text("Noch keine Ordner. Mit + anlegen.")
                            .font(.system(size: 11.5)).foregroundStyle(.secondary)
                    }
                    OutlineGroup(FolderNode.tree(recorder.library.folders), children: \.children) { node in
                        Label(node.name, systemImage: "folder")
                            .badge(recorder.library.count(inFolder: node.path))
                            .tag(SidebarItem.folder(node.path))
                    }
                } header: {
                    HStack {
                        Text("Ordner")
                        Spacer()
                        Button { newFolder = true } label: { Image(systemName: "plus") }
                            .buttonStyle(.borderless).help("Neuer Ordner")
                    }
                }
            }
            .navigationSplitViewColumnWidth(min: 230, ideal: 250, max: 300)
            .safeAreaInset(edge: .bottom) {
                VStack(spacing: 14) {
                    RecordSidebarButton()
                    Divider().opacity(0.5)
                    SidebarFooter()
                }
                .padding(.horizontal, 12).padding(.top, 10).padding(.bottom, 12)
            }
        } detail: {
            Group {
                switch appState.selection {
                case .dictate: WorkbenchView()
                case .recordings, .folder: RecordingsView()
                case .tasks: TasksView()
                case .assistant: AssistantView()
                case .history: HistoryView()
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Theme.canvas)
        }
        .tint(Theme.accent)
        .toast(Binding(get: { recorder.notice }, set: { recorder.notice = $0 }))
        .sheet(isPresented: $newFolder) { NewFolderSheet(preselected: appState.selection.folderPath) }
    }

    private func badge(_ item: SidebarItem) -> Text? {
        switch item {
        case .history:
            let n = controller.history.today.count
            return n > 0 ? Text("\(n)") : nil
        case .recordings:
            let n = recorder.library.recordings.count
            return n > 0 ? Text("\(n)") : nil
        case .tasks:
            let n = TaskStore.shared.openCount
            return n > 0 ? Text("\(n)") : nil
        default: return nil
        }
    }
}

/// "Neue Aufnahme" / "Aufnahme beenden" + source menu at the bottom of the sidebar.
struct RecordSidebarButton: View {
    @Environment(AppState.self) private var appState
    @Environment(RecorderController.self) private var recorder
    @State private var hovering = false

    var body: some View {
        VStack(spacing: 8) {
            Button {
                if !appState.selection.isRecordingsPage { appState.select(.recordings) }
                recorder.toggleRecording()
            } label: {
                HStack(spacing: 9) {
                    ZStack {
                        Circle().fill(.white.opacity(recorder.isRecording ? 0.25 : 0.22)).frame(width: 22, height: 22)
                        if recorder.isRecording {
                            RoundedRectangle(cornerRadius: 2).fill(.white).frame(width: 8, height: 8)
                        } else {
                            Circle().fill(.white).frame(width: 9, height: 9)
                        }
                    }
                    Text(recorder.isRecording ? "Aufnahme beenden" : "Neue Aufnahme")
                        .font(.system(size: 13, weight: .semibold))
                    Spacer(minLength: 0)
                    if recorder.isRecording {
                        Text(formatClock(recorder.elapsed)).font(.system(size: 12.5, weight: .semibold).monospacedDigit())
                            .contentTransition(.numericText())
                    } else {
                        Text("⇧⌘N").font(.system(size: 11, weight: .medium)).opacity(hovering ? 0.75 : 0)
                    }
                }
                .foregroundStyle(.white)
                .padding(.leading, 6).padding(.trailing, 12)
                .frame(height: 36)
                .background(recorder.isRecording ? AnyShapeStyle(Theme.record) : AnyShapeStyle(Theme.accent), in: .capsule)
                .shadow(color: (recorder.isRecording ? Theme.recordRed : Theme.accent).opacity(0.3), radius: 8, y: 3)
                .contentShape(.capsule)
            }
            .buttonStyle(.plain)
            .onHover { hovering = $0 }
            .help("Lange Aufnahme starten: Call, Vorlesung, Meeting")
            .animation(.snappy, value: recorder.isRecording)

            Menu {
                Picker("Quelle", selection: Binding(get: { recorder.config.recorderSource },
                                                    set: { ConfigStore.shared.config.recorderSource = $0 })) {
                    ForEach(RecorderSource.allCases, id: \.self) { Label($0.title, systemImage: $0.symbol).tag($0) }
                }
                .pickerStyle(.inline)
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: recorder.config.recorderSource.symbol)
                    Text(recorder.config.recorderSource.title)
                    Image(systemName: "chevron.up.chevron.down").font(.system(size: 8, weight: .bold))
                }
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(.secondary)
            }
            .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
            .disabled(recorder.isRecording)
        }
    }
}

struct NewFolderSheet: View {
    let preselected: String?
    @Environment(\.dismiss) private var dismiss
    @Environment(AppState.self) private var appState
    @State private var name = ""
    @State private var parent = ""

    var body: some View {
        let folders = RecordingLibrary.shared.folders
        VStack(alignment: .leading, spacing: 14) {
            Text("Neuer Ordner").font(.system(size: 18, weight: .bold))
            Text("Ordner können ineinander liegen, z. B. Uni › Verteilte Systeme.")
                .font(.callout).foregroundStyle(.secondary)
            TextField("Name, z. B. Fuhrmann", text: $name)
                .textFieldStyle(.roundedBorder)
                .onSubmit(create)
            Picker("Ort", selection: $parent) {
                Text("Ganz oben").tag("")
                ForEach(folders, id: \.self) { f in Text("In: " + f.replacingOccurrences(of: "/", with: " › ")).tag(f) }
            }
            HStack {
                Spacer()
                Button("Abbrechen") { dismiss() }.buttonStyle(.soft).keyboardShortcut(.cancelAction)
                Button("Anlegen", action: create).buttonStyle(.pill).keyboardShortcut(.defaultAction)
                    .disabled(name.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }
        .padding(22)
        .frame(width: 400)
        .onAppear { parent = preselected ?? "" }
    }

    private func create() {
        let clean = name.replacingOccurrences(of: "/", with: " ").trimmingCharacters(in: .whitespaces)
        guard !clean.isEmpty else { return }
        let path = parent.isEmpty ? clean : parent + "/" + clean
        RecordingLibrary.shared.createFolder(path)
        appState.select(.folder(RecordingLibrary.normalizeFolder(path)))
        RecorderController.shared.say("Ordner „\(clean)“ angelegt")
        dismiss()
    }
}

struct SidebarFooter: View {
    @Environment(DictationController.self) private var controller
    @Environment(\.openSettings) private var openSettings

    var body: some View {
        VStack(spacing: 8) {
            if !controller.hasAccessibility || controller.micStatus != .authorized {
                Button { openSettings() } label: {
                    Label("Berechtigungen fehlen", systemImage: "exclamationmark.triangle.fill")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(PillButtonStyle(kind: .danger, size: .small))
            }
            HStack(spacing: 9) {
                Circle().fill(controller.phase.color).frame(width: 7, height: 7)
                    .shadow(color: controller.phase.color.opacity(0.6), radius: 3)
                VStack(alignment: .leading, spacing: 0) {
                    Text(controller.phase.title).font(.system(size: 12, weight: .semibold))
                    Text("\(WhisperModel.named(controller.config.model).name) · \(LanguageOption.named(controller.config.language).name)")
                        .font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer(minLength: 0)
                IconButton(symbol: "gearshape", help: "Einstellungen (⌘,)", size: 26) { openSettings() }
            }
            .padding(.horizontal, 6)
        }
    }
}
