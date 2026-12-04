import Observation
import UIKit

/// Zustand und Logik der Tastatur: Tippen, Shift, Vorschläge, Trackpad und Whisper-Diktat.
@Observable
final class KeyboardModel {
    enum Shift { case off, once, locked }

    enum Dictation: Equatable {
        case idle
        case opening      // App wird geöffnet, um die Sitzung zu starten
        case recording
        case transcribing
    }

    struct Suggestion: Identifiable, Hashable {
        let id: Int
        let text: String
        let isTyped: Bool  // linkes Feld: das getippte Wort in Anführungszeichen
    }

    // MARK: Zustand für die Oberfläche

    var page: KeyboardPage = .letters
    var shift: Shift = .off
    var trackpad = false
    var isDark = false
    var showsGlobe = true
    var hasFullAccess = false
    var returnType: UIReturnKeyTypeName = .standard
    var returnEnabled = true
    var currentWord = ""
    var suggestions: [Suggestion] = []

    var dictation: Dictation = .idle
    /// Pegelverlauf für die Wellenform (neueste rechts).
    var levels: [Double] = Array(repeating: 0, count: 28)
    var elapsed: Double = 0
    /// Kurzer Hinweis / Fehler in der Vorschlagsleiste.
    var barMessage: String?

    @ObservationIgnored weak var controller: KeyboardViewController?
    @ObservationIgnored let suggester = Suggester()
    @ObservationIgnored private var lastShiftTap: Date = .distantPast
    @ObservationIgnored private var lastSpaceTap: Date = .distantPast
    @ObservationIgnored private var messageTask: Task<Void, Never>?
    @ObservationIgnored private var pollTask: Task<Void, Never>?
    @ObservationIgnored private var recordingRequestedAt: Date = .distantPast
    @ObservationIgnored private let haptics = UIImpactFeedbackGenerator(style: .light)

    /// Für die Darwin-Benachrichtigungen (C-Callbacks ohne Kontext).
    static weak var current: KeyboardModel?

    private var proxy: UITextDocumentProxy? { controller?.textDocumentProxy }

    // MARK: Tippen

    func feedback() {
        if hasFullAccess { haptics.impactOccurred() }
        UIDevice.current.playInputClick()
    }

    /// Zeichen, wie es auf der Taste steht (Groß-/Kleinschreibung nach Shift).
    func display(_ char: String) -> String {
        page == .letters && shift != .off ? char.uppercased() : char
    }

    func type(_ text: String) {
        guard let proxy else { return }
        proxy.insertText(text)
        if shift == .once { shift = .off }
        if page != .letters, text == "'" { page = .letters }
        refresh()
    }

    func tapShift() {
        let now = Date()
        if now.timeIntervalSince(lastShiftTap) < 0.3 {
            shift = .locked
        } else {
            shift = shift == .off ? .once : .off
        }
        lastShiftTap = now
    }

    func deleteBackward() {
        guard let proxy else { return }
        proxy.deleteBackward()
        refresh()
    }

    func deleteWord() {
        guard let proxy else { return }
        let n = TextContext.wordDeletionCount(before: proxy.documentContextBeforeInput)
        for _ in 0..<n { proxy.deleteBackward() }
        refresh()
    }

    func space() {
        guard let proxy else { return }
        let now = Date()
        let before = proxy.documentContextBeforeInput ?? ""
        // Doppel-Leerzeichen → „. “
        if now.timeIntervalSince(lastSpaceTap) < 0.35, before.hasSuffix(" "),
           let prev = before.dropLast().last, prev.isLetter || prev.isNumber {
            proxy.deleteBackward()
            proxy.insertText(". ")
            lastSpaceTap = .distantPast
            refresh()
            return
        }
        lastSpaceTap = now
        // Textersetzungen (UILexicon) beim Leerzeichen anwenden, wie bei Apple.
        let word = TextContext.currentWord(before: before)
        if !word.isEmpty, let replacement = suggester.replacement(for: word) {
            for _ in 0..<word.count { proxy.deleteBackward() }
            proxy.insertText(replacement)
        }
        proxy.insertText(" ")
        if page != .letters { page = .letters }
        if shift == .once { shift = .off }
        refresh()
    }

    func returnKey() {
        guard returnEnabled, let proxy else { return }
        proxy.insertText("\n")
        refresh()
    }

    func moveCursor(by offset: Int) {
        guard offset != 0, let proxy else { return }
        proxy.adjustTextPosition(byCharacterOffset: offset)
    }

    func pick(_ suggestion: Suggestion) {
        guard let proxy else { return }
        let word = TextContext.currentWord(before: proxy.documentContextBeforeInput)
        for _ in 0..<word.count { proxy.deleteBackward() }
        proxy.insertText(suggestion.text + " ")
        feedback()
        refresh()
    }

    // MARK: Kontext auswerten

    /// Nach jeder Änderung: Großschreibung, Vorschläge, Return-Taste.
    func refresh() {
        guard let proxy else { return }
        let before = proxy.documentContextBeforeInput

        if shift != .locked {
            switch proxy.autocapitalizationType ?? .sentences {
            case .none: if shift == .once && page != .letters { shift = .off }
            case .allCharacters: shift = .locked
            case .words: if TextContext.atWordStart(before: before) { shift = .once }
            case .sentences: if TextContext.atSentenceStart(before: before) { shift = .once }
            @unknown default: break
            }
        }

        returnType = Self.map(proxy.returnKeyType ?? .default)
        returnEnabled = !(proxy.enablesReturnKeyAutomatically ?? false) || proxy.hasText

        let word = TextContext.currentWord(before: before)
        currentWord = word
        if word.isEmpty {
            suggestions = []
        } else {
            let found = suggester.suggestions(for: word)
            var list = [Suggestion(id: 0, text: word, isTyped: true)]
            for (i, s) in found.enumerated() { list.append(Suggestion(id: i + 1, text: s, isTyped: false)) }
            suggestions = list
        }
    }

    static func map(_ type: UIReturnKeyType) -> UIReturnKeyTypeName {
        switch type {
        case .go: .go
        case .google, .yahoo, .search: .search
        case .join: .join
        case .next: .next
        case .route: .route
        case .send: .send
        case .done: .done
        case .emergencyCall: .emergencyCall
        case .continue: .continue
        default: .standard
        }
    }

    func show(_ message: String, for seconds: Double = 4) {
        messageTask?.cancel()
        barMessage = message
        messageTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(seconds))
            guard !Task.isCancelled else { return }
            self?.barMessage = nil
        }
    }

    // MARK: Whisper-Diktat

    private static let openRequestKey = "dictateRequestedAt"
    private static let lastResultKey = "lastInsertedResultID"

    func micTapped() {
        feedback()
        switch dictation {
        case .recording:
            DictationShared.post(DictationShared.Note.stop)
            dictation = .transcribing
            startPolling()
            return
        case .transcribing:
            return
        case .idle, .opening:
            break
        }
        guard hasFullAccess else {
            show("Für Diktat Vollzugriff erlauben: Einstellungen › Allgemein › Tastatur › Tastaturen › Whisper Tastatur", for: 7)
            return
        }
        if DictationShared.readState()?.isLive == true {
            recordingRequestedAt = Date()
            DictationShared.post(DictationShared.Note.start)
            levels = Array(repeating: 0, count: levels.count)
            elapsed = 0
            barMessage = nil
            dictation = .recording
            startPolling()
        } else {
            UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: Self.openRequestKey)
            dictation = .opening
            show("Whisper Rekorder öffnet sich – danach zurückwischen", for: 8)
            if controller?.openContainingApp(DictationShared.dictateURL) != true {
                dictation = .idle
                show("Whisper Rekorder ließ sich nicht öffnen – bitte die App einmal selbst öffnen.", for: 6)
            } else {
                startPolling()
            }
        }
    }

    func cancelDictation() {
        DictationShared.post(DictationShared.Note.cancel)
        dictation = .idle
        stopPolling()
    }

    /// Beim Erscheinen der Tastatur: Sitzung bereit, nachdem die App geöffnet wurde?
    func checkSessionAfterAppear() {
        let requested = UserDefaults.standard.double(forKey: Self.openRequestKey)
        guard requested > 0, Date().timeIntervalSince1970 - requested < 60 else { return }
        if DictationShared.readState()?.isLive == true {
            UserDefaults.standard.removeObject(forKey: Self.openRequestKey)
            dictation = .idle
            show("Diktat bereit – Mikrofon tippen", for: 5)
        } else {
            dictation = .opening
            startPolling()
        }
    }

    /// Darwin-Benachrichtigung von der App.
    func darwin(_ name: String) {
        switch name {
        case DictationShared.Note.result: deliverResultIfNew()
        case DictationShared.Note.state: pollOnce()
        default: break
        }
    }

    func startPolling() {
        guard pollTask == nil else { return }
        pollTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                let keepGoing = self.pollOnce()
                if !keepGoing { break }
                try? await Task.sleep(for: .milliseconds(self.dictation == .opening ? 500 : 80))
            }
            self?.pollTask = nil
        }
    }

    func stopPolling() {
        pollTask?.cancel()
        pollTask = nil
    }

    /// Liest den Zustand der App. Rückgabe: weiter abfragen?
    @discardableResult
    private func pollOnce() -> Bool {
        let state = DictationShared.readState()
        switch dictation {
        case .idle:
            return false
        case .opening:
            let requested = UserDefaults.standard.double(forKey: Self.openRequestKey)
            if state?.isLive == true {
                UserDefaults.standard.removeObject(forKey: Self.openRequestKey)
                dictation = .idle
                show("Diktat bereit – Mikrofon tippen", for: 5)
                return false
            }
            if requested == 0 || Date().timeIntervalSince1970 - requested > 60 {
                dictation = .idle
                return false
            }
            return true
        case .recording:
            guard let state else { return true }
            if state.phase == "error" {
                dictation = .idle
                show(state.message ?? "Diktat fehlgeschlagen.", for: 5)
                return false
            }
            if state.phase == "recording" {
                levels.removeFirst()
                levels.append(max(0, min(1, state.level)))
                elapsed = state.elapsed
            } else if !state.isLive, Date().timeIntervalSince(recordingRequestedAt) > 3 {
                dictation = .idle
                show("Die Diktat-Sitzung ist beendet – Mikrofon erneut tippen.", for: 5)
                return false
            } else if state.phase == "transcribing" {
                dictation = .transcribing
            }
            return true
        case .transcribing:
            if deliverResultIfNew() { return false }
            if let state, state.phase == "error" {
                dictation = .idle
                show(state.message ?? "Transkription fehlgeschlagen.", for: 5)
                return false
            }
            if let state, !state.isLive, Date().timeIntervalSince(recordingRequestedAt) > 10 {
                dictation = .idle
                show("Die Diktat-Sitzung ist beendet.", for: 4)
                return false
            }
            return true
        }
    }

    /// Fügt ein neues Ergebnis genau einmal ein. Rückgabe: eingefügt.
    @discardableResult
    private func deliverResultIfNew() -> Bool {
        guard let result = DictationShared.readResult() else { return false }
        let last = UserDefaults.standard.string(forKey: Self.lastResultKey)
        guard result.id.uuidString != last, result.at >= recordingRequestedAt.addingTimeInterval(-2) else { return false }
        UserDefaults.standard.set(result.id.uuidString, forKey: Self.lastResultKey)
        insertDictation(result.text)
        dictation = .idle
        stopPolling()
        return true
    }

    private func insertDictation(_ raw: String) {
        guard let proxy else { return }
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else {
            show("Nichts verstanden.", for: 3)
            return
        }
        let before = proxy.documentContextBeforeInput ?? ""
        if TextContext.atSentenceStart(before: before), let first = text.first, first.isLowercase {
            text = first.uppercased() + text.dropFirst()
        }
        let startsWithPunctuation = text.first.map { ".,;:!?)…".contains($0) } ?? false
        if let last = before.last, !last.isWhitespace, !startsWithPunctuation {
            text = " " + text
        }
        proxy.insertText(text)
        refresh()
    }
}
