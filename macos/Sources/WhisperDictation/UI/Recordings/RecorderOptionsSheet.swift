import SwiftUI

/// "Rekorder-Optionen" – devices, model, automation. Every change applies immediately.
struct RecorderOptionsSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(DictationController.self) private var controller
    @State private var mics: [AudioInputDevice] = []

    private var store: ConfigStore { ConfigStore.shared }

    private let recorderModels = ["openai_whisper-large-v3_947MB", "openai_whisper-large-v3", "openai_whisper-large-v3-v20240930_turbo",
                                  "openai_whisper-large-v3-v20240930_turbo_632MB", "distil-whisper_distil-large-v3"]
    private let languages = ["de", "en", "auto", "fr", "es", "it", "nl", "pt"]

    var body: some View {
        @Bindable var store = store
        VStack(spacing: 0) {
            HStack {
                Text("Aufnahme-Optionen").font(.system(size: 18, weight: .bold))
                Spacer()
                Button("Fertig") { dismiss() }.buttonStyle(.pill).keyboardShortcut(.defaultAction)
            }
            .padding(.horizontal, 20).padding(.vertical, 14)
            Divider()
            Form {
                Section {
                    Picker("Quelle", selection: $store.config.recorderSource) {
                        Text("Mikrofon + System-Ton (Meeting)").tag(RecorderSource.both)
                        Text("Nur System-Ton (Call/Video)").tag(RecorderSource.system)
                        Text("Nur Mikrofon (Präsenz)").tag(RecorderSource.mic)
                    }
                    Picker("Mikrofon", selection: $store.config.recorderMicUID) {
                        Text("Wie beim Diktieren").tag("")
                        ForEach(mics) { Text(String($0.name.prefix(46))).tag($0.uid) }
                    }
                    Picker("Qualität", selection: $store.config.recorderBitrate) {
                        Text("Sprache — klein (24 kbit)").tag(24)
                        Text("Standard (32 kbit)").tag(32)
                        Text("Hoch (64 kbit)").tag(64)
                        Text("Musik (96 kbit)").tag(96)
                    }
                } header: { Text("Aufnahme") } footer: {
                    Text("Der Systemton wird direkt vom Mac abgegriffen – beim ersten Mal fragt macOS nach „Systemaudioaufnahme“.")
                }

                Section("Transkription und Notizen") {
                    Picker("Modell", selection: $store.config.recorderModel) {
                        ForEach(recorderModels, id: \.self) { v in
                            let m = WhisperModel.named(v)
                            Text("\(m.name) — \(m.size)\(controller.downloadedVariants.contains(v) ? "" : " · wird geladen")").tag(v)
                        }
                    }
                    Picker(selection: $store.config.recorderLanguage) {
                        ForEach(languages, id: \.self) { code in
                            let l = LanguageOption.named(code)
                            Text(code == "auto" ? "Auto-Erkennung" : l.name).tag(code)
                        }
                    } label: {
                        Text("Sprache")
                        Text("Auto erkennt Deutsch, Englisch und mehr selbst und übersetzt nichts. Eine feste Sprache zwingt Whisper, alles in diese Sprache zu übertragen.")
                    }
                    Stepper(value: $store.config.recorderChunkSeconds, in: 60...900, step: 30) {
                        Text("Chunk-Länge: \(store.config.recorderChunkSeconds) s")
                        Text("Teil-Speicherung; Grenzen werden an Sprechpausen ausgerichtet")
                    }
                    Toggle(isOn: $store.config.recorderAutoProcess) {
                        Text("Nach Stopp automatisch transkribieren")
                        Text("Danach läuft die Automatik unten.")
                    }
                    Toggle(isOn: $store.config.recorderAutoTitle) {
                        Text("Automatisch einordnen")
                        Text("Die KI vergibt Art und Titel nach der Transkription.")
                    }
                    Toggle(isOn: $store.config.recorderAutoFolder) {
                        Text("Ordner automatisch wählen")
                        Text("Nur für Aufnahmen ohne Ordner; deine eigenen Zuordnungen bleiben.")
                    }
                    .disabled(!store.config.recorderAutoTitle)
                    Toggle(isOn: $store.config.recorderAutoChapters) {
                        Text("Kapitel automatisch erkennen")
                        Text("Sprungmarken am Player, ab 2 Minuten Länge.")
                    }
                    Toggle(isOn: $store.config.recorderAutoSpeakers) {
                        Text("Sprecher automatisch erkennen")
                        Text("Wer sagt was — benötigt aktivierte Sprechererkennung (Einstellungen › KI & Kontext).")
                    }
                    Toggle(isOn: $store.config.recorderAutoNote) {
                        Text("Passende Notiz automatisch erstellen")
                        Text("Meeting → Protokoll · Vorlesung → Lernnotizen · Memo → Zusammenfassung.")
                    }
                    Toggle(isOn: $store.config.recorderAutoTasks) {
                        Text("Aufgaben aus Meetings finden")
                        Text("Landen unter „Aufgaben“, sortiert nach Wichtigkeit.")
                    }
                }

                Section("Export") {
                    LabeledContent {
                        Button("Wählen …") { pickVault() }
                    } label: {
                        Text("Obsidian-Vault")
                        Text(store.config.obsidianVault.isEmpty ? "Nicht gesetzt — wird beim ersten Export gewählt" : store.config.obsidianVault)
                    }
                }
            }
            .formStyle(.grouped)
        }
        .frame(width: 560, height: 680)
        .onAppear { mics = AudioDevices.inputDevices() }
    }

    private func pickVault() {
        if let url = Exporter.chooseFolder(message: "Obsidian-Vault wählen") { store.config.obsidianVault = url.path }
    }
}
