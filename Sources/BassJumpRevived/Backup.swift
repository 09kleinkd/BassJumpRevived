import AppKit
import UniformTypeIdentifiers

/// Export and import all of BassJump's settings (per-speaker profiles, presets, EQs, app
/// rules, shortcut…) as a property list — for moving to a new Mac or keeping a backup.
enum SettingsBackup {
    private static let domain = "local.bassjump.revived"
    /// Machine- or moment-specific keys that shouldn't travel to another Mac.
    private static let skipPrefixes = ["SU", "NS", "status", "debug", "lastSpeakers", "presetName", "tapVerified"]

    static func exportSettings() {
        let all = UserDefaults.standard.persistentDomain(forName: domain) ?? [:]
        let settings = all.filter { key, _ in !skipPrefixes.contains { key.hasPrefix($0) } }
        let info = Bundle.main.infoDictionary ?? [:]
        let file: [String: Any] = [
            "app": "BassJump Revived",
            "version": info["CFBundleShortVersionString"] as? String ?? "",
            "exported": Date(),
            "settings": settings,
        ]
        guard let data = try? PropertyListSerialization.data(fromPropertyList: file, format: .xml, options: 0) else { return }
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "BassJump Settings.plist"
        panel.allowedContentTypes = [.propertyList]
        NSApp.activate()
        if panel.runModal() == .OK, let url = panel.url { try? data.write(to: url) }
    }

    /// Returns an error message, or nil on success (the app then relaunches).
    @MainActor
    static func importSettings() -> String? {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.propertyList]
        panel.prompt = "Import"
        NSApp.activate()
        guard panel.runModal() == .OK, let url = panel.url else { return nil }
        guard let data = try? Data(contentsOf: url),
              let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              plist["app"] as? String == "BassJump Revived",
              let settings = plist["settings"] as? [String: Any] else {
            return "That file isn't a BassJump settings backup."
        }
        var current = UserDefaults.standard.persistentDomain(forName: domain) ?? [:]
        for (k, v) in settings where !skipPrefixes.contains(where: { k.hasPrefix($0) }) { current[k] = v }
        current["onboarded"] = true
        UserDefaults.standard.setPersistentDomain(current, forName: domain)
        UserDefaults.standard.synchronize()
        relaunch()
        return nil
    }

    /// Settings are read at launch, so start a fresh copy of the app.
    static func relaunch() {
        let path = Bundle.main.bundlePath
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/bin/sh")
        task.arguments = ["-c", "sleep 1; /usr/bin/open \"$0\"", path]
        try? task.run()
        NSApp.terminate(nil)
    }
}
