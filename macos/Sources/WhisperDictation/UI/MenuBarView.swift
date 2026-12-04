import SwiftUI

struct MenuBarView: View {
    @Environment(DictationController.self) private var controller
    @Environment(AppState.self) private var appState
    @Environment(RecorderController.self) private var recorder
    @Environment(\.openWindow) private var openWindow
    @Environment(\.openSettings) private var openSettings

    var body: some View {
        @Bindable var store = controller.store
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 10) {
                Image(systemName: "waveform").font(.system(size: 14, weight: .bold)).foregroundStyle(.white)
                    .frame(width: 30, height: 30).background(Theme.brand, in: .rect(cornerRadius: 8, style: .continuous))
                VStack(alignment: .leading, spacing: 1) {
                    Text("Whisper Dictation").font(.system(size: 13, weight: .semibold))
                    HStack(spacing: 5) {
                        Circle().fill(controller.phase.color).frame(width: 6, height: 6)
                        Text(controller.phase.title).font(.system(size: 11)).foregroundStyle(.secondary)
                    }
                }
                Spacer()
            }
            HStack(spacing: 8) {
                Button { controller.toggle() } label: {
                    HStack(spacing: 7) {
                        if controller.phase == .recording {
                            AudioVisualizer(levels: Array(controller.levels.suffix(14)), style: .waves, color: .white).frame(width: 44, height: 14)
                        } else {
                            Image(systemName: "mic.fill")
                        }
                        Text(controller.phase == .recording ? "Beenden" : "Diktieren")
                    }
                    .frame(maxWidth: .infinity)
                }
                .buttonStyle(PillButtonStyle(kind: controller.phase == .recording ? .record : .pill))
                Button { recorder.toggleRecording() } label: {
                    HStack(spacing: 6) {
                        Image(systemName: recorder.isRecording ? "stop.fill" : "record.circle")
                        Text(recorder.isRecording ? formatClock(recorder.elapsed) : "Aufnahme").monospacedDigit()
                    }
                    .frame(maxWidth: .infinity)
                }
                .buttonStyle(PillButtonStyle(kind: recorder.isRecording ? .record : .soft))
                .help("Lange Aufnahme: Call, Vorlesung, Meeting")
            }

            if let entry = controller.lastEntry ?? controller.history.entries.first {
                VStack(alignment: .leading, spacing: 6) {
                        HStack {
                        Eyebrow(text: "Zuletzt")
                        Spacer()
                        IconButton(symbol: "doc.on.doc", help: "Kopieren", size: 22) { TextInserter.copy(entry.text) }
                    }
                    Text(entry.text).font(.system(size: 12.5)).lineLimit(3)
                }
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .wellStyle(cornerRadius: 12)
            }
            VStack(spacing: 8) {
                Picker("Modus", selection: $store.config.dictationMode) {
                    ForEach(DictationMode.allCases, id: \.self) { Text($0.title).tag($0) }
                }
                Picker("Sprache", selection: $store.config.language) {
                    ForEach(LanguageOption.all) { Text("\($0.flag) \($0.name)").tag($0.code) }
                }
                Toggle("KI-Feinschliff", isOn: $store.config.postprocess).toggleStyle(.switch)
                Toggle("Tasten aktiv", isOn: Binding(get: { controller.isListening }, set: { controller.setListening($0) })).toggleStyle(.switch)
            }
            .font(.system(size: 12))
            Divider()
            HStack {
                Button("Öffnen …") { openWindow(id: "main"); NSApp.activate() }
                Button("Einstellungen …") { openSettings(); NSApp.activate() }
                Spacer()
                Button("Beenden") { NSApp.terminate(nil) }
            }
            .buttonStyle(.borderless).font(.system(size: 12))
        }
        .padding(16)
        .frame(width: 310)
        .tint(Theme.accent)
    }
}
