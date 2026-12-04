import SwiftUI

/// Transcript as a conversation: consecutive paragraphs of one speaker form a turn.
struct TranscriptPane: View {
    let base: String
    let text: String
    let transcribed: Bool
    let colors: [String: Color]
    let onSaved: () -> Void
    @Environment(RecorderController.self) private var recorder
    @State private var searching = false
    @State private var query = ""
    @State private var editing = false
    @State private var draft = ""
    @State private var hitIndex = 0
    private let player = AudioPlayer.shared

    struct Turn: Identifiable {
        var speaker: String?
        var paragraphs: [TranscriptParagraph]
        var id: Int { paragraphs.first?.index ?? 0 }
        var start: Double? { paragraphs.first?.seconds }
    }

    private var turns: [Turn] {
        var out: [Turn] = []
        for p in Transcript.parse(text) {
            if let last = out.last, last.speaker == p.speaker, p.speaker != nil { out[out.count - 1].paragraphs.append(p) }
            else { out.append(Turn(speaker: p.speaker, paragraphs: [p])) }
        }
        return out
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 4) {
                if searching {
                    SearchField(prompt: "Im Transkript suchen …", text: $query)
                        .frame(maxWidth: 300)
                        .onSubmit { hitIndex += 1 }
                    if !query.isEmpty {
                        Text("\(hits.count) Treffer").font(.system(size: 12)).foregroundStyle(.secondary).padding(.leading, 6)
                    }
                }
                Spacer()
                IconButton(symbol: "magnifyingglass", help: "Im Transkript suchen", tint: searching ? Theme.accent : nil) {
                    searching.toggle(); if !searching { query = "" }
                }
                IconButton(symbol: "doc.on.doc", help: "Transkript kopieren") {
                    Exporter.copy(text)
                    recorder.say("In Zwischenablage kopiert ✓")
                }
                IconButton(symbol: editing ? "checkmark" : "pencil", help: editing ? "Fertig bearbeiten" : "Transkript als Text bearbeiten",
                           tint: editing ? Theme.accent : nil) { setEditing(!editing) }
            }
            .disabled(!transcribed && text.isEmpty)

            if text.isEmpty {
                EmptyState(symbol: "text.quote", title: "Noch kein Transkript",
                           message: recorder.jobs[base] != nil ? "Wird gerade erstellt …" : "Whisper schreibt die Aufnahme hier Wort für Wort mit – lokal auf diesem Mac.") {
                    if recorder.jobs[base] == nil && RecordingLibrary.audioURL(base) != nil {
                        Button { recorder.transcribe(base) } label: { Label("Transkribieren", systemImage: "waveform") }.buttonStyle(.pill)
                    }
                }
            } else if editing {
                TextEditor(text: $draft)
                    .font(.system(size: 14))
                    .lineSpacing(4)
                    .scrollContentBackground(.hidden)
                    .padding(16)
                    .frame(minHeight: 520)
                    .cardStyle()
            } else {
                ScrollViewReader { proxy in
                    LazyVStack(alignment: .leading, spacing: 4) {
                        ForEach(turns) { turn in
                            turnView(turn).id(turn.id)
                        }
                    }
                    .padding(12)
                    .cardStyle()
                    .onChange(of: query) { scrollToHit(proxy) }
                    .onChange(of: hitIndex) { scrollToHit(proxy) }
                }
            }
        }
    }

    private var hits: [Int] {
        guard !query.isEmpty else { return [] }
        return turns.filter { t in t.paragraphs.contains { $0.body.localizedCaseInsensitiveContains(query) } }.map(\.id)
    }

    private func scrollToHit(_ proxy: ScrollViewProxy) {
        let h = hits
        guard !h.isEmpty else { return }
        withAnimation { proxy.scrollTo(h[hitIndex % h.count], anchor: .center) }
    }

    private func setEditing(_ on: Bool) {
        if on { draft = text; editing = true; return }
        editing = false
        let trimmed = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, draft != text else { return }
        RecordingLibrary.writeTranscript(base, draft.hasSuffix("\n") ? draft : draft + "\n")
        onSaved()
        recorder.say("Transkript gespeichert ✓")
    }

    private var playingTurnID: Int? {
        guard player.isCurrent(base), player.hasStarted else { return nil }
        return turns.last { ($0.start ?? .infinity) <= player.position + 0.3 }?.id
    }

    @ViewBuilder
    private func turnView(_ turn: Turn) -> some View {
        let color = turn.speaker.flatMap { colors[$0] } ?? .secondary
        let playing = playingTurnID == turn.id
        HStack(alignment: .top, spacing: 14) {
            if let speaker = turn.speaker {
                Text(SpeakerPalette.initials(speaker))
                    .font(.system(size: speaker == "Ich" ? 10.5 : 12.5, weight: .bold))
                    .foregroundStyle(color)
                    .frame(width: 34, height: 34)
                    .background(color.opacity(0.14), in: .circle)
            }
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 8) {
                    if let speaker = turn.speaker {
                        ReassignSpeakerButton(base: base, paragraph: turn.paragraphs[0], speaker: speaker, color: color, onChange: onSaved)
                    }
                    if let stamp = turn.paragraphs.first?.stamp, let s = turn.start {
                        Button { player.play(base, from: s) } label: {
                            HStack(spacing: 3) {
                                Image(systemName: playing ? "speaker.wave.2.fill" : "play.fill").font(.system(size: 7.5, weight: .bold))
                                Text(stamp).font(.system(size: 11, weight: .medium).monospacedDigit())
                            }
                            .foregroundStyle(playing ? Theme.accent : .secondary)
                            .padding(.horizontal, 7).padding(.vertical, 2)
                            .background(playing ? Theme.accent.opacity(0.12) : Theme.subtle, in: .capsule)
                        }
                        .buttonStyle(.plain)
                        .help("Ab hier abspielen")
                        .disabled(RecordingLibrary.audioURL(base) == nil)
                    }
                }
                ForEach(turn.paragraphs) { p in
                    highlighted(p.body)
                        .font(.system(size: 15))
                        .lineSpacing(4)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(12)
        .background(playing ? Theme.accent.opacity(0.06) : .clear, in: .rect(cornerRadius: 12, style: .continuous))
        .animation(.easeOut(duration: 0.2), value: playing)
    }

    private func highlighted(_ body: String) -> Text {
        guard !query.isEmpty else { return Text(body) }
        var attr = AttributedString(body)
        var searchStart = attr.startIndex
        while let range = attr[searchStart...].range(of: query, options: .caseInsensitive) {
            attr[range].backgroundColor = Color.yellow.opacity(0.45)
            searchStart = range.upperBound
        }
        return Text(attr)
    }
}
