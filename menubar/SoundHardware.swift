import AudioToolbox
import CoreAudio
import Foundation

struct SoundDevice: Identifiable, Equatable {
    let id: AudioDeviceID
    let name: String
    let input: Bool
    let output: Bool
}
enum NoiseMode: UInt32, CaseIterable, Identifiable {
    case off = 1, cancellation = 2, transparency = 3, adaptive = 4
    var id: UInt32 { rawValue }
    var title: String {
        switch self {
        case .off: return "Off";
        case .cancellation: return "Noise Cancellation";
        case .transparency: return "Transparency";
        case .adaptive: return "Adaptive"
        }
    }
    static func available(mask: UInt32) -> [NoiseMode] {
        guard mask & 7 != 0 else { return [] }
        return [.off]
            + [
                (mask & 1 != 0 ? .cancellation : nil), (mask & 2 != 0 ? .transparency : nil),
                (mask & 4 != 0 ? .adaptive : nil),
            ].compactMap { $0 }
    }
}
// Equatable so the visible-tab poll publishes only real hardware changes.
struct SoundSnapshot: Equatable {
    var devices: [SoundDevice] = []
    var output: AudioDeviceID = 0
    var input: AudioDeviceID = 0
    var volume: Double?
    var outputWritable = false
    var muted: Bool?
    var muteWritable = false
    var gain: Double?
    var gainWritable = false
    var noiseMode: NoiseMode?
    var noiseModes: [NoiseMode] = []
    var noiseWritable = false
    var outputName: String { devices.first { $0.id == output }?.name ?? "No output device" }
    var inputName: String { devices.first { $0.id == input }?.name ?? "No input device" }
}
struct SoundFailure: LocalizedError {
    let errorDescription: String?
    init(_ text: String) { errorDescription = text }
}

// Public Core Audio for routing/volume. lstm/lsms are runtime-detected,
// undocumented Bluetooth HAL properties; never assume support from a product name.
// Numeric mode semantics corroborated by github.com/raulgg/pods-control.
// No AV private classes, injected libraries or Bluetooth pairing are used.
enum SoundHardware {
    static let listening: UInt32 = 0x6c73746d
    static let listeningSupport: UInt32 = 0x6c736d73
    static func address(_ selector: UInt32, _ scope: UInt32 = kAudioObjectPropertyScopeGlobal, _ element: UInt32 = 0)
        -> AudioObjectPropertyAddress
    {
        .init(mSelector: selector, mScope: scope, mElement: element)
    }
    static func uint(_ id: UInt32, _ selector: UInt32, _ scope: UInt32 = kAudioObjectPropertyScopeGlobal) -> UInt32? {
        var a = address(selector, scope); var value: UInt32 = 0; var size: UInt32 = 4
        guard AudioObjectHasProperty(id, &a), AudioObjectGetPropertyData(id, &a, 0, nil, &size, &value) == noErr,
            size == 4
        else { return nil }
        return value
    }
    static func string(_ id: UInt32, _ selector: UInt32) -> String? {
        var a = address(selector); var value: Unmanaged<CFString>?;
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(id, &a, 0, nil, &size, &value) == noErr else { return nil }
        return value?.takeRetainedValue() as String?
    }
    static func settable(_ id: UInt32, _ address: AudioObjectPropertyAddress) -> Bool {
        var a = address; var flag: DarwinBoolean = false
        return AudioObjectHasProperty(id, &a) && AudioObjectIsPropertySettable(id, &a, &flag) == noErr && flag.boolValue
    }
    static func channels(_ id: UInt32, _ scope: UInt32) -> Int {
        var a = address(kAudioDevicePropertyStreamConfiguration, scope); var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(id, &a, 0, nil, &size) == noErr,
            size >= MemoryLayout<AudioBufferList>.size, size < 65536
        else { return 0 }
        let p = UnsafeMutableRawPointer.allocate(
            byteCount: Int(size), alignment: MemoryLayout<AudioBufferList>.alignment);
        defer { p.deallocate() }
        guard AudioObjectGetPropertyData(id, &a, 0, nil, &size, p) == noErr else { return 0 }
        return UnsafeMutableAudioBufferListPointer(p.assumingMemoryBound(to: AudioBufferList.self)).reduce(0) {
            $0 + Int($1.mNumberChannels)
        }
    }
    static func devices() -> [SoundDevice] {
        var a = address(kAudioHardwarePropertyDevices); var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(1, &a, 0, nil, &size) == noErr, size > 0, size < 65536, size % 4 == 0
        else { return [] }
        var ids = [UInt32](repeating: 0, count: Int(size) / 4)
        guard AudioObjectGetPropertyData(1, &a, 0, nil, &size, &ids) == noErr else { return [] }
        return ids.compactMap { id in
            guard uint(id, kAudioDevicePropertyDeviceIsAlive) == 1 else { return nil }
            let input = channels(id, kAudioObjectPropertyScopeInput) > 0,
                output = channels(id, kAudioObjectPropertyScopeOutput) > 0
            guard input || output else { return nil }
            return SoundDevice(
                id: id, name: string(id, kAudioObjectPropertyName) ?? "Audio device", input: input, output: output)
        }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }
    static func scalar(_ id: UInt32, _ a: AudioObjectPropertyAddress) -> Double? {
        var a = a; var value: Float32 = 0; var size: UInt32 = 4
        guard AudioObjectHasProperty(id, &a), AudioObjectGetPropertyData(id, &a, 0, nil, &size, &value) == noErr,
            size == 4, value.isFinite, (0...1).contains(value)
        else { return nil }
        return Double(value)
    }
    static func volumeAddresses(_ id: UInt32, input: Bool) -> [AudioObjectPropertyAddress] {
        let scope = input ? kAudioObjectPropertyScopeInput : kAudioObjectPropertyScopeOutput
        for selector in [kAudioDevicePropertyVolumeScalar, kAudioHardwareServiceDeviceProperty_VirtualMainVolume] {
            let a = address(selector, scope)
            if scalar(id, a) != nil { return [a] }
        }
        return (1...max(1, channels(id, scope))).map { address(kAudioDevicePropertyVolumeScalar, scope, UInt32($0)) }
            .filter { scalar(id, $0) != nil }
    }
    static func volume(_ id: UInt32, input: Bool) -> (Double?, Bool) {
        let addresses = volumeAddresses(id, input: input), values = addresses.compactMap { scalar(id, $0) }
        return (
            values.isEmpty ? nil : values.reduce(0, +) / Double(values.count),
            !addresses.isEmpty && addresses.allSatisfy { settable(id, $0) }
        )
    }
    static func read() -> SoundSnapshot {
        var result = SoundSnapshot(); result.devices = devices()
        result.output = uint(1, kAudioHardwarePropertyDefaultOutputDevice) ?? 0
        result.input = uint(1, kAudioHardwarePropertyDefaultInputDevice) ?? 0
        (result.volume, result.outputWritable) = volume(result.output, input: false)
        (result.gain, result.gainWritable) = volume(result.input, input: true)
        result.muted = uint(result.output, kAudioDevicePropertyMute, kAudioObjectPropertyScopeOutput).map { $0 != 0 }
        result.muteWritable = settable(
            result.output, address(kAudioDevicePropertyMute, kAudioObjectPropertyScopeOutput))
        result.noiseMode = uint(result.output, listening).flatMap(NoiseMode.init(rawValue:))
        result.noiseModes = NoiseMode.available(mask: uint(result.output, listeningSupport) ?? 0)
        result.noiseWritable = !result.noiseModes.isEmpty && settable(result.output, address(listening))
        return result
    }
    static func writeUInt(_ id: UInt32, _ a: AudioObjectPropertyAddress, _ value: UInt32) throws {
        var a = a; var value = value
        guard settable(id, a) else { throw SoundFailure("This control is not available for the selected device.") }
        let status = AudioObjectSetPropertyData(id, &a, 0, nil, 4, &value)
        guard status == noErr else { throw SoundFailure("macOS could not apply this change (\(status)).") }
    }
    static func select(_ id: UInt32, input: Bool) throws {
        guard devices().contains(where: { $0.id == id && (input ? $0.input : $0.output) }) else {
            throw SoundFailure("That device disconnected. Choose another device.")
        }
        let selector = input ? kAudioHardwarePropertyDefaultInputDevice : kAudioHardwarePropertyDefaultOutputDevice
        try writeUInt(1, address(selector), id)
        guard uint(1, selector) == id else { throw SoundFailure("macOS did not select that device.") }
    }
    static func setVolume(_ id: UInt32, input: Bool, value: Double) throws {
        guard value.isFinite, (0...1).contains(value) else { throw SoundFailure("Volume must be between 0 and 100%.") }
        guard
            uint(1, input ? kAudioHardwarePropertyDefaultInputDevice : kAudioHardwarePropertyDefaultOutputDevice) == id
        else { throw SoundFailure("The active device changed. Try again.") }
        let addresses = volumeAddresses(id, input: input)
        guard !addresses.isEmpty, addresses.allSatisfy({ settable(id, $0) }) else {
            throw SoundFailure("This device controls its own volume.")
        }
        for var a in addresses {
            var v = Float32(value)
            guard AudioObjectSetPropertyData(id, &a, 0, nil, 4, &v) == noErr else {
                throw SoundFailure("macOS could not change the volume.")
            }
        }
        guard let observed = volume(id, input: input).0, abs(observed - value) < 0.03 else {
            throw SoundFailure("Volume change has not been confirmed by macOS.")
        }
    }
}
