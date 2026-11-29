import SwiftUI

/// The Settings window: everything you set once and forget. Everyday sound controls stay in
/// the menu bar popover. Built as a classic toolbar-tab preferences window (NSTabViewController),
/// which resizes to each tab and shows the tab name as the window title.
enum SettingsWindow {
    @MainActor
    static func make(controller: BassJumpController, updater: Updater) -> NSWindow {
        let tabs = SettingsTabsController()
        tabs.tabStyle = .toolbar
        tabs.canPropagateSelectedChildViewControllerTitle = true

        func add<V: View>(_ view: V, _ label: String, _ symbol: String, height: CGFloat) {
            let root = view
                .environmentObject(controller).environmentObject(updater)
                .frame(width: 500, height: height)
            let host = NSHostingController(rootView: root)
            host.sizingOptions = []
            host.preferredContentSize = NSSize(width: 500, height: height)
            host.title = label
            let item = NSTabViewItem(viewController: host)
            item.label = label
            item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: label)
            tabs.addTabViewItem(item)
        }
        add(GeneralSettings(), String(localized: "General"), "gearshape", height: 530)
        add(SoundSettings(), String(localized: "Speakers"), "hifispeaker.2", height: 710)
        add(AppsSettings(), String(localized: "Apps"), "app.badge", height: 520)
        add(HelpSettings(), String(localized: "Help"), "questionmark.circle", height: 400)

        // `--settings-tab N` opens a given tab (for screenshots/testing).
        let args = CommandLine.arguments
        if let i = args.firstIndex(of: "--settings-tab"), i + 1 < args.count, let n = Int(args[i + 1]), n < tabs.tabViewItems.count {
            tabs.selectedTabViewItemIndex = n
        }
        let window = NSWindow(contentViewController: tabs)
        window.styleMask = [.titled, .closable]
        window.toolbarStyle = .preference
        window.isReleasedWhenClosed = false
        tabs.fitWindow(animated: false)
        window.center()
        return window
    }
}

/// Resizes the window to each tab's height, keeping the top edge fixed (like System Settings).
final class SettingsTabsController: NSTabViewController {
    override func tabView(_ tabView: NSTabView, didSelect tabViewItem: NSTabViewItem?) {
        super.tabView(tabView, didSelect: tabViewItem)
        fitWindow(animated: true)
    }

    func fitWindow(animated: Bool) {
        guard let vc = tabViewItems[safe: selectedTabViewItemIndex]?.viewController else { return }
        let size = vc.preferredContentSize
        guard size.height > 0 else { return }
        if let window = view.window {
            let content = window.contentRect(forFrameRect: window.frame)
            let newContent = NSRect(x: content.minX, y: content.maxY - size.height, width: size.width, height: size.height)
            window.setFrame(window.frameRect(forContentRect: newContent), display: true, animate: animated)
        } else {
            view.setFrameSize(size)
        }
    }
}

private extension Array {
    subscript(safe i: Int) -> Element? { indices.contains(i) ? self[i] : nil }
}

// MARK: General

private struct GeneralSettings: View {
    @EnvironmentObject var c: BassJumpController
    @EnvironmentObject var updater: Updater
    @State private var importError: String?

    var body: some View {
        Form {
            Section {
                Toggle("Launch at login", isOn: $c.launchAtLogin)
                Toggle("Notify when a BassJump connects or disconnects", isOn: $c.notifyOnConnect)
                Toggle("Animate the menu bar icon with the bass", isOn: $c.liveIcon)
            }
            Section {
                Toggle("Turn BassJump on and off with a keyboard shortcut", isOn: $c.hotKeyEnabled)
                LabeledContent("Shortcut") {
                    ShortcutRecorder()
                }
                .disabled(!c.hotKeyEnabled)
                if c.hotKeyConflict && c.hotKeyEnabled {
                    Label("Another app is using \(c.shortcut.display). Pick a different shortcut.",
                          systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange).font(.callout)
                }
            } header: { Text("Keyboard") }
            Section {
                Toggle("Check for updates automatically", isOn: $updater.automaticChecks)
                LabeledContent("Version \(Bundle.main.shortVersion)") {
                    Button("Check Now") { updater.checkForUpdates() }.disabled(!updater.canCheck)
                }
            } header: { Text("Updates") }
            Section {
                LabeledContent("Walk through the setup steps again") {
                    Button("Run Setup…") { AppDelegate.shared?.showOnboarding() }
                }
                LabeledContent {
                    HStack {
                        Button("Export…") { SettingsBackup.exportSettings() }
                        Button("Import…") { importError = SettingsBackup.importSettings() }
                    }
                } label: {
                    Text("Back up or restore settings")
                    Text("Speakers, presets, EQ, app rules and shortcut — handy for a new Mac")
                }
                if let importError {
                    Text(importError).foregroundStyle(.orange).font(.callout)
                }
            }
        }
        .formStyle(.grouped)
    }
}

/// Click, then press the new key combination. Esc cancels.
private struct ShortcutRecorder: View {
    @EnvironmentObject var c: BassJumpController
    @State private var recording = false
    @State private var monitor: Any?

    var body: some View {
        HStack(spacing: 6) {
            Button {
                recording ? stop() : start()
            } label: {
                Text(recording ? "Type a shortcut…" : c.shortcut.display)
                    .monospaced(!recording)
                    .frame(minWidth: 110)
            }
            .help(recording ? "Press the keys, or Esc to cancel" : "Click to record a new shortcut")
            if c.shortcut != .standard && !recording {
                Button("Reset") { c.shortcut = .standard }
            }
        }
        .onDisappear(perform: stop)
    }

    private func start() {
        recording = true
        c.hotKeySuspended = true
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            if event.keyCode == 53 { stop(); return nil }          // Esc
            if let s = Shortcut(event: event) { c.shortcut = s; stop() }
            else { NSSound.beep() }                                 // needs ⌘, ⌃ or ⌥
            return nil
        }
    }

    private func stop() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        if recording { recording = false; c.hotKeySuspended = false }
    }
}

// MARK: Speakers

private struct SoundSettings: View {
    @EnvironmentObject var c: BassJumpController

    var body: some View {
        Form {
            Section {
                Picker("Subwoofer", selection: $c.subwooferUID) {
                    Text("Automatic (first BassJump)").tag("")
                    ForEach(c.outputDevices.filter { !$0.isBuiltIn }) { Text($0.name).tag($0.uid) }
                }
                Toggle(isOn: $c.stereoSubs) {
                    Text("Stereo with two BassJumps")
                    Text(c.stereoActive ? "Active — left bass to one, right bass to the other"
                                        : "With two BassJumps plugged in, left bass goes to one and right to the other")
                }
            } header: { Text("Subwoofer") }
            Section {
                Toggle(isOn: $c.followSystemVolume) {
                    Text("Follow the system volume")
                    Text("The bass rises and falls with your Mac's volume and mute")
                }
                Toggle(isOn: $c.standbyEnabled) {
                    Text("Stand by when nothing is playing")
                    Text("Saves battery: the sub sleeps when no app is playing sound and wakes as soon as one does")
                }
                Toggle(isOn: $c.pauseForHeadphones) {
                    Text("Pause for headphones and wireless speakers")
                    Text("Stops the sub when sound goes to headphones, Bluetooth or AirPlay")
                }
                Toggle(isOn: $c.guardOutput) {
                    Text("Keep BassJump Core from becoming the sound output")
                    Text("If it's picked in Sound settings, switch back to your speakers. BassJump plays the bass automatically.")
                }
            } header: { Text("Playback") }
            Section {
                Toggle(isOn: $c.nightScheduleEnabled) {
                    Text("Turn night mode on automatically")
                    Text("Quieter bass with peaks held down. You can still switch it by hand in between.")
                }
                if c.nightScheduleEnabled {
                    DatePicker("From", selection: timeBinding(\.nightStart), displayedComponents: .hourAndMinute)
                    DatePicker("Until", selection: timeBinding(\.nightEnd), displayedComponents: .hourAndMinute)
                }
            } header: { Text("Night Mode") }
        }
        .formStyle(.grouped)
    }
}

extension SoundSettings {
    /// Minutes-after-midnight ⇄ Date for the time pickers.
    func timeBinding(_ key: ReferenceWritableKeyPath<BassJumpController, Int>) -> Binding<Date> {
        Binding(get: {
            let m = c[keyPath: key]
            return Calendar.current.date(bySettingHour: m / 60, minute: m % 60, second: 0, of: Date()) ?? Date()
        }, set: { d in
            let p = Calendar.current.dateComponents([.hour, .minute], from: d)
            c[keyPath: key] = (p.hour ?? 0) * 60 + (p.minute ?? 0)
        })
    }
}

// MARK: Apps

private struct AppsSettings: View {
    @EnvironmentObject var c: BassJumpController

    var body: some View {
        Form {
            Section {
                Toggle(isOn: $c.skipCalls) {
                    Text("Skip calls")
                    Text("No bass for Zoom, Teams, FaceTime, Webex, Slack, Discord and other call apps")
                }
            }
            Section {
                if c.ignoredApps.isEmpty {
                    Text("Every app gets bass.").foregroundStyle(.secondary)
                }
                ForEach(c.ignoredApps, id: \.self) { bundle in
                    HStack {
                        Label(c.appName(for: bundle), systemImage: "speaker.slash")
                        Spacer()
                        Button("Give Bass Back") { c.toggleIgnored(bundle) }
                    }
                }
                Menu("No Bass for an App…") {
                    let candidates = c.audioApps.filter { !c.ignoredApps.contains($0.bundleID) && !$0.isCallApp }
                    if candidates.isEmpty { Text("Play something in the app first") }
                    ForEach(candidates) { app in
                        Button { c.toggleIgnored(app.bundleID) } label: {
                            Label(app.name, systemImage: app.isPlaying ? "speaker.wave.2.fill" : "app")
                        }
                    }
                }
                .fixedSize()
            } header: { Text("Apps without bass") }
            Section {
                if c.appRules.isEmpty {
                    Text("Give an app its own sound — for example Rock for Music, or night mode for the TV app. It switches back when the app stops playing.")
                        .foregroundStyle(.secondary).font(.callout)
                }
                ForEach($c.appRules) { $rule in
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Label(rule.appName, systemImage: "app")
                            Spacer()
                            Button("Remove") { c.appRules.removeAll { $0.bundleID == rule.bundleID } }
                                .controlSize(.small)
                        }
                        HStack(spacing: 12) {
                            Picker("Preset", selection: $rule.presetName) {
                                Text("Don't change").tag(String?.none)
                                ForEach(c.allPresets) { p in Text(p.name).tag(String?.some(p.name)) }
                            }
                            Picker("Night mode", selection: $rule.nightMode) {
                                Text("Don't change").tag(Bool?.none)
                                Text("On").tag(Bool?.some(true))
                                Text("Off").tag(Bool?.some(false))
                            }
                        }
                        .controlSize(.small)
                    }
                    .padding(.vertical, 2)
                }
                HStack {
                    Menu("Add Playing App…") {
                        let candidates = c.audioApps.filter { app in !c.appRules.contains { $0.bundleID == app.bundleID } }
                        if candidates.isEmpty { Text("Play something in the app first") }
                        ForEach(candidates) { app in
                            Button { c.addAppRule(bundleID: app.bundleID, name: app.name) } label: {
                                Label(app.name, systemImage: app.isPlaying ? "speaker.wave.2.fill" : "app")
                            }
                        }
                    }
                    .fixedSize()
                    Button("Choose App…") { chooseApp() }
                }
            } header: { Text("Sound for specific apps") }
        }
        .formStyle(.grouped)
    }
}

extension AppsSettings {
    func chooseApp() {
        let panel = NSOpenPanel()
        panel.directoryURL = URL(fileURLWithPath: "/Applications")
        panel.allowedContentTypes = [.application]
        panel.prompt = "Choose"
        NSApp.activate()
        guard panel.runModal() == .OK, let url = panel.url, let bundle = Bundle(url: url),
              let id = bundle.bundleIdentifier else { return }
        let name = FileManager.default.displayName(atPath: url.path).replacingOccurrences(of: ".app", with: "")
        c.addAppRule(bundleID: id, name: name)
    }
}

// MARK: Help

private struct HelpSettings: View {
    @EnvironmentObject var c: BassJumpController
    @State private var copied = false
    @State private var working = false

    var body: some View {
        Form {
            Section {
                Text("If something isn't working, copy the diagnostic report and paste it into a GitHub issue. It lists your Mac's audio devices, BassJump's settings and its recent log — no audio and no personal files.")
                    .font(.callout).foregroundStyle(.secondary)
                HStack {
                    Button(copied ? "Copied" : "Copy Diagnostic Info") {
                        working = true
                        Task { await Diagnostics.copy(controller: c); working = false; copied = true
                               try? await Task.sleep(for: .seconds(2)); copied = false }
                    }
                    Button("Save as File…") { Task { await Diagnostics.save(controller: c) } }
                    if working { ProgressView().controlSize(.small) }
                }
                Link("Report a problem on GitHub…", destination: Diagnostics.issuesURL)
            } header: { Text("Troubleshooting") }
            Section {
                LabeledContent("BassJump Revived", value: Bundle.main.shortVersion)
                Link("Project page and documentation", destination: URL(string: "https://github.com/09kleinkd/BassJumpRevived")!)
                Text("Not affiliated with Twelve South. “BassJump” is a trademark of Twelve South LLC.")
                    .font(.caption).foregroundStyle(.secondary)
            } header: { Text("About") }
        }
        .formStyle(.grouped)
    }
}

extension Bundle {
    var shortVersion: String { object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "" }
}
