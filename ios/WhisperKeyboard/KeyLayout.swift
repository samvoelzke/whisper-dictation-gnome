import Foundation

// Tastenbelegung wie Apples deutsche iPhone-Tastatur (QWERTZ).

enum KeyKind: Hashable {
    case char(String)
    case shift
    case delete
    case toNumbers      // „123“
    case toSymbols      // „#+=“
    case toLetters      // „ABC“
    case globe
    case mic
    case space
    case ret
}

enum KeyboardPage: Hashable {
    case letters, numbers, symbols
}

/// Breitenklasse einer Taste in einer Zeile.
enum KeyWidth: Hashable {
    case unit          // normale Buchstabentaste
    case wide          // Shift / Löschen (Rest der Zeile)
    case punctuation   // „. , ? ! '“ auf den Zahlenseiten (breiter)
    case bottom        // 123 / ABC / Globus / Mikrofon
    case flexible      // Leerzeichen
    case returnKey
}

struct KeySpec: Identifiable, Hashable {
    let id: String
    let kind: KeyKind
    let width: KeyWidth

    static func char(_ s: String, _ width: KeyWidth = .unit) -> KeySpec { KeySpec(id: "c:" + s, kind: .char(s), width: width) }
    static func fn(_ kind: KeyKind, _ id: String, _ width: KeyWidth) -> KeySpec { KeySpec(id: id, kind: kind, width: width) }

    /// Funktionstasten sind grau hinterlegt.
    var isFunction: Bool {
        switch kind {
        case .char, .space: false
        default: true
        }
    }
}

enum KeyLayout {
    /// Die drei oberen Zeilen einer Seite (die untere Zeile ist für alle Seiten gleich).
    static func rows(_ page: KeyboardPage) -> [[KeySpec]] {
        switch page {
        case .letters:
            return [
                "qwertzuiopü".map { .char(String($0)) },
                "asdfghjklöä".map { .char(String($0)) },
                [.fn(.shift, "shift", .wide)] + "yxcvbnm".map { .char(String($0)) } + [.fn(.delete, "delete", .wide)],
            ]
        case .numbers:
            return [
                "1234567890".map { .char(String($0)) },
                ["-", "/", ":", ";", "(", ")", "€", "&", "@", "\""].map { .char($0) },
                [.fn(.toSymbols, "symbols", .wide)] + [".", ",", "?", "!", "'"].map { .char($0, .punctuation) } + [.fn(.delete, "delete", .wide)],
            ]
        case .symbols:
            return [
                ["[", "]", "{", "}", "#", "%", "^", "*", "+", "="].map { .char($0) },
                ["_", "\\", "|", "~", "<", ">", "$", "£", "¥", "•"].map { .char($0) },
                [.fn(.toNumbers, "numbers2", .wide)] + [".", ",", "?", "!", "'"].map { .char($0, .punctuation) } + [.fn(.delete, "delete", .wide)],
            ]
        }
    }

    /// Untere Zeile: 123/ABC, Globus (nur wenn nötig), Whisper-Mikrofon, Leerzeichen, Return.
    static func bottomRow(page: KeyboardPage, showsGlobe: Bool) -> [KeySpec] {
        var row: [KeySpec] = [page == .letters ? .fn(.toNumbers, "numbers", .bottom) : .fn(.toLetters, "letters", .bottom)]
        if showsGlobe { row.append(.fn(.globe, "globe", .bottom)) }
        row.append(.fn(.mic, "mic", .bottom))
        row.append(.fn(.space, "space", .flexible))
        row.append(.fn(.ret, "return", .returnKey))
        return row
    }

    /// Anzahl der „Einheiten“ in der breitesten Zeile einer Seite (für die Tastenbreite).
    static func columns(_ page: KeyboardPage) -> Int { page == .letters ? 11 : 10 }

    /// Akzente / Varianten beim langen Drücken (erstes Element = Grundzeichen).
    static func alternates(for base: String) -> [String] {
        let lower = base.lowercased()
        let table: [String: [String]] = [
            "a": ["a", "à", "á", "â", "ä", "æ", "ã", "å", "ā"],
            "e": ["e", "è", "é", "ê", "ë", "ē", "ė", "ę"],
            "i": ["i", "î", "ï", "í", "ī", "į", "ì"],
            "o": ["o", "ô", "ö", "ò", "ó", "œ", "ø", "ō", "õ"],
            "u": ["u", "û", "ü", "ù", "ú", "ū"],
            "ü": ["ü", "u", "û", "ù", "ú", "ū"],
            "ö": ["ö", "o", "ô", "ò", "ó", "œ", "ø", "ō", "õ"],
            "ä": ["ä", "a", "à", "á", "â", "æ", "ã", "å", "ā"],
            "s": ["s", "ß", "ś", "š"],
            "c": ["c", "ç", "ć", "č"],
            "n": ["n", "ñ", "ń"],
            "y": ["y", "ÿ"],
            "z": ["z", "ž", "ź", "ż"],
            "l": ["l", "ł"],
            "-": ["-", "–", "—", "•"],
            "?": ["?", "¿"],
            "!": ["!", "¡"],
            "€": ["€", "$", "£", "¥", "₩"],
            "$": ["$", "€", "£", "¥", "₩"],
            "\"": ["\"", "„", "“", "”", "«", "»"],
            "'": ["'", "‚", "‘", "’", "`"],
            ".": [".", "…"],
            "&": ["&", "§"],
            "0": ["0", "°"],
            "/": ["/", "\\"],
        ]
        guard let list = table[lower] else { return [] }
        // Großbuchstaben bleiben groß (ß hat keine Großform auf der Tastatur).
        if base != lower {
            return list.map { $0 == "ß" ? "ẞ" : $0.uppercased() }
        }
        return list
    }

    /// Text der Return-Taste (nil = Symbol „return.left“).
    static func returnTitle(_ type: UIReturnKeyTypeName) -> String? { type.title }
}

/// Entkoppelt die Return-Beschriftung von UIKit (für die Logik im Modell).
enum UIReturnKeyTypeName: Hashable {
    case standard, go, search, join, next, route, send, done, emergencyCall, `continue`

    var title: String? {
        switch self {
        case .standard: nil
        case .go: "Los"
        case .search: "Suchen"
        case .join: "Beitreten"
        case .next: "Weiter"
        case .route: "Route"
        case .send: "Senden"
        case .done: "Fertig"
        case .emergencyCall: "Notruf"
        case .continue: "Weiter"
        }
    }

    var isAction: Bool { self != .standard }
}
