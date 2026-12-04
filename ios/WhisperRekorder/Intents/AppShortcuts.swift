import AppIntents

struct RekorderShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(intent: StartRecordingIntent(),
                    phrases: ["Starte eine Aufnahme mit \(.applicationName)",
                              "Neue Aufnahme in \(.applicationName)",
                              "\(.applicationName) aufnehmen"],
                    shortTitle: "Aufnahme starten",
                    systemImageName: "record.circle")
    }
}
