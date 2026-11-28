import Foundation

/// A crossover/level preset. Built-ins come from BassJump Sound System 3.0.1 (SettingsDB.plist).
struct BassPreset: Identifiable, Hashable, Codable {
    let name: String
    let crossover: Double
    let level: Double
    var isCustom = false
    // Custom presets (5.4+) also keep the rest of the sound. nil = leave as is (built-ins,
    // and presets saved by older versions).
    var invertSub: Bool?
    var nightMode: Bool?
    var subEQ: SubEQ?
    var speakerEQEnabled: Bool?
    var speakerEQ: [Double]?
    var id: String { name }

    struct SubEQ: Codable, Hashable { var enabled: Bool; var hz1: Double; var db1: Double; var hz2: Double; var db2: Double }

    /// Short description of what the preset sets, for menus.
    var summary: String {
        var parts = ["\(Int(crossover)) Hz", "\(Int((level * 100).rounded()))%"]
        if let e = subEQ, e.enabled, e.db1 != 0 || e.db2 != 0 { parts.append("sub EQ") }
        if let g = speakerEQ, speakerEQEnabled != false, g.contains(where: { $0 != 0 }) { parts.append("speaker EQ") }
        if nightMode == true { parts.append("night") }
        return parts.joined(separator: " · ")
    }

    /// SF Symbol shown next to the preset in menus.
    var symbol: String {
        if isCustom { return "star" }
        switch name {
        case "Default": return "slider.horizontal.3"
        case "Pop": return "music.mic"
        case "Rock": return "guitars"
        case "R&B": return "music.note"
        case "Classical": return "pianokeys"
        default: return "dial.medium"
        }
    }

    static let builtIn: [BassPreset] = [
        BassPreset(name: "Default", crossover: 150, level: 0.6),
        BassPreset(name: "Pop", crossover: 200, level: 0.75),
        BassPreset(name: "Rock", crossover: 175, level: 0.8),
        BassPreset(name: "R&B", crossover: 150, level: 1.0),
        BassPreset(name: "Classical", crossover: 175, level: 0.5),
    ]
}

/// Sound settings remembered separately for each output device (MacBook speakers, displays…).
struct OutputProfile: Codable, Equatable {
    var aligned = false
    var crossover = 150.0
    var level = 0.6
    var highPassMain = false
    var alignmentMs = 0.0
    var invertSub = false
    /// Sub EQ: two peaking bands; gain 0 dB = band off. Room-specific, so new outputs start flat.
    var eqEnabled = true
    var eq1Hz = 60.0, eq1DB = 0.0
    var eq2Hz = 100.0, eq2DB = 0.0
    /// Speaker EQ (time-aligned mode): 10 octave-band gains in dB, 31 Hz – 16 kHz.
    var speakerEQEnabled = true
    var speakerEQ = [Double](repeating: 0, count: 10)
    /// Speaker level trim for time-aligned mode (dB); nil = the default for this kind of speaker.
    var speakerTrimDB: Double?

    init(aligned: Bool = false, crossover: Double = 150, level: Double = 0.6,
         highPassMain: Bool = false, alignmentMs: Double = 0, invertSub: Bool = false,
         speakerTrimDB: Double? = nil,
         eqEnabled: Bool = true, eq1Hz: Double = 60, eq1DB: Double = 0, eq2Hz: Double = 100, eq2DB: Double = 0,
         speakerEQEnabled: Bool = true, speakerEQ: [Double] = [Double](repeating: 0, count: 10)) {
        self.aligned = aligned; self.crossover = crossover; self.level = level
        self.highPassMain = highPassMain; self.alignmentMs = alignmentMs; self.invertSub = invertSub
        self.speakerTrimDB = speakerTrimDB
        self.eqEnabled = eqEnabled; self.eq1Hz = eq1Hz; self.eq1DB = eq1DB; self.eq2Hz = eq2Hz; self.eq2DB = eq2DB
        self.speakerEQEnabled = speakerEQEnabled; self.speakerEQ = speakerEQ
    }

    /// Mode for an output BassJump hasn't seen before: time-aligned for a Mac's own stereo
    /// speakers (keeps the sub in sync), sub-only for everything else — multichannel displays
    /// like the Studio Display play ~10 dB quieter when driven directly.
    static func suggestsAlignedMode(for output: AudioDeviceInfo) -> Bool {
        output.isBuiltIn && output.outputChannels <= 2
    }

    /// Tolerates profiles saved by older versions (missing keys fall back to defaults).
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        aligned = try c.decodeIfPresent(Bool.self, forKey: .aligned) ?? false
        crossover = try c.decodeIfPresent(Double.self, forKey: .crossover) ?? 150
        level = try c.decodeIfPresent(Double.self, forKey: .level) ?? 0.6
        highPassMain = try c.decodeIfPresent(Bool.self, forKey: .highPassMain) ?? false
        alignmentMs = try c.decodeIfPresent(Double.self, forKey: .alignmentMs) ?? 0
        invertSub = try c.decodeIfPresent(Bool.self, forKey: .invertSub) ?? false
        eqEnabled = try c.decodeIfPresent(Bool.self, forKey: .eqEnabled) ?? true
        eq1Hz = try c.decodeIfPresent(Double.self, forKey: .eq1Hz) ?? 60
        eq1DB = try c.decodeIfPresent(Double.self, forKey: .eq1DB) ?? 0
        eq2Hz = try c.decodeIfPresent(Double.self, forKey: .eq2Hz) ?? 100
        eq2DB = try c.decodeIfPresent(Double.self, forKey: .eq2DB) ?? 0
        speakerEQEnabled = try c.decodeIfPresent(Bool.self, forKey: .speakerEQEnabled) ?? true
        let bands = try c.decodeIfPresent([Double].self, forKey: .speakerEQ) ?? []
        speakerEQ = bands.count == 10 ? bands : [Double](repeating: 0, count: 10)
        speakerTrimDB = try c.decodeIfPresent(Double.self, forKey: .speakerTrimDB)
    }

    /// Default speaker trim for time-aligned mode. Apple Studio Displays play ~10 dB quieter when
    /// fed directly than through macOS's own stereo path: measured 9.6 dB (Oct 2026, mic) and
    /// matched by ear at +10 dB (Nov 2026). Everything else starts at 0 dB.
    static func defaultSpeakerTrim(for output: AudioDeviceInfo) -> Double {
        output.name.localizedCaseInsensitiveContains("Studio Display") && output.outputChannels >= 6 ? 10 : 0
    }
}

/// Speaker EQ presets (10 octave bands, 31 Hz – 16 kHz).
struct SpeakerEQPreset: Identifiable, Hashable {
    let name: String
    let gains: [Double]
    var id: String { name }

    static let all: [SpeakerEQPreset] = [
        SpeakerEQPreset(name: "Flat", gains: [0, 0, 0, 0, 0, 0, 0, 0, 0, 0]),
        SpeakerEQPreset(name: "Warm", gains: [3, 2.5, 1.5, 0.5, 0, 0, -0.5, -1, -1.5, -2]),
        SpeakerEQPreset(name: "Bright", gains: [0, 0, 0, 0, 0, 0.5, 1.5, 2.5, 3.5, 4]),
        SpeakerEQPreset(name: "Vocal", gains: [-2, -1.5, -1, 0, 1.5, 3, 3, 1.5, 0, -1]),
        SpeakerEQPreset(name: "Smile", gains: [4, 3, 1.5, 0, -1, -1, 0, 1.5, 3, 4]),
        SpeakerEQPreset(name: "Late Night", gains: [-3, -2, -1, 0, 1, 2, 2, 1, 0, -1]),
    ]

    static func matching(_ gains: [Double]) -> SpeakerEQPreset? {
        all.first { zip($0.gains, gains).allSatisfy { abs($0 - $1) < 0.05 } }
    }
}

/// "When this app is playing, use this sound." nil fields leave that part alone.
struct AppSoundRule: Codable, Identifiable, Hashable {
    var bundleID: String
    var appName: String
    var presetName: String?
    var nightMode: Bool?
    var id: String { bundleID }

    func matches(_ bundle: String) -> Bool { bundle == bundleID || bundle.hasPrefix(bundleID + ".") }
}

/// Apps whose audio is usually a call — skipped by default so voices don't rumble the sub.
/// Matched as bundle-ID prefixes (helpers like `com.microsoft.teams2.helper` match too).
enum CallApps {
    static let bundlePrefixes = [
        "us.zoom.", "com.microsoft.teams", "com.apple.FaceTime", "com.apple.avconferenced",
        "com.apple.TelephonyUtilities", "com.apple.mobilephone", "com.cisco.webexmeetings",
        "Cisco-Systems.Spark", "com.tinyspeck.slackmacgap", "com.hnc.Discord", "com.skype.",
        "com.webex.", "com.ringcentral.",
    ]
}

/// Small JSON-in-UserDefaults helper.
extension UserDefaults {
    func decoded<T: Decodable>(_ type: T.Type, forKey key: String) -> T? {
        guard let data = data(forKey: key) else { return nil }
        return try? JSONDecoder().decode(type, from: data)
    }

    func encode<T: Encodable>(_ value: T, forKey key: String) {
        if let data = try? JSONEncoder().encode(value) { set(data, forKey: key) }
    }
}
