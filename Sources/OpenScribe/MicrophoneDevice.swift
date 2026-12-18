import AudioToolbox
import CoreAudio
import Foundation

struct MicrophoneDevice: Identifiable {
    /// How a microphone is attached, which decides whether a recording may fall back to it unasked.
    enum Kind: Equatable {
        /// The Mac's own microphone: the most reliable fallback.
        case builtIn
        /// USB, Bluetooth, Thunderbolt and other real hardware.
        case hardware
        /// Virtual, aggregate, AirPlay and Continuity (iPhone) inputs. Used when chosen or made the
        /// default, never picked as a fallback: they may record nothing, or wake someone's phone.
        case remote
    }

    let id: String
    let name: String
    let deviceID: AudioDeviceID
    var kind: Kind = .hardware

    static func defaultDeviceID() -> AudioDeviceID? {
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultInputDevice, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var id: AudioDeviceID = 0
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &id) == noErr, id != 0 else { return nil }
        return id
    }

    /// The microphone to record from: the chosen one while it is connected, otherwise the system default.
    /// Meetings move between the two as headsets and docks come and go.
    static func resolve(requestedUID: String) -> MicrophoneDevice? {
        resolve(requestedUID: requestedUID, available: available(), defaultID: defaultDeviceID())
    }

    static func resolve(requestedUID: String, available: [MicrophoneDevice], defaultID: AudioDeviceID?) -> MicrophoneDevice? {
        if !requestedUID.isEmpty, let chosen = available.first(where: { $0.id == requestedUID }) { return chosen }
        if let defaultID, let fallback = available.first(where: { $0.deviceID == defaultID }) { return fallback }
        // The default device can briefly name something that isn't listed yet; record from it anyway.
        if let defaultID { return MicrophoneDevice(id: "", name: "System default", deviceID: defaultID) }
        return available.first
    }

    static func available() -> [MicrophoneDevice] {
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDevices, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size) == noErr else { return [] }
        var ids = [AudioDeviceID](repeating: 0, count: Int(size) / MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &ids) == noErr else { return [] }
        return ids.compactMap { id in
            var input = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyStreams, mScope: kAudioDevicePropertyScopeInput, mElement: kAudioObjectPropertyElementMain)
            var inputSize: UInt32 = 0
            guard AudioObjectGetPropertyDataSize(id, &input, 0, nil, &inputSize) == noErr, inputSize > 0,
                  let uid = string(id, selector: kAudioDevicePropertyDeviceUID), let name = string(id, selector: kAudioObjectPropertyName) else { return nil }
            return MicrophoneDevice(id: uid, name: name, deviceID: id, kind: kind(of: id))
        }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    static func kind(transportType: UInt32) -> Kind {
        switch transportType {
        case kAudioDeviceTransportTypeBuiltIn: return .builtIn
        case kAudioDeviceTransportTypeUSB, kAudioDeviceTransportTypeBluetooth, kAudioDeviceTransportTypeBluetoothLE,
             kAudioDeviceTransportTypeFireWire, kAudioDeviceTransportTypePCI, kAudioDeviceTransportTypeThunderbolt,
             kAudioDeviceTransportTypeHDMI, kAudioDeviceTransportTypeDisplayPort, kAudioDeviceTransportTypeAVB:
            return .hardware
        default: return .remote
        }
    }

    private static func kind(of id: AudioDeviceID) -> Kind {
        var address = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyTransportType, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var transport: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        guard AudioObjectGetPropertyData(id, &address, 0, nil, &size, &transport) == noErr else { return .remote }
        return kind(transportType: transport)
    }

    private static func string(_ id: AudioDeviceID, selector: AudioObjectPropertySelector) -> String? {
        var address = AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        let value = UnsafeMutablePointer<CFString?>.allocate(capacity: 1)
        value.initialize(to: nil)
        defer { value.deinitialize(count: 1); value.deallocate() }
        var size = UInt32(MemoryLayout<CFString?>.size)
        guard AudioObjectGetPropertyData(id, &address, 0, nil, &size, value) == noErr else { return nil }
        return value.pointee as String?
    }
}

/// Where a recorder learns which microphones exist. `system` reads Core Audio; tests pass a fake.
struct MicrophoneCatalog {
    var available: () -> [MicrophoneDevice]
    var defaultID: () -> AudioDeviceID?
    /// Calls `onChange` on the main actor whenever the device list or the default input changes.
    /// Returns a function that stops observing.
    var observe: (_ onChange: @escaping @MainActor () -> Void) -> (() -> Void)

    static let system = MicrophoneCatalog(
        available: { MicrophoneDevice.available() },
        defaultID: { MicrophoneDevice.defaultDeviceID() },
        observe: { onChange in
            var listeners: [(AudioObjectPropertyAddress, AudioObjectPropertyListenerBlock)] = []
            for selector in [kAudioHardwarePropertyDefaultInputDevice, kAudioHardwarePropertyDevices] {
                var address = AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
                // Registered on the main queue below.
                let block: AudioObjectPropertyListenerBlock = { _, _ in MainActor.assumeIsolated { onChange() } }
                if AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, .main, block) == noErr {
                    listeners.append((address, block))
                }
            }
            return {
                for (address, block) in listeners {
                    var address = address
                    AudioObjectRemovePropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, .main, block)
                }
            }
        })
}

/// Decides which microphone a recording should try, and in what order, when the one it uses fails.
///
/// The chosen microphone comes first, then the system default, then the Mac's built-in microphone, then
/// other real hardware. A device that failed to open, or opened but never delivered audio (a virtual
/// input whose app quit, a Bluetooth headset stuck mid-switch, an input that came with a cast display),
/// rests for a while: it moves to the end of the list, so the recording falls back to a working one
/// instead of retrying the broken one forever. Each further failure doubles the rest, up to a minute.
/// Rested devices stay at the end rather than being dropped, so there is always something to try.
struct MicrophoneFailover {
    private struct Strike { var count: Int; var until: Date }
    private var strikes: [AudioDeviceID: Strike] = [:]
    var baseCooldown: TimeInterval = 5
    var maxCooldown: TimeInterval = 60

    func candidates(requestedUID: String, available: [MicrophoneDevice], defaultID: AudioDeviceID?, now: Date = Date()) -> [MicrophoneDevice] {
        var ordered: [MicrophoneDevice] = []
        func add(_ device: MicrophoneDevice?) {
            guard let device, !ordered.contains(where: { $0.deviceID == device.deviceID }) else { return }
            ordered.append(device)
        }
        if !requestedUID.isEmpty { add(available.first { $0.id == requestedUID }) }
        if let defaultID {
            // The default can briefly name something that isn't listed yet; it is still worth a try.
            add(available.first { $0.deviceID == defaultID } ?? MicrophoneDevice(id: "", name: "System default", deviceID: defaultID))
        }
        available.filter { $0.kind == .builtIn }.forEach(add)
        available.filter { $0.kind == .hardware }.forEach(add)
        if ordered.isEmpty { add(available.first) }
        let fresh = ordered.filter { !isResting($0.deviceID, now: now) }
        let resting = ordered.filter { isResting($0.deviceID, now: now) }
            .sorted { (strikes[$0.deviceID]?.until ?? now) < (strikes[$1.deviceID]?.until ?? now) }
        return fresh + resting
    }

    func isResting(_ id: AudioDeviceID, now: Date = Date()) -> Bool {
        guard let strike = strikes[id] else { return false }
        return strike.until > now
    }

    /// Records a failure and returns how long the device now rests.
    @discardableResult
    mutating func penalize(_ id: AudioDeviceID, now: Date = Date()) -> TimeInterval {
        let count = (strikes[id]?.count ?? 0) + 1
        let cooldown = min(maxCooldown, baseCooldown * pow(2, Double(count - 1)))
        strikes[id] = Strike(count: count, until: now.addingTimeInterval(cooldown))
        return cooldown
    }

    /// The device has been delivering audio for a while: forget its failures.
    mutating func clear(_ id: AudioDeviceID) { strikes[id] = nil }
    mutating func reset() { strikes = [:] }
}
