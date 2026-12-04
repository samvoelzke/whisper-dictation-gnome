import SwiftUI

// SwiftUI-Oberfläche der Tastatur: Vorschlagsleiste + vier Tastenreihen.

private let kbSpace = "kb"

/// Farben nah an Apples Systemtastatur.
struct KeyPalette {
    let isDark: Bool
    var letter: Color { isDark ? Color(white: 0.42) : .white }
    var function: Color { isDark ? Color(white: 0.27) : Color(red: 0.67, green: 0.69, blue: 0.73) }
    var text: Color { isDark ? .white : .black }
    var shadow: Color { isDark ? .black.opacity(0.45) : Color(red: 0.53, green: 0.55, blue: 0.59).opacity(0.75) }
    var action: Color { .accentColor }
    var accent: Color { .accentColor }
}

struct KeyboardRootView: View {
    let model: KeyboardModel

    var body: some View {
        VStack(spacing: 0) {
            SuggestionBar(model: model)
                .frame(height: 44)
            KeysArea(model: model)
        }
        .coordinateSpace(name: kbSpace)
        .background(Color.clear)
        .environment(\.colorScheme, model.isDark ? .dark : .light)
    }
}

// MARK: - Vorschlagsleiste

struct SuggestionBar: View {
    let model: KeyboardModel

    var body: some View {
        let palette = KeyPalette(isDark: model.isDark)
        ZStack {
            if model.trackpad {
                Color.clear
            } else if model.dictation == .recording {
                HStack(spacing: 12) {
                    Button { model.cancelDictation() } label: {
                        Image(systemName: "xmark").font(.system(size: 15, weight: .semibold))
                            .frame(width: 36, height: 36).contentShape(.rect)
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(palette.text.opacity(0.7))
                    .accessibilityLabel("Diktat abbrechen")
                    Waveform(levels: model.levels, color: palette.accent)
                        .frame(height: 26)
                    Text(clock(model.elapsed))
                        .font(.system(size: 15, weight: .regular).monospacedDigit())
                        .foregroundStyle(palette.text.opacity(0.75))
                        .frame(minWidth: 42, alignment: .trailing)
                }
                .padding(.horizontal, 10)
            } else if model.dictation == .transcribing {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("Transkribiere …").font(.system(size: 15)).foregroundStyle(palette.text.opacity(0.8))
                }
            } else if let message = model.barMessage {
                Text(message)
                    .font(.system(size: 13))
                    .foregroundStyle(palette.text.opacity(0.8))
                    .multilineTextAlignment(.center)
                    .lineLimit(2)
                    .minimumScaleFactor(0.8)
                    .padding(.horizontal, 12)
            } else if !model.suggestions.isEmpty {
                HStack(spacing: 0) {
                    ForEach(0..<3, id: \.self) { slot in
                        if slot > 0 {
                            Rectangle().fill(palette.text.opacity(0.18)).frame(width: 0.5, height: 24)
                        }
                        slotView(slot, palette: palette)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .animation(.easeOut(duration: 0.15), value: model.dictation)
    }

    @ViewBuilder
    private func slotView(_ slot: Int, palette: KeyPalette) -> some View {
        if slot < model.suggestions.count {
            let s = model.suggestions[slot]
            Button { model.pick(s) } label: {
                Text(s.isTyped ? "„\(s.text)“" : s.text)
                    .font(.system(size: 16))
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
                    .foregroundStyle(palette.text)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .contentShape(.rect)
            }
            .buttonStyle(.plain)
        } else {
            Color.clear.frame(maxWidth: .infinity)
        }
    }

    private func clock(_ s: Double) -> String {
        let t = max(0, Int(s))
        return String(format: "%d:%02d", t / 60, t % 60)
    }
}

/// Live-Pegel als schmale Balken.
struct Waveform: View {
    let levels: [Double]
    let color: Color

    var body: some View {
        GeometryReader { geo in
            let gap: CGFloat = 2.5
            let w = max(1.5, (geo.size.width - gap * CGFloat(levels.count - 1)) / CGFloat(levels.count))
            HStack(alignment: .center, spacing: gap) {
                ForEach(Array(levels.enumerated()), id: \.offset) { _, level in
                    Capsule().fill(color)
                        .frame(width: w, height: max(3, geo.size.height * level))
                }
            }
            .frame(width: geo.size.width, height: geo.size.height)
        }
        .accessibilityHidden(true)
    }
}

// MARK: - Tasten

struct KeyMetrics {
    var unit: CGFloat
    var wide: CGFloat
    var punctuation: CGFloat
    var bottom: CGFloat
    var returnKey: CGFloat
    var space: CGFloat
    var height: CGFloat
    var gap: CGFloat
    var kbWidth: CGFloat

    func width(_ w: KeyWidth) -> CGFloat {
        switch w {
        case .unit: unit
        case .wide: wide
        case .punctuation: punctuation
        case .bottom: bottom
        case .returnKey: returnKey
        case .flexible: space
        }
    }
}

struct KeysArea: View {
    let model: KeyboardModel

    var body: some View {
        GeometryReader { geo in
            let landscape = geo.size.width > 600
            let side: CGFloat = 3
            let gap: CGFloat = landscape ? 6 : 6
            let rowGap: CGFloat = landscape ? 6 : 11
            let topPad: CGFloat = 2
            let bottomPad: CGFloat = 3
            let total = geo.size.width - side * 2
            let rows = KeyLayout.rows(model.page)
            let bottomRow = KeyLayout.bottomRow(page: model.page, showsGlobe: model.showsGlobe)
            let height = max(30, (geo.size.height - topPad - bottomPad - rowGap * 3) / 4)
            let metrics = metricsFor(total: total, gap: gap, height: height, rows: rows, bottomRow: bottomRow, kbWidth: geo.size.width)

            VStack(spacing: rowGap) {
                ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
                    HStack(spacing: gap) {
                        ForEach(row) { spec in KeyView(spec: spec, model: model, metrics: metrics) }
                    }
                    .frame(maxWidth: .infinity)
                }
                HStack(spacing: gap) {
                    ForEach(bottomRow) { spec in KeyView(spec: spec, model: model, metrics: metrics) }
                }
            }
            .padding(.horizontal, side)
            .padding(.top, topPad)
            .padding(.bottom, bottomPad)
        }
    }

    private func metricsFor(total: CGFloat, gap: CGFloat, height: CGFloat, rows: [[KeySpec]], bottomRow: [KeySpec], kbWidth: CGFloat) -> KeyMetrics {
        let cols = CGFloat(KeyLayout.columns(model.page))
        let unit = (total - gap * (cols - 1)) / cols
        // Buchstaben: Shift/Löschen teilen sich den Rest neben 7 Buchstaben.
        let wideLetters = (total - 7 * unit - 8 * gap) / 2
        let wideFn = model.page == .letters ? wideLetters : unit * 1.4
        let punctuation = (total - 2 * wideFn - 6 * gap) / 5
        let bottom = (total - 10 * gap) / 10 * 1.2
        let returnKey = bottom * 1.9
        let fixed = bottomRow.reduce(CGFloat(0)) { sum, spec in
            switch spec.width {
            case .bottom: sum + bottom
            case .returnKey: sum + returnKey
            default: sum
            }
        }
        let space = max(80, total - fixed - gap * CGFloat(bottomRow.count - 1))
        return KeyMetrics(unit: unit, wide: wideFn, punctuation: punctuation, bottom: bottom,
                          returnKey: returnKey, space: space, height: height, gap: gap, kbWidth: kbWidth)
    }
}

/// Grundform einer Taste.
struct KeyCap<Label: View>: View {
    let palette: KeyPalette
    var fill: Color
    var width: CGFloat
    var height: CGFloat
    @ViewBuilder var label: Label

    var body: some View {
        RoundedRectangle(cornerRadius: 7, style: .continuous)
            .fill(fill)
            .shadow(color: palette.shadow, radius: 0, x: 0, y: 1)
            .overlay { label }
            .frame(width: width, height: height)
    }
}

struct KeyView: View {
    let spec: KeySpec
    let model: KeyboardModel
    let metrics: KeyMetrics

    var body: some View {
        switch spec.kind {
        case .char(let c): CharKey(base: c, model: model, metrics: metrics, width: metrics.width(spec.width))
        case .space: SpaceKey(model: model, metrics: metrics)
        case .delete: DeleteKey(model: model, metrics: metrics, width: metrics.width(spec.width))
        default: FunctionKey(spec: spec, model: model, metrics: metrics)
        }
    }
}

// MARK: Buchstaben mit Vorschau und Akzent-Auswahl

struct CharKey: View {
    let base: String
    let model: KeyboardModel
    let metrics: KeyMetrics
    let width: CGFloat

    @State private var pressed = false
    @State private var alternates: [String] = []
    @State private var selected = 0
    @State private var frame: CGRect = .zero
    @State private var longPress: Task<Void, Never>?

    var body: some View {
        let palette = KeyPalette(isDark: model.isDark)
        let label = model.display(base)
        KeyCap(palette: palette, fill: model.trackpad ? palette.letter.opacity(0.6) : palette.letter, width: width, height: metrics.height) {
            Text(label)
                .font(.system(size: model.page == .letters && label.count == 1 && label.first!.isLetter ? 25 : 23, weight: .regular))
                .foregroundStyle(palette.text)
                .opacity(model.trackpad ? 0 : 1)
                .offset(y: label.first?.isLowercase == true ? -1.5 : 0)
        }
        .background {
            GeometryReader { g in
                Color.clear
                    .onAppear { frame = g.frame(in: .named(kbSpace)) }
                    .onChange(of: g.frame(in: .named(kbSpace))) { _, new in frame = new }
            }
        }
        .overlay(alignment: .bottom) {
            if pressed && alternates.isEmpty {
                popup(label, palette: palette)
            }
        }
        .overlay(alignment: .bottomLeading) {
            if !alternates.isEmpty {
                picker(palette: palette)
            }
        }
        .contentShape(.rect)
        .gesture(
            DragGesture(minimumDistance: 0, coordinateSpace: .named(kbSpace))
                .onChanged { value in
                    if !pressed {
                        pressed = true
                        model.feedback()
                        longPress = Task {
                            try? await Task.sleep(for: .milliseconds(450))
                            guard !Task.isCancelled, pressed else { return }
                            let alts = KeyLayout.alternates(for: model.display(base))
                            if alts.count > 1 {
                                alternates = alts
                                selected = 0
                            }
                        }
                    }
                    if !alternates.isEmpty {
                        let cell = width
                        let start = pickerX()
                        let index = Int(((value.location.x - start) / cell).rounded(.down))
                        selected = min(max(0, index), alternates.count - 1)
                    }
                }
                .onEnded { _ in
                    longPress?.cancel()
                    let text = alternates.isEmpty ? model.display(base) : alternates[selected]
                    pressed = false
                    alternates = []
                    model.type(text)
                }
        )
        .zIndex(pressed ? 10 : 0)
        .accessibilityElement()
        .accessibilityLabel(label)
        .accessibilityAddTraits(.isKeyboardKey)
        .accessibilityAction { model.type(model.display(base)) }
    }

    private func popup(_ label: String, palette: KeyPalette) -> some View {
        Text(label)
            .font(.system(size: 34, weight: .regular))
            .foregroundStyle(palette.text)
            .frame(width: width + 14, height: metrics.height + 6)
            .background(palette.letter, in: .rect(cornerRadius: 9, style: .continuous))
            .shadow(color: .black.opacity(0.25), radius: 3, y: 1)
            .offset(y: -(metrics.height + 4))
            .allowsHitTesting(false)
    }

    /// x-Position (im Tastatur-Koordinatenraum) der Akzent-Leiste, an den Rändern begrenzt.
    private func pickerX() -> CGFloat {
        let total = width * CGFloat(alternates.count)
        return min(max(2, frame.minX), metrics.kbWidth - total - 2)
    }

    private func picker(palette: KeyPalette) -> some View {
        let total = width * CGFloat(alternates.count)
        return HStack(spacing: 0) {
            ForEach(Array(alternates.enumerated()), id: \.offset) { i, alt in
                Text(alt)
                    .font(.system(size: 24))
                    .foregroundStyle(i == selected ? .white : palette.text)
                    .frame(width: width, height: metrics.height)
                    .background(i == selected ? palette.action : .clear, in: .rect(cornerRadius: 6, style: .continuous))
            }
        }
        .padding(3)
        .frame(width: total + 6)
        .background(palette.letter, in: .rect(cornerRadius: 10, style: .continuous))
        .shadow(color: .black.opacity(0.28), radius: 4, y: 1)
        .offset(x: pickerX() - frame.minX - 3, y: -(metrics.height + 8))
        .allowsHitTesting(false)
    }
}

// MARK: Leerzeichen mit Trackpad

struct SpaceKey: View {
    let model: KeyboardModel
    let metrics: KeyMetrics

    @State private var pressed = false
    @State private var anchorX: CGFloat = 0
    @State private var usedTrackpad = false
    @State private var longPress: Task<Void, Never>?

    var body: some View {
        let palette = KeyPalette(isDark: model.isDark)
        KeyCap(palette: palette, fill: pressed && !model.trackpad ? palette.function : palette.letter,
               width: metrics.space, height: metrics.height) {
            Text("Leerzeichen")
                .font(.system(size: 16))
                .foregroundStyle(palette.text)
                .opacity(model.trackpad ? 0 : 1)
        }
        .contentShape(.rect)
        .gesture(
            DragGesture(minimumDistance: 0, coordinateSpace: .named(kbSpace))
                .onChanged { value in
                    if !pressed {
                        pressed = true
                        usedTrackpad = false
                        anchorX = value.location.x
                        model.feedback()
                        longPress = Task {
                            try? await Task.sleep(for: .milliseconds(400))
                            guard !Task.isCancelled, pressed else { return }
                            startTrackpad()
                        }
                    }
                    if !model.trackpad, abs(value.translation.width) > 14 {
                        startTrackpad()
                        anchorX = value.location.x
                    }
                    if model.trackpad {
                        let steps = Int((value.location.x - anchorX) / 9)
                        if steps != 0 {
                            model.moveCursor(by: steps)
                            anchorX += CGFloat(steps) * 9
                        }
                    }
                }
                .onEnded { _ in
                    longPress?.cancel()
                    pressed = false
                    if model.trackpad {
                        model.trackpad = false
                        model.refresh()
                    } else if !usedTrackpad {
                        model.space()
                    }
                }
        )
        .accessibilityElement()
        .accessibilityLabel("Leerzeichen")
        .accessibilityAddTraits(.isKeyboardKey)
        .accessibilityAction { model.space() }
    }

    private func startTrackpad() {
        guard !model.trackpad else { return }
        usedTrackpad = true
        withAnimation(.easeOut(duration: 0.15)) { model.trackpad = true }
        model.feedback()
    }
}

// MARK: Löschen mit Wiederholung

struct DeleteKey: View {
    let model: KeyboardModel
    let metrics: KeyMetrics
    let width: CGFloat

    @State private var pressed = false
    @State private var repeatTask: Task<Void, Never>?

    var body: some View {
        let palette = KeyPalette(isDark: model.isDark)
        KeyCap(palette: palette, fill: pressed ? palette.letter : palette.function, width: width, height: metrics.height) {
            Image(systemName: pressed ? "delete.left.fill" : "delete.left")
                .font(.system(size: 20, weight: .regular))
                .foregroundStyle(palette.text)
                .opacity(model.trackpad ? 0 : 1)
        }
        .contentShape(.rect)
        .gesture(
            DragGesture(minimumDistance: 0)
                .onChanged { _ in
                    guard !pressed else { return }
                    pressed = true
                    model.feedback()
                    model.deleteBackward()
                    repeatTask = Task {
                        try? await Task.sleep(for: .milliseconds(450))
                        let start = Date()
                        while !Task.isCancelled {
                            if Date().timeIntervalSince(start) > 1.05 {
                                model.deleteWord()
                                try? await Task.sleep(for: .milliseconds(160))
                            } else {
                                model.deleteBackward()
                                try? await Task.sleep(for: .milliseconds(80))
                            }
                        }
                    }
                }
                .onEnded { _ in
                    repeatTask?.cancel()
                    repeatTask = nil
                    pressed = false
                }
        )
        .accessibilityElement()
        .accessibilityLabel("Löschen")
        .accessibilityAddTraits(.isKeyboardKey)
        .accessibilityAction { model.deleteBackward() }
    }
}

// MARK: Funktionstasten

struct FunctionKey: View {
    let spec: KeySpec
    let model: KeyboardModel
    let metrics: KeyMetrics

    @State private var pressed = false

    var body: some View {
        let palette = KeyPalette(isDark: model.isDark)
        let width = metrics.width(spec.width)
        Group {
            if spec.kind == .globe {
                KeyCap(palette: palette, fill: palette.function, width: width, height: metrics.height) {
                    GlobeKeyButton(controller: model.controller, isDark: model.isDark)
                        .opacity(model.trackpad ? 0 : 1)
                }
            } else {
                KeyCap(palette: palette, fill: fill(palette), width: width, height: metrics.height) {
                    label(palette)
                        .opacity(model.trackpad ? 0 : 1)
                }
                .contentShape(.rect)
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { _ in
                            guard !pressed else { return }
                            pressed = true
                            model.feedback()
                            // Shift reagiert beim Drücken (für Doppeltipp = Feststelltaste).
                            if spec.kind == .shift { model.tapShift() }
                        }
                        .onEnded { _ in
                            pressed = false
                            action()
                        }
                )
            }
        }
        .accessibilityElement()
        .accessibilityLabel(accessibilityTitle)
        .accessibilityAddTraits(.isKeyboardKey)
        .accessibilityAction { if spec.kind == .shift { model.tapShift() } else { action() } }
    }

    private func fill(_ palette: KeyPalette) -> Color {
        switch spec.kind {
        case .shift:
            return model.shift == .off ? (pressed ? palette.letter : palette.function) : palette.letter
        case .ret:
            if model.returnType.isAction && model.returnEnabled { return pressed ? palette.function : palette.action }
            return pressed ? palette.letter : palette.function
        case .mic:
            if model.dictation == .recording { return .red }
            return pressed ? palette.letter : palette.function
        default:
            return pressed ? palette.letter : palette.function
        }
    }

    @ViewBuilder
    private func label(_ palette: KeyPalette) -> some View {
        switch spec.kind {
        case .shift:
            Image(systemName: model.shift == .locked ? "capslock.fill" : model.shift == .once ? "shift.fill" : "shift")
                .font(.system(size: 19, weight: .regular))
                .foregroundStyle(palette.text)
        case .toNumbers:
            Text("123").font(.system(size: 16)).foregroundStyle(palette.text)
        case .toSymbols:
            Text("#+=").font(.system(size: 16)).foregroundStyle(palette.text)
        case .toLetters:
            Text("ABC").font(.system(size: 16)).foregroundStyle(palette.text)
        case .mic:
            switch model.dictation {
            case .recording:
                Image(systemName: "stop.fill").font(.system(size: 17, weight: .semibold)).foregroundStyle(.white)
            case .transcribing, .opening:
                ProgressView().controlSize(.small)
            case .idle:
                Image(systemName: "waveform")
                    .font(.system(size: 19, weight: .semibold))
                    .foregroundStyle(palette.accent)
            }
        case .ret:
            let actionStyle = model.returnType.isAction && model.returnEnabled
            Group {
                if let title = model.returnType.title {
                    Text(title).font(.system(size: 16))
                } else {
                    Image(systemName: "return.left").font(.system(size: 19))
                }
            }
            .foregroundStyle(actionStyle ? Color.white : palette.text.opacity(model.returnEnabled ? 1 : 0.35))
        default:
            EmptyView()
        }
    }

    private func action() {
        switch spec.kind {
        case .toNumbers: model.page = .numbers
        case .toSymbols: model.page = .symbols
        case .toLetters:
            model.page = .letters
            model.refresh()
        case .mic: model.micTapped()
        case .ret: model.returnKey()
        default: break
        }
    }

    private var accessibilityTitle: String {
        switch spec.kind {
        case .shift: model.shift == .locked ? "Feststelltaste" : "Umschalttaste"
        case .toNumbers: "Zahlen"
        case .toSymbols: "Symbole"
        case .toLetters: "Buchstaben"
        case .globe: "Nächste Tastatur"
        case .mic:
            switch model.dictation {
            case .recording: "Diktat beenden"
            case .transcribing: "Transkribiere"
            default: "Diktieren mit Whisper"
            }
        case .ret: model.returnType.title ?? "Zeilenumbruch"
        default: ""
        }
    }
}
