import AppIntents
import SwiftUI
import WidgetKit

@main
struct RekorderControlsBundle: WidgetBundle {
    var body: some Widget {
        StartRecordingControl()
    }
}

/// Control Center, Lock Screen and Action button: one tap starts a recording.
struct StartRecordingControl: ControlWidget {
    var body: some ControlWidgetConfiguration {
        StaticControlConfiguration(kind: "io.whisperdictation.recorder.start") {
            ControlWidgetButton(action: StartRecordingIntent()) {
                Label("Aufnahme starten", systemImage: "record.circle")
            }
        }
        .displayName("Aufnahme starten")
        .description("Startet sofort eine neue Aufnahme in Whisper Rekorder.")
    }
}
