import SwiftUI
import UIKit
import VisionKit

struct PairingView: View {
    let prefill: PairingRequest
    // Your own home server is pre-filled – only the one-time code has to be typed in.
    @State private var server = "192.168.178.22"
    @State private var code = ""
    @State private var fingerprint = "8f530cdba84c1eb80a92f0020399d187d376a00f11e48daafe0b8a214f109545"
    @State private var name = "iPhone von Sam"
    @State private var vpnHost = "10.66.66.1"
    @State private var scanning = false
    @State private var busy = false
    @State private var errorText: String?
    @State private var fromLink = false
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form {
                if fromLink {
                    Section {
                        Label("Daten aus dem Kopplungs-Link übernommen. Prüfe Adresse und Fingerabdruck und tippe auf „Koppeln“.",
                              systemImage: "link")
                            .font(.callout)
                    }
                }
                Section {
                    Button("QR-Code scannen", systemImage: "qrcode.viewfinder") { scanning = true }
                        .disabled(!QRScanner.available)
                } footer: {
                    Text(QRScanner.available
                         ? "Auf dem NAS: docker exec whisper-hub hub pair \"iPhone\" – der QR-Code enthält alles Nötige."
                         : "Die Kamera ist hier nicht verfügbar. Öffne den whisperhub://-Link oder gib die Daten unten ein.")
                }

                Section("Manuell") {
                    LabeledContent("Server") {
                        TextField("192.168.178.22:8765", text: $server)
                            .keyboardType(.numbersAndPunctuation)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .multilineTextAlignment(.trailing)
                    }
                    LabeledContent("Code") {
                        TextField("6 Ziffern", text: $code)
                            .keyboardType(.numberPad)
                            .multilineTextAlignment(.trailing)
                    }
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Fingerabdruck (SHA-256)").font(.callout)
                        TextField("8f530cdb…", text: $fingerprint, axis: .vertical)
                            .font(.caption.monospaced())
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .lineLimit(2...4)
                    }
                    LabeledContent("Gerätename") {
                        TextField(UIDevice.current.name, text: $name).multilineTextAlignment(.trailing)
                    }
                }

                Section {
                    TextField("10.66.66.1", text: $vpnHost)
                        .keyboardType(.numbersAndPunctuation)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                } header: {
                    Text("Adresse im VPN (optional)")
                } footer: {
                    Text("Verbindungen gehen nur an private Adressen im Heimnetz oder VPN. Passt das Zertifikat nicht zum Fingerabdruck, wird abgebrochen.")
                }

                if let errorText {
                    Section { Label(errorText, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.red) }
                }
            }
            .navigationTitle("Heimserver koppeln")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Abbrechen") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    if busy { ProgressView() } else {
                        Button("Koppeln") { pair() }.disabled(server.isEmpty || code.isEmpty || fingerprint.isEmpty)
                    }
                }
            }
            .sheet(isPresented: $scanning) {
                QRScannerSheet { payload in
                    scanning = false
                    if let url = URL(string: payload), let request = PairingRequest(url: url) {
                        apply(request)
                        fromLink = true
                    } else {
                        errorText = "Das ist kein Kopplungs-Code des Heimservers."
                    }
                }
            }
            .onAppear { apply(prefill); fromLink = !prefill.host.isEmpty }
        }
    }

    private func apply(_ r: PairingRequest) {
        if !r.host.isEmpty { server = r.port == 8765 ? r.host : "\(r.host):\(r.port)" }
        if !r.code.isEmpty { code = r.code }
        if !r.fingerprint.isEmpty { fingerprint = r.fingerprint }
        if !r.name.isEmpty { name = r.name }
        if !r.host.isEmpty, !HubSecurity.isPrivateHost(r.host) {
            errorText = HubError.notPrivate(r.host).localizedDescription
        }
    }

    private func pair() {
        var request = PairingRequest()
        let parts = server.trimmingCharacters(in: .whitespaces).split(separator: ":")
        request.host = parts.first.map(String.init) ?? ""
        request.port = parts.count > 1 ? Int(parts[1]) ?? 8765 : 8765
        request.code = code
        request.fingerprint = fingerprint
        request.name = name
        busy = true
        errorText = nil
        Task {
            do {
                try await HubConnection.shared.pair(request, vpnHost: vpnHost)
                LibraryStore.shared.startSync()
                await LibraryStore.shared.refreshNow()
                UploadQueue.shared.retryNow()
                dismiss()
            } catch {
                errorText = error.localizedDescription
            }
            busy = false
        }
    }
}

// MARK: - QR scanner (VisionKit)

enum QRScanner {
    static var available: Bool { DataScannerViewController.isSupported && DataScannerViewController.isAvailable }
}

struct QRScannerSheet: View {
    let found: (String) -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            QRScannerView(found: found)
                .ignoresSafeArea()
                .navigationTitle("QR-Code scannen")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Abbrechen") { dismiss() } } }
        }
    }
}

struct QRScannerView: UIViewControllerRepresentable {
    let found: (String) -> Void

    func makeUIViewController(context: Context) -> DataScannerViewController {
        let vc = DataScannerViewController(recognizedDataTypes: [.barcode(symbologies: [.qr])], qualityLevel: .balanced,
                                           recognizesMultipleItems: false, isHighFrameRateTrackingEnabled: false,
                                           isHighlightingEnabled: true)
        vc.delegate = context.coordinator
        try? vc.startScanning()
        return vc
    }

    func updateUIViewController(_ vc: DataScannerViewController, context: Context) {}

    static func dismantleUIViewController(_ vc: DataScannerViewController, coordinator: Coordinator) { vc.stopScanning() }

    func makeCoordinator() -> Coordinator { Coordinator(found: found) }

    final class Coordinator: NSObject, DataScannerViewControllerDelegate {
        let found: (String) -> Void
        private var done = false
        init(found: @escaping (String) -> Void) { self.found = found }

        func dataScanner(_ dataScanner: DataScannerViewController, didAdd addedItems: [RecognizedItem], allItems: [RecognizedItem]) {
            for item in addedItems {
                if case .barcode(let code) = item, let payload = code.payloadStringValue, payload.lowercased().hasPrefix("whisperhub://"), !done {
                    done = true
                    dataScanner.stopScanning()
                    UINotificationFeedbackGenerator().notificationOccurred(.success)
                    found(payload)
                }
            }
        }
    }
}
