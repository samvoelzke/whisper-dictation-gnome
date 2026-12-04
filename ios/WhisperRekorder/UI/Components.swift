import SwiftUI

// Shared building blocks in the style of Apple's own apps.

/// Round check circle like Reminders.
struct CheckCircle: View {
    let done: Bool
    var tint: Color = .accentColor
    var size: CGFloat = 22
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: done ? "checkmark.circle.fill" : "circle")
                .font(.system(size: size, weight: .regular))
                .foregroundStyle(done ? tint : Color.secondary.opacity(0.6))
                .contentTransition(.symbolEffect(.replace))
                .frame(width: size + 10, height: size + 10)
                .contentShape(.circle)
        }
        .buttonStyle(.borderless)
        .sensoryFeedback(.success, trigger: done) { _, new in new }
        .accessibilityLabel(done ? "Erledigt" : "Offen")
        .accessibilityHint("Doppeltippen zum Abhaken")
    }
}

/// Small capsule for states ("wird transkribiert").
struct StatusPill: View {
    let text: String
    var symbol: String? = nil
    var tint: Color = .secondary
    var spinning = false

    var body: some View {
        HStack(spacing: 4) {
            if spinning { ProgressView().controlSize(.mini) }
            else if let symbol { Image(systemName: symbol).imageScale(.small) }
            Text(text)
        }
        .font(.caption.weight(.medium))
        .foregroundStyle(tint)
        .padding(.horizontal, 8).padding(.vertical, 3)
        .background(tint.opacity(0.12), in: .capsule)
    }
}

struct StageView: View {
    let stage: RecordingStage
    var progress: Double? = nil

    var body: some View {
        switch stage {
        case .done: StatusPill(text: stage.label, symbol: stage.symbol, tint: .green)
        case .failed: StatusPill(text: "Fehler", symbol: stage.symbol, tint: .red)
        case .uploading:
            StatusPill(text: progress.map { "lädt hoch · \(Int($0 * 100)) %" } ?? stage.label, tint: .accentColor, spinning: true)
        case .transcribing: StatusPill(text: stage.label, tint: .accentColor, spinning: true)
        case .local: StatusPill(text: stage.label, symbol: stage.symbol, tint: .orange)
        case .onServer: StatusPill(text: stage.label, symbol: stage.symbol, tint: .secondary)
        }
    }
}

/// Hint shown while a job waits and no laptop with an LLM is online.
struct WorkerHint: View {
    var status: String
    @State private var connection = HubConnection.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text(HubJobs.statusText(status)).font(.callout)
            }
            if status != "claimed" && connection.health?.laptopOnline != true {
                Text("Gerade ist kein Rechner mit KI online. Die Antwort kommt, sobald dein Mac läuft.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
        }
    }
}

/// Minimal Markdown: headings, bullets, numbered lists, quotes, inline bold/italic.
struct MarkdownText: View {
    let text: String
    var font: Font = .body

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(Array(blocks.enumerated()), id: \.offset) { _, block in
                switch block {
                case .heading(let s):
                    Text(inline(s)).font(.headline).padding(.top, 4)
                case .bullet(let s, let marker):
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text(marker).foregroundStyle(.secondary).monospacedDigit()
                        Text(inline(s))
                    }
                case .quote(let s):
                    Text(inline(s)).foregroundStyle(.secondary).italic()
                case .paragraph(let s):
                    Text(inline(s))
                }
            }
        }
        .font(font)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    enum Block { case heading(String), bullet(String, String), quote(String), paragraph(String) }

    private var blocks: [Block] {
        text.components(separatedBy: .newlines).compactMap { raw in
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.isEmpty || line.allSatisfy({ "-*_=".contains($0) }) { return nil }
            if line.hasPrefix("|") {
                let cells = line.split(separator: "|").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
                if cells.allSatisfy({ $0.allSatisfy { "-:".contains($0) } }) { return nil }
                return .paragraph(cells.joined(separator: " · "))
            }
            if line.hasPrefix(">") { return .quote(line.drop { $0 == ">" }.trimmingCharacters(in: .whitespaces)) }
            if line.hasPrefix("#") { return .heading(line.drop { $0 == "#" }.trimmingCharacters(in: .whitespaces)) }
            if let r = line.range(of: #"^[-*+•]\s+"#, options: .regularExpression) { return .bullet(String(line[r.upperBound...]), "•") }
            if let r = line.range(of: #"^\d+[.)]\s+"#, options: .regularExpression) {
                return .bullet(String(line[r.upperBound...]), line[r].trimmingCharacters(in: .whitespaces))
            }
            return .paragraph(line)
        }
    }

    private func inline(_ s: String) -> AttributedString {
        (try? AttributedString(markdown: s, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))) ?? AttributedString(s)
    }
}

/// A question in a chat: right-aligned, plain grey bubble (Messages style).
struct QuestionBubble: View {
    let text: String

    var body: some View {
        HStack {
            Spacer(minLength: 56)
            Text(text)
                .padding(.horizontal, 14).padding(.vertical, 9)
                .background(Color(.secondarySystemFill), in: .rect(cornerRadius: 18, style: .continuous))
        }
    }
}

/// An AI answer: plain text, no bubble.
struct AnswerView<Footer: View>: View {
    let text: String
    @ViewBuilder var footer: Footer

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            MarkdownText(text: text.replacingOccurrences(of: #"\[Q(\d+)\]"#, with: "[$1]", options: .regularExpression))
                .textSelection(.enabled)
                .lineSpacing(3)
            footer
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .contextMenu {
            Button("Antwort kopieren", systemImage: "doc.on.doc") { UIPasteboard.general.string = text }
        }
    }
}

extension AnswerView where Footer == EmptyView {
    init(text: String) { self.init(text: text) { EmptyView() } }
}

/// Bottom toast with optional undo.
struct ToastView: View {
    let toast: Toast
    let dismiss: () -> Void

    var body: some View {
        HStack(spacing: 14) {
            Text(toast.text).font(.subheadline.weight(.medium)).lineLimit(2)
            if let undo = toast.undo {
                Button("Widerrufen") { undo(); dismiss() }.font(.subheadline.weight(.semibold))
            }
        }
        .padding(.horizontal, 18).padding(.vertical, 12)
        .glassEffect(.regular, in: .capsule)
        .padding(.horizontal, 24)
        .transition(.move(edge: .bottom).combined(with: .opacity))
    }
}

/// Note / document in a sheet (Markdown).
struct NoteSheet: View {
    let note: RecordingNote
    let title: String
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ScrollView {
                MarkdownText(text: note.text).textSelection(.enabled).padding(20)
            }
            .navigationTitle(note.displayLabel)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    ShareLink(item: "\(title) – \(note.displayLabel)\n\n\(note.text)") { Image(systemName: "square.and.arrow.up") }
                        .accessibilityLabel("Teilen")
                }
                ToolbarItem(placement: .confirmationAction) { Button("Fertig") { dismiss() } }
            }
        }
    }
}

extension RecordingNote: Identifiable {
    public var id: String { label + created + String(text.prefix(40)) }
}

/// Speaker colours / initials (Mac `SpeakerPalette`).
enum SpeakerPalette {
    static let colors: [Color] = [.blue, .orange, .green, .pink, .teal, .purple, .brown]

    static func color(_ name: String, in names: [String]) -> Color {
        if name == "Ich" { return .accentColor }
        let others = names.filter { $0 != "Ich" }
        return colors[(others.firstIndex(of: name) ?? 0) % colors.count]
    }

    static func initials(_ name: String) -> String {
        if name.hasPrefix("Sprecher "), let n = name.split(separator: " ").last { return String(n) }
        let parts = name.split(separator: " ")
        return parts.prefix(2).compactMap { $0.first.map(String.init) }.joined().uppercased()
    }
}

struct ServerBadge: View {
    @State private var connection = HubConnection.shared
    @State private var queue = UploadQueue.shared

    var body: some View {
        Label {
            Text(text)
        } icon: {
            Image(systemName: symbol).foregroundStyle(color)
                .symbolEffect(.pulse, isActive: connection.status == .checking || uploading)
        }
        .font(.footnote.weight(.medium))
        .foregroundStyle(.secondary)
        .animation(.snappy, value: text)
    }

    private var uploading: Bool { queue.items.contains { $0.state == .uploading } }
    private var waiting: Int { queue.pending.count }

    private var symbol: String {
        switch connection.status {
        case .online: uploading ? "arrow.up.circle.fill" : "checkmark.circle.fill"
        case .checking: "antenna.radiowaves.left.and.right"
        case .offline: "wifi.slash"
        case .unpaired: "link.badge.plus"
        }
    }

    private var text: String {
        switch connection.status {
        case .unpaired: return "Nicht mit dem Heimserver gekoppelt"
        case .checking: return "Suche Heimserver …"
        case .online:
            if uploading { return "Lädt auf den Heimserver …" }
            if waiting > 0 && queue.wifiOnly && !queue.onWiFi { return "\(waiting) warten auf WLAN" }
            return waiting > 0 ? "Verbunden · \(waiting) in der Warteschlange" : "Mit dem Heimserver verbunden"
        case .offline:
            return waiting > 0 ? "Offline · \(waiting) \(waiting == 1 ? "Aufnahme wartet" : "Aufnahmen warten")" : "Heimserver nicht erreichbar"
        }
    }

    private var color: Color {
        switch connection.status {
        case .online: .green
        case .checking: .orange
        default: .secondary
        }
    }
}
