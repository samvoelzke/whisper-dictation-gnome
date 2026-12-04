import Foundation
import Observation
import ReplayKit
import SwiftUI
import UIKit

/// App side of "Systemton" recording: configures the broadcast extension, shows its live state and
/// imports finished files from the App Group into the upload queue.
@Observable
final class BroadcastMonitor {
    static let shared = BroadcastMonitor()

    private(set) var state: BroadcastState?
    private var poller: Task<Void, Never>?
    /// The hidden system picker whose button we trigger from our own UI.
    weak var picker: RPSystemBroadcastPickerView?

    var available: Bool { BroadcastShared.container != nil }

    /// A broadcast is running (state fresh within the last few seconds).
    var isLive: Bool {
        guard let s = state, s.active else { return false }
        return s.updated.timeIntervalSinceNow > -4
    }

    private init() {
        let center = CFNotificationCenterGetDarwinNotifyCenter()
        CFNotificationCenterAddObserver(center, nil, { _, _, _, _, _ in
            Task { @MainActor in BroadcastMonitor.shared.importFinished() }
        }, BroadcastShared.finishedNotification as CFString, nil, .deliverImmediately)
    }

    /// Mode + title for the extension, then opens the system picker.
    func start(mode: RecordSource, title: String) {
        BroadcastShared.defaults?.set(mode == .both ? "both" : "system", forKey: BroadcastShared.modeKey)
        BroadcastShared.defaults?.set(title.trimmingCharacters(in: .whitespacesAndNewlines), forKey: BroadcastShared.titleKey)
        openPicker()
    }

    /// Same system sheet – stopping happens there (or via the red status pill).
    func openPicker() {
        guard let picker else { return }
        for case let button as UIButton in picker.subviews { button.sendActions(for: .touchUpInside) }
    }

    func startPolling() {
        importFinished()
        guard poller == nil else { return }
        poller = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                let s = BroadcastShared.readState()
                if s != self.state { self.state = s }
                try? await Task.sleep(for: .milliseconds(self.isLive ? 400 : 1500))
            }
        }
    }

    func stopPolling() {
        poller?.cancel()
        poller = nil
    }

    /// Moves finished broadcast files (sidecar present) into the recordings folder and queues them.
    func importFinished() {
        guard let outbox = BroadcastShared.outbox else { return }
        let fm = FileManager.default
        let files = (try? fm.contentsOfDirectory(at: outbox, includingPropertiesForKeys: nil)) ?? []
        for sidecarURL in files where sidecarURL.pathExtension == "json" {
            guard let data = try? Data(contentsOf: sidecarURL),
                  let sidecar = try? JSONDecoder().decode(BroadcastSidecar.self, from: data) else { continue }
            let audio = outbox.appending(path: sidecar.file)
            guard fm.fileExists(atPath: audio.path) else { try? fm.removeItem(at: sidecarURL); continue }
            let name = "\(UUID().uuidString).m4a"
            do { try fm.moveItem(at: audio, to: Paths.recordings.appending(path: name)) } catch { continue }
            try? fm.removeItem(at: sidecarURL)
            let created = Format.parseCreated(sidecar.created) ?? .now
            UploadQueue.shared.add(fileName: name, title: sidecar.title, created: created, duration: sidecar.duration,
                                   source: sidecar.source)
        }
        // Leftovers of a broadcast that iOS killed: keep the partial audio if it is playable.
        for part in files where part.lastPathComponent.hasSuffix(".m4a.part") && !isLive {
            let age = (try? part.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate)?.timeIntervalSinceNow ?? 0
            guard age < -30 else { continue }
            let name = "\(UUID().uuidString).m4a"
            let dest = Paths.recordings.appending(path: name)
            guard (try? fm.moveItem(at: part, to: dest)) != nil else { continue }
            Task {
                let d = await AudioInfo.duration(dest)
                if d > 0.5 { UploadQueue.shared.add(fileName: name, title: "Systemton (abgebrochen)", created: .now, duration: d, source: "system") }
                else { try? FileManager.default.removeItem(at: dest) }
            }
        }
    }
}

/// Invisible system broadcast picker; our own button triggers it.
struct BroadcastPickerHost: UIViewRepresentable {
    func makeUIView(context: Context) -> RPSystemBroadcastPickerView {
        let picker = RPSystemBroadcastPickerView(frame: CGRect(x: 0, y: 0, width: 44, height: 44))
        picker.preferredExtension = BroadcastShared.extensionBundleID
        picker.showsMicrophoneButton = true
        picker.alpha = 0.011
        BroadcastMonitor.shared.picker = picker
        return picker
    }

    func updateUIView(_ view: RPSystemBroadcastPickerView, context: Context) {
        BroadcastMonitor.shared.picker = view
    }
}
