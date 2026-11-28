import AppIntents
import SwiftUI
import WidgetKit

/// Control Center controls and the desktop widget. This extension is sandboxed: it reads the
/// app's preferences (read-only exception) and asks the app to change things by posting
/// Darwin notifications, which the menu bar app acts on. The app then reloads us.
@main
struct BassJumpControlsBundle: WidgetBundle {
    var body: some Widget {
        BassJumpPowerControl()
        BassJumpNightControl()
        BassJumpWidget()
    }
}

// MARK: Shared state

enum Shared {
    static let defaults = UserDefaults(suiteName: "local.bassjump.revived")

    static var enabled: Bool { defaults?.object(forKey: "enabled") as? Bool ?? true }
    static var nightMode: Bool { defaults?.object(forKey: "nightMode") as? Bool ?? false }
    static var statusText: String { defaults?.string(forKey: "statusText") ?? "" }
    static var isPlaying: Bool { defaults?.bool(forKey: "statusPlaying") ?? false }
    static var presetName: String { defaults?.string(forKey: "presetName") ?? "Custom" }

    static func post(_ name: String) {
        CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(),
                                             CFNotificationName(name as CFString), nil, nil, true)
    }

    static let presets: [(name: String, symbol: String)] = [
        ("Default", "slider.horizontal.3"), ("Pop", "music.mic"), ("Rock", "guitars"),
        ("R&B", "music.note"), ("Classical", "pianokeys"),
    ]
}

// MARK: Control Center

struct BassJumpPowerControl: ControlWidget {
    static let kind = "local.bassjump.revived.power"

    var body: some ControlWidgetConfiguration {
        StaticControlConfiguration(kind: Self.kind, provider: PowerProvider()) { isOn in
            ControlWidgetToggle("BassJump", isOn: isOn, action: SetPowerFromControlIntent()) { on in
                Label(on ? "On" : "Off", systemImage: on ? "hifispeaker.fill" : "hifispeaker")
            }
            .tint(.blue)
        }
        .displayName("BassJump")
        .description("Turn the BassJump subwoofer on or off.")
    }
}

struct PowerProvider: ControlValueProvider {
    var previewValue: Bool { true }
    func currentValue() async throws -> Bool { Shared.enabled }
}

struct SetPowerFromControlIntent: SetValueIntent {
    static let title: LocalizedStringResource = "Set BassJump"
    @Parameter(title: "On") var value: Bool

    func perform() async throws -> some IntentResult {
        Shared.post(value ? "local.bassjump.revived.control.on" : "local.bassjump.revived.control.off")
        return .result()
    }
}

struct BassJumpNightControl: ControlWidget {
    static let kind = "local.bassjump.revived.night"

    var body: some ControlWidgetConfiguration {
        StaticControlConfiguration(kind: Self.kind, provider: NightProvider()) { isOn in
            ControlWidgetToggle("BassJump Night Mode", isOn: isOn, action: SetNightFromControlIntent()) { on in
                Label(on ? "Night On" : "Night Off", systemImage: on ? "moon.fill" : "moon")
            }
            .tint(.indigo)
        }
        .displayName("BassJump Night Mode")
        .description("Quieter bass with peaks held down.")
    }
}

struct NightProvider: ControlValueProvider {
    var previewValue: Bool { false }
    func currentValue() async throws -> Bool { Shared.nightMode }
}

struct SetNightFromControlIntent: SetValueIntent {
    static let title: LocalizedStringResource = "Set BassJump Night Mode"
    @Parameter(title: "On") var value: Bool

    func perform() async throws -> some IntentResult {
        Shared.post(value ? "local.bassjump.revived.night.on" : "local.bassjump.revived.night.off")
        return .result()
    }
}

// MARK: Desktop widget

struct ApplyPresetFromWidgetIntent: AppIntent {
    static let title: LocalizedStringResource = "Apply BassJump Preset"
    static let isDiscoverable = false
    @Parameter(title: "Preset") var index: Int

    init() {}
    init(index: Int) { self.index = index }

    func perform() async throws -> some IntentResult {
        Shared.post("local.bassjump.revived.preset.\(index)")
        return .result()
    }
}

struct WidgetState: TimelineEntry {
    let date = Date()
    let enabled: Bool, night: Bool, playing: Bool
    let status: String, preset: String

    static var current: WidgetState {
        WidgetState(enabled: Shared.enabled, night: Shared.nightMode, playing: Shared.isPlaying,
                    status: Shared.statusText, preset: Shared.presetName)
    }
    static let preview = WidgetState(enabled: true, night: false, playing: true,
                                     status: "Playing through BassJump Core", preset: "Rock")
}

struct WidgetProvider: TimelineProvider {
    func placeholder(in context: Context) -> WidgetState { .preview }
    func getSnapshot(in context: Context, completion: @escaping (WidgetState) -> Void) {
        completion(context.isPreview ? .preview : .current)
    }
    func getTimeline(in context: Context, completion: @escaping (Timeline<WidgetState>) -> Void) {
        // The app reloads the widget whenever something changes; refresh hourly as a fallback.
        completion(Timeline(entries: [.current], policy: .after(Date().addingTimeInterval(3600))))
    }
}

struct BassJumpWidget: Widget {
    static let kind = "local.bassjump.revived.widget"

    var body: some WidgetConfiguration {
        StaticConfiguration(kind: Self.kind, provider: WidgetProvider()) { entry in
            BassJumpWidgetView(entry: entry)
                .containerBackground(.fill.tertiary, for: .widget)
        }
        .configurationDisplayName("BassJump")
        .description("Turn BassJump and night mode on or off, and pick a preset.")
        .supportedFamilies([.systemSmall, .systemMedium])
    }
}

struct BassJumpWidgetView: View {
    let entry: WidgetState
    @Environment(\.widgetFamily) private var family

    var body: some View {
        if family == .systemSmall { small } else { medium }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text("BassJump").font(.headline)
            Text(entry.enabled ? (entry.status.isEmpty ? "On" : entry.status) : "Off")
                .font(.caption2).foregroundStyle(.secondary).lineLimit(2)
        }
    }

    private var toggles: some View {
        HStack(spacing: 8) {
            Toggle(isOn: entry.enabled, intent: SetPowerFromControlIntent.with(!entry.enabled)) {
                Image(systemName: "power")
            }
            .toggleStyle(.button).tint(.blue)
            Toggle(isOn: entry.night, intent: SetNightFromControlIntent.with(!entry.night)) {
                Image(systemName: entry.night ? "moon.fill" : "moon")
            }
            .toggleStyle(.button).tint(.indigo)
        }
        .font(.title3)
    }

    private var small: some View {
        VStack(alignment: .leading) {
            header
            Spacer(minLength: 4)
            Text(entry.preset).font(.caption.weight(.semibold)).foregroundStyle(.blue)
            toggles
        }
    }

    private var medium: some View {
        HStack(alignment: .top, spacing: 14) {
            VStack(alignment: .leading) {
                header
                Spacer(minLength: 4)
                toggles
            }
            .frame(maxWidth: 130, alignment: .leading)
            VStack(alignment: .leading, spacing: 6) {
                Text("PRESET").font(.caption2.weight(.semibold)).foregroundStyle(.secondary)
                LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 6) {
                    ForEach(Array(Shared.presets.enumerated()), id: \.offset) { i, p in
                        Button(intent: ApplyPresetFromWidgetIntent(index: i)) {
                            Label(p.name, systemImage: p.symbol).font(.caption).lineLimit(1)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .tint(entry.preset == p.name ? .blue : .secondary)
                    }
                }
            }
        }
    }
}

extension SetPowerFromControlIntent {
    static func with(_ value: Bool) -> Self { var i = Self(); i.value = value; return i }
}
extension SetNightFromControlIntent {
    static func with(_ value: Bool) -> Self { var i = Self(); i.value = value; return i }
}
