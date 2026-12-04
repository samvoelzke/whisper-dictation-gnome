import SwiftUI

/// "Heimserver" – pair with the Whisper Hub on the NAS, sync the library, help as a worker.
struct HubSettings: View {
    @State private var hub = HubService.shared
    @State private var link = ""
    @State private var host = "192.168.178.22"
    @State private var code = ""
    @State private var fingerprint = ""
    @State private var busy = false
    @State private var message: String?
    @State private var confirmUnpair = false

    var body: some View {
        @Bindable var store = ConfigStore.shared
        Form {
            if hub.isPaired {
                Section {
                    LabeledContent {
                        statusPill
                    } label: {
                        Text(store.config.hubHost + ":\(store.config.hubPort)")
                        Text("Gekoppelt als „\(store.config.hubDeviceName)“")
                    }
                    if let last = hub.lastSync {
                        LabeledContent("Letzter Abgleich", value: last.formatted(date: .omitted, time: .standard))
                    }
                    if let job = hub.currentJob {
                        LabeledContent("Arbeitet gerade an", value: job)
                    }
                    if !hub.workers.isEmpty {
                        LabeledContent("Rechner") {
                            Text(hub.workers.map { "\($0.name)\($0.online ? " ●" : "")" }.joined(separator: ", "))
                                .foregroundStyle(.secondary)
                        }
                    }
                } header: { Text("Heimserver") }

                Section {
                    Toggle(isOn: Binding(get: { store.config.hubEnabled }, set: { store.config.hubEnabled = $0; $0 ? hub.start() : hub.stop() })) {
                        Text("Verbindung aktiv")
                        Text("Nur im Heimnetz oder über dein eigenes VPN – nie übers Internet.")
                    }
                    Toggle(isOn: $store.config.hubSync) {
                        Text("Bibliothek abgleichen")
                        Text("Aufnahmen, Notizen, Aufgaben und Assistent liegen auf dem Server – auch Uploads vom iPhone erscheinen hier.")
                    }
                    Toggle(isOn: Binding(get: { store.config.hubWorker }, set: { store.config.hubWorker = $0; hub.start() })) {
                        Text("Als Rechner helfen")
                        Text("Dieser Mac übernimmt Transkriptionen und KI-Schritte vom Server, solange die App läuft. Sonst rechnet der NAS selbst (langsamer).")
                    }
                    HStack {
                        Button {
                            Task { do { try await hub.syncNow(); message = "Abgeglichen ✓" } catch { message = error.localizedDescription } }
                        } label: { Label("Jetzt abgleichen", systemImage: "arrow.triangle.2.circlepath") }
                        .disabled(hub.syncing)
                        Spacer()
                        Button("Entkoppeln …", role: .destructive) { confirmUnpair = true }
                    }
                }
            } else {
                Section {
                    Text("Auf dem NAS einmal ausführen und den Link oder Code hier eintragen:")
                        .foregroundStyle(.secondary)
                    Text("docker exec whisper-hub hub pair \"\(Host.current().localizedName ?? "Mac")\"")
                        .font(.system(size: 12, design: .monospaced)).textSelection(.enabled)
                    TextField("whisperhub://pair?…", text: $link, axis: .vertical).lineLimit(1...3)
                    Button { pairWithLink() } label: { Label("Mit Link koppeln", systemImage: "link") }
                        .disabled(link.isEmpty || busy)
                } header: { Text("Mit dem Heimserver koppeln") } footer: {
                    Text("Die Verbindung ist verschlüsselt und an das Zertifikat deines Servers gebunden. Der Mac spricht nur mit Adressen im Heimnetz.")
                }
                Section("Oder von Hand") {
                    TextField("Adresse", text: $host)
                    TextField("Kopplungscode", text: $code)
                    TextField("Fingerabdruck", text: $fingerprint)
                    Button("Koppeln") { pairManually() }.disabled(code.isEmpty || fingerprint.isEmpty || busy)
                }
            }
            if let message {
                Section { Text(message).foregroundStyle(.secondary) }
            }
        }
        .formStyle(.grouped)
        .confirmationDialog("Vom Heimserver entkoppeln?", isPresented: $confirmUnpair) {
            Button("Entkoppeln", role: .destructive) { hub.unpair() }
        } message: { Text("Lokale Aufnahmen bleiben auf diesem Mac. Der Server behält seine Kopie.") }
    }

    @ViewBuilder private var statusPill: some View {
        switch hub.status {
        case .online: StatusPill(text: hub.syncing ? "gleicht ab …" : "verbunden", color: .green)
        case .connecting: StatusPill(text: "verbindet …", color: .orange)
        case .offline(let why): StatusPill(text: "nicht erreichbar", color: .red).help(why)
        case .off: StatusPill(text: "aus", color: .secondary)
        }
    }

    private func pairWithLink() {
        busy = true
        Task {
            do { try await hub.pair(link: link); message = "Gekoppelt ✓"; link = "" }
            catch { message = error.localizedDescription }
            busy = false
        }
    }

    private func pairManually() {
        busy = true
        Task {
            do {
                try await hub.pair(endpoint: HubEndpoint(host: host.trimmingCharacters(in: .whitespaces), port: 8765,
                                                         fingerprint: fingerprint.lowercased().replacingOccurrences(of: ":", with: "")),
                                   code: code)
                message = "Gekoppelt ✓"
            } catch { message = error.localizedDescription }
            busy = false
        }
    }
}
