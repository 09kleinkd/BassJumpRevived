import Foundation
#if canImport(WidgetKit)
import WidgetKit
#endif

/// Link between the app and its Control Center controls / desktop widget (a sandboxed
/// extension). The extension reads the app's preferences (read-only exception) and asks the
/// app to change things with Darwin notifications; the app reloads them when state changes.
enum ControlBridge {
    enum Request { case power(Bool), night(Bool), preset(Int) }

    static let powerKind = "local.bassjump.revived.power"
    static let nightKind = "local.bassjump.revived.night"
    static let widgetKind = "local.bassjump.revived.widget"

    private static let names: [String: Request] = {
        var n: [String: Request] = [
            "local.bassjump.revived.control.on": .power(true),
            "local.bassjump.revived.control.off": .power(false),
            "local.bassjump.revived.night.on": .night(true),
            "local.bassjump.revived.night.off": .night(false),
        ]
        for i in 0..<5 { n["local.bassjump.revived.preset.\(i)"] = .preset(i) }
        return n
    }()

    private static var handler: ((Request) -> Void)?

    static func listen(_ onRequest: @escaping (Request) -> Void) {
        handler = onRequest
        let center = CFNotificationCenterGetDarwinNotifyCenter()
        for name in names.keys {
            CFNotificationCenterAddObserver(center, nil, { _, _, name, _, _ in
                guard let key = name?.rawValue as String?, let request = ControlBridge.names[key] else { return }
                DispatchQueue.main.async { ControlBridge.handler?(request) }
            }, name as CFString, nil, .deliverImmediately)
        }
    }

    /// Call after anything the controls or widget show has changed (and been saved).
    static func stateChanged() {
        #if canImport(WidgetKit)
        DispatchQueue.main.async {
            if #available(macOS 26.0, *) {
                ControlCenter.shared.reloadControls(ofKind: powerKind)
                ControlCenter.shared.reloadControls(ofKind: nightKind)
            }
            WidgetCenter.shared.reloadTimelines(ofKind: widgetKind)
        }
        #endif
    }
}
