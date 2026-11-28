import AppIntents
import Foundation

// Actions behind the Control Center controls and the desktop widget's buttons.
//
// This file is compiled into BOTH the app and the widget extension: macOS looks up widget
// button actions in the containing app's App Intents metadata ("There is no metadata for …
// in local.bassjump.revived" otherwise), while controls run them in the extension. Either
// way the action just posts a Darwin notification, which the running app acts on.

enum WidgetBridge {
    static func post(_ name: String) {
        CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(),
                                             CFNotificationName(name as CFString), nil, nil, true)
    }
}

@available(macOS 14.0, *)
struct SetPowerFromControlIntent: SetValueIntent {
    static let title: LocalizedStringResource = "Set BassJump"
    static let isDiscoverable = false
    @Parameter(title: "On") var value: Bool

    init() {}
    init(_ value: Bool) { self.value = value }

    func perform() async throws -> some IntentResult {
        WidgetBridge.post(value ? "local.bassjump.revived.control.on" : "local.bassjump.revived.control.off")
        return .result()
    }
}

@available(macOS 14.0, *)
struct SetNightFromControlIntent: SetValueIntent {
    static let title: LocalizedStringResource = "Set BassJump Night Mode"
    static let isDiscoverable = false
    @Parameter(title: "On") var value: Bool

    init() {}
    init(_ value: Bool) { self.value = value }

    func perform() async throws -> some IntentResult {
        WidgetBridge.post(value ? "local.bassjump.revived.night.on" : "local.bassjump.revived.night.off")
        return .result()
    }
}

struct ApplyPresetFromWidgetIntent: AppIntent {
    static let title: LocalizedStringResource = "Apply BassJump Preset"
    static let isDiscoverable = false
    @Parameter(title: "Preset") var index: Int

    init() {}
    init(index: Int) { self.index = index }

    func perform() async throws -> some IntentResult {
        WidgetBridge.post("local.bassjump.revived.preset.\(index)")
        return .result()
    }
}
