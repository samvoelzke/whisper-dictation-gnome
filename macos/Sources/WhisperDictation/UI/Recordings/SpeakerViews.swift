import SwiftUI

/// People button in the detail header: avatars + names by talk time, popover to name speakers.
struct SpeakerButton: View {
    let base: String
    let transcript: String
    let onChange: () -> Void
    @State private var open = false
    @State private var renaming: String?

    private var ranked: [(String, Double)] {
        let talk = SpeakerService.talkTime(base)
        let names = Transcript.speakers(transcript)
        let known = talk.map(\.0)
        return talk + names.filter { !known.contains($0) }.map { ($0, 0) }
    }

    var body: some View {
        let ranked = ranked
        let colors = SpeakerPalette.colors(for: Transcript.speakers(transcript))
        Button { open = true } label: {
            HStack(spacing: 6) {
                HStack(spacing: -6) {
                    ForEach(ranked.prefix(4), id: \.0) { name, _ in
                        Text(SpeakerPalette.initials(name)).font(.system(size: 8.5, weight: .bold)).foregroundStyle(.white)
                            .frame(width: 20, height: 20).background((colors[name] ?? .gray).gradient, in: .circle)
                            .overlay(Circle().strokeBorder(.background, lineWidth: 1.5))
                    }
                }
                Text(ranked.prefix(3).map(\.0).joined(separator: ", ") + (ranked.count > 3 ? " +\(ranked.count - 3)" : ""))
                    .font(.system(size: 12)).foregroundStyle(.secondary).lineLimit(1)
            }
        }
        .buttonStyle(.plain)
        .help("Sprecher benennen — Stimmen werden künftig erkannt")
        .popover(isPresented: $open) {
            VStack(alignment: .leading, spacing: 10) {
                Text("Wer spricht — klicken zum Benennen").font(.headline)
                FlowLayout(spacing: 6) {
                    ForEach(ranked, id: \.0) { name, seconds in
                        let time = seconds >= 60 ? "\(Int((seconds / 60).rounded())) min" : "\(Int(seconds)) s"
                        Chip(title: seconds > 0 ? "\(name) · \(time)" : name) {
                            if name == "Ich" { RecorderController.shared.say("Das bist du — erkannt über dein Stimmprofil.") }
                            else { open = false; renaming = name }
                        }
                        .help(name == "Ich" ? "Deine Stimme — über dein Stimmprofil erkannt"
                              : name.hasPrefix("Sprecher ") ? "Klicken zum Benennen — die Stimme wird künftig automatisch erkannt"
                              : "Aus dem Stimm-Register erkannt — klicken zum Umbenennen")
                    }
                }
            }
            .padding(16)
            .frame(width: 360)
        }
        .sheet(item: Binding(get: { renaming.map { NameRef(name: $0) } }, set: { renaming = $0?.name })) { ref in
            RenameSpeakerSheet(base: base, old: ref.name, onChange: onChange)
        }
    }

    struct NameRef: Identifiable { let name: String; var id: String { name } }
}

struct RenameSpeakerSheet: View {
    let base: String
    let old: String
    let onChange: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Wer ist „\(old)“?").font(.system(size: 18, weight: .bold))
            Text("Ein Name ersetzt das Label im Transkript; die Stimme wird gemerkt und künftig automatisch erkannt. „Das bin ich“ lernt die Stimme stattdessen in dein eigenes Stimmprofil.")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            TextField("z. B. Anna", text: $name).textFieldStyle(.roundedBorder).onSubmit(rename)
                .onChange(of: name) { _, v in if v.count > 20 { name = String(v.prefix(20)) } }
            HStack {
                Button("Abbrechen") { dismiss() }.buttonStyle(.soft).keyboardShortcut(.cancelAction)
                Spacer()
                Button {
                    let r = RecorderController.shared
                    do {
                        let count = try SpeakerService.shared.markMe(base, label: old)
                        r.say("Deine Stimme gelernt ✓ (Profil: \(count) Probe(n))")
                    } catch { r.say("Fehlgeschlagen: \(error.localizedDescription)") }
                    onChange(); dismiss()
                } label: { Label("Das bin ich", systemImage: "person.crop.circle.badge.checkmark") }
                .buttonStyle(.soft)
                Button("Benennen", action: rename).buttonStyle(.pill).keyboardShortcut(.defaultAction)
            }
        }
        .padding(22)
        .frame(width: 440)
        .onAppear { name = old.hasPrefix("Sprecher ") ? "" : old }
    }

    private func rename() {
        let r = RecorderController.shared
        let new = name.trimmingCharacters(in: .whitespaces)
        guard !new.isEmpty, !new.contains(":") else { r.say("Bitte einen Namen ohne Doppelpunkt eingeben."); return }
        do {
            let result = try SpeakerService.shared.rename(base, from: old, to: new)
            var msg = "„\(new)“ gespeichert"
            if result.voiceSaved { msg += " — wird künftig automatisch erkannt" }
            if !result.also.isEmpty { msg += ", auch in \(result.also.count) weiteren Aufnahme(n) benannt" }
            r.say(msg + " ✓")
        } catch { r.say("Benennen fehlgeschlagen: \(error.localizedDescription)") }
        onChange(); dismiss()
    }
}

/// Speaker name in the transcript: move this paragraph to another speaker.
struct ReassignSpeakerButton: View {
    let base: String
    let paragraph: TranscriptParagraph
    let speaker: String
    let color: Color
    let onChange: () -> Void
    @State private var open = false
    @State private var renaming = false

    private var labels: [String] {
        var out: [String] = []
        for l in (SpeakerService.readFile(base)?.segments.map(\.label) ?? []) + Transcript.speakers(RecordingLibrary.transcript(base))
        where !out.contains(l) { out.append(l) }
        return out
    }

    private var nextNew: String {
        let n = labels.compactMap { $0.hasPrefix("Sprecher ") ? Int($0.dropFirst(9)) : nil }.max() ?? 1
        return "Sprecher \(n + 1)"
    }

    var body: some View {
        Button(speaker) { open = true }
            .buttonStyle(.plain)
            .font(.system(size: 13, weight: .semibold))
            .foregroundStyle(color)
            .help("Diesen Abschnitt einem anderen Sprecher zuordnen")
            .popover(isPresented: $open) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Absatz [\(paragraph.stamp ?? "")] gehört zu …").font(.headline).padding(.bottom, 4)
                    ForEach(labels.filter { $0 != speaker }, id: \.self) { l in
                        Button(l) { assign(l) }.buttonStyle(.borderless)
                    }
                    Button("Neuer Sprecher (\(nextNew))") { assign(nextNew) }.buttonStyle(.borderless)
                    Divider()
                    Button("„\(speaker)“ überall ändern …") { open = false; renaming = true }.buttonStyle(.borderless)
                }
                .padding(14)
                .frame(minWidth: 240, alignment: .leading)
            }
            .sheet(isPresented: $renaming) { RenameSpeakerSheet(base: base, old: speaker, onChange: onChange) }
    }

    private func assign(_ name: String) {
        open = false
        guard let stamp = paragraph.stamp else { return }
        do {
            _ = try SpeakerService.shared.reassign(base, stamp: stamp, to: name)
            RecorderController.shared.say("Absatz [\(stamp)] → „\(name)“ ✓")
        } catch { RecorderController.shared.say("Zuordnen fehlgeschlagen: \(error.localizedDescription)") }
        onChange()
    }
}

/// Settings group "Sprechererkennung".
struct SpeakerSettingsSection: View {
    @State private var service = SpeakerService.shared
    @State private var profileCount = SpeakerService.loadProfile()?.count ?? 0
    @State private var registry = SpeakerService.loadRegistry()
    @State private var showVoices = false
    @State private var error: String?

    var body: some View {
        let store = ConfigStore.shared
        Section {
            Toggle(isOn: Binding(get: { store.config.speakerEnabled }, set: { on in
                store.config.speakerEnabled = on
                guard on else { return }
                Task {
                    do { try await service.ensureModels(); error = nil }
                    catch { self.error = "Modell-Download fehlgeschlagen (Internet?)."; store.config.speakerEnabled = false }
                }
            })) {
                Text("Sprechererkennung aktivieren")
                Text(service.downloading ? "Lade Sprecher-Modelle …" : "Einmaliger Modell-Download (~30 MB), läuft danach komplett auf diesem Mac.")
            }
            if let error { Text(error).foregroundStyle(.red).font(.callout) }
            Toggle(isOn: Binding(get: { store.config.speakerAutolearn }, set: { store.config.speakerAutolearn = $0 })) {
                Text("Stimme aus Diktaten lernen")
                Text("Jedes Diktat ab 2 Sekunden verfeinert dein Stimmprofil.")
            }
            .disabled(!store.config.speakerEnabled)
            LabeledContent {
                Button("Zurücksetzen") { service.resetProfile(); profileCount = 0 }.disabled(profileCount == 0)
            } label: {
                Text("Stimmprofil")
                Text(profileCount > 0 ? "Aus \(profileCount) Diktat(en) gelernt" : "Noch nichts gelernt — diktiere ein paar Sätze.")
            }
            LabeledContent {
                Button("Verwalten …") { registry = SpeakerService.loadRegistry(); showVoices = true }.disabled(registry.isEmpty)
            } label: {
                Text("Bekannte Stimmen")
                Text(registry.isEmpty ? "Noch keine — benenne Sprecher in einer Aufnahme." : registry.keys.sorted().joined(separator: ", "))
            }
        } header: { Text("Sprechererkennung") } footer: {
            Text("Lernt deine Stimme aus jedem Diktat. In Aufnahmen wird dann „Ich“ von anderen Sprechern unterschieden. Alles lokal.")
        }
        .onAppear {
            profileCount = SpeakerService.loadProfile()?.count ?? 0
            registry = SpeakerService.loadRegistry()
        }
        .sheet(isPresented: $showVoices) {
            VStack(alignment: .leading, spacing: 12) {
                Text("Bekannte Stimmen").font(.title3.bold())
                Text("Diese Stimmen werden in neuen Aufnahmen automatisch erkannt und mit Namen beschriftet.").foregroundStyle(.secondary)
                List {
                    ForEach(registry.keys.sorted(), id: \.self) { name in
                        HStack {
                            VStack(alignment: .leading) {
                                Text(name).font(.headline)
                                Text("aus \(registry[name]?.count ?? 0) Aufnahme(n) gelernt").font(.caption).foregroundStyle(.secondary)
                            }
                            Spacer()
                            Button { service.forgetVoice(name); registry = SpeakerService.loadRegistry() } label: { Image(systemName: "trash") }
                                .buttonStyle(.borderless).help("Stimme vergessen")
                        }
                    }
                }
                .frame(minHeight: 220)
                HStack { Spacer(); Button("Fertig") { showVoices = false }.buttonStyle(.pill).keyboardShortcut(.defaultAction) }
            }
            .padding(20)
            .frame(width: 420, height: 400)
        }
    }
}
