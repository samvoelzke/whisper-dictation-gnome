import SwiftUI

/// One row: a recording on the hub, or one still waiting on the phone.
struct LibraryEntry: Identifiable, Hashable {
    var id: String
    var title: String
    var created: Date
    var duration: Double
    var kind: RecordingKind?
    var folder: String?
    var stage: RecordingStage
    var summary: String?
    var openTasks: Int
    var route: LibraryRoute
    var uploadProgress: Double?
}

enum LibraryFilter: String, CaseIterable, Identifiable {
    case all, meeting, vorlesung, memo, untranscribed
    var id: String { rawValue }
    var title: String {
        switch self {
        case .all: "Alle"
        case .meeting: "Meetings"
        case .vorlesung: "Vorlesungen"
        case .memo: "Sprachmemos"
        case .untranscribed: "Nicht transkribiert"
        }
    }
    var kind: RecordingKind? { RecordingKind(rawValue: rawValue) }
}

/// "Transkripte" tab.
struct LibraryView: View {
    @State private var app = AppModel.shared

    var body: some View {
        @Bindable var app = app
        NavigationStack(path: $app.libraryPath) {
            RecordingList(folder: nil)
                .navigationDestination(for: LibraryRoute.self) { route in
                    switch route {
                    case .hub(let base): RecordingDetailView(base: base)
                    case .local(let id): LocalRecordingView(id: id)
                    case .folder(let path): RecordingList(folder: path)
                    }
                }
        }
    }
}

/// The list of recordings – all, or one folder (with its subfolders).
struct RecordingList: View {
    let folder: String?
    @State private var library = LibraryStore.shared
    @State private var queue = UploadQueue.shared
    @State private var connection = HubConnection.shared
    @State private var app = AppModel.shared
    @State private var search = ""
    @State private var filter: LibraryFilter = .all
    @State private var deleting: LibraryEntry?
    @State private var renaming: LibraryEntry?
    @State private var newTitle = ""
    @State private var moving: LibraryEntry?

    var body: some View {
        let entries = filtered
        List {
            if search.isEmpty && filter == .all && !subfolders.isEmpty {
                Section {
                    ForEach(subfolders, id: \.self) { path in
                        NavigationLink(value: LibraryRoute.folder(path)) {
                            HStack {
                                Label(path.split(separator: "/").last.map(String.init) ?? path, systemImage: "folder")
                                Spacer()
                                Text("\(count(in: path))").foregroundStyle(.secondary)
                            }
                        }
                    }
                }
            }
            if entries.isEmpty {
                emptyState.listRowSeparator(.hidden)
            }
            ForEach(grouped(entries), id: \.title) { group in
                Section {
                    ForEach(group.entries) { entry in
                        NavigationLink(value: entry.route) { LibraryRow(entry: entry) }
                            .swipeActions(edge: .trailing) {
                                Button("Löschen", systemImage: "trash") { deleting = entry }.tint(.red)
                            }
                            .contextMenu { menu(entry) }
                    }
                } header: {
                    Text(group.title)
                }
            }
        }
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    Picker("Filter", selection: $filter.animation()) {
                        ForEach(LibraryFilter.allCases) { Text($0.title).tag($0) }
                    }
                } label: {
                    Image(systemName: filter == .all ? "line.3.horizontal.decrease" : "line.3.horizontal.decrease.circle.fill")
                }
                .accessibilityLabel("Filter: \(filter.title)")
            }
        }
        .listStyle(.plain)
        .navigationTitle(folder.map { $0.split(separator: "/").last.map(String.init) ?? $0 } ?? "Transkripte")
        .searchable(text: $search, prompt: "Titel, Zusammenfassung, Transkript")
        .refreshable {
            await connection.refresh()
            await library.refreshNow()
            queue.retryNow()
        }
        .animation(.snappy, value: entries.map(\.id))
        .confirmationDialog(deleteTitle, isPresented: .init(get: { deleting != nil }, set: { if !$0 { deleting = nil } }),
                            titleVisibility: .visible, presenting: deleting) { entry in
            Button("Löschen", role: .destructive) { delete(entry) }
        } message: { entry in
            switch entry.route {
            case .local: Text("Die Aufnahme ist noch nicht hochgeladen und wird vom iPhone gelöscht.")
            default: Text("Audio, Transkript, Notizen und Aufgaben werden auf dem Heimserver gelöscht – für alle Geräte.")
            }
        }
        .alert("Titel ändern", isPresented: .init(get: { renaming != nil }, set: { if !$0 { renaming = nil } })) {
            TextField("Titel", text: $newTitle)
            Button("Abbrechen", role: .cancel) {}
            Button("Speichern") { if let e = renaming, case .hub(let base) = e.route { RecordingActions.rename(base, to: newTitle) } }
        } message: { Text("Neuer Titel der Aufnahme:") }
        .sheet(item: $moving) { entry in
            if case .hub(let base) = entry.route { FolderPicker(base: base, current: entry.folder) }
        }
    }

    @ViewBuilder private func menu(_ entry: LibraryEntry) -> some View {
        if case .hub = entry.route {
            Button("Titel ändern …", systemImage: "pencil") { newTitle = entry.title; renaming = entry }
            Button("In Ordner verschieben …", systemImage: "folder") { moving = entry }
        }
        Button("Löschen …", systemImage: "trash", role: .destructive) { deleting = entry }
    }

    private var deleteTitle: String {
        if case .local = deleting?.route { return "Aufnahme löschen?" }
        return "Vom Heimserver löschen?"
    }

    @ViewBuilder private var emptyState: some View {
        if !connection.isPaired && library.recordings.isEmpty && queue.items.isEmpty {
            ContentUnavailableView {
                Label("Noch nicht gekoppelt", systemImage: "server.rack")
            } description: {
                Text("Kopple das iPhone mit deinem Heimserver, um deine Transkripte zu sehen.")
            } actions: {
                Button("Jetzt koppeln") { app.pairing = PairingRequest() }.buttonStyle(.glassProminent)
            }
        } else if !search.isEmpty {
            ContentUnavailableView.search(text: search)
        } else if filter != .all {
            ContentUnavailableView("Keine passenden Aufnahmen", systemImage: "line.3.horizontal.decrease",
                                   description: Text("Ändere den Filter oder die Suche."))
        } else {
            ContentUnavailableView("Noch keine Aufnahmen", systemImage: "waveform",
                                   description: Text("Was du aufnimmst, landet hier – transkribiert und zusammengefasst."))
        }
    }

    // MARK: Data

    private var allEntries: [LibraryEntry] {
        var out: [LibraryEntry] = []
        let hubBases = Set(library.recordings.map(\.base))
        if folder == nil {
            for item in queue.items where item.base == nil || !hubBases.contains(item.base!) {
                out.append(LibraryEntry(id: item.id.uuidString, title: item.title, created: item.createdDate, duration: item.duration,
                                        kind: nil, folder: nil, stage: queue.stage(item), summary: item.lastError, openTasks: 0,
                                        route: .local(item.id), uploadProgress: queue.progress[item.id]))
            }
        }
        for rec in library.recordings {
            if let folder, !(rec.meta.folder == folder || (rec.meta.folder ?? "").hasPrefix(folder + "/")) { continue }
            out.append(LibraryEntry(id: rec.base, title: rec.title, created: rec.created, duration: rec.meta.durationSeconds,
                                    kind: rec.meta.kind, folder: rec.meta.folder, stage: rec.stage, summary: rec.summary,
                                    openTasks: rec.openTasks, route: .hub(rec.base)))
        }
        return out.sorted { $0.created > $1.created }
    }

    private var filtered: [LibraryEntry] {
        let q = search.trimmingCharacters(in: .whitespaces).lowercased()
        return allEntries.filter { e in
            switch filter {
            case .all: break
            case .untranscribed: if e.stage == .done { return false }
            default: if e.kind != filter.kind { return false }
            }
            guard !q.isEmpty else { return true }
            if case .hub(let base) = e.route, let text = library.searchText[base] { return text.contains(q) }
            return e.title.lowercased().contains(q)
        }
    }

    /// Direct subfolders of the current folder.
    private var subfolders: [String] {
        var set = Set<String>()
        for rec in library.recordings {
            guard let f = rec.meta.folder?.trimmingCharacters(in: CharacterSet(charactersIn: "/ ")), !f.isEmpty else { continue }
            let parts = f.split(separator: "/").map(String.init)
            if let folder {
                let base = folder.split(separator: "/").map(String.init)
                guard parts.count > base.count, Array(parts.prefix(base.count)) == base else { continue }
                set.insert((base + [parts[base.count]]).joined(separator: "/"))
            } else {
                set.insert(parts[0])
            }
        }
        return set.sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
    }

    private func count(in path: String) -> Int {
        library.recordings.filter { $0.meta.folder == path || ($0.meta.folder ?? "").hasPrefix(path + "/") }.count
    }

    private struct Group { var title: String; var entries: [LibraryEntry] }

    private func grouped(_ entries: [LibraryEntry]) -> [Group] {
        var groups: [Group] = []
        for e in entries {
            let title = Format.group(e.created)
            if groups.last?.title == title { groups[groups.count - 1].entries.append(e) }
            else { groups.append(Group(title: title, entries: [e])) }
        }
        return groups
    }

    private func delete(_ entry: LibraryEntry) {
        switch entry.route {
        case .local(let id): queue.remove(id)
        case .hub(let base): RecordingActions.delete(base)
        case .folder: break
        }
        deleting = nil
    }
}

struct LibraryRow: View {
    let entry: LibraryEntry

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(entry.title).font(.headline).lineLimit(2)
            Text(secondary)
                .font(.subheadline).foregroundStyle(.secondary).monospacedDigit().lineLimit(1)
        }
        .padding(.vertical, 4)
        .accessibilityElement(children: .combine)
    }

    private var secondary: String {
        var bits = [Format.time(entry.created)]
        if entry.duration > 0 { bits.append(Format.short(entry.duration)) }
        switch entry.stage {
        case .done: if let kind = entry.kind { bits.append(kind.title) }
        case .uploading: bits.append(entry.uploadProgress.map { "lädt hoch · \(Int($0 * 100)) %" } ?? "lädt hoch")
        default: bits.append(entry.stage.label)
        }
        if entry.openTasks > 0 { bits.append("\(entry.openTasks) offen") }
        return bits.joined(separator: " · ")
    }
}

/// Shared write actions for a hub recording (meta via If-Match, jobs).
enum RecordingActions {
    static func rename(_ base: String, to title: String) {
        let t = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return }
        Task {
            do {
                try await LibraryStore.shared.updateJSON("recordings/\(base).meta.json") { meta in
                    meta["title"] = String(t.prefix(120))
                    meta["title_source"] = "user"
                }
                AppModel.shared.show("Umbenannt ✓")
            } catch { AppModel.shared.show("Umbenennen fehlgeschlagen: \(error.localizedDescription)") }
        }
    }

    static func move(_ base: String, to folder: String) {
        let n = folder.split(separator: "/").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }.joined(separator: "/")
        Task {
            do {
                try await LibraryStore.shared.updateJSON("recordings/\(base).meta.json") { meta in
                    if n.isEmpty { meta.removeValue(forKey: "folder") } else { meta["folder"] = n }
                    meta["folder_source"] = "user"
                }
                AppModel.shared.show(n.isEmpty ? "Aus dem Ordner genommen ✓" : "Verschoben nach „\(n.replacingOccurrences(of: "/", with: " › "))“ ✓")
            } catch { AppModel.shared.show("Verschieben fehlgeschlagen: \(error.localizedDescription)") }
        }
    }

    static func enqueue(_ kind: String, _ base: String, done: String) {
        Task {
            do {
                _ = try await HubConnection.shared.client().enqueue(kind: kind, base: base, params: [:])
                AppModel.shared.show(done)
            } catch { AppModel.shared.show("Fehlgeschlagen: \(error.localizedDescription)") }
        }
    }

    static func delete(_ base: String) {
        Task {
            do { try await LibraryStore.shared.deleteRecording(base); AppModel.shared.show("Gelöscht") }
            catch { AppModel.shared.show("Löschen fehlgeschlagen: \(error.localizedDescription)") }
        }
    }
}

/// "In Ordner verschieben".
struct FolderPicker: View {
    let base: String
    let current: String?
    @State private var library = LibraryStore.shared
    @State private var newFolder = ""
    @Environment(\.dismiss) private var dismiss

    private var folders: [String] {
        var set = Set<String>()
        for r in library.recordings {
            guard let f = r.meta.folder, !f.isEmpty else { continue }
            var parts = f.split(separator: "/").map(String.init)
            while !parts.isEmpty { set.insert(parts.joined(separator: "/")); parts.removeLast() }
        }
        return set.sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    TextField("Neuer Ordner (Unterordner mit „/“)", text: $newFolder)
                        .onSubmit { choose(newFolder) }
                }
                Section {
                    Button { choose("") } label: { row("Ohne Ordner", symbol: "tray", selected: (current ?? "").isEmpty) }
                    ForEach(folders, id: \.self) { f in
                        Button { choose(f) } label: { row(f.replacingOccurrences(of: "/", with: " › "), symbol: "folder", selected: current == f) }
                    }
                }
            }
            .navigationTitle("In Ordner verschieben")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Abbrechen") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Sichern") { choose(newFolder) }.disabled(newFolder.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }
        }
        .presentationDetents([.medium, .large])
    }

    private func row(_ title: String, symbol: String, selected: Bool) -> some View {
        HStack {
            Label(title, systemImage: symbol)
            Spacer()
            if selected { Image(systemName: "checkmark").foregroundStyle(.tint) }
        }
        .foregroundStyle(.primary)
    }

    private func choose(_ folder: String) {
        RecordingActions.move(base, to: folder)
        dismiss()
    }
}

/// A recording that is (still) only on the phone.
struct LocalRecordingView: View {
    let id: UUID
    @State private var queue = UploadQueue.shared
    @State private var library = LibraryStore.shared
    @State private var player = PlayerModel()

    var body: some View {
        if let item = queue.items.first(where: { $0.id == id }) {
            List {
                Section {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(item.title).font(.title2.bold())
                        Text("\(Format.dayAndTime(item.createdDate)) · \(Format.duration(item.duration))").foregroundStyle(.secondary)
                        StageView(stage: queue.stage(item), progress: queue.progress[item.id]).padding(.top, 4)
                    }
                    .padding(.vertical, 6)
                }
                Section {
                    if item.state == .local {
                        Button("Jetzt hochladen", systemImage: "arrow.up.circle") { queue.retryNow() }
                    }
                    if let error = item.lastError {
                        Label(error, systemImage: "exclamationmark.triangle").foregroundStyle(.red).font(.footnote)
                    }
                } footer: {
                    Text("Die Aufnahme wird automatisch hochgeladen, sobald der Heimserver im WLAN oder über das VPN erreichbar ist. Danach wird sie dort transkribiert.")
                }
            }
            .navigationTitle("Aufnahme")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar(.hidden, for: .tabBar)
            .safeAreaInset(edge: .bottom) {
                if !item.audioDeleted {
                    PlayerBar(player: player, fallbackDuration: item.duration).padding(.horizontal, 12).padding(.bottom, 6)
                }
            }
            .onAppear { player.load { item.fileURL } }
            .onDisappear { player.stop() }
        } else {
            ContentUnavailableView("Aufnahme nicht mehr vorhanden", systemImage: "waveform")
        }
    }
}
