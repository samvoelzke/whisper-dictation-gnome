import SwiftUI

/// Shown when the keyboard opened the app to start a dictation session.
struct DictationReadyView: View {
    @State private var session = DictationSession.shared
    @State private var engine = WhisperEngine.shared
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            VStack(spacing: 20) {
                Spacer()
                Image(systemName: session.phase == .recording ? "waveform" : "mic.fill")
                    .font(.system(size: 56))
                    .foregroundStyle(session.phase == .recording ? Color.red : Color.accentColor)
                    .symbolEffect(.variableColor.iterative, isActive: session.phase == .recording)
                Text(title).font(.title2.bold()).multilineTextAlignment(.center)
                Text(detail).foregroundStyle(.secondary).multilineTextAlignment(.center).padding(.horizontal, 32)
                if let message = session.message {
                    Text(message).font(.footnote).foregroundStyle(.orange).multilineTextAlignment(.center).padding(.horizontal, 32)
                }
                if !engine.isDownloaded {
                    NavigationLink("Modell laden") { DictationSettingsView() }
                        .buttonStyle(.borderedProminent)
                }
                Spacer()
                Button("Diktat beenden", role: .destructive) { session.end(); dismiss() }
                    .padding(.bottom, 24)
            }
            .frame(maxWidth: .infinity)
            .navigationTitle("Diktat")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Fertig") { dismiss() } } }
        }
    }

    private var title: String {
        switch session.phase {
        case .recording: "Hört zu …"
        case .transcribing: "Transkribiere …"
        case .loading: "Modell wird geladen …"
        case .off: "Diktat ist aus"
        default: "Diktat bereit"
        }
    }

    private var detail: String {
        session.isActive
            ? "Wechsle zurück zur vorherigen App (oben links „‹ Zurück“ oder unten nach rechts wischen) und tippe auf das Mikrofon der Whisper Tastatur. Das Diktat bleibt 5 Minuten bereit."
            : "Starte das Diktat über das Mikrofon der Whisper Tastatur."
    }
}

/// Settings › Diktat & Tastatur.
struct DictationSettingsView: View {
    @State private var engine = WhisperEngine.shared
    @State private var session = DictationSession.shared
    @State private var newTerm = ""
    @State private var testResult: String?
    @State private var testing = false

    var body: some View {
        @Bindable var engine = engine
        Form {
            Section {
                Label("Einstellungen › Allgemein › Tastatur › Tastaturen › Neue Tastatur hinzufügen › Whisper Tastatur", systemImage: "1.circle")
                Label("Whisper Tastatur antippen und „Vollen Zugriff erlauben“ einschalten – nötig für das Mikrofon und das Öffnen dieser App.", systemImage: "2.circle")
                Label("Beim ersten Diktat öffnet sich Whisper Rekorder kurz, danach zurückwischen und lossprechen.", systemImage: "3.circle")
            } header: {
                Text("Tastatur einrichten")
            } footer: {
                Text("Erkannt wird nur auf dem iPhone (WhisperKit, Neural Engine). Tastaturen anderer Anbieter bekommen keine Autokorrektur, Wortvorhersage und Wischen-Tippen von Apple – die Whisper Tastatur bietet eine einfache Vorschlagsleiste.")
            }

            Section {
                Picker("Modell", selection: $engine.choice) {
                    ForEach(WhisperEngine.Choice.allCases) { Text($0.title).tag($0) }
                }
                LabeledContent("Verwendet", value: engine.variantTitle)
                switch engine.state {
                case .notDownloaded:
                    Button("Modell laden", systemImage: "arrow.down.circle") { Task { await engine.download() } }
                case .downloading(let f):
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Wird geladen … \(Int(f * 100)) %").font(.subheadline)
                        ProgressView(value: f)
                    }
                case .loading:
                    HStack { ProgressView(); Text("Modell wird vorbereitet …") }
                case .ready:
                    Label("Auf dem iPhone – bereit", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
                case .failed(let text):
                    Text(text).foregroundStyle(.red).font(.footnote)
                    Button("Erneut versuchen") { Task { await engine.download() } }
                }
            } header: {
                Text("Sprachmodell")
            } footer: {
                Text("Automatisch: Large v3 Turbo ab 6 GB Arbeitsspeicher, sonst Small. Einmaliger Download vom Modell-Archiv auf Hugging Face, danach komplett offline.")
            }

            Section {
                ForEach(engine.dictionary, id: \.self) { term in Text(term) }
                    .onDelete { engine.dictionary.remove(atOffsets: $0) }
                HStack {
                    TextField("Neuer Begriff", text: $newTerm).onSubmit(addTerm)
                    Button("Hinzufügen", action: addTerm).disabled(newTerm.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            } header: {
                Text("Wörterbuch")
            } footer: {
                Text("Namen und Fachbegriffe, die Whisper richtig schreiben soll.")
            }

            Section("Startprompt") {
                TextField("Startprompt", text: $engine.initialPrompt, axis: .vertical).lineLimit(2...5)
            }

            Section {
                LabeledContent("Status", value: session.isActive ? "läuft" : "aus")
                if session.isActive {
                    Button("Diktat beenden", role: .destructive) { session.end() }
                } else {
                    Button("Diktat starten") { session.start() }
                }
            } header: {
                Text("Diktat-Sitzung")
            } footer: {
                Text("Während die Sitzung läuft, zeigt iOS den orangen Mikrofon-Punkt. Aufgenommen wird nur zwischen den Tipps auf das Mikrofon der Tastatur.")
            }

            #if DEBUG
            Section("Test") {
                Button(testing ? "Transkribiere …" : "Testdatei transkribieren") { runTest() }.disabled(testing)
                if let testResult { Text(testResult).font(.callout) }
                if let d = engine.lastDuration { LabeledContent("Dauer", value: String(format: "%.1f s", d)) }
            }
            #endif
        }
        .navigationTitle("Diktat & Tastatur")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { engine.refreshState() }
    }

    private func addTerm() {
        let t = newTerm.trimmingCharacters(in: .whitespaces)
        guard !t.isEmpty, !engine.dictionary.contains(t) else { return }
        engine.dictionary.append(t)
        newTerm = ""
    }

    #if DEBUG
    /// Transcribes `Import/dictation-test.*` from the app container (simulator test).
    private func runTest() {
        let files = (try? FileManager.default.contentsOfDirectory(at: Paths.importInbox, includingPropertiesForKeys: nil)) ?? []
        guard let file = files.first(where: { $0.lastPathComponent.hasPrefix("dictation-test") }) else {
            testResult = "Keine Datei Import/dictation-test.* gefunden."
            return
        }
        testing = true
        Task {
            do { testResult = try await engine.transcribeFile(file) } catch { testResult = "Fehler: \(error.localizedDescription)" }
            testing = false
        }
    }
    #endif
}
