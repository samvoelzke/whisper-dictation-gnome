import Observation
import SwiftUI

enum AppTab: Hashable { case record, tasks, library, assistant }

/// A short message at the bottom, optionally with "Widerrufen".
struct Toast: Identifiable, Equatable {
    let id = UUID()
    var text: String
    var undo: (() -> Void)?
    static func == (a: Toast, b: Toast) -> Bool { a.id == b.id }
}

/// Navigation state shared by the intent, URL handling and the views.
@Observable
final class AppModel {
    static let shared = AppModel()
    var tab: AppTab = .record
    var pairing: PairingRequest?
    var showSettings = false
    var showDictation = false
    var libraryPath = NavigationPath()
    /// Set by the assistant ("open that recording at that second"); consumed by the detail page.
    var pendingSeek: (base: String, seconds: Double)?
    var toast: Toast?
    private init() {}

    func openRecording(_ base: String, at seconds: Double? = nil) {
        if let seconds { pendingSeek = (base, seconds) }
        tab = .library
        libraryPath = NavigationPath()
        libraryPath.append(LibraryRoute.hub(base))
    }

    func show(_ text: String, undo: (() -> Void)? = nil) {
        let t = Toast(text: text, undo: undo)
        withAnimation(.snappy) { toast = t }
        Task {
            try? await Task.sleep(for: .seconds(undo == nil ? 2.5 : 4.5))
            if toast?.id == t.id { withAnimation(.snappy) { toast = nil } }
        }
    }
}

enum LibraryRoute: Hashable {
    case hub(String)
    case local(UUID)
    case folder(String)
}
