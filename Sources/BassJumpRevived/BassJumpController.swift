import AppKit
import CoreAudio
import Foundation
import ServiceManagement
import SwiftUI
import UserNotifications
import os

private let log = Logger(subsystem: "local.bassjump.revived", category: "controller")

@MainActor
final class BassJumpController: ObservableObject {
    /// The live controller, for Shortcuts actions.
    private(set) static weak var shared: BassJumpController?

    enum Status: Equatable {
        case off, playing(sub: String, main: String?), standby(sub: String), noDevice, notSpeakers, bassJumpIsOutput, error(String)

        var text: String {
            switch self {
            case .off: return String(localized: "Off")
            case .playing(let sub, nil): return String(localized: "Playing through \(sub)")
            case .playing(let sub, let main?): return String(localized: "Time-aligned: \(main) + \(sub)")
            case .noDevice: return String(localized: "BassJump not connected")
            case .notSpeakers: return String(localized: "Paused — sound is going to headphones or a wireless device")
            case .standby: return String(localized: "Ready — starts when something plays")
            case .bassJumpIsOutput: return String(localized: "Paused — BassJump Core is selected as your sound output. Pick your speakers in Sound settings.")
            case .error(let msg): return msg
            }
        }
        var isPlaying: Bool { if case .playing = self { return true } else { return false } }
    }

    // MARK: Global settings (persisted)
    @Published var enabled: Bool { didSet { saveGlobal(); reconcile(); ControlBridge.stateChanged() } }
    @Published var followSystemVolume: Bool { didSet { saveGlobal(); applyParameters() } }
    @Published var pauseForHeadphones: Bool { didSet { saveGlobal(); reconcile() } }
    @Published var subwooferUID: String { didSet { saveGlobal(); reconcile() } }   // "" = automatic
    @Published var hotKeyEnabled: Bool { didSet { saveGlobal(); updateHotKey() } }
    @Published var skipCalls: Bool { didSet { saveGlobal(); reconcile() } }
    @Published var ignoredApps: [String] { didSet { saveGlobal(); reconcile() } }   // bundle IDs
    @Published var loudness: Bool { didSet { saveGlobal(); applyParameters() } }
    @Published var stereoSubs: Bool { didSet { saveGlobal(); reconcile() } }
    @Published var notifyOnConnect: Bool { didSet { saveGlobal() } }
    @Published var liveIcon: Bool { didSet { saveGlobal() } }
    /// Switch sound back to the speakers if someone picks "BassJump Core" as the output
    /// (3.0.1 hid the device with a kext; modern macOS won't load one).
    @Published var guardOutput: Bool { didSet { saveGlobal(); reconcile() } }
    /// Night mode on a schedule: switches on at `nightStart` and off at `nightEnd` (minutes
    /// after midnight). Only the switch-over moments act, so a manual toggle in between sticks.
    @Published var nightScheduleEnabled: Bool { didSet { saveGlobal(); evaluateNightSchedule(force: true) } }
    @Published var nightStart: Int { didSet { saveGlobal(); evaluateNightSchedule(force: true) } }
    @Published var nightEnd: Int { didSet { saveGlobal(); evaluateNightSchedule(force: true) } }
    /// Per-app sound: when one of these apps is playing, its preset / night mode is applied.
    @Published var appRules: [AppSoundRule] { didSet { defaults.encode(appRules, forKey: "appRules"); evaluateAppRules(force: true) } }
    /// App whose rule is in effect right now (shown in the menu).
    @Published private(set) var activeRuleAppName: String?
    /// Stop the audio engine while nothing is playing (saves battery); restarts on the next sound.
    @Published var standbyEnabled: Bool { didSet { saveGlobal(); if !standbyEnabled { wakeFromStandby() } } }
    /// Keeps the engine running (calibration needs it).
    var holdAwake = false { didSet { if holdAwake { wakeFromStandby() } } }
    /// Quieter bass with peaks held well down, for late at night.
    @Published var nightMode: Bool { didSet { saveGlobal(); applyParameters(); ControlBridge.stateChanged() } }

    // MARK: Per-output settings (remembered for each speaker/output device)
    @Published var crossover: Double { didSet { profileChanged(applyOnly: true); updatePresetName() } }
    @Published var level: Double { didSet { profileChanged(applyOnly: true); updatePresetName() } }
    @Published var alignedMode: Bool { didSet { profileChanged(applyOnly: false) } }
    @Published var highPassMain: Bool { didSet { profileChanged(applyOnly: true) } }
    @Published var alignmentMs: Double { didSet { profileChanged(applyOnly: true) } }
    @Published var speakerTrimDB: Double = 0 { didSet { profileChanged(applyOnly: true) } }
    @Published var invertSub: Bool { didSet { profileChanged(applyOnly: true); updatePresetName() } }
    @Published var eqEnabled: Bool { didSet { profileChanged(applyOnly: true); updatePresetName() } }
    @Published var eq1Hz: Double { didSet { profileChanged(applyOnly: true); updatePresetName() } }
    @Published var eq1DB: Double { didSet { profileChanged(applyOnly: true); updatePresetName() } }
    @Published var eq2Hz: Double { didSet { profileChanged(applyOnly: true); updatePresetName() } }
    @Published var eq2DB: Double { didSet { profileChanged(applyOnly: true); updatePresetName() } }
    @Published var speakerEQEnabled: Bool { didSet { profileChanged(applyOnly: true); updatePresetName() } }
    @Published var speakerEQ: [Double] { didSet { profileChanged(applyOnly: true); updatePresetName() } }

    // MARK: State
    @Published private(set) var status: Status = .off {
        didSet {
            guard status != oldValue else { return }
            defaults.set(status.text, forKey: "statusText")
            defaults.set(status.isPlaying, forKey: "statusPlaying")
            ControlBridge.stateChanged()
        }
    }
    @Published private(set) var presetName = "Custom"
    @Published private(set) var customPresets: [BassPreset] = []
    @Published private(set) var outputDevices: [AudioDeviceInfo] = []
    @Published private(set) var profileOutputName: String?
    @Published private(set) var permissionProblem = false
    /// True while the limiter is turning the bass down (shown next to the level meter).
    @Published private(set) var limiting = false
    /// Apps currently using audio (for the "ignore an app" menu), excluding ourselves.
    @Published private(set) var audioApps: [AudioAppInfo] = []
    /// 0–3, drives the animated menu bar icon.
    @Published private(set) var iconLevel = 0
    @Published private(set) var stereoActive = false
    /// Separate model so 20 Hz meter updates don't redraw the menu bar icon.
    let meterModel = MeterModel()
    @Published var launchAtLogin: Bool = SMAppService.mainApp.status == .enabled {
        didSet {
            do {
                if launchAtLogin { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
            } catch { log.error("Launch at login: \(String(describing: error), privacy: .public)") }
        }
    }

    var allPresets: [BassPreset] { BassPreset.builtIn + customPresets }
    var hotKeyDisplay: String { shortcut.display }
    /// The global shortcut (⌃⌥⌘B unless changed in Settings).
    @Published var shortcut: Shortcut = .standard {
        didSet { defaults.encode(shortcut, forKey: "shortcut"); updateHotKey() }
    }
    /// Registration failed — another app owns this combination.
    @Published private(set) var hotKeyConflict = false
    /// While recording a new shortcut, the old one must not fire.
    var hotKeySuspended = false { didSet { updateHotKey() } }

    private let engine = BassEngine()
    private let defaults = UserDefaults.standard
    private var debugLogging: Bool { defaults.bool(forKey: "debugLogging") }
    private var profiles: [String: OutputProfile] = [:]
    private var profileUID: String?
    private var loadingProfile = false
    private var systemListeners: [PropertyListener] = []
    private var outputListeners: [PropertyListener] = []
    private var deviceHealthListeners: [PropertyListener] = []
    private var listenedOutput = AudioObjectID(kAudioObjectUnknown)
    private var meterTimer: Timer?
    private var reconcilePending = false
    private var isAsleep = false
    private var restartAttempts = 0
    private var workspaceObservers: [NSObjectProtocol] = []
    private var hotKey: HotKey?

    init() {
        defaults.register(defaults: [
            "enabled": true, "followSystemVolume": true, "pauseForHeadphones": true,
            "subwooferUID": "", "hotKeyEnabled": true, "skipCalls": true, "loudness": false,
            "stereoSubs": true, "notifyOnConnect": true, "liveIcon": true, "nightMode": false, "guardOutput": true, "nightScheduleEnabled": false, "standbyEnabled": true, "nightStart": 22 * 60, "nightEnd": 7 * 60,
            "crossover": 150.0, "level": 0.6, "alignedMode": false, "highPassMain": false, "alignmentMs": 0.0,
        ])
        enabled = defaults.bool(forKey: "enabled")
        followSystemVolume = defaults.bool(forKey: "followSystemVolume")
        pauseForHeadphones = defaults.bool(forKey: "pauseForHeadphones")
        subwooferUID = defaults.string(forKey: "subwooferUID") ?? ""
        hotKeyEnabled = defaults.bool(forKey: "hotKeyEnabled")
        skipCalls = defaults.bool(forKey: "skipCalls")
        ignoredApps = defaults.stringArray(forKey: "ignoredApps") ?? []
        loudness = defaults.bool(forKey: "loudness")
        stereoSubs = defaults.bool(forKey: "stereoSubs")
        notifyOnConnect = defaults.bool(forKey: "notifyOnConnect")
        liveIcon = defaults.bool(forKey: "liveIcon")
        nightMode = defaults.bool(forKey: "nightMode")
        guardOutput = defaults.bool(forKey: "guardOutput")
        nightScheduleEnabled = defaults.bool(forKey: "nightScheduleEnabled")
        standbyEnabled = defaults.bool(forKey: "standbyEnabled")
        nightStart = defaults.integer(forKey: "nightStart")
        nightEnd = defaults.integer(forKey: "nightEnd")
        tapVerified = defaults.bool(forKey: "tapVerified")
        // Last-used sound settings seed any output that has no profile yet.
        crossover = defaults.double(forKey: "crossover")
        level = defaults.double(forKey: "level")
        alignedMode = defaults.bool(forKey: "alignedMode")
        highPassMain = defaults.bool(forKey: "highPassMain")
        alignmentMs = defaults.double(forKey: "alignmentMs")
        invertSub = defaults.bool(forKey: "invertSub")
        eqEnabled = true; eq1Hz = 60; eq1DB = 0; eq2Hz = 100; eq2DB = 0   // per-output only
        speakerEQEnabled = true; speakerEQ = [Double](repeating: 0, count: 10)
        profiles = defaults.decoded([String: OutputProfile].self, forKey: "profiles") ?? [:]
        customPresets = defaults.decoded([BassPreset].self, forKey: "customPresets") ?? []
        shortcut = defaults.decoded(Shortcut.self, forKey: "shortcut") ?? .standard
        appRules = defaults.decoded([AppSoundRule].self, forKey: "appRules") ?? []
        updatePresetName()

        let system = AudioObjectID(kAudioObjectSystemObject)
        for sel in [kAudioHardwarePropertyDevices, kAudioHardwarePropertyDefaultOutputDevice,
                    kAudioHardwarePropertyDefaultSystemOutputDevice, kAudioHardwarePropertyProcessObjectList] {
            if let l = PropertyListener(system, address(sel), { [weak self] in self?.scheduleReconcile() }) {
                systemListeners.append(l)
            }
        }

        // Sleep/wake: tear down before sleep, rebuild a moment after wake.
        let ws = NSWorkspace.shared.notificationCenter
        workspaceObservers.append(ws.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.isAsleep = true
                self?.engine.stop()
                log.info("Sleeping — engine stopped")
            }
        })
        workspaceObservers.append(ws.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.isAsleep = false
                log.info("Woke — restarting")
                self?.evaluateNightSchedule()
                self?.scheduleReconcile(after: 2)
            }
        })

        meterModel.onVisibilityChange = { [weak self] in self?.updateTimerRate() }
        updateTimerRate()
        updateHotKey()
        Self.shared = self
        ControlBridge.listen { [weak self] request in
            guard let self else { return }
            switch request {
            case .power(let on): self.enabled = on
            case .night(let on): self.nightMode = on
            case .preset(let i): if BassPreset.builtIn.indices.contains(i) { self.apply(BassPreset.builtIn[i]) }
            }
        }
        evaluateNightSchedule()
        reconcile()
    }

    // MARK: Per-app sound

    private var activeRule: AppSoundRule?
    private var soundBeforeRule: BassPreset?     // what to go back to
    private var soundAfterRule: BassPreset?      // what the rule set; if the user changes it, keep theirs
    private var ruleAppQuietSince: Date?

    /// The whole current sound as an (unnamed) preset.
    private func snapshot() -> BassPreset {
        BassPreset(name: "", crossover: crossover, level: level, isCustom: true,
                   invertSub: invertSub, nightMode: nightMode,
                   subEQ: .init(enabled: eqEnabled, hz1: eq1Hz, db1: eq1DB, hz2: eq2Hz, db2: eq2DB),
                   speakerEQEnabled: speakerEQEnabled, speakerEQ: speakerEQ)
    }

    private func evaluateAppRules(force: Bool = false) {
        let playing = AudioSystem.audioProcesses().filter(\.isPlaying).map(\.bundleID)
        if let rule = activeRule {
            let stillHere = appRules.first { $0.bundleID == rule.bundleID }
            if let stillHere, playing.contains(where: stillHere.matches) {
                ruleAppQuietSince = nil
                if force && stillHere != rule { activeRule = nil; restoreAfterRule(); evaluateAppRules() }
                return
            }
            // Gaps between songs are short; wait a few seconds before switching back.
            if stillHere != nil && !force {
                if ruleAppQuietSince == nil { ruleAppQuietSince = Date(); return }
                if Date().timeIntervalSince(ruleAppQuietSince!) < 6 { return }
            }
            activeRule = nil
            restoreAfterRule()
        }
        guard let rule = appRules.first(where: { r in playing.contains(where: r.matches) }) else { return }
        let before = snapshot()
        if let name = rule.presetName, let p = allPresets.first(where: { $0.name == name }) { apply(p) }
        if let night = rule.nightMode { nightMode = night }
        activeRule = rule
        soundBeforeRule = before
        soundAfterRule = snapshot()
        ruleAppQuietSince = nil
        activeRuleAppName = rule.appName
        log.info("\(rule.appName, privacy: .public) is playing — applied its sound")
    }

    private func restoreAfterRule() {
        defer { soundBeforeRule = nil; soundAfterRule = nil; activeRuleAppName = nil; ruleAppQuietSince = nil }
        guard let before = soundBeforeRule else { return }
        if let after = soundAfterRule, snapshot() != after {
            log.info("Sound was changed while an app rule was active — keeping the change")
            return
        }
        apply(before)
        if let night = before.nightMode { nightMode = night }
        log.info("App rule ended — restored the previous sound")
    }

    func addAppRule(bundleID: String, name: String) {
        guard !appRules.contains(where: { $0.bundleID == bundleID }) else { return }
        appRules.append(AppSoundRule(bundleID: bundleID, appName: name, presetName: presetName == "Custom" ? nil : presetName, nightMode: nil))
    }

    // MARK: Night schedule

    private var lastInNightWindow: Bool?

    /// True if `minutes` (after midnight) falls in [start, end), wrapping past midnight.
    nonisolated static func inWindow(_ minutes: Int, start: Int, end: Int) -> Bool {
        if start == end { return false }
        return start < end ? (minutes >= start && minutes < end) : (minutes >= start || minutes < end)
    }

    private func evaluateNightSchedule(force: Bool = false, now: Date = Date()) {
        guard nightScheduleEnabled else { lastInNightWindow = nil; return }
        let parts = Calendar.current.dateComponents([.hour, .minute], from: now)
        let inside = Self.inWindow((parts.hour ?? 0) * 60 + (parts.minute ?? 0), start: nightStart, end: nightEnd)
        if force || lastInNightWindow != inside {
            lastInNightWindow = inside
            if nightMode != inside {
                nightMode = inside
                log.info("Night schedule: night mode \(inside ? "on" : "off", privacy: .public)")
            }
        }
    }

    var nightScheduleText: String {
        func t(_ m: Int) -> String {
            let d = Calendar.current.date(bySettingHour: m / 60, minute: m % 60, second: 0, of: Date()) ?? Date()
            return d.formatted(date: .omitted, time: .shortened)
        }
        return "\(t(nightStart)) – \(t(nightEnd))"
    }

    // MARK: Keyboard shortcut

    private func updateHotKey() {
        hotKey = nil
        guard hotKeyEnabled, !hotKeySuspended else { hotKeyConflict = false; return }
        hotKey = HotKey(keyCode: shortcut.keyCode, modifiers: shortcut.modifiers) { [weak self] in
            Task { @MainActor in
                guard let self else { return }
                self.enabled.toggle()
                log.info("Shortcut: BassJump \(self.enabled ? "on" : "off", privacy: .public)")
            }
        }
        hotKeyConflict = hotKey == nil
        if hotKey == nil { log.error("Couldn't register \(self.shortcut.display, privacy: .public) — another app may be using it") }
    }

    // MARK: Meter, watchdog, permission check, diagnostics

    private var ticks = 0
    private var lastRenderCount: UInt64 = 0
    private var maxPeak: Float = 0, maxInput: Float = 0
    private var silentWhileOthersPlay = 0
    private var suspectApp = ""
    /// The tap has delivered sound at least once, so the audio-recording permission works.
    @Published private(set) var tapVerified: Bool
    /// True for someone who has used BassJump Revived before (skips first-run setup).
    var hasHistory: Bool { !profiles.isEmpty || tapVerified }

    /// An app (not us, not one we exclude from the tap) that currently has audio output running.
    private func playingIncludedApp() -> String? {
        AudioSystem.audioProcesses().first { $0.isPlaying && !isExcluded($0.bundleID) }
            .map { $0.bundleID.isEmpty ? "pid \($0.pid)" : $0.bundleID }
    }

    /// 20 Hz only while something needs it (open menu, animated icon while playing); otherwise
    /// a relaxed 1 Hz housekeeping tick with generous tolerance so macOS can coalesce wake-ups.
    private var timerIsFast: Bool?
    private func updateTimerRate() {
        let fast = meterModel.isVisible || (liveIcon && engine.isRunning) || iconLevel != 0
        guard fast != timerIsFast else { return }
        timerIsFast = fast
        meterTimer?.invalidate()
        let interval = fast ? 1.0 / 20 : 1.0
        let t = Timer(timeInterval: interval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        t.tolerance = fast ? 0.01 : 0.5
        RunLoop.main.add(t, forMode: .common)
        meterTimer = t
    }

    private var lastTwoSecond = 0.0, lastFiveSecond = 0.0, lastTenSecond = 0.0, lastMinute = 0.0

    private func tick() {
        let now = ProcessInfo.processInfo.systemUptime
        let running = engine.isRunning
        let value = running ? engine.dsp.peak : 0
        if meterModel.isVisible || meterModel.level != 0 { meterModel.level = meterModel.isVisible ? value : 0 }
        if running { maxPeak = max(maxPeak, value); maxInput = max(maxInput, engine.dsp.inputPeak) }
        ticks += 1
        if timerIsFast != true || ticks % 3 == 0 {   // ~7 Hz is plenty for the menu bar icon
            let peak = running ? engine.dsp.peak : 0
            let bucket = !liveIcon || peak < 0.02 ? 0 : (peak < 0.15 ? 1 : (peak < 0.4 ? 2 : 3))
            if bucket != iconLevel { iconLevel = bucket }
            let isLimiting = running && engine.dsp.limiterGainNow < 0.8   // > ~2 dB of limiting
            if isLimiting != limiting { limiting = isLimiting }
        }

        if now - lastTwoSecond >= 1.95 {   // every 2 s
            lastTwoSecond = now
            checkStandby()
            if !appRules.isEmpty { evaluateAppRules() }
            // Watchdog: if the audio callback stopped running, rebuild the engine.
            let count = engine.dsp.renderCount
            if running && !isAsleep && count == lastRenderCount {
                log.error("Watchdog: audio callback stalled — restarting")
                restart()
            } else if running {
                restartAttempts = 0
            }
            lastRenderCount = count

            // Permission check: an app we're *not* excluding is playing, yet the tap delivers
            // digital silence. Apps often keep a silent output stream open (paused players,
            // browsers), so once the tap has ever delivered sound with this build's permission,
            // require a full minute of silence instead of 10 s before warning.
            if running && engine.dsp.inputPeak == 0, let app = playingIncludedApp() {
                silentWhileOthersPlay += 1
                suspectApp = app
            } else if engine.dsp.inputPeak > 0 {
                silentWhileOthersPlay = 0
                if !tapVerified { tapVerified = true; defaults.set(true, forKey: "tapVerified") }
            }
            let problem = silentWhileOthersPlay >= (tapVerified ? 30 : 5)
            if problem != permissionProblem {
                permissionProblem = problem
                if problem { log.error("Tap is silent while \(self.suspectApp, privacy: .public) plays — system audio permission is probably off") }
            }
            if running && debugLogging {
                let g = engine.dsp.limiterGainNow
                if g < 0.99 { log.notice("Limiter: \(20 * log10(g), privacy: .public) dB") }
            }
        }
        if now - lastTenSecond >= 9.9 { lastTenSecond = now; evaluateNightSchedule() }
        if now - lastMinute >= 60 { lastMinute = now; checkIdleCPU() }
        if now - lastFiveSecond >= 4.95 {
            lastFiveSecond = now
            if running && debugLogging {
                log.notice("Last 5 s — tap in: \(self.maxInput, privacy: .public), sub out: \(self.maxPeak, privacy: .public), gain \(self.engine.dsp.subGain, privacy: .public)")
            }
            maxPeak = 0; maxInput = 0
        }
        updateTimerRate()
    }

    // MARK: Standby (battery)

    private(set) var inStandby = false
    private var quietChecks = 0
    private var processListeners: [PropertyListener] = []

    /// Something (not us, not an app we exclude) has audio output running.
    private func anyIncludedAppPlaying() -> Bool {
        AudioSystem.audioProcesses().contains { $0.isPlaying && !isExcluded($0.bundleID) }
    }

    /// Every 2 s while running: after ~6 s with no app playing at all, stop the engine. Apps that
    /// keep a silent stream open (some browsers) count as playing, so no sound is ever missed.
    private func checkStandby() {
        if inStandby {
            if anyIncludedAppPlaying() { wakeFromStandby() }   // safety net for a missed listener
            return
        }
        guard standbyEnabled, !holdAwake, engine.isRunning, case .playing = status,
              calibrationOverride == nil, !anyIncludedAppPlaying() else { quietChecks = 0; return }
        quietChecks += 1
        guard quietChecks >= 3 else { return }
        quietChecks = 0
        inStandby = true
        engine.stop()
        watchDeviceHealth(sub: nil, main: nil)
        if case .playing(let sub, _) = status { status = .standby(sub: sub) }
        watchProcessesForSound()
        log.info("Nothing playing — standing by")
        updateTimerRate()
    }

    func wakeFromStandby() {
        guard inStandby else { return }
        inStandby = false
        processListeners.removeAll()
        log.info("Sound started — waking up")
        reconcile()
    }

    /// While standing by, listen for any process starting output (instant wake, no polling).
    private func watchProcessesForSound() {
        processListeners.removeAll()
        let addr = address(kAudioProcessPropertyIsRunningOutput)
        for p in CA.objectList(AudioObjectID(kAudioObjectSystemObject), address(kAudioHardwarePropertyProcessObjectList)) {
            if let l = PropertyListener(p, addr, { [weak self] in
                DispatchQueue.main.async { if self?.anyIncludedAppPlaying() == true { self?.wakeFromStandby() } }
            }) { processListeners.append(l) }
        }
    }

    // MARK: Idle CPU safety net

    private var lastCPUTime = 0.0, lastCPUWall = 0.0, busyIdleMinutes = 0
    @Published private(set) var lastCPUPercent = 0.0

    /// Once a minute: our own CPU use. If we're burning CPU while the engine is stopped, something
    /// is stuck (e.g. a device vanished mid-IO) — tear audio down and rebuild.
    private func checkIdleCPU() {
        var usage = rusage(); getrusage(RUSAGE_SELF, &usage)
        let cpu = Double(usage.ru_utime.tv_sec + usage.ru_stime.tv_sec) + Double(usage.ru_utime.tv_usec + usage.ru_stime.tv_usec) / 1e6
        let wall = ProcessInfo.processInfo.systemUptime
        defer { lastCPUTime = cpu; lastCPUWall = wall }
        guard lastCPUWall > 0, wall > lastCPUWall else { return }
        lastCPUPercent = (cpu - lastCPUTime) / (wall - lastCPUWall) * 100
        if !engine.isRunning && lastCPUPercent > 3 && !meterModel.isVisible {
            busyIdleMinutes += 1
            log.error("Idle but using \(self.lastCPUPercent, format: .fixed(precision: 1))% CPU (minute \(self.busyIdleMinutes))")
            if busyIdleMinutes >= 2 {
                busyIdleMinutes = 0
                log.error("Resetting audio to recover from high idle CPU")
                engine.stop()
                deviceHealthListeners.removeAll(); watchedHealth = []
                outputListeners.removeAll(); listenedOutput = AudioObjectID(kAudioObjectUnknown)
                processListeners.removeAll()
                reconcile()
            }
        } else {
            busyIdleMinutes = 0
        }
    }

    func openPrivacySettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
            NSWorkspace.shared.open(url)
        }
    }

    /// Tear down and rebuild, backing off if it keeps failing.
    private func restart() {
        engine.stop()
        restartAttempts += 1
        let delay = min(Double(restartAttempts) * 1.5, 15)
        scheduleReconcile(after: delay)
    }

    // MARK: Presets

    func apply(_ preset: BassPreset) {
        crossover = preset.crossover
        level = preset.level
        if let v = preset.invertSub { invertSub = v }
        if let v = preset.nightMode { nightMode = v }
        if let e = preset.subEQ { eqEnabled = e.enabled; eq1Hz = e.hz1; eq1DB = e.db1; eq2Hz = e.hz2; eq2DB = e.db2 }
        if let v = preset.speakerEQEnabled { speakerEQEnabled = v }
        if let g = preset.speakerEQ, g.count == 10 { speakerEQ = g }
        updatePresetName()
    }

    func saveCustomPreset(named rawName: String) {
        let name = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, !BassPreset.builtIn.contains(where: { $0.name == name }) else { return }
        customPresets.removeAll { $0.name == name }
        customPresets.append(BassPreset(
            name: name, crossover: crossover, level: level, isCustom: true,
            invertSub: invertSub, nightMode: nightMode,
            subEQ: .init(enabled: eqEnabled, hz1: eq1Hz, db1: eq1DB, hz2: eq2Hz, db2: eq2DB),
            speakerEQEnabled: speakerEQEnabled, speakerEQ: speakerEQ))
        defaults.encode(customPresets, forKey: "customPresets")
        updatePresetName()
    }

    func deleteCustomPreset(named name: String) {
        customPresets.removeAll { $0.name == name }
        defaults.encode(customPresets, forKey: "customPresets")
        updatePresetName()
    }

    /// A preset matches when everything it stores equals the current sound.
    private func matchesCurrent(_ p: BassPreset) -> Bool {
        guard abs(p.crossover - crossover) < 0.5, abs(p.level - level) < 0.005 else { return false }
        if let v = p.invertSub, v != invertSub { return false }
        if let e = p.subEQ, e != BassPreset.SubEQ(enabled: eqEnabled, hz1: eq1Hz, db1: eq1DB, hz2: eq2Hz, db2: eq2DB) { return false }
        if let g = p.speakerEQ, g != speakerEQ { return false }
        if let v = p.speakerEQEnabled, v != speakerEQEnabled { return false }
        return true
    }

    private func updatePresetName() {
        let name = allPresets.first(where: matchesCurrent)?.name ?? "Custom"
        if name != presetName || defaults.string(forKey: "presetName") != name {
            presetName = name
            defaults.set(name, forKey: "presetName")
            ControlBridge.stateChanged()
        }
    }

    // MARK: Per-output profiles

    private var currentProfile: OutputProfile {
        OutputProfile(aligned: alignedMode, crossover: crossover, level: level,
                      highPassMain: highPassMain, alignmentMs: alignmentMs, invertSub: invertSub,
                      speakerTrimDB: speakerTrimDB,
                      eqEnabled: eqEnabled, eq1Hz: eq1Hz, eq1DB: eq1DB, eq2Hz: eq2Hz, eq2DB: eq2DB,
                      speakerEQEnabled: speakerEQEnabled, speakerEQ: speakerEQ)
    }

    private func profileChanged(applyOnly: Bool) {
        guard !loadingProfile else { return }
        let p = currentProfile
        if let uid = profileUID { profiles[uid] = p; defaults.encode(profiles, forKey: "profiles") }
        // Also remember as "last used", which seeds new outputs.
        defaults.set(p.crossover, forKey: "crossover")
        defaults.set(p.level, forKey: "level")
        defaults.set(p.aligned, forKey: "alignedMode")
        defaults.set(p.highPassMain, forKey: "highPassMain")
        defaults.set(p.alignmentMs, forKey: "alignmentMs")
        defaults.set(p.invertSub, forKey: "invertSub")
        if applyOnly { applyParameters() } else { reconcile() }
    }

    /// Switch to the profile for the current output, creating it from the last-used settings.
    private func selectProfile(for output: AudioDeviceInfo?) {
        guard let output, output.uid != profileUID else { return }
        profileUID = output.uid
        profileOutputName = output.name
        let p: OutputProfile
        if let saved = profiles[output.uid] {
            p = saved
        } else {
            // New output: keep the last-used level/crossover/phase, but pick the mode that suits
            // this kind of speaker, and start with a flat EQ (EQ cuts are room/speaker-specific).
            var fresh = currentProfile
            fresh.aligned = OutputProfile.suggestsAlignedMode(for: output)
            fresh.highPassMain = false; fresh.alignmentMs = 0; fresh.speakerTrimDB = nil
            fresh.eq1DB = 0; fresh.eq2DB = 0
            fresh.speakerEQ = [Double](repeating: 0, count: 10)
            p = fresh
            log.info("New output \(output.name, privacy: .public): \(fresh.aligned ? "time-aligned" : "sub-only", privacy: .public) mode")
        }
        profiles[output.uid] = p
        defaults.encode(profiles, forKey: "profiles")
        loadingProfile = true
        crossover = p.crossover; level = p.level; alignedMode = p.aligned
        highPassMain = p.highPassMain; alignmentMs = p.alignmentMs; invertSub = p.invertSub
        speakerTrimDB = p.speakerTrimDB ?? OutputProfile.defaultSpeakerTrim(for: output)
        eqEnabled = p.eqEnabled; eq1Hz = p.eq1Hz; eq1DB = p.eq1DB; eq2Hz = p.eq2Hz; eq2DB = p.eq2DB
        speakerEQEnabled = p.speakerEQEnabled; speakerEQ = p.speakerEQ
        loadingProfile = false
        updatePresetName()
        log.info("Using settings for \(output.name, privacy: .public)")
    }

    // MARK: Core logic

    /// Device-change notifications arrive in bursts; coalesce them.
    private func scheduleReconcile(after delay: Double = 0.3) {
        guard !reconcilePending else { return }
        reconcilePending = true
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            self?.reconcilePending = false
            self?.reconcile()
        }
    }

    func reconcile() {
        guard !isAsleep else { return }
        outputDevices = AudioSystem.outputDevices()
        watchDefaultOutput()

        let bassJumps = outputDevices.filter(\.looksLikeBassJump)
        let sub: AudioDeviceInfo? = subwooferUID.isEmpty
            ? bassJumps.first
            : outputDevices.first(where: { $0.uid == subwooferUID })
        let sub2: AudioDeviceInfo? = stereoSubs ? bassJumps.first(where: { $0.id != sub?.id }) : nil
        stereoActive = sub != nil && sub2 != nil
        notifyConnectionChange(present: sub != nil, name: sub?.name)
        if guardOutput && rescueOutputFromBassJump() { return }   // the switch triggers another reconcile
        let defaultOut = AudioSystem.defaultOutputDevice()
        if let out = AudioSystem.info(for: defaultOut), !out.looksLikeBassJump, AudioSystem.isSpeakers(defaultOut) {
            if defaults.string(forKey: "lastSpeakersUID") != out.uid { defaults.set(out.uid, forKey: "lastSpeakersUID") }
        }
        let main = AudioSystem.info(for: defaultOut)
        if let main, main.id != sub?.id { selectProfile(for: main) }
        refreshAudioApps()

        let desired: Status
        if !enabled { desired = .off }
        else if sub == nil { desired = .noDevice }
        else if defaultOut == sub!.id || AudioSystem.info(for: defaultOut)?.looksLikeBassJump == true {
            desired = .bassJumpIsOutput                                // the BassJump itself is the output
        }
        else if pauseForHeadphones && !AudioSystem.isSpeakers(defaultOut) { desired = .notSpeakers }
        else { desired = .playing(sub: stereoActive ? "two BassJumps" : sub!.name, main: alignedMode ? main?.name : nil) }

        if case .playing(let subName, _) = desired, inStandby, !holdAwake {
            // Still standing by: keep the engine off until something plays.
            if !anyIncludedAppPlaying() {
                status = .standby(sub: subName)
                watchProcessesForSound()
                return
            }
            inStandby = false
            processListeners.removeAll()
        }
        if !(desired.isPlaying) { inStandby = false; processListeners.removeAll() }

        if case .playing = desired, let sub {
            let config = EngineConfig(aligned: alignedMode && main != nil, subUID: sub.uid,
                                      mainUID: alignedMode ? main?.uid : nil,
                                      fillAllChannels: defaults.bool(forKey: "fillAllChannels"),
                                      fillCenter: defaults.bool(forKey: "fillCenter"),
                                      subUID2: sub2?.uid,
                                      excludedProcesses: excludedProcessObjects())
            if engine.config != config {
                do {
                    try engine.start(config)
                } catch {
                    status = .error(String(localized: "Couldn't start: \(error.localizedDescription)"))
                    watchDeviceHealth(sub: nil, main: nil)
                    return
                }
            }
            watchDeviceHealth(sub: sub.id, main: config.aligned ? main?.id : sub2?.id)
            applyParameters()
        } else {
            engine.stop()
            watchDeviceHealth(sub: nil, main: nil)
            silentWhileOthersPlay = 0
            permissionProblem = false
        }
        status = desired
        updateTimerRate()
    }

    /// If a BassJump has become the system's sound output (or alert-sound output), switch back
    /// to the last speakers used — or the Mac's own — and say so. Returns true if it switched.
    private func rescueOutputFromBassJump() -> Bool {
        let devices = AudioSystem.outputDevices()
        let isBJ: (AudioObjectID) -> Bool = { id in devices.first { $0.id == id }?.looksLikeBassJump == true }
        let out = AudioSystem.defaultOutputDevice(), sys = AudioSystem.defaultSystemOutputDevice()
        guard isBJ(out) || isBJ(sys) else { return false }
        let remembered = defaults.string(forKey: "lastSpeakersUID").flatMap { uid in devices.first { $0.uid == uid } }
        guard let target = remembered ?? devices.first(where: \.isBuiltIn)
                ?? devices.first(where: { !$0.looksLikeBassJump && AudioSystem.isSpeakers($0.id) }) else { return false }
        var switched = false
        if isBJ(out) { switched = AudioSystem.setDefaultOutput(target.id) || switched }
        if isBJ(sys) { switched = AudioSystem.setDefaultOutput(target.id, system: true) || switched }
        guard switched else { return false }
        log.notice("BassJump was chosen as the sound output — switched back to \(target.name, privacy: .public)")
        if isBJ(out) {
            notify(title: String(localized: "Sound switched back to \(target.name)"),
                   body: String(localized: "BassJump plays the bass automatically, so it doesn't need to be the output. You can turn this off in Settings → Speakers."))
        }
        return true
    }

    /// Restart if a device in use dies (unplugged) or changes sample rate.
    private var watchedHealth: [AudioObjectID] = []
    private func watchDeviceHealth(sub: AudioObjectID?, main: AudioObjectID?) {
        let ids = [sub, main].compactMap { $0 }
        guard ids != watchedHealth else { return }
        watchedHealth = ids
        deviceHealthListeners.removeAll()
        for id in ids {
            for sel in [kAudioDevicePropertyDeviceIsAlive, kAudioDevicePropertyNominalSampleRate] {
                if let l = PropertyListener(id, address(sel), { [weak self] in
                    log.info("Device \(id) changed ('\(CA.fourCC(sel), privacy: .public)') — restarting")
                    self?.restart()
                }) { deviceHealthListeners.append(l) }
            }
        }
    }

    private func watchDefaultOutput() {
        let out = AudioSystem.defaultOutputDevice()
        guard out != listenedOutput else { return }
        listenedOutput = out
        outputListeners.removeAll()
        guard out != kAudioObjectUnknown else { return }
        let volumeAddresses = [
            address(kAudioDevicePropertyVolumeScalar, kAudioObjectPropertyScopeOutput, kAudioObjectPropertyElementMain),
            address(kAudioDevicePropertyVolumeScalar, kAudioObjectPropertyScopeOutput, 1),
            address(kAudioDevicePropertyVolumeScalar, kAudioObjectPropertyScopeOutput, 2),
            address(kAudioDevicePropertyMute, kAudioObjectPropertyScopeOutput, kAudioObjectPropertyElementMain),
        ].filter { CA.has(out, $0) }
        for a in volumeAddresses {
            if let l = PropertyListener(out, a, { [weak self] in self?.applyParameters() }) { outputListeners.append(l) }
        }
        let ds = address(kAudioDevicePropertyDataSource, kAudioObjectPropertyScopeOutput)
        if CA.has(out, ds), let l = PropertyListener(out, ds, { [weak self] in self?.scheduleReconcile() }) {
            outputListeners.append(l)
        }
    }

    // MARK: Calibration hooks

    private var calibrationOverride: (gain: Float, invert: Bool, crossover: Double?)?

    func setCalibrationOverride(gain: Float, invert: Bool, crossover: Double?) {
        calibrationOverride = (gain, invert, crossover)
        applyParameters()
    }

    func clearCalibrationOverride() {
        guard calibrationOverride != nil else { return }
        calibrationOverride = nil
        applyParameters()
    }

    func applyCalibration(crossover: Double, level: Double, invert: Bool, eqCut: (hz: Double, db: Double)) {
        self.crossover = crossover
        self.level = level
        self.invertSub = invert
        // Band 1 is the room band: calibration sets it (or flattens it if no boom was found).
        eq1Hz = eqCut.hz; eq1DB = eqCut.db
        if eqCut.db != 0 { eqEnabled = true }
        log.info("Applied calibration: \(crossover) Hz, level \(level), invert \(invert), EQ \(eqCut.db) dB @ \(eqCut.hz) Hz")
    }


    private func applyParameters() {
        let dsp = engine.dsp
        let eqOn = eqEnabled && calibrationOverride == nil   // calibration measures with EQ off
        dsp.eq1Hz = eq1Hz; dsp.eq1DB = eqOn ? eq1DB : 0
        dsp.eq2Hz = eq2Hz; dsp.eq2DB = eqOn ? eq2DB : 0
        dsp.setSpeakerEQ(speakerEQEnabled && calibrationOverride == nil ? speakerEQ : [])
        if let o = calibrationOverride {
            dsp.subGain = o.gain
            dsp.invertSub = o.invert
            dsp.limiterThreshold = 0.89; dsp.limiterReleaseMs = 150
            if let x = o.crossover { dsp.crossoverHz = x }
            return
        }
        var gain = Float(level) * 2.0          // level 1.0 = +6 dB into the limiter
        if followSystemVolume {
            let out = AudioSystem.defaultOutputDevice()
            if AudioSystem.isMuted(out) { gain = 0 }
            else if let v = AudioSystem.volume(out) {
                gain *= v
                // Loudness: ears lose bass at low volume, so add up to +9 dB as volume falls.
                if loudness && !nightMode { gain *= Float(pow(10, 9 * Double(1 - v) / 20)) }
            }
        }
        // Night mode: −6 dB, and the limiter holds peaks ~10 dB lower with a slow, smooth release
        // so explosions and drops don't boom through the house.
        if nightMode { gain *= 0.5 }
        dsp.limiterThreshold = nightMode ? 0.3 : 0.89
        dsp.limiterReleaseMs = nightMode ? 400 : 150
        dsp.crossoverHz = crossover
        dsp.subGain = gain
        dsp.highPassMain = highPassMain
        dsp.alignmentMs = alignmentMs
        dsp.speakerTrimDB = speakerTrimDB
        dsp.invertSub = invertSub
    }

    // MARK: Per-app rules

    private func isExcluded(_ bundleID: String) -> Bool {
        guard !bundleID.isEmpty else { return false }
        if skipCalls && CallApps.bundlePrefixes.contains(where: { bundleID.hasPrefix($0) }) { return true }
        return ignoredApps.contains { bundleID == $0 || bundleID.hasPrefix($0 + ".") }
    }

    private func excludedProcessObjects() -> [AudioObjectID] {
        AudioSystem.audioProcesses().filter { isExcluded($0.bundleID) }.map(\.object).sorted()
    }

    private func refreshAudioApps() {
        var seen = Set<String>()
        audioApps = AudioSystem.audioProcesses().compactMap { p -> AudioAppInfo? in
            let app = NSRunningApplication(processIdentifier: p.pid)
            let bundle = app?.bundleIdentifier ?? p.bundleID
            guard !bundle.isEmpty, seen.insert(bundle).inserted else { return nil }
            return AudioAppInfo(bundleID: bundle, name: app?.localizedName ?? bundle, isPlaying: p.isPlaying,
                                isCallApp: CallApps.bundlePrefixes.contains { bundle.hasPrefix($0) })
        }
        .sorted { ($0.isPlaying ? 0 : 1, $0.name) < ($1.isPlaying ? 0 : 1, $1.name) }
    }

    func toggleIgnored(_ bundleID: String) {
        if ignoredApps.contains(bundleID) { ignoredApps.removeAll { $0 == bundleID } }
        else { ignoredApps.append(bundleID) }
    }

    func appName(for bundleID: String) -> String {
        audioApps.first { $0.bundleID == bundleID }?.name
            ?? NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID)
                .map { FileManager.default.displayName(atPath: $0.path).replacingOccurrences(of: ".app", with: "") }
            ?? bundleID
    }

    // MARK: Diagnostics

    /// Engine and settings state for the diagnostics report.
    func diagnosticState() -> [String] {
        let dsp = engine.dsp
        var lines = [
            "Status: \(status.text)",
            "Enabled: \(enabled)   Night mode: \(nightMode)   Loudness: \(loudness)   Follow volume: \(followSystemVolume)",
            "Pause for headphones: \(pauseForHeadphones)   Skip calls: \(skipCalls)   Stereo subs: \(stereoSubs) (active: \(stereoActive))",
            "Subwoofer setting: \(subwooferUID.isEmpty ? "Automatic" : subwooferUID)",
            "Ignored apps: \(ignoredApps.isEmpty ? "none" : ignoredApps.joined(separator: ", "))",
            "Shortcut: \(hotKeyEnabled ? shortcut.display : "off")\(hotKeyConflict ? " (conflict — not registered)" : "")",
            "Audio permission verified: \(tapVerified)   Permission warning showing: \(permissionProblem)",
            "Standby: \(standbyEnabled ? "on" : "off") (standing by now: \(inStandby))   App CPU last minute: \(String(format: "%.1f", lastCPUPercent))%",
            "Profile for: \(profileOutputName ?? "—")",
            "  crossover \(Int(crossover)) Hz, level \(Int(level * 100))%, aligned \(alignedMode), high-pass \(highPassMain), alignment \(alignmentMs) ms, phase \(invertSub ? "flipped" : "normal")",
            "  EQ \(eqEnabled ? "on" : "off"): \(eq1DB) dB @ \(Int(eq1Hz)) Hz, \(eq2DB) dB @ \(Int(eq2Hz)) Hz",
            "Saved profiles: \(profiles.count)   Custom presets: \(customPresets.count)",
        ]
        if let config = engine.config {
            lines.append("Engine: running — aligned \(config.aligned), sub \(config.subUID), main \(config.mainUID ?? "—"), second sub \(config.subUID2 ?? "—"), excluded processes \(config.excludedProcesses.count)")
            lines.append("DSP: \(Int(dsp.sampleRate)) Hz, gain \(dsp.subGain), crossover \(dsp.crossoverHz), limiter ceiling \(dsp.limiterThreshold), limiter gain \(dsp.limiterGainNow), renders \(dsp.renderCount), input peak \(dsp.inputPeak), output peak \(dsp.peak)")
        } else {
            lines.append("Engine: stopped")
        }
        let playing = AudioSystem.audioProcesses().filter(\.isPlaying).map { $0.bundleID.isEmpty ? "pid \($0.pid)" : $0.bundleID }
        lines.append("Apps with audio running: \(playing.isEmpty ? "none" : playing.joined(separator: ", "))")
        return lines
    }

    // MARK: Notifications

    private var lastSubPresent: Bool?
    private func notifyConnectionChange(present: Bool, name: String?) {
        defer { lastSubPresent = present }
        guard let last = lastSubPresent, last != present, notifyOnConnect else { return }
        let title = present ? String(localized: "BassJump connected") : String(localized: "BassJump disconnected")
        let body = present ? String(localized: "Bass is playing through \(name ?? String(localized: "your BassJump")).")
                           : String(localized: "Plug it back in to bring the bass back.")
        notify(title: title, body: body)
    }

    private func notify(title: String, body: String) {
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert]) { granted, _ in
            guard granted else { return }
            let content = UNMutableNotificationContent()
            content.title = title
            content.body = body
            UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil))
        }
    }

    private func saveGlobal() {
        defaults.set(enabled, forKey: "enabled")
        defaults.set(followSystemVolume, forKey: "followSystemVolume")
        defaults.set(pauseForHeadphones, forKey: "pauseForHeadphones")
        defaults.set(subwooferUID, forKey: "subwooferUID")
        defaults.set(hotKeyEnabled, forKey: "hotKeyEnabled")
        defaults.set(skipCalls, forKey: "skipCalls")
        defaults.set(ignoredApps, forKey: "ignoredApps")
        defaults.set(loudness, forKey: "loudness")
        defaults.set(stereoSubs, forKey: "stereoSubs")
        defaults.set(notifyOnConnect, forKey: "notifyOnConnect")
        defaults.set(liveIcon, forKey: "liveIcon")
        defaults.set(nightMode, forKey: "nightMode")
        defaults.set(guardOutput, forKey: "guardOutput")
        defaults.set(nightScheduleEnabled, forKey: "nightScheduleEnabled")
        defaults.set(standbyEnabled, forKey: "standbyEnabled")
        defaults.set(nightStart, forKey: "nightStart")
        defaults.set(nightEnd, forKey: "nightEnd")
    }
}

@MainActor
final class MeterModel: ObservableObject {
    @Published var level: Float = 0
    var isVisible = false { didSet { if isVisible != oldValue { onVisibilityChange?() } } }
    var onVisibilityChange: (() -> Void)?
}

struct AudioAppInfo: Identifiable, Hashable {
    let bundleID: String
    let name: String
    let isPlaying: Bool
    let isCallApp: Bool
    var id: String { bundleID }
}
