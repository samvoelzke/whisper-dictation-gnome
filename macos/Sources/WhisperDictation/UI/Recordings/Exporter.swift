import AppKit
import UniformTypeIdentifiers

enum Exporter {
    static func chooseFolder(message: String) -> URL? {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.message = message
        return panel.runModal() == .OK ? panel.url : nil
    }

    static func save(_ text: String, suggestedName: String, type: UTType) -> URL? {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = suggestedName
        panel.allowedContentTypes = [type]
        guard panel.runModal() == .OK, let url = panel.url else { return nil }
        do { try Data(text.utf8).write(to: url, options: .atomic); return url } catch { return nil }
    }

    /// `<vault>/Aufnahmen/YYYY-MM-DD Title.md`, never overwriting.
    static func obsidian(_ base: String) throws -> URL {
        var vault = ConfigStore.shared.config.obsidianVault
        if vault.isEmpty {
            guard let url = chooseFolder(message: "Obsidian-Vault wählen") else { throw CocoaError(.userCancelled) }
            vault = url.path
            ConfigStore.shared.config.obsidianVault = vault
        }
        let folder = URL(filePath: vault).appending(path: "Aufnahmen", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let meta = RecordingLibrary.readMeta(base)
        let date = String((meta?.created ?? "").prefix(10))
        let safe = (meta?.title ?? base).filter { !"\\/:*?\"<>|".contains($0) }
        let stem = (date.isEmpty ? "" : date + " ") + safe
        var url = folder.appending(path: stem + ".md")
        var n = 2
        while FileManager.default.fileExists(atPath: url.path) {
            url = folder.appending(path: "\(stem) (\(n)).md"); n += 1
        }
        try Data(RecordingLibrary.obsidianMarkdown(base).utf8).write(to: url)
        return url
    }

    static func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }
}
