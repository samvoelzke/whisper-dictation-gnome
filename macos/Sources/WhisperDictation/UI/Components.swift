import AppKit
import SwiftUI

// MARK: - Design system
//
// Calm, native macOS 26 look: a light neutral canvas, white surfaces with a hairline and a soft
// shadow, one indigo accent, typography with tight display tracking. Dark mode uses raised greys.

extension Color {
    /// Dynamic colour from two hex values (light / dark).
    init(light: UInt32, dark: UInt32) {
        self.init(nsColor: NSColor(name: nil) { appearance in
            let hex = appearance.bestMatch(from: [.darkAqua, .vibrantDark]) != nil ? dark : light
            return NSColor(srgbRed: CGFloat((hex >> 16) & 0xFF) / 255, green: CGFloat((hex >> 8) & 0xFF) / 255,
                           blue: CGFloat(hex & 0xFF) / 255, alpha: 1)
        })
    }
}

enum Theme {
    // Apple system colours only. The accent follows the user's macOS accent colour.
    static let accent = Color.accentColor
    static let canvas = Color(nsColor: .textBackgroundColor)          // white / near-black
    static let surface = Color(nsColor: .textBackgroundColor)
    static let surfaceRaised = Color(nsColor: .windowBackgroundColor)
    static let fill = Color(nsColor: .quaternarySystemFill)           // grouped boxes, like System Settings
    static let hairline = Color(nsColor: .separatorColor)
    static let subtle = Color(nsColor: .quaternarySystemFill)
    static let recordRed = Color(nsColor: .systemRed)

    static let brand = LinearGradient(colors: [Color.accentColor, Color.accentColor], startPoint: .top, endPoint: .bottom)
    /// AI marks: Apple-Intelligence-like system purple → blue, only on the sparkle symbol.
    static let ai = LinearGradient(colors: [Color(nsColor: .systemPurple), Color(nsColor: .systemBlue)],
                                   startPoint: .leading, endPoint: .trailing)
    static let record = LinearGradient(colors: [Color(nsColor: .systemRed), Color(nsColor: .systemRed)], startPoint: .top, endPoint: .bottom)
    static let speakerColors: [Color] = [.blue, .orange, .green, .pink, .teal, .indigo, .brown]

    enum Radius {
        static let card: CGFloat = 14
        static let control: CGFloat = 9
    }
}

// MARK: - Page scaffold

/// Standard page: canvas background, centered column, generous spacing.
struct Page<Content: View>: View {
    var maxWidth: CGFloat = 920
    @ViewBuilder var content: Content

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 28) { content }
                .padding(.horizontal, 40).padding(.top, 30).padding(.bottom, 40)
                .frame(maxWidth: maxWidth)
                .frame(maxWidth: .infinity)
        }
        .scrollContentBackground(.hidden)
        .background(Theme.canvas)
    }
}

struct PageHeader<Trailing: View>: View {
    let title: String
    var subtitle: String? = nil
    @ViewBuilder var trailing: Trailing

    var body: some View {
        HStack(alignment: .center, spacing: 16) {
            VStack(alignment: .leading, spacing: 4) {
                Text(title).font(.system(size: 28, weight: .bold)).tracking(-0.6)
                if let subtitle {
                    Text(subtitle).font(.system(size: 13.5)).foregroundStyle(.secondary)
                        .contentTransition(.numericText())
                }
            }
            Spacer(minLength: 0)
            trailing
        }
    }
}

extension PageHeader where Trailing == EmptyView {
    init(title: String, subtitle: String? = nil) { self.init(title: title, subtitle: subtitle) { EmptyView() } }
}

// MARK: - Surfaces

extension View {
    /// Grouped box like System Settings: light system fill, no border, no shadow.
    func cardStyle(cornerRadius: CGFloat = Theme.Radius.card) -> some View {
        background(Theme.fill, in: .rect(cornerRadius: cornerRadius, style: .continuous))
    }

    /// Quiet inset well (secondary content, excerpts).
    func wellStyle(cornerRadius: CGFloat = 10) -> some View {
        background(Theme.subtle, in: .rect(cornerRadius: cornerRadius, style: .continuous))
    }

    /// Floating bar (composers): raised surface with stronger shadow.
    func floatingStyle(cornerRadius: CGFloat = 20) -> some View {
        glassEffect(.regular, in: .rect(cornerRadius: cornerRadius, style: .continuous))
    }
}

struct Card<Content: View>: View {
    var padding: CGFloat = 18
    @ViewBuilder var content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 12) { content }
            .padding(padding)
            .frame(maxWidth: .infinity, alignment: .leading)
            .cardStyle()
    }
}

/// Section title above a group ("Heute", "Dokumente" …).
struct SectionLabel: View {
    let text: String
    var symbol: String? = nil
    var count: Int? = nil

    var body: some View {
        HStack(spacing: 6) {
            if let symbol { Image(systemName: symbol).font(.system(size: 11.5, weight: .semibold)).foregroundStyle(.secondary) }
            Text(text).font(.system(size: 13, weight: .semibold))
            if let count { Text("\(count)").font(.system(size: 12, weight: .medium)).foregroundStyle(.tertiary) }
        }
        .foregroundStyle(.primary)
    }
}

/// Small uppercase eyebrow for cards ("KURZ GESAGT").
struct Eyebrow: View {
    let text: String
    var ai = false
    var body: some View {
        HStack(spacing: 5) {
            if ai { Image(systemName: "sparkle").font(.system(size: 10, weight: .bold)) }
            Text(text.uppercased()).font(.system(size: 10.5, weight: .semibold)).tracking(0.9)
        }
        .foregroundStyle(ai ? AnyShapeStyle(Theme.ai) : AnyShapeStyle(.secondary))
    }
}

/// Row container: rows separated by inset hairlines.
struct RowGroup<Content: View>: View {
    @ViewBuilder var content: Content
    var body: some View {
        VStack(spacing: 0) {
            Group(subviews: content) { subviews in
                ForEach(Array(subviews.enumerated()), id: \.offset) { i, view in
                    view
                    if i < subviews.count - 1 { Divider().opacity(0.6).padding(.leading, 16) }
                }
            }
        }
        .clipShape(.rect(cornerRadius: Theme.Radius.card, style: .continuous))
        .cardStyle()
    }
}

/// Rounded tinted square with an SF Symbol.
struct IconTile: View {
    let symbol: String
    var tint: Color = Theme.accent
    var size: CGFloat = 32
    var body: some View {
        Image(systemName: symbol)
            .font(.system(size: size * 0.5, weight: .regular))
            .foregroundStyle(tint)
            .frame(width: size, height: size)
    }
}

/// Hover highlight for list rows.
struct RowHover: ViewModifier {
    @State private var hovering = false
    func body(content: Content) -> some View {
        content
            .background(hovering ? Color.primary.opacity(0.035) : .clear)
            .onHover { h in withAnimation(.easeOut(duration: 0.12)) { hovering = h } }
    }
}

extension View {
    func rowHover() -> some View { modifier(RowHover()) }
}

// MARK: - Buttons

/// Capsule buttons: `.pill` (accent filled), `.soft` (neutral), `.danger`.
struct PillButtonStyle: ButtonStyle {
    enum Kind { case pill, soft, danger, record }
    var kind: Kind = .pill
    var size: ControlSize = .regular
    @Environment(\.isEnabled) private var enabled

    func makeBody(configuration: Configuration) -> some View {
        let small = size == .small || size == .mini
        configuration.label
            .font(.system(size: small ? 12 : 13, weight: .semibold))
            .labelStyle(PillLabelStyle())
            .padding(.horizontal, small ? 11 : 14).frame(height: small ? 26 : 30)
            .foregroundStyle(foreground)
            .background(background(pressed: configuration.isPressed), in: .capsule)
            .opacity(enabled ? 1 : 0.45)
            .scaleEffect(configuration.isPressed ? 0.97 : 1)
            .animation(.snappy(duration: 0.15), value: configuration.isPressed)
            .contentShape(.capsule)
    }

    private var foreground: Color {
        switch kind {
        case .pill, .record: .white
        case .soft: .primary
        case .danger: Theme.recordRed
        }
    }

    private func background(pressed: Bool) -> AnyShapeStyle {
        switch kind {
        case .pill: AnyShapeStyle(Theme.accent.opacity(pressed ? 0.85 : 1))
        case .record: AnyShapeStyle(Theme.record)
        case .soft: AnyShapeStyle(Color.primary.opacity(pressed ? 0.12 : 0.07))
        case .danger: AnyShapeStyle(Theme.recordRed.opacity(pressed ? 0.18 : 0.1))
        }
    }
}

private struct PillLabelStyle: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 6) { configuration.icon.font(.system(size: 11.5, weight: .bold)); configuration.title }
    }
}

extension ButtonStyle where Self == PillButtonStyle {
    static var pill: PillButtonStyle { PillButtonStyle(kind: .pill) }
    static var soft: PillButtonStyle { PillButtonStyle(kind: .soft) }
    static var danger: PillButtonStyle { PillButtonStyle(kind: .danger) }
}

/// Round icon-only button with hover state.
struct IconButton: View {
    let symbol: String
    let help: String
    var tint: Color? = nil
    var size: CGFloat = 28
    let action: () -> Void
    @State private var hovering = false
    @Environment(\.isEnabled) private var enabled

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: size * 0.46, weight: .medium))
                .foregroundStyle(tint ?? (hovering ? .primary : .secondary))
                .frame(width: size, height: size)
                .background(hovering ? Color.primary.opacity(0.07) : .clear, in: .circle)
                .contentShape(.circle)
        }
        .buttonStyle(.plain)
        .opacity(enabled ? 1 : 0.35)
        .help(help)
        .onHover { hovering = $0 }
    }
}

/// Send button for composers.
struct SendButton: View {
    let enabled: Bool
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            Image(systemName: "arrow.up")
                .font(.system(size: 13, weight: .bold))
                .foregroundStyle(.white)
                .frame(width: 28, height: 28)
                .background(enabled ? AnyShapeStyle(Theme.accent) : AnyShapeStyle(Color.primary.opacity(0.15)), in: .circle)
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .help("Senden")
        .animation(.snappy, value: enabled)
    }
}

// MARK: - Small pieces

struct StatusPill: View {
    let text: String
    let color: Color

    var body: some View {
        HStack(spacing: 6) {
            Circle().fill(color).frame(width: 6, height: 6)
            Text(text).font(.system(size: 11.5, weight: .semibold))
        }
        .padding(.horizontal, 9).padding(.vertical, 3)
        .background(color.opacity(0.12), in: .capsule)
        .foregroundStyle(color)
    }
}

struct Dots: View {
    let value: Int
    var color: Color = Theme.accent

    var body: some View {
        HStack(spacing: 3) {
            ForEach(1...5, id: \.self) { i in
                Capsule().fill(i <= value ? AnyShapeStyle(color) : AnyShapeStyle(.quaternary)).frame(width: 10, height: 4)
            }
        }
    }
}

/// Filter / suggestion chip.
struct Chip: View {
    let title: String
    var symbol: String? = nil
    var selected = false
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 5) {
                if let symbol { Image(systemName: symbol).font(.system(size: 10.5, weight: .semibold)) }
                Text(title).font(.system(size: 12.5, weight: .medium))
            }
            .padding(.horizontal, 11).frame(height: 28)
            .foregroundStyle(selected ? Theme.accent : .primary)
            .background(selected ? AnyShapeStyle(Theme.accent.opacity(0.13))
                        : AnyShapeStyle(Color.primary.opacity(hovering ? 0.09 : 0.05)), in: .capsule)
            .contentShape(.capsule)
        }
        .buttonStyle(.plain)
        .onHover { h in withAnimation(.easeOut(duration: 0.12)) { hovering = h } }
    }
}

/// Search field in the page (not the window toolbar).
struct SearchField: View {
    let prompt: String
    @Binding var text: String

    var body: some View {
        HStack(spacing: 7) {
            Image(systemName: "magnifyingglass").font(.system(size: 12, weight: .medium)).foregroundStyle(.secondary)
            TextField(prompt, text: $text).textFieldStyle(.plain).font(.system(size: 13))
            if !text.isEmpty {
                Button { text = "" } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(.tertiary) }.buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 11).frame(height: 32)
        .background(Theme.fill, in: .rect(cornerRadius: Theme.Radius.control, style: .continuous))
    }
}

/// Centered empty state with icon, text and optional action.
struct EmptyState<Actions: View>: View {
    let symbol: String
    let title: String
    let message: String
    @ViewBuilder var actions: Actions

    var body: some View {
        VStack(spacing: 14) {
            Image(systemName: symbol)
                .font(.system(size: 40, weight: .light))
                .foregroundStyle(.tertiary)
                .frame(height: 50)
            VStack(spacing: 6) {
                Text(title).font(.system(size: 17, weight: .semibold))
                Text(message).font(.system(size: 13.5)).foregroundStyle(.secondary).multilineTextAlignment(.center)
                    .frame(maxWidth: 380)
            }
            actions
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 56)
    }
}

extension EmptyState where Actions == EmptyView {
    init(symbol: String, title: String, message: String) {
        self.init(symbol: symbol, title: title, message: message) { EmptyView() }
    }
}

/// The ✦ AI avatar.
struct AIAvatar: View {
    var size: CGFloat = 26
    var body: some View {
        Image(systemName: "sparkle")
            .font(.system(size: size * 0.46, weight: .bold))
            .foregroundStyle(.white)
            .frame(width: size, height: size)
            .background(Theme.ai, in: .circle)
    }
}

/// Question bubble (right aligned).
struct QuestionBubble: View {
    let text: String
    var help: String? = nil
    var body: some View {
        HStack {
            Spacer(minLength: 80)
            Text(text).font(.system(size: 13.5)).textSelection(.enabled)
                .padding(.horizontal, 13).padding(.vertical, 8)
                .background(Theme.accent.opacity(0.12), in: .rect(cornerRadius: 16, style: .continuous))
                .help(help ?? "")
        }
    }
}

/// Wrapping layout for chips.
struct FlowLayout: Layout {
    var spacing: CGFloat = 8

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width ?? .infinity
        var x: CGFloat = 0, y: CGFloat = 0, rowHeight: CGFloat = 0, maxX: CGFloat = 0
        for view in subviews {
            let size = view.sizeThatFits(.unspecified)
            if x > 0 && x + size.width > width { x = 0; y += rowHeight + spacing; rowHeight = 0 }
            x += size.width + spacing
            maxX = max(maxX, x - spacing)
            rowHeight = max(rowHeight, size.height)
        }
        return CGSize(width: min(maxX, width), height: y + rowHeight)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var x = bounds.minX, y = bounds.minY, rowHeight: CGFloat = 0
        for view in subviews {
            let size = view.sizeThatFits(.unspecified)
            if x > bounds.minX && x + size.width > bounds.maxX { x = bounds.minX; y += rowHeight + spacing; rowHeight = 0 }
            view.place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(size))
            x += size.width + spacing
            rowHeight = max(rowHeight, size.height)
        }
    }
}

// MARK: - Audio visualizer (GNOME: waves / bar / off)

struct AudioVisualizer: View {
    let levels: [Float]
    var style: VisualizerStyle = .waves
    var color: Color = .red
    var active = true

    var body: some View {
        switch style {
        case .off: EmptyView()
        case .bars: barView
        case .waves: waveView
        }
    }

    private var barView: some View {
        GeometryReader { geo in
            let level = CGFloat(levels.suffix(4).reduce(0, +) / 4)
            ZStack(alignment: .leading) {
                Capsule().fill(.quaternary)
                Capsule().fill(color.gradient).frame(width: max(4, geo.size.width * level))
            }
            .frame(height: 8)
            .frame(maxHeight: .infinity)
            .animation(.linear(duration: 0.08), value: levels)
        }
    }

    private var waveView: some View {
        GeometryReader { geo in
            let count = levels.count
            let spacing: CGFloat = 2.5
            let width = max(1.5, (geo.size.width - spacing * CGFloat(count - 1)) / CGFloat(count))
            HStack(alignment: .center, spacing: spacing) {
                ForEach(Array(levels.enumerated()), id: \.offset) { index, level in
                    // Fade towards older samples.
                    let age = Double(index) / Double(max(count - 1, 1))
                    Capsule()
                        .fill(color.opacity(active ? 0.25 + 0.75 * age : 0.2))
                        .frame(width: width, height: max(3, CGFloat(level) * geo.size.height))
                }
            }
            .frame(width: geo.size.width, height: geo.size.height)
            .animation(.linear(duration: 0.08), value: levels)
        }
    }
}

struct PulsingDot: View {
    var color: Color = .red
    @State private var on = false
    var body: some View {
        Circle().fill(color).frame(width: 10, height: 10)
            .shadow(color: color.opacity(0.8), radius: on ? 6 : 1)
            .scaleEffect(on ? 1.15 : 0.85)
            .animation(.easeInOut(duration: 0.8).repeatForever(), value: on)
            .onAppear { on = true }
    }
}

struct ElapsedText: View {
    let start: Date?
    var font: Font = .system(size: 14, weight: .semibold, design: .rounded)
    var body: some View {
        TimelineView(.periodic(from: .now, by: 0.5)) { context in
            Text(formatClock(context.date.timeIntervalSince(start ?? context.date)))
                .font(font).monospacedDigit()
        }
    }
}

/// Round record button used across the app.
struct RecordButton: View {
    let recording: Bool
    var busy = false
    var size: CGFloat = 44
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            ZStack {
                if recording {
                    Circle().stroke(Theme.recordRed.opacity(0.3), lineWidth: 6).frame(width: size + 6, height: size + 6)
                }
                Circle().fill(Theme.record).frame(width: size, height: size)
                    .shadow(color: Theme.recordRed.opacity(recording ? 0.5 : 0.28), radius: recording ? 10 : 5, y: 2)
                if busy {
                    ProgressView().controlSize(.small).environment(\.colorScheme, .dark)
                } else {
                    Image(systemName: recording ? "stop.fill" : "mic.fill")
                        .font(.system(size: size * 0.38, weight: .semibold))
                        .foregroundStyle(.white)
                        .contentTransition(.symbolEffect(.replace))
                }
            }
        }
        .buttonStyle(.plain)
        .help(recording ? "Aufnahme beenden" : "Aufnahme starten")
    }
}

struct KeyCap: View {
    let text: String
    var body: some View {
        Text(text)
            .font(.system(size: 13, weight: .medium, design: .rounded))
            .padding(.horizontal, 8).padding(.vertical, 3)
            .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(.background)
                .shadow(color: .black.opacity(0.2), radius: 0, y: 1.5))
            .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).strokeBorder(.separator, lineWidth: 0.5))
    }
}

extension DictationPhase {
    var color: Color {
        switch self {
        case .ready: .green
        case .recording: .red
        case .transcribing, .refining: .purple
        case .downloading, .loading, .starting: .orange
        case .failed: .red
        }
    }
}

extension Flash.Kind {
    var symbol: String {
        switch self {
        case .success: "checkmark.circle.fill"
        case .info: "info.circle.fill"
        case .warning: "exclamationmark.triangle.fill"
        }
    }

    var color: Color {
        switch self {
        case .success: .green
        case .info: .blue
        case .warning: .orange
        }
    }
}

/// Small transient toast at the bottom of a view ("Kopiert", "Rückgängig").
struct Toast: Equatable {
    let text: String
    var undo: (@MainActor () -> Void)? = nil
    var id = UUID()
    static func == (a: Toast, b: Toast) -> Bool { a.id == b.id }
}

struct ToastHost: ViewModifier {
    @Binding var toast: Toast?
    func body(content: Content) -> some View {
        content.overlay(alignment: .bottom) {
            if let toast {
                HStack(spacing: 14) {
                    Text(toast.text).font(.system(size: 13, weight: .medium))
                    if let undo = toast.undo {
                        Button("Rückgängig") { undo(); self.toast = nil }
                            .buttonStyle(.plain).font(.system(size: 13, weight: .semibold)).foregroundStyle(Theme.accent)
                    }
                }
                .padding(.horizontal, 18).padding(.vertical, 11)
                .glassEffect(.regular, in: .capsule)
                .padding(.bottom, 24)
                .transition(.move(edge: .bottom).combined(with: .opacity))
                .task(id: toast.id) {
                    try? await Task.sleep(for: .seconds(toast.undo == nil ? 2.5 : 6))
                    withAnimation { self.toast = nil }
                }
            }
        }
        .animation(.spring(response: 0.35), value: toast)
    }
}

extension View {
    func toast(_ toast: Binding<Toast?>) -> some View { modifier(ToastHost(toast: toast)) }
}

/// Round check toggle for tasks.
struct CheckCircle: View {
    let done: Bool
    var tint: Color = Theme.accent
    let toggle: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: toggle) {
            ZStack {
                Circle().strokeBorder(done ? tint : Color.primary.opacity(hovering ? 0.45 : 0.25), lineWidth: 1.5)
                    .background(Circle().fill(done ? tint : .clear))
                Image(systemName: "checkmark").font(.system(size: 9, weight: .heavy)).foregroundStyle(.white)
                    .opacity(done ? 1 : (hovering ? 0.0 : 0))
                if hovering && !done {
                    Image(systemName: "checkmark").font(.system(size: 9, weight: .heavy)).foregroundStyle(Color.primary.opacity(0.35))
                }
            }
            .frame(width: 19, height: 19)
            .contentShape(.circle)
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .help("Erledigt")
        .animation(.snappy(duration: 0.2), value: done)
    }
}
