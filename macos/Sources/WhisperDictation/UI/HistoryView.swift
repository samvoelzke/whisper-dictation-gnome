import SwiftUI

/// All dictations: search, day groups, merged duplicates, copy (also raw), edit in workbench, delete.
struct HistoryView: View {
    @Environment(DictationController.self) private var controller
    @Environment(AppState.self) private var appState
    @State private var query = ""
    @State private var confirmClear = false
    @State private var toast: Toast?

    /// Consecutive identical texts collapse into one row with a count.
    struct Group: Identifiable {
        let entries: [DictationEntry]
        var id: UUID { entries[0].id }
        var entry: DictationEntry { entries[0] }
    }

    private var days: [(String, [Group])] {
        let all = controller.history.entries.filter {
            query.isEmpty || $0.text.localizedCaseInsensitiveContains(query) || ($0.appName ?? "").localizedCaseInsensitiveContains(query)
        }
        var groups: [Group] = []
        for entry in all {
            if let last = groups.last, last.entry.text == entry.text,
               Calendar.current.isDate(last.entry.date, inSameDayAs: entry.date) {
                groups[groups.count - 1] = Group(entries: last.entries + [entry])
            } else {
                groups.append(Group(entries: [entry]))
            }
        }
        var order: [String] = []
        var buckets: [String: [Group]] = [:]
        for group in groups {
            let key = Self.dayLabel(group.entry.date)
            if buckets[key] == nil { order.append(key) }
            buckets[key, default: []].append(group)
        }
        return order.map { ($0, buckets[$0] ?? []) }
    }

    static func dayLabel(_ date: Date) -> String {
        let cal = Calendar.current
        if cal.isDateInToday(date) { return "Heute" }
        if cal.isDateInYesterday(date) { return "Gestern" }
        let f = DateFormatter()
        f.locale = Locale(identifier: "de_DE")
        if let days = cal.dateComponents([.day], from: date, to: .now).day, days < 7 {
            f.dateFormat = "EEEE"
        } else {
            f.dateFormat = "LLLL yyyy"
        }
        return f.string(from: date)
    }

    var body: some View {
        Page(maxWidth: 860) {
            PageHeader(title: "Verlauf", subtitle: "\(controller.history.entries.count) Diktate · nur auf diesem Mac gespeichert") {
                Button(role: .destructive) { confirmClear = true } label: { Label("Alles löschen", systemImage: "trash") }
                    .buttonStyle(PillButtonStyle(kind: .danger, size: .small))
                    .disabled(controller.history.entries.isEmpty)
            }
            if controller.history.entries.isEmpty {
                EmptyState(symbol: "waveform", title: "Noch keine Diktate",
                           message: "Tippe zweimal auf \(controller.config.hotkey.label) und sprich los – jedes Diktat landet hier.")
            } else {
                SearchField(prompt: "Diktate durchsuchen", text: $query).frame(maxWidth: 340)
                if days.isEmpty {
                    EmptyState(symbol: "magnifyingglass", title: "Nichts gefunden", message: "Kein Diktat enthält „\(query)“.")
                }
                ForEach(days, id: \.0) { day, groups in
                    VStack(alignment: .leading, spacing: 10) {
                        SectionLabel(text: day, count: groups.count)
                        RowGroup {
                            ForEach(groups) { group in
                                HistoryRow(group: group, onCopy: { toast = Toast(text: "Kopiert") }, onEdit: {
                                    appState.workbenchText = group.entry.text
                                    appState.workbenchOriginal = group.entry.raw ?? group.entry.text
                                    appState.select(.dictate)
                                }, onDelete: {
                                    let removed = group.entries
                                    controller.history.delete(Set(removed.map(\.id)))
                                    toast = Toast(text: "Gelöscht")
                                })
                            }
                        }
                    }
                }
            }
        }
        .toast($toast)
        .confirmationDialog("Gesamten Verlauf löschen?", isPresented: $confirmClear) {
            Button("Alles löschen", role: .destructive) { controller.history.clear() }
        } message: { Text("Das kann nicht rückgängig gemacht werden.") }
    }
}

struct HistoryRow: View {
    let group: HistoryView.Group
    let onCopy: () -> Void
    let onEdit: () -> Void
    let onDelete: () -> Void
    @State private var expanded = false
    @State private var hovering = false

    private var entry: DictationEntry { group.entry }

    var body: some View {
        HStack(alignment: .top, spacing: 14) {
            Text(entry.date.formatted(date: .omitted, time: .shortened))
                .font(.system(size: 12, weight: .medium)).foregroundStyle(.tertiary).monospacedDigit()
                .frame(width: 40, alignment: .leading)
                .padding(.top, 1)
            VStack(alignment: .leading, spacing: 8) {
                Text(entry.text)
                    .font(.system(size: 14))
                    .lineSpacing(2)
                    .lineLimit(expanded ? nil : 2)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                if expanded {
                    HStack(spacing: 14) {
                        Label("\(entry.wordCount) Wörter", systemImage: "text.word.spacing")
                        if let app = entry.appName { Label(app, systemImage: "macwindow") }
                        if let mode = entry.mode.flatMap(DictationMode.init(rawValue:)), mode != .standard {
                            Label(mode.title, systemImage: mode.symbol)
                        }
                        if entry.raw != nil { Label("KI-bearbeitet", systemImage: "sparkles") }
                    }
                    .font(.system(size: 11.5)).foregroundStyle(.secondary)
                }
            }
            if group.entries.count > 1 {
                Text("\(group.entries.count)×").font(.system(size: 11, weight: .semibold)).foregroundStyle(.secondary)
                    .padding(.horizontal, 7).padding(.vertical, 2)
                    .background(Theme.subtle, in: .capsule)
            }
            HStack(spacing: 0) {
                IconButton(symbol: "doc.on.doc", help: "Kopieren") { TextInserter.copy(entry.text); onCopy() }
                if let raw = entry.raw {
                    IconButton(symbol: "text.badge.minus", help: "Rohtext (vor der KI) kopieren") { TextInserter.copy(raw); onCopy() }
                }
                IconButton(symbol: "square.and.pencil", help: "In der Werkbank weiterbearbeiten", action: onEdit)
                IconButton(symbol: "trash", help: "Löschen", action: onDelete)
            }
            .opacity(hovering ? 1 : 0)
            .padding(.top, -4)
        }
        .padding(.horizontal, 16).padding(.vertical, 13)
        .background(hovering ? Color.primary.opacity(0.03) : .clear)
        .contentShape(.rect)
        .onTapGesture { withAnimation(.snappy) { expanded.toggle() } }
        .onHover { hovering = $0 }
    }
}
