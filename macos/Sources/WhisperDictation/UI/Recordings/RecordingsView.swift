import SwiftUI
import UniformTypeIdentifiers

/// "Aufnahmen" – library list grouped by date, live recording card, import, folders.
struct RecordingsView: View {
    @Environment(AppState.self) private var appState
    @Environment(RecorderController.self) private var recorder
    @State private var search = ""
    @State private var filter: Filter = .all
    @State private var showOptions = false
    @State private var importing = false
    @State private var dropTargeted = false

    enum Filter: Hashable, CaseIterable {
        case all, meetings, lectures, memos, untranscribed
        var title: String {
            switch self {
            case .all: "Alle"
            case .meetings: "Meetings"
            case .lectures: "Vorlesungen"
            case .memos: "Sprachmemos"
            case .untranscribed: "Nicht transkribiert"
            }
        }
    }

    var body: some View {
        @Bindable var appState = appState
        NavigationStack(path: $appState.recordingPath) {
            list
                .navigationDestination(for: String.self) { base in RecordingDetailView(base: base) }
        }
        .fileImporter(isPresented: $importing, allowedContentTypes: [.audio, .movie, .audiovisualContent],
                      allowsMultipleSelection: true) { result in
            if case .success(let urls) = result { recorder.importFiles(urls) }
        }
        .onDrop(of: [.fileURL], isTargeted: $dropTargeted) { providers in
            Task {
                var urls: [URL] = []
                for p in providers {
                    if let url = try? await p.loadItem(forTypeIdentifier: UTType.fileURL.identifier) as? URL { urls.append(url) }
                    else if let data = try? await p.loadItem(forTypeIdentifier: UTType.fileURL.identifier) as? Data,
                            let url = URL(dataRepresentation: data, relativeTo: nil) { urls.append(url) }
                }
                recorder.importFiles(urls)
            }
            return true
        }
        .overlay {
            if dropTargeted {
                RoundedRectangle(cornerRadius: 20, style: .continuous)
                    .strokeBorder(Theme.accent, style: StrokeStyle(lineWidth: 2, dash: [7, 6]))
                    .background(Theme.accent.opacity(0.06), in: .rect(cornerRadius: 20, style: .continuous))
                    .overlay {
                        VStack(spacing: 10) {
                            IconTile(symbol: "square.and.arrow.down", size: 52)
                            Text("Loslassen zum Importieren").font(.system(size: 15, weight: .semibold))
                        }
                    }
                    .padding(14)
                    .allowsHitTesting(false)
            }
        }
        .sheet(isPresented: $showOptions) { RecorderOptionsSheet() }
        .onAppear { recorder.library.reload() }
    }

    private var headerActions: some View {
        HStack(spacing: 6) {
            Button { importing = true } label: { Label("Importieren", systemImage: "square.and.arrow.down") }
                .buttonStyle(PillButtonStyle(kind: .soft, size: .small))
                .help("Audio/Video importieren und transkribieren — oder Datei einfach aufs Fenster ziehen")
            Menu {
                Button("Alle einordnen (Art, Titel, Ordner)", systemImage: "wand.and.stars") { recorder.organizeAll() }
                Button("Sprecher in allen Aufnahmen neu erkennen", systemImage: "person.2.wave.2") { recorder.rediarizeAll() }
                    .disabled(!recorder.config.speakerEnabled)
                Divider()
                Button("Aufnahme-Optionen …", systemImage: "slider.horizontal.3") { showOptions = true }
            } label: {
                Image(systemName: "ellipsis").font(.system(size: 13, weight: .semibold))
                    .frame(width: 28, height: 26)
                    .background(Theme.surface, in: .capsule)
                    .overlay(Capsule().strokeBorder(Theme.hairline, lineWidth: 0.5))
            }
            .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
            .help("Für alle Aufnahmen: einordnen oder Sprecher neu erkennen · Optionen")
        }
    }

    // MARK: List

    private var folder: String? { appState.selection.folderPath }

    private var visible: [Recording] {
        recorder.library.recordings.filter { r in
            if let folder, !(r.meta.folder == folder || (r.meta.folder ?? "").hasPrefix(folder + "/")) { return false }
            if !search.isEmpty && !r.displayTitle.localizedCaseInsensitiveContains(search) { return false }
            switch filter {
            case .all: return true
            case .meetings: return r.meta.kind == .meeting
            case .lectures: return r.meta.kind == .vorlesung
            case .memos: return r.meta.kind == .memo
            case .untranscribed: return !r.transcribed
            }
        }
    }

    private var subtitle: String {
        let all = recorder.library.recordings
        let items = visible
        let whereText = folder.map { "Ordner " + $0.replacingOccurrences(of: "/", with: " › ") + " · " } ?? ""
        if all.isEmpty { return "Calls, Vorlesungen und Meetings – transkribiert und zusammengefasst" }
        if items.isEmpty { return whereText + "keine passenden Aufnahmen" }
        let total = items.reduce(0) { $0 + $1.meta.durationSeconds }
        let h = Int(total) / 3600, m = (Int(total) % 3600) / 60
        let span = h > 0 ? "\(h) Std. \(m) Min." : "\(m) Min."
        return "\(whereText)\(items.count) Aufnahme\(items.count == 1 ? "" : "n") · \(span)"
    }

    private var list: some View {
        Page(maxWidth: 900) {
            PageHeader(title: folder.map { $0.split(separator: "/").last.map(String.init) ?? $0 } ?? "Aufnahmen", subtitle: subtitle) {
                headerActions
            }
            if recorder.isRecording { LiveRecordingCard() }
            if recorder.library.recordings.isEmpty && !recorder.isRecording {
                EmptyState(symbol: "waveform", title: "Noch keine Aufnahmen",
                           message: "Starte eine Aufnahme für Calls, Vorlesungen oder Meetings – sie wird laufend gespeichert. Oder zieh eine Audio- oder Videodatei aufs Fenster.") {
                    HStack(spacing: 8) {
                        Button { recorder.startRecording() } label: { Label("Neue Aufnahme", systemImage: "record.circle") }
                            .buttonStyle(.pill)
                        Button { importing = true } label: { Label("Datei importieren", systemImage: "square.and.arrow.down") }
                            .buttonStyle(.soft)
                    }
                    .padding(.top, 4)
                }
            } else {
                HStack(spacing: 12) {
                    SearchField(prompt: "Aufnahmen durchsuchen", text: $search).frame(width: 240)
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 6) {
                            ForEach(Filter.allCases, id: \.self) { f in
                                Chip(title: f.title, selected: filter == f) { withAnimation(.snappy) { filter = f } }
                            }
                        }
                    }
                }
                if visible.isEmpty {
                    EmptyState(symbol: "line.3.horizontal.decrease", title: "Keine passenden Aufnahmen",
                               message: "Ändere den Filter oder die Suche.")
                }
                ForEach(DateBuckets.group(visible), id: \.title) { group in
                    VStack(alignment: .leading, spacing: 10) {
                        SectionLabel(text: group.title, count: group.items.count)
                        RowGroup {
                            ForEach(group.items) { rec in
                                RecordingRow(recording: rec, currentFolder: folder)
                            }
                        }
                    }
                }
            }
        }
    }
}

// MARK: - Date buckets

enum DateBuckets {
    struct Group { let title: String; var items: [Recording] }

    static let weekdays = ["Sonntag", "Montag", "Dienstag", "Mittwoch", "Donnerstag", "Freitag", "Samstag"]
    static let months = ["Januar", "Februar", "März", "April", "Mai", "Juni", "Juli", "August", "September", "Oktober", "November", "Dezember"]
    static let shortMonths = ["Jan.", "Feb.", "März", "Apr.", "Mai", "Juni", "Juli", "Aug.", "Sep.", "Okt.", "Nov.", "Dez."]

    static func bucket(_ date: Date?) -> String {
        guard let date else { return "Ohne Datum" }
        let cal = Calendar.current
        if cal.isDateInToday(date) { return "Heute" }
        if cal.isDateInYesterday(date) { return "Gestern" }
        let days = cal.dateComponents([.day], from: cal.startOfDay(for: date), to: cal.startOfDay(for: .now)).day ?? 99
        if days >= 2 && days <= 6 { return weekdays[cal.component(.weekday, from: date) - 1] }
        return "\(months[cal.component(.month, from: date) - 1]) \(cal.component(.year, from: date))"
    }

    static func group(_ items: [Recording]) -> [Group] {
        var groups: [Group] = []
        for item in items {
            let title = bucket(item.createdDate)
            if groups.last?.title == title { groups[groups.count - 1].items.append(item) }
            else { groups.append(Group(title: title, items: [item])) }
        }
        return groups
    }

    /// "14:05 Uhr" (last 7 days), "18. Nov." (this year), "18. Nov. 2025".
    static func short(_ date: Date?) -> String {
        guard let date else { return "" }
        let cal = Calendar.current
        let days = cal.dateComponents([.day], from: date, to: .now).day ?? 99
        if days < 7 {
            let f = DateFormatter(); f.dateFormat = "HH:mm"
            return f.string(from: date) + " Uhr"
        }
        let d = "\(cal.component(.day, from: date)). \(shortMonths[cal.component(.month, from: date) - 1])"
        return cal.component(.year, from: date) == cal.component(.year, from: .now) ? d : "\(d) \(cal.component(.year, from: date))"
    }

    static func long(_ date: Date?) -> String {
        guard let date else { return "" }
        let cal = Calendar.current
        let f = DateFormatter(); f.dateFormat = "HH:mm"
        return "\(cal.component(.day, from: date)). \(shortMonths[cal.component(.month, from: date) - 1]) \(cal.component(.year, from: date)), \(f.string(from: date))"
    }
}

// MARK: - Row

struct RecordingRow: View {
    let recording: Recording
    let currentFolder: String?
    @Environment(AppState.self) private var appState
    @Environment(RecorderController.self) private var recorder
    @State private var hovering = false
    @State private var confirmDelete = false
    @State private var folderPopover = false
    private let player = AudioPlayer.shared

    private var isLive: Bool { recorder.active?.base == recording.base }
    private var job: RecordingJob? { recorder.jobs[recording.base] }

    var body: some View {
        HStack(spacing: 13) {
            tile
            Button { appState.openRecording(recording.base) } label: {
                VStack(alignment: .leading, spacing: 3) {
                    Text(recording.displayTitle).font(.system(size: 14, weight: .semibold)).lineLimit(1)
                    TimelineView(.periodic(from: .now, by: 1)) { _ in
                        Text(subtitle).font(.system(size: 12))
                            .foregroundStyle(job != nil || isLive ? AnyShapeStyle(Theme.accent) : AnyShapeStyle(.secondary))
                            .lineLimit(1)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            if !recording.transcribed && job == nil && !isLive && recording.hasAudio {
                Button("Transkribieren") { recorder.transcribe(recording.base) }
                    .buttonStyle(PillButtonStyle(kind: .soft, size: .small))
            }
            if !isLive {
                HStack(spacing: 0) {
                    if recording.hasAudio {
                        IconButton(symbol: player.isCurrent(recording.base) && player.isPlaying ? "stop.fill" : "play.fill",
                                   help: "Anhören") { player.toggle(recording.base) }
                    }
                    IconButton(symbol: "folder", help: "In Ordner verschieben") { folderPopover = true }
                        .popover(isPresented: $folderPopover) {
                            FolderMovePopover(base: recording.base, current: recording.meta.folder) { folderPopover = false }
                        }
                    IconButton(symbol: "trash", help: "Löschen") { confirmDelete = true }
                }
                .opacity(hovering || (player.isCurrent(recording.base) && player.isPlaying) ? 1 : 0)
            }
            Image(systemName: "chevron.right").font(.system(size: 11, weight: .semibold)).foregroundStyle(.tertiary)
        }
        .padding(.horizontal, 14).padding(.vertical, 11)
        .background(hovering ? Color.primary.opacity(0.03) : .clear)
        .onHover { h in withAnimation(.easeOut(duration: 0.12)) { hovering = h } }
        .contextMenu {
            Button("Öffnen") { appState.openRecording(recording.base) }
            if !recording.transcribed && recording.hasAudio { Button("Transkribieren") { recorder.transcribe(recording.base) } }
            Divider()
            Button("Löschen …", role: .destructive) { confirmDelete = true }
        }
        .confirmationDialog("Aufnahme löschen?", isPresented: $confirmDelete) {
            Button("Löschen", role: .destructive) {
                if player.isCurrent(recording.base) { player.stop() }
                recorder.library.delete(recording.base)
                recorder.say("Gelöscht")
            }
        } message: { Text("Audio, Transkript und Notizen werden entfernt.") }
    }

    @ViewBuilder private var tile: some View {
        if job != nil {
            ProgressView().controlSize(.small)
                .frame(width: 34, height: 34)
                .background(Theme.accent.opacity(0.1), in: .rect(cornerRadius: 10, style: .continuous))
        } else {
            let (symbol, color) = Self.style(recording, live: isLive)
            IconTile(symbol: symbol, tint: color, size: 34)
                .help(recording.transcribed ? "" : "Noch nicht transkribiert")
        }
    }

    static func style(_ r: Recording, live: Bool) -> (String, Color) {
        if live { return ("record.circle.fill", Theme.recordRed) }
        if r.transcribed, let kind = r.meta.kind {
            switch kind {
            case .meeting: return (kind.symbol, Color(nsColor: .systemBlue))
            case .vorlesung: return (kind.symbol, Color(nsColor: .systemPurple))
            case .memo: return (kind.symbol, Color(nsColor: .systemOrange))
            }
        }
        if r.summarized { return ("checkmark", Color(nsColor: .systemGreen)) }
        if r.transcribed { return ("waveform", Theme.accent) }
        return ("waveform", .secondary)
    }

    private var subtitle: String {
        if isLive { return "nimmt auf …" }
        if let job { return job.label }
        var parts = [DateBuckets.short(recording.createdDate)]
        if let kind = recording.meta.kind { parts.append(kind.title) }
        if recording.meta.durationSeconds > 0 { parts.append(formatDuration(recording.meta.durationSeconds)) }
        if let f = recording.meta.folder, f != currentFolder { parts.append(f.replacingOccurrences(of: "/", with: " › ")) }
        if !recording.transcribed && job == nil { parts.append("nicht transkribiert") }
        if !recording.hasAudio { parts.append("Audio entfernt") }
        return parts.filter { !$0.isEmpty }.joined(separator: " · ")
    }
}

struct FolderMovePopover: View {
    let base: String
    let current: String?
    let done: () -> Void

    var body: some View {
        let folders = RecordingLibrary.shared.folders
        VStack(alignment: .leading, spacing: 4) {
            Text("In Ordner verschieben").font(.headline).padding(.bottom, 4)
            if folders.isEmpty {
                Text("Noch keine Ordner. Links bei „Ordner“ mit + anlegen.").font(.callout).foregroundStyle(.secondary)
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(folders, id: \.self) { f in
                        let depth = f.split(separator: "/").count - 1
                        Button {
                            RecordingLibrary.shared.setFolder(base, folder: f)
                            RecorderController.shared.say("In „\(f.split(separator: "/").last ?? "")“ verschoben")
                            done()
                        } label: {
                            Label(String(f.split(separator: "/").last ?? ""), systemImage: f == current ? "folder.fill" : "folder")
                                .padding(.leading, CGFloat(depth) * 14)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(.vertical, 4).padding(.horizontal, 6)
                                .background(f == current ? Color.accentColor.opacity(0.15) : .clear, in: .rect(cornerRadius: 6))
                                .contentShape(.rect)
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            .frame(maxHeight: 280)
            if current != nil {
                Divider()
                Button("Aus dem Ordner nehmen") {
                    RecordingLibrary.shared.setFolder(base, folder: "")
                    RecorderController.shared.say("Aus dem Ordner genommen")
                    done()
                }
                .buttonStyle(.borderless)
            }
        }
        .padding(14)
        .frame(width: 280)
    }
}

// MARK: - Live recording card

struct LiveRecordingCard: View {
    @Environment(RecorderController.self) private var recorder
    @State private var title = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack(alignment: .center, spacing: 18) {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 8) {
                        if recorder.paused {
                            Image(systemName: "pause.fill").font(.system(size: 10, weight: .bold)).foregroundStyle(.orange)
                            Text("PAUSIERT").font(.system(size: 10.5, weight: .bold)).tracking(1).foregroundStyle(.orange)
                        } else {
                            PulsingDot(color: Theme.recordRed)
                            Text("AUFNAHME LÄUFT").font(.system(size: 10.5, weight: .bold)).tracking(1).foregroundStyle(Theme.recordRed)
                        }
                        Text("· \(recorder.active?.source.short ?? "") · \(AppPaths.formatBytes(recorder.fileSize))")
                            .font(.system(size: 11.5, weight: .medium)).foregroundStyle(.secondary)
                    }
                    Text(formatClock(recorder.elapsed))
                        .font(.system(size: 44, weight: .semibold, design: .rounded).monospacedDigit())
                        .tracking(-1)
                        .foregroundStyle(recorder.paused ? .secondary : .primary)
                        .contentTransition(.numericText())
                    TextField("Titel der Aufnahme …", text: $title)
                        .textFieldStyle(.plain).font(.system(size: 15, weight: .medium))
                        .onChange(of: title) { _, new in recorder.renameActive(new) }
                }
                Spacer()
                Button { recorder.togglePause() } label: {
                    Image(systemName: recorder.paused ? "play.fill" : "pause.fill").font(.system(size: 17, weight: .semibold))
                        .frame(width: 50, height: 50)
                        .background(Theme.subtle, in: .circle)
                        .overlay(Circle().strokeBorder(Theme.hairline, lineWidth: 0.5))
                }
                .buttonStyle(.plain)
                .help(recorder.paused ? "Fortsetzen" : "Pause")
                Button { recorder.stopRecording() } label: {
                    RoundedRectangle(cornerRadius: 5, style: .continuous).fill(.white).frame(width: 20, height: 20)
                        .frame(width: 64, height: 64)
                        .background(Theme.record, in: .circle)
                        .shadow(color: Theme.recordRed.opacity(0.4), radius: 12, y: 4)
                }
                .buttonStyle(.plain)
                .help("Aufnahme beenden")
            }
            if !recorder.paused && recorder.config.visualizer != .off, let source = recorder.active?.source {
                VStack(alignment: .leading, spacing: 10) {
                    if source != .system { meter("Mikrofon", "mic", recorder.micLevels) }
                    if source != .mic { meter("Systemton", "speaker.wave.2", recorder.systemLevels) }
                }
                .padding(.top, 2)
            }
        }
        .padding(22)
        .cardStyle(cornerRadius: 18)
        .overlay(alignment: .top) {
            Capsule().fill(Theme.record).frame(height: 3).padding(.horizontal, 22)
                .opacity(recorder.paused ? 0 : 1)
        }
        .onAppear { title = recorder.active?.title == "Aufnahme" ? "" : (recorder.active?.title ?? "") }
    }

    private func meter(_ label: String, _ symbol: String, _ levels: [Float]) -> some View {
        HStack(spacing: 12) {
            Label(label, systemImage: symbol).font(.system(size: 11.5, weight: .medium)).foregroundStyle(.secondary)
                .frame(width: 96, alignment: .leading)
            AudioVisualizer(levels: levels, style: recorder.config.visualizer, color: Theme.recordRed).frame(height: 26)
        }
    }
}
