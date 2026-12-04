import AppIntents

/// "Aufnahme starten" – for the Action button, Shortcuts, Siri and the Control Center / Lock Screen control.
/// Compiled into the app and the controls extension; the system runs it in the app process
/// because it opens the app.
struct StartRecordingIntent: AppIntent {
    static let title: LocalizedStringResource = "Aufnahme starten"
    static let description = IntentDescription("Öffnet Whisper Rekorder und startet sofort eine neue Aufnahme.")
    static let openAppWhenRun = true

    @MainActor
    func perform() async throws -> some IntentResult {
        #if APP_TARGET
        RecorderModel.shared.startFromShortcut()
        #endif
        return .result()
    }
}
