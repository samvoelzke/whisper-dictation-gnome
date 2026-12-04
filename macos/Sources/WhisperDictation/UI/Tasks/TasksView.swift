import SwiftUI

enum Priority {
    static let all: [(String, String)] = [("hoch", "Sehr wichtig"), ("mittel", "Wichtig"), ("niedrig", "Nice to have")]
    static func label(_ p: String) -> String { all.first { $0.0 == p }?.1 ?? "Wichtig" }
    static func color(_ p: String) -> Color {
        switch p {
        case "hoch": Color(nsColor: .systemRed)
        case "niedrig": Color(nsColor: .tertiaryLabelColor)
        default: Color(nsColor: .systemOrange)
        }
    }
}

extension TaskStore.DueStyle {
    var color: Color? {
        switch self {
        case .over: Color(nsColor: .systemRed)
        case .today: Color(nsColor: .systemOrange)
        default: nil
        }
    }
}

/// "Aufgaben" page.
struct TasksView: View {
    @State private var store = TaskStore.shared
    @State private var showDone = false
    @State private var newText = ""
    @State private var newPriority = "mittel"
    @State private var toast: Toast?
    @State private var openTask: TaskRef?
    @State private var paste = false
    @State private var pasteNow = false

    private var mine: [TaskRef] { store.items.filter(\.task.isMine).sorted { $0.created > $1.created } }

    private var subtitle: String {
        let open = mine.filter { !$0.task.isDone }
        if !open.isEmpty {
            let k = Set(open.map { "\($0.source.rawValue):\($0.ref)" }).count
            return "\(open.count) offen · aus \(k) Quelle\(k == 1 ? "" : "n")"
        }
        return mine.isEmpty ? "Eigene Aufgaben eintippen oder eine Mail einfügen" : "Alles erledigt"
    }

    private struct Section: Identifiable { let title: String; let symbol: String?; let color: Color?; let items: [TaskRef]; var id: String { title } }

    private var sections: [Section] {
        let open = mine.filter { !$0.task.isDone }
        let iso = DateFormatter(); iso.dateFormat = "yyyy-MM-dd"
        let soonLimit = iso.string(from: Calendar.current.date(byAdding: .day, value: 7, to: .now)!)
        let soon = open.filter { !($0.task.dueDate ?? "").isEmpty && $0.task.dueDate! <= soonLimit }
            .sorted { (($0.task.dueDate ?? ""), $0.task.order ?? 999) < (($1.task.dueDate ?? ""), $1.task.order ?? 999) }
        let soonIDs = Set(soon.map(\.id))
        var out: [Section] = []
        if !soon.isEmpty { out.append(Section(title: "Bald fällig", symbol: "alarm", color: nil, items: soon)) }
        for (p, label) in Priority.all {
            let items = open.filter { !soonIDs.contains($0.id) && $0.task.prio == p }.sorted {
                let a = ($0.task.order.flatMap { $0 > 0 ? $0 : nil } ?? 999, ($0.task.dueDate ?? "").isEmpty ? "9999" : $0.task.dueDate!)
                let b = ($1.task.order.flatMap { $0 > 0 ? $0 : nil } ?? 999, ($1.task.dueDate ?? "").isEmpty ? "9999" : $1.task.dueDate!)
                return a != b ? a < b : $0.created > $1.created
            }
            if !items.isEmpty { out.append(Section(title: label, symbol: nil, color: Priority.color(p), items: items)) }
        }
        let done = mine.filter(\.task.isDone)
        if showDone && !done.isEmpty { out.append(Section(title: "Erledigt", symbol: nil, color: nil, items: done)) }
        return out
    }

    var body: some View {
        Page(maxWidth: 900) {
            PageHeader(title: "Aufgaben", subtitle: subtitle) {
                HStack(spacing: 8) {
                    Chip(title: "Erledigte", symbol: "checkmark", selected: showDone) { withAnimation(.snappy) { showDone.toggle() } }
                        .help("Erledigte Aufgaben zeigen")
                    Button { pasteNow = false; paste = true } label: { Label("Mail einfügen", systemImage: "envelope") }
                        .buttonStyle(.pill)
                        .help("E-Mail, Nachricht oder Screenshot einfügen: die KI sortiert die Aufgaben heraus (auch ⌘V auf dieser Seite)")
                }
            }
            quickAdd
            if mine.isEmpty {
                EmptyState(symbol: "checklist", title: "Noch keine Aufgaben",
                           message: "Aufgaben entstehen automatisch aus Meetings – oder du tippst sie oben ein oder fügst eine Mail ein.")
            }
            ForEach(sections) { section in
                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 7) {
                        if let symbol = section.symbol { Image(systemName: symbol).font(.system(size: 11, weight: .bold)).foregroundStyle(.orange) }
                        else if let color = section.color { Circle().fill(color).frame(width: 7, height: 7) }
                        SectionLabel(text: section.title, count: section.items.count)
                    }
                    RowGroup {
                        ForEach(section.items) { ref in
                            TaskRow(ref: ref, toast: $toast) { openTask = ref }
                        }
                    }
                }
            }
        }
        .toast($toast)
        .onAppear { store.reload() }
        .onPasteCommand(of: [.image, .png, .tiff, .plainText]) { _ in pasteNow = true; paste = true }
        .sheet(isPresented: $paste) {
            PasteSheet(pasteNow: pasteNow) { result in toast = Toast(text: result.toastText) }
        }
        .sheet(item: $openTask) { ref in TaskSheet(initial: ref) }
    }

    private var quickAdd: some View {
        HStack(spacing: 12) {
            Image(systemName: "plus").font(.system(size: 13, weight: .semibold)).foregroundStyle(Theme.accent)
                .frame(width: 19)
            TextField("Neue Aufgabe …", text: $newText).textFieldStyle(.plain).font(.system(size: 14)).onSubmit(add)
            Menu {
                Picker("Wichtigkeit", selection: $newPriority) {
                    ForEach(Priority.all, id: \.0) { Text($0.1).tag($0.0) }
                }
                .pickerStyle(.inline)
            } label: {
                HStack(spacing: 5) {
                    Circle().fill(Priority.color(newPriority)).frame(width: 7, height: 7)
                    Text(Priority.label(newPriority)).font(.system(size: 12, weight: .medium))
                    Image(systemName: "chevron.up.chevron.down").font(.system(size: 8, weight: .bold)).foregroundStyle(.tertiary)
                }
                .padding(.horizontal, 10).frame(height: 26)
                .background(Theme.subtle, in: .capsule)
                .contentShape(.capsule)
            }
            .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
            SendButton(enabled: !newText.trimmingCharacters(in: .whitespaces).isEmpty, action: add)
                .help("Hinzufügen (Enter)")
        }
        .padding(.leading, 16).padding(.trailing, 8).frame(height: 48)
        .cardStyle()
    }

    private func add() {
        guard !newText.trimmingCharacters(in: .whitespaces).isEmpty else { return }
        store.addManual(newText, priority: newPriority)
        newText = ""
    }
}

struct TaskRow: View {
    let ref: TaskRef
    @Binding var toast: Toast?
    let open: () -> Void
    @Environment(AppState.self) private var appState
    @State private var inbox: String?
    @State private var hovering = false
    @State private var justDone = false

    var body: some View {
        let (dueText, dueStyle) = TaskStore.dueInfo(ref.task)
        let done = ref.task.isDone || justDone
        HStack(spacing: 13) {
            CheckCircle(done: done, tint: ref.task.isDone ? .secondary : Theme.accent) {
                let target = !ref.task.isDone
                justDone = target
                Task {
                    try? await Task.sleep(for: .milliseconds(320))
                    toast = TaskStore.shared.setDone(ref, target)
                    justDone = false
                }
            }
            Button(action: open) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(ref.task.task).font(.system(size: 14, weight: .medium))
                        .strikethrough(done, color: .secondary)
                        .foregroundStyle(done ? .secondary : .primary)
                    HStack(spacing: 0) {
                        Text([ref.sourceLabel, ref.task.from.flatMap { $0.isEmpty ? nil : "von \($0)" }].compactMap { $0 }.joined(separator: " · "))
                            .foregroundStyle(.secondary)
                        if !dueText.isEmpty {
                            Text(" · ").foregroundStyle(.secondary)
                            Text(dueText).foregroundStyle(dueStyle.color ?? .secondary).fontWeight(dueStyle.color != nil ? .semibold : .regular)
                        }
                    }
                    .font(.system(size: 12)).lineLimit(1)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .help("Details und KI zu dieser Aufgabe")
            if let order = ref.task.order, order > 0, !ref.task.isDone {
                Text("#\(order)").font(.system(size: 11, weight: .bold).monospacedDigit())
                    .padding(.horizontal, 7).padding(.vertical, 2)
                    .background(Theme.accent.opacity(0.12), in: .capsule).foregroundStyle(Theme.accent)
                    .help("Reihenfolge laut Auftraggeber")
            }
            switch ref.source {
            case .manual:
                IconButton(symbol: "trash", help: "Aufgabe löschen") { toast = TaskStore.shared.deleteManual(ref) }
                    .opacity(hovering ? 1 : 0)
            case .recording:
                IconButton(symbol: "waveform", help: "Aufnahme öffnen") { appState.openRecording(ref.ref) }
                    .opacity(hovering ? 1 : 0.6)
            case .inbox:
                IconButton(symbol: "envelope", help: "Nachricht ansehen") { inbox = ref.ref }
                    .opacity(hovering ? 1 : 0.6)
            }
        }
        .padding(.horizontal, 16).padding(.vertical, 12)
        .background(hovering ? Color.primary.opacity(0.03) : .clear)
        .onHover { h in withAnimation(.easeOut(duration: 0.12)) { hovering = h } }
        .sheet(item: Binding(get: { inbox.map { InboxRef(id: $0) } }, set: { inbox = $0?.id })) { InboxItemSheet(id: $0.id) }
    }
}

struct InboxRef: Identifiable { let id: String }

/// "Mail oder To-do-Liste einfügen".
struct PasteSheet: View {
    let pasteNow: Bool
    let onDone: (InboxResult) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var text = ""
    @State private var image: URL?
    @State private var status = ""
    @State private var running = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                IconTile(symbol: "envelope.badge", size: 32)
                Text("Mail oder To-do-Liste einfügen").font(.system(size: 18, weight: .bold))
            }
            Text(LLMClient.current.provider == .claude
                 ? "Füge eine E-Mail oder Nachricht ein: Text oder Screenshot (⌘V). Die KI gleicht sie mit deinen Aufgaben ab: Neues kommt dazu, Bekanntes bekommt Frist und Reihenfolge."
                 : "Füge eine E-Mail oder Nachricht ein: Text oder Screenshot (⌘V). Screenshots liest die Texterkennung des Mac. Die KI gleicht alles mit deinen Aufgaben ab.")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if let image, let ns = NSImage(contentsOf: image) {
                Image(nsImage: ns).resizable().scaledToFit().frame(maxHeight: 220).frame(maxWidth: .infinity)
                    .cardStyle()
                    .overlay(alignment: .topTrailing) {
                        Button { self.image = nil } label: { Image(systemName: "xmark.circle.fill").font(.title3) }
                            .buttonStyle(.plain).padding(8).help("Bild entfernen")
                    }
            }
            TextEditor(text: $text)
                .font(.system(size: 13.5))
                .scrollContentBackground(.hidden)
                .padding(12)
                .frame(minHeight: 180)
                .wellStyle(cornerRadius: 12)
                .onPasteCommand(of: [.image, .png, .tiff, .plainText]) { _ in pasteFromClipboard(textFallback: true) }
            HStack {
                Text(status).font(.callout).foregroundStyle(.secondary).lineLimit(2)
                Spacer()
                Button("Abbrechen") { dismiss() }.buttonStyle(.soft).keyboardShortcut(.cancelAction)
                Button(action: run) {
                    if running { ProgressView().controlSize(.mini).tint(.white) }
                    Label("Aufgaben herausholen", systemImage: "sparkles")
                }
                .buttonStyle(.pill).keyboardShortcut(.defaultAction).disabled(running)
            }
        }
        .padding(26)
        .frame(width: 640, height: 600)
        .background(Theme.surface)
        .onAppear { if pasteNow { pasteFromClipboard(textFallback: true) } }
    }

    private func pasteFromClipboard(textFallback: Bool) {
        let pb = NSPasteboard.general
        if let img = NSImage(pasteboard: pb), pb.availableType(from: [.png, .tiff]) != nil,
           let tiff = img.tiffRepresentation, let rep = NSBitmapImageRep(data: tiff), let png = rep.representation(using: .png, properties: [:]) {
            let url = FileManager.default.temporaryDirectory.appending(path: "whisper-paste-\(Int(Date().timeIntervalSince1970)).png")
            do { try png.write(to: url); image = url; status = "Screenshot übernommen." }
            catch { status = "Bild nicht lesbar: \(error.localizedDescription)" }
        } else if textFallback, let s = pb.string(forType: .string) {
            text += s
        }
    }

    private func run() {
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || image != nil else { status = "Erst Text oder Screenshot einfügen."; return }
        running = true
        status = "Die KI liest die Nachricht …"
        Task {
            do {
                let result = try await TaskStore.shared.inboxAdd(text: text, image: image)
                onDone(result)
                dismiss()
            } catch {
                status = "Fehler: \(error.localizedDescription)"
                running = false
            }
        }
    }
}

struct InboxItemSheet: View {
    let id: String
    @Environment(\.dismiss) private var dismiss

    static func dueLabel(_ e: InboxListEntry) -> String {
        var t = TaskItem(task: e.task)
        t.dueDate = e.dueDate
        return TaskStore.dueInfo(t).0
    }

    var body: some View {
        let item = TaskStore.readInbox(id)
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                IconTile(symbol: "envelope", size: 32)
                Text(item?.title ?? "Nachricht").font(.system(size: 18, weight: .bold)).lineLimit(2)
                Spacer()
                Button("Fertig") { dismiss() }.buttonStyle(.pill).keyboardShortcut(.defaultAction)
            }
            .padding(20)
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    if let item {
                        Text(DateBuckets.short(RecordingLibrary.parseCreated(item.created))).font(.caption).foregroundStyle(.secondary)
                        if !item.image.isEmpty, let img = NSImage(contentsOf: AppPaths.inbox.appending(path: item.image)) {
                            Image(nsImage: img).resizable().scaledToFit().frame(maxHeight: 320).cardStyle()
                        }
                        Text(item.text.isEmpty ? item.imageText : item.text).textSelection(.enabled).font(.system(size: 13.5))
                        if !item.summary.isEmpty {
                            Text(item.summary).font(.system(size: 13.5)).padding(14).frame(maxWidth: .infinity, alignment: .leading)
                                .background(Theme.accent.opacity(0.08), in: .rect(cornerRadius: 12, style: .continuous))
                        }
                        if !item.list.isEmpty {
                            Text("Reihenfolge").font(.headline)
                            ForEach(Array(item.list.enumerated()), id: \.offset) { n, e in
                                let due = Self.dueLabel(e)
                                Text("\(e.order.flatMap { $0 > 0 ? $0 : nil } ?? n + 1). \(e.task)\(due.isEmpty ? "" : "  ·  \(due)")  ·  \(e.status == "bekannt" ? "war schon bekannt" : "neu")")
                            }
                        } else if !item.tasks.isEmpty {
                            Text("Erkannte Aufgaben").font(.headline)
                            ForEach(Array(item.tasks.enumerated()), id: \.offset) { _, t in Text((t.isDone ? "✓ " : "• ") + t.task) }
                        }
                    }
                }
                .padding(.horizontal, 20).padding(.bottom, 20)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .frame(width: 680, height: 680)
        .background(Theme.surface)
    }
}
