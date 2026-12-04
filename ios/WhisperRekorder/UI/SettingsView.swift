import SwiftUI

struct SettingsView: View {
    @State private var connection = HubConnection.shared
    @State private var queue = UploadQueue.shared
    @State private var library = LibraryStore.shared
    @State private var app = AppModel.shared
    @State private var confirmUnpair = false
    @State private var vpnHost = ""
    @State private var vpnError: String?
    @State private var checking = false
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        @Bindable var queue = queue
        NavigationStack {
            Form {
                serverSection
                if connection.isPaired { vpnSection }

                Section {
                    Toggle("Nur über WLAN hochladen", isOn: $queue.wifiOnly)
                    Toggle("Speicher sparen", isOn: $queue.saveStorage)
                    if !queue.pending.isEmpty {
                        HStack {
                            Text("\(queue.pending.count) \(queue.pending.count == 1 ? "Aufnahme wartet" : "Aufnahmen warten")")
                            Spacer()
                            Button("Jetzt hochladen") { queue.retryNow() }.disabled(!connection.isPaired)
                        }
                    }
                } header: {
                    Text("Hochladen")
                } footer: {
                    Text("Aufnahmen werden zuerst auf dem iPhone gesichert und hochgeladen, sobald der Heimserver erreichbar ist – auch im Hintergrund. „Speicher sparen“ löscht die Audiodatei auf dem iPhone, sobald sie sicher auf dem Server liegt.")
                }

                Section {
                    Label("Nur Adressen im Heimnetz oder VPN (10.x, 172.16–31.x, 192.168.x)", systemImage: "house")
                    Label("Zertifikat des Servers fest hinterlegt (Pinning)", systemImage: "lock.shield")
                    Label("Zugangsschlüssel im Schlüsselbund, nur auf diesem iPhone", systemImage: "key")
                    Label("Keine Cloud, keine Analyse, kein iCloud-Backup der Aufnahmen", systemImage: "icloud.slash")
                    Label("Diktat nur auf dem Gerät erkannt", systemImage: "waveform.badge.mic")
                } header: {
                    Text("Datenschutz")
                }
                .font(.callout)
                .foregroundStyle(.secondary)

                Section {
                    NavigationLink { DictationSettingsView() } label: {
                        Label("Diktat & Tastatur", systemImage: "keyboard")
                    }
                }

                Section {
                    Text("Lege „Aufnahme starten“ auf den Action-Button (Einstellungen › Action-Button › Kurzbefehl) oder füge die Steuerung im Kontrollzentrum bzw. auf dem Sperrbildschirm hinzu.")
                        .font(.callout).foregroundStyle(.secondary)
                } header: {
                    Text("Schnell aufnehmen")
                }

                Section {
                    LabeledContent("Version", value: Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0")
                }
            }
            .navigationTitle("Einstellungen")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Fertig") { dismiss() } } }
            .onAppear { vpnHost = connection.config?.hosts.dropFirst().first ?? "" }
            .onChange(of: connection.config) { vpnHost = connection.config?.hosts.dropFirst().first ?? "" }
            .confirmationDialog("Vom Heimserver trennen?", isPresented: $confirmUnpair, titleVisibility: .visible) {
                Button("Trennen", role: .destructive) {
                    connection.unpair()
                    library.clear()
                }
            } message: {
                Text("Der Zugang wird von diesem iPhone gelöscht. Nicht hochgeladene Aufnahmen bleiben erhalten. Auf dem Server kannst du das Gerät mit „hub revoke“ sperren.")
            }
        }
    }

    @ViewBuilder private var serverSection: some View {
        Section {
            if let config = connection.config {
                HStack {
                    Circle().fill(statusColor).frame(width: 9, height: 9)
                    Text(statusText)
                    Spacer()
                    if checking || connection.status == .checking { ProgressView() }
                    else {
                        Button("Prüfen") {
                            checking = true
                            Task { await connection.refresh(); await library.refreshNow(); checking = false }
                        }
                    }
                }
                if let error = connection.lastError, connection.status == .offline {
                    Text(error).font(.footnote).foregroundStyle(.secondary)
                }
                LabeledContent("Adresse", value: "\(connection.activeHost ?? config.hosts.first ?? "–"):\(config.port)")
                LabeledContent("Gerät", value: config.deviceName)
                LabeledContent("Fingerabdruck") {
                    Text(shortFingerprint(config.fingerprint)).font(.caption.monospaced()).foregroundStyle(.secondary)
                }
                if let health = connection.health {
                    LabeledContent("Server-Version", value: health.version)
                    ForEach(health.workers, id: \.name) { worker in
                        HStack {
                            Image(systemName: worker.name == "hub" ? "server.rack" : "laptopcomputer")
                                .foregroundStyle(worker.online ? Color.green : .secondary)
                                .frame(width: 24)
                            Text(worker.name == "hub" ? "Heimserver (Notfall-Transkription)" : worker.name)
                            Spacer()
                            Text(worker.online ? "online" : "offline").foregroundStyle(worker.online ? Color.green : .secondary)
                        }
                        .font(.callout)
                    }
                }
                if let last = library.lastSync {
                    LabeledContent("Zuletzt abgeglichen", value: last.formatted(date: .omitted, time: .shortened))
                }
                Button("Vom Heimserver trennen", role: .destructive) { confirmUnpair = true }
            } else {
                Text("Kopple dieses iPhone mit deinem Heimserver. Auf dem NAS: docker exec whisper-hub hub pair \"iPhone\" – dann den QR-Code scannen oder den Link öffnen.")
                    .font(.callout).foregroundStyle(.secondary)
                Button("Mit Heimserver koppeln", systemImage: "qrcode.viewfinder") { app.pairing = PairingRequest() }
            }
        } header: {
            Text("Heimserver")
        }
    }

    private var vpnSection: some View {
        Section {
            TextField("z. B. 10.66.66.1", text: $vpnHost)
                .keyboardType(.numbersAndPunctuation)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .onSubmit {
                    do { try connection.setVPNHost(vpnHost); vpnError = nil; Task { await connection.refresh() } }
                    catch { vpnError = error.localizedDescription }
                }
            if let vpnError { Text(vpnError).font(.footnote).foregroundStyle(Color.red) }
        } header: {
            Text("Adresse im VPN")
        } footer: {
            Text("Unterwegs über WireGuard erreichbar. Die App versucht zuerst die Heimnetz-Adresse, dann diese.")
        }
    }

    private var statusText: String {
        switch connection.status {
        case .online: "Verbunden"
        case .checking: "Prüfe …"
        case .offline: "Nicht erreichbar"
        case .unpaired: "Nicht gekoppelt"
        }
    }

    private var statusColor: Color {
        switch connection.status {
        case .online: Color.green
        case .checking: Color.orange
        default: .secondary
        }
    }

    private func shortFingerprint(_ fp: String) -> String {
        let chars = Array(fp.uppercased())
        let pairs = stride(from: 0, to: min(chars.count, 16), by: 2).map { String(chars[$0..<min($0 + 2, chars.count)]) }
        return pairs.joined(separator: ":") + " …"
    }
}
