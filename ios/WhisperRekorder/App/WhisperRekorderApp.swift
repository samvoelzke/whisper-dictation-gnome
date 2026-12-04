import SwiftUI
import UIKit

final class AppDelegate: NSObject, UIApplicationDelegate {
    func application(_ application: UIApplication, handleEventsForBackgroundURLSession identifier: String,
                     completionHandler: @escaping () -> Void) {
        guard identifier == BackgroundUploader.identifier else { completionHandler(); return }
        _ = UploadQueue.shared   // wires the uploader callbacks
        nonisolated(unsafe) let handler = completionHandler
        BackgroundUploader.shared.attach { handler() }
    }
}

@main
struct WhisperRekorderApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @Environment(\.scenePhase) private var scenePhase
    @State private var app = AppModel.shared

    var body: some Scene {
        WindowGroup {
            RootView()
                #if DEBUG
                .task { await DebugHooks.runIfRequested() }
                #endif
                .onOpenURL { url in
                    if let request = PairingRequest(url: url) {
                        app.pairing = request
                    } else if url.scheme == "whisperrekorder" && url.host() == "dictate" {
                        DictationSession.shared.start()
                        app.showDictation = true
                    }
                }
        }
        .onChange(of: scenePhase) { _, phase in
            switch phase {
            case .active:
                Task {
                    #if DEBUG
                    await UploadQueue.shared.importInbox()
                    #endif
                    await HubConnection.shared.refresh()
                    LibraryStore.shared.startSync()
                    UploadQueue.shared.start()
                    AskStore.shared.startPolling()
                    BroadcastMonitor.shared.startPolling()
                }
            case .background:
                LibraryStore.shared.stopSync()
                UploadQueue.shared.stopTimer()
                AskStore.shared.stopPolling()
                BroadcastMonitor.shared.stopPolling()
            default: break
            }
        }
    }
}

#if DEBUG
/// Simulator tests: `-dictationTest` transcribes Import/dictation-test.* with WhisperKit and writes
/// the result to Application Support/WhisperRekorder/dictation-test-result.txt.
enum DebugHooks {
    static func runIfRequested() async {
        guard CommandLine.arguments.contains("-dictationTest") else { return }
        let out = Paths.support.appending(path: "dictation-test-result.txt")
        let files = (try? FileManager.default.contentsOfDirectory(at: Paths.importInbox, includingPropertiesForKeys: nil)) ?? []
        guard let file = files.first(where: { $0.lastPathComponent.hasPrefix("dictation-test") }) else {
            try? Data("FEHLER: keine Testdatei".utf8).write(to: out); return
        }
        let start = Date()
        do {
            let text = try await WhisperEngine.shared.transcribeFile(file)
            let report = "MODEL \(WhisperEngine.shared.variant)\nSECONDS \(Int(Date().timeIntervalSince(start)))\nTEXT \(text)\n"
            try? Data(report.utf8).write(to: out)
        } catch {
            try? Data("FEHLER: \(error)".utf8).write(to: out)
        }
    }
}
#endif
