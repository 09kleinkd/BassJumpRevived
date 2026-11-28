// chplay — play a stereo WAV straight to chosen channels of a multichannel device (bypassing
// macOS's own stereo handling), to find out how macOS spreads stereo across e.g. a Studio Display.
//   chplay --info "<device name>"                       channel count, labels, preferred stereo pair
//   chplay "<device name>" file.wav "L=0,4 R=1,5" [gain]  0-based channels; same signal to each listed
import AudioToolbox
import CoreAudio
import Foundation

func prop<T>(_ id: AudioObjectID, _ sel: AudioObjectPropertySelector, _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal, _ v: T) -> T {
    var a = AudioObjectPropertyAddress(mSelector: sel, mScope: scope, mElement: kAudioObjectPropertyElementMain)
    var x = v; var s = UInt32(MemoryLayout<T>.size)
    AudioObjectGetPropertyData(id, &a, 0, nil, &s, &x); return x
}
func name(_ id: AudioObjectID) -> String {
    var a = AudioObjectPropertyAddress(mSelector: kAudioObjectPropertyName, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
    var s = UInt32(MemoryLayout<CFString?>.size); var n: Unmanaged<CFString>?
    AudioObjectGetPropertyData(id, &a, 0, nil, &s, &n); return (n?.takeRetainedValue() as String?) ?? "?"
}
func devices() -> [AudioObjectID] {
    var a = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDevices, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
    var s: UInt32 = 0; AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &a, 0, nil, &s)
    var ids = [AudioObjectID](repeating: 0, count: Int(s) / 4)
    AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &a, 0, nil, &s, &ids); return ids
}
func outChannels(_ id: AudioObjectID) -> Int {
    var a = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyStreamConfiguration, mScope: kAudioObjectPropertyScopeOutput, mElement: kAudioObjectPropertyElementMain)
    var s: UInt32 = 0; guard AudioObjectGetPropertyDataSize(id, &a, 0, nil, &s) == noErr, s > 0 else { return 0 }
    let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(s), alignment: 16); defer { raw.deallocate() }
    AudioObjectGetPropertyData(id, &a, 0, nil, &s, raw)
    return UnsafeMutableAudioBufferListPointer(raw.assumingMemoryBound(to: AudioBufferList.self)).reduce(0) { $0 + Int($1.mNumberChannels) }
}
func labels(_ id: AudioObjectID) -> [UInt32] {
    var a = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyPreferredChannelLayout, mScope: kAudioObjectPropertyScopeOutput, mElement: kAudioObjectPropertyElementMain)
    var s: UInt32 = 0; guard AudioObjectGetPropertyDataSize(id, &a, 0, nil, &s) == noErr else { return [] }
    let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(s), alignment: 16); defer { raw.deallocate() }
    AudioObjectGetPropertyData(id, &a, 0, nil, &s, raw)
    let l = raw.assumingMemoryBound(to: AudioChannelLayout.self)
    let off = MemoryLayout<AudioChannelLayout>.offset(of: \AudioChannelLayout.mChannelDescriptions)!
    let d = (raw + off).assumingMemoryBound(to: AudioChannelDescription.self)
    return (0..<Int(l.pointee.mNumberChannelDescriptions)).map { d[$0].mChannelLabel }
}

let args = CommandLine.arguments
let info = args.count > 1 && args[1] == "--info"
let devName = info ? args[2] : args[1]
guard let dev = devices().first(where: { name($0) == devName && outChannels($0) > 0 }) else { print("no output device named \(devName)"); exit(1) }
if info {
    let pair: (UInt32, UInt32) = prop(dev, kAudioDevicePropertyPreferredChannelsForStereo, kAudioObjectPropertyScopeOutput, (UInt32(0), UInt32(0)))
    print("channels: \(outChannels(dev))  preferred stereo (1-based): \(pair.0),\(pair.1)  labels: \(labels(dev))")
    exit(0)
}

// Load 16-bit stereo WAV (data chunk search).
let data = try! Data(contentsOf: URL(fileURLWithPath: args[2]))
var p = 12; var pcm = Data()
while p + 8 <= data.count {
    let id = String(data: data[p..<p+4], encoding: .ascii)!
    let len = Int(data[p+4..<p+8].withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) })
    if id == "data" { pcm = data[p+8..<min(p+8+len, data.count)]; break }
    p += 8 + len
}
let frames = pcm.count / 4
var left = [Float](repeating: 0, count: frames), right = left
pcm.withUnsafeBytes { b in
    let s = b.bindMemory(to: Int16.self)
    for i in 0..<frames { left[i] = Float(s[2*i]) / 32768; right[i] = Float(s[2*i+1]) / 32768 }
}
let gain = args.count > 4 ? Float(args[4])! : 1
var lch: [Int] = [], rch: [Int] = []
for part in args[3].split(separator: " ") {
    let kv = part.split(separator: "="); let chans = kv[1].split(separator: ",").map { Int($0)! }
    if kv[0] == "L" { lch = chans } else { rch = chans }
}
let n = outChannels(dev)

final class State { var pos = 0; var l: [Float] = []; var r: [Float] = []; var lch: [Int] = []; var rch: [Int] = []; var g: Float = 1; var n = 0 }
let st = State(); st.l = left; st.r = right; st.lch = lch; st.rch = rch; st.g = gain; st.n = n

var desc = AudioComponentDescription(componentType: kAudioUnitType_Output, componentSubType: kAudioUnitSubType_HALOutput,
                                     componentManufacturer: kAudioUnitManufacturer_Apple, componentFlags: 0, componentFlagsMask: 0)
var unit: AudioUnit?
AudioComponentInstanceNew(AudioComponentFindNext(nil, &desc)!, &unit)
var d = dev
AudioUnitSetProperty(unit!, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0, &d, 4)
var fmt = AudioStreamBasicDescription(mSampleRate: 48_000, mFormatID: kAudioFormatLinearPCM,
    mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked | kAudioFormatFlagIsNonInterleaved,
    mBytesPerPacket: 4, mFramesPerPacket: 1, mBytesPerFrame: 4, mChannelsPerFrame: UInt32(n), mBitsPerChannel: 32, mReserved: 0)
AudioUnitSetProperty(unit!, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, 0, &fmt, UInt32(MemoryLayout.size(ofValue: fmt)))
var cb = AURenderCallbackStruct(inputProc: { ref, _, _, _, count, io in
    let st = Unmanaged<State>.fromOpaque(ref).takeUnretainedValue()
    let abl = UnsafeMutableAudioBufferListPointer(io!)
    for b in abl { memset(b.mData, 0, Int(b.mDataByteSize)) }
    for i in 0..<Int(count) {
        let k = st.pos + i
        let l = k < st.l.count ? st.l[k] * st.g : 0, r = k < st.r.count ? st.r[k] * st.g : 0
        for c in st.lch where c < abl.count { abl[c].mData!.assumingMemoryBound(to: Float.self)[i] += l }
        for c in st.rch where c < abl.count { abl[c].mData!.assumingMemoryBound(to: Float.self)[i] += r }
    }
    st.pos += Int(count); return noErr
}, inputProcRefCon: Unmanaged.passUnretained(st).toOpaque())
AudioUnitSetProperty(unit!, kAudioUnitProperty_SetRenderCallback, kAudioUnitScope_Input, 0, &cb, UInt32(MemoryLayout.size(ofValue: cb)))
AudioUnitInitialize(unit!); AudioOutputUnitStart(unit!)
Thread.sleep(forTimeInterval: Double(frames) / 48_000 + 0.3)
AudioOutputUnitStop(unit!)
