import AVFoundation
import AudioToolbox
import Combine
import CoreAudio
import Foundation
import OpenScribeObjC

@MainActor
final class AudioRecorder: ObservableObject {
    @Published private(set) var isRecording = false
    @Published private(set) var inputLevel: Float = 0
    @Published private(set) var inputLevels = Array(repeating: Float(0.04), count: 11)
    /// Loudest meter reading of the current recording, used to recognise stray taps with no speech.
    private(set) var peakLevel: Float = 0
    /// The microphone audio is coming from right now.
    @Published private(set) var activeDeviceName: String?
    /// Set while the microphone is lost and the recorder is waiting for one to come back.
    @Published private(set) var deviceNotice: String?

    /// Meetings keep waiting for a microphone indefinitely; dictation gives up after a short grace period.
    var waitsForDevice = false
    /// Called when the recording cannot continue: storage failed, or (when `waitsForDevice` is false)
    /// no microphone came back in time.
    var onInterruption: ((Error) -> Void)?
    /// Called on the main actor when the recording moves to another microphone (its name), or loses
    /// one (nil). Lets the owner tell the user without observing the meter-rate published values.
    var onDeviceChange: ((String?) -> Void)?

    private var engine = AVAudioEngine()
    private let chunkStore = AudioChunkStore()
    private var startedAt: Date?
    private var tapInstalled = false
    private var preservesFiles = false
    /// Set while recording from `appendExternal` rather than the audio engine.
    private var externalFormat: AVAudioFormat?
    private var externalFrames = 0
    private var configurationObserver: NSObjectProtocol?

    // Device following: what the user asked for, and what is actually running.
    private var requestedDeviceUID = ""
    private var timelineOrigin: TimeInterval?
    private var boundDeviceID: AudioDeviceID?
    private var boundFormat: AVAudioFormat?
    /// The format the chunk store is writing, which can differ from `boundFormat` after a failed restart.
    private var storeFormat: AVAudioFormat?
    /// When the microphone was first found missing in the current outage; dictation gives up 3 s later.
    private var lostSince: Date?
    /// Restarts in a row for a device that never delivered audio; each one waits longer.
    private var stallRestarts = 0
    private var recoveryTask: Task<Void, Never>?
    private var watchdogTask: Task<Void, Never>?
    private var hardwareListeners: [(AudioObjectPropertyAddress, AudioObjectPropertyListenerBlock)] = []
    private let bufferClock = BufferClock()
    private static let stallInterval: TimeInterval = 2.5

    var duration: TimeInterval {
        // Network audio arrives in bursts, so phone recordings are measured by the samples received.
        if let externalFormat { return Double(externalFrames) / externalFormat.sampleRate }
        guard let startedAt else { return 0 }
        return Date().timeIntervalSince(startedAt)
    }

    init() {
        chunkStore.onError = { [weak self] error in
            Task { @MainActor in self?.onInterruption?(error) }
        }
        chunkStore.onLevel = { [weak self] level in
            DispatchQueue.main.async { [weak self] in
                self?.receiveMeterLevel(level)
            }
        }
    }

    func start(directoryURL: URL? = nil, timelineOrigin: TimeInterval? = nil, deviceUID: String = "", liveSink: LiveAudioSink? = nil) async throws {
        guard !isRecording else { return }
        let granted = await requestPermission()
        try Task.checkCancellation()
        guard granted else { throw RecorderError.microphonePermissionDenied }

        preservesFiles = directoryURL != nil
        requestedDeviceUID = deviceUID
        self.timelineOrigin = timelineOrigin
        // The chosen microphone when it is connected, otherwise the system default.
        guard let device = MicrophoneDevice.resolve(requestedUID: deviceUID) else { throw RecorderError.noInputDevice }
        let format = try prepareEngine(on: device.deviceID)

        let directory = directoryURL ?? FileManager.default.temporaryDirectory
            .appendingPathComponent("openscribe-recording-\(UUID().uuidString)", isDirectory: true)
        chunkStore.liveSink = liveSink
        try chunkStore.begin(format: format, directoryURL: directory)
        storeFormat = format
        inputLevel = 0
        inputLevels = Array(repeating: 0.04, count: inputLevels.count)
        isRecording = true
        startedAt = Date()
        peakLevel = 0

        do {
            try runEngine(format: format)
        } catch {
            isRecording = false
            chunkStore.cancel()
            stopEngine()
            startedAt = nil
            throw error
        }
        lostSince = nil
        stallRestarts = 0
        bind(device, format: format)
        startFollowingDevices()
    }

    // MARK: - Engine

    /// A fresh engine bound to `deviceID`. After a device change an old AVAudioEngine can be left in a
    /// state it never leaves, so every (re)start builds a new one.
    private func prepareEngine(on deviceID: AudioDeviceID) throws -> AVAudioFormat {
        teardownEngine()
        let engine = AVAudioEngine()
        self.engine = engine
        if let configurationObserver { NotificationCenter.default.removeObserver(configurationObserver) }
        // Fires when any device the engine touches changes: the input, the output, or their formats.
        // Headphones, Bluetooth and screen-sharing apps all switch devices mid-meeting.
        configurationObserver = NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.scheduleRecovery(force: true) }
        }
        // Device changes can make AVAudioEngine raise Objective-C exceptions; surface them as errors.
        let input: AVAudioInputNode = try Self.guarded { engine.inputNode }
        var id = deviceID
        guard let unit = input.audioUnit,
              AudioUnitSetProperty(unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0,
                                   &id, UInt32(MemoryLayout.size(ofValue: id))) == noErr else { throw RecorderError.noInputDevice }
        let format = try Self.guarded { input.outputFormat(forBus: 0) }
        guard format.sampleRate > 0, format.channelCount > 0 else { throw RecorderError.noInputDevice }
        return format
    }

    private func runEngine(format: AVAudioFormat) throws {
        let state = chunkStore
        let origin = timelineOrigin
        let clock = bufferClock
        let engine = engine
        tapInstalled = true
        try Self.guarded {
            engine.inputNode.installTap(onBus: 0, bufferSize: 1024, format: format) { buffer, time in
                clock.tick()
                state.updateMeter(Self.level(from: buffer))
                let timestamp = origin.map { AVAudioTime.seconds(forHostTime: time.hostTime) - $0 }
                state.append(buffer, at: timestamp)
            }
        }
        bufferClock.reset()
        try Self.guarded {
            engine.prepare()
            try engine.start()
        }
    }

    private func bind(_ device: MicrophoneDevice, format: AVAudioFormat) {
        let changed = boundDeviceID != nil && boundDeviceID != device.deviceID
        let wasLost = deviceNotice != nil
        boundDeviceID = device.deviceID
        boundFormat = format
        activeDeviceName = device.name
        deviceNotice = nil
        lostSince = nil
        if changed || wasLost { onDeviceChange?(device.name) }
    }

    private func teardownEngine() {
        try? ObjCTry.perform {
            if self.engine.isRunning { self.engine.stop() }
            if self.tapInstalled { self.engine.inputNode.removeTap(onBus: 0) }
            self.engine.reset()
        }
        tapInstalled = false
    }

    // MARK: - Following device changes

    private func startFollowingDevices() {
        stopFollowingDevices()
        for selector in [kAudioHardwarePropertyDefaultInputDevice, kAudioHardwarePropertyDevices] {
            var address = AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
            let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
                // Registered on the main queue below.
                MainActor.assumeIsolated { self?.scheduleRecovery(force: false) }
            }
            if AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, .main, block) == noErr {
                hardwareListeners.append((address, block))
            }
        }
        // A device can go silent without telling anyone (a Bluetooth link dropping, a USB hub resetting).
        watchdogTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                guard let self, !Task.isCancelled else { return }
                guard self.isRecording, self.externalFormat == nil, self.recoveryTask == nil else { continue }
                if self.bufferClock.hasDelivered { self.stallRestarts = 0 }
                if self.bufferClock.secondsSinceLastBuffer > self.stallThreshold {
                    // Lengthens the wait for the *next* engine; this one is restarted regardless.
                    if !self.bufferClock.hasDelivered { self.stallRestarts += 1 }
                    self.scheduleRecovery(force: true, delay: 0, stalled: true)
                }
            }
        }
    }

    private func stopFollowingDevices() {
        for (address, block) in hardwareListeners {
            var address = address
            AudioObjectRemovePropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, .main, block)
        }
        hardwareListeners = []
        watchdogTask?.cancel()
        watchdogTask = nil
        recoveryTask?.cancel()
        recoveryTask = nil
    }

    /// Device notifications arrive in bursts (a Bluetooth headset connecting changes the device list,
    /// the default input and the default output within a second), so wait for them to settle.
    /// `force` restarts even when the same device is still selected, e.g. after its format changed.
    /// `stalled` restarts unconditionally: the watchdog already found the device silent.
    private func scheduleRecovery(force: Bool, delay: TimeInterval = 0.4, stalled: Bool = false) {
        guard isRecording, externalFormat == nil else { return }
        let forced = force || pendingForce
        let stall = stalled || pendingStall
        pendingForce = forced
        pendingStall = stall
        recoveryTask?.cancel()
        recoveryTask = Task { [weak self] in
            if delay > 0 { try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000)) }
            guard !Task.isCancelled, let self else { return }
            self.pendingForce = false
            self.pendingStall = false
            await self.recover(force: forced, stalled: stall)
            if !Task.isCancelled { self.recoveryTask = nil }
        }
    }
    private var pendingForce = false
    private var pendingStall = false

    /// How long without audio counts as stalled. A freshly opened device gets longer: Bluetooth headsets
    /// can take several seconds to switch into call mode. A device that never delivers anything (a virtual
    /// microphone whose app isn't running) is retried less and less often.
    private var stallThreshold: TimeInterval {
        bufferClock.hasDelivered ? Self.stallInterval : min(30, 6 * pow(2, Double(min(stallRestarts, 3))))
    }

    private func recover(force: Bool, stalled: Bool = false) async {
        var attempt = 0
        while isRecording, externalFormat == nil, !Task.isCancelled {
            let target = MicrophoneDevice.resolve(requestedUID: requestedDeviceUID)
            if let target {
                let healthy = engine.isRunning && bufferClock.secondsSinceLastBuffer <= stallThreshold
                if attempt == 0, !stalled, target.deviceID == boundDeviceID, healthy, !force || formatUnchanged { return }
                do {
                    try restart(on: target)
                    return
                } catch {
                    NSLog("OpenScribe microphone restart on %@ failed: %@", target.name, error.localizedDescription)
                }
            }
            // The outage is timed from its first failure, however many device events restart recovery.
            let lost = lostSince ?? Date()
            lostSince = lost
            // A device that is present but not ready yet usually starts on the next try; don't cry wolf.
            if deviceNotice == nil, target == nil || attempt >= 3 {
                deviceNotice = "Microphone disconnected. Recording resumes when one is available."
                activeDeviceName = nil
                onDeviceChange?(nil)
            }
            if !waitsForDevice, Date().timeIntervalSince(lost) > 3 {
                onInterruption?(RecorderError.noInputDevice)
                return
            }
            attempt += 1
            try? await Task.sleep(nanoseconds: UInt64(min(2.0, 0.25 * Double(attempt)) * 1_000_000_000))
        }
    }

    /// A configuration change that left the running engine's input format alone needs no restart.
    /// Bluetooth headsets post one when their microphone is first opened, which would otherwise loop.
    private var formatUnchanged: Bool {
        guard let boundFormat, let current = try? Self.guarded({ engine.inputNode.outputFormat(forBus: 0) }) else { return false }
        return current.isEqual(boundFormat)
    }

    private func restart(on device: MicrophoneDevice) throws {
        let format: AVAudioFormat
        do { format = try prepareEngine(on: device.deviceID) } catch { teardownEngine(); throw error }
        // One WAV section holds one format; a different microphone may use another sample rate.
        if storeFormat.map({ !$0.isEqual(format) }) ?? true {
            chunkStore.changeFormat(format)
            storeFormat = format
        }
        do { try runEngine(format: format) } catch { teardownEngine(); throw error }
        bind(device, format: format)
    }

    /// What AVAudioEngine posts when a device it uses changes; used by `--capture-smoke`.
    func simulateConfigurationChange() {
        // The engine stops itself before posting it.
        try? ObjCTry.perform { self.engine.stop() }
        NotificationCenter.default.post(name: .AVAudioEngineConfigurationChange, object: engine)
    }

    // MARK: - Phone microphone

    /// Records audio pushed in by `appendExternal` (the paired phone's microphone) instead of a Mac input device.
    /// Chunks, metering, `stop()` and `cancel()` behave exactly as for the Mac microphone.
    func startExternal(directoryURL: URL, sampleRate: Double = PhoneLinkProtocol.audioSampleRate, liveSink: LiveAudioSink? = nil) throws {
        guard !isRecording else { return }
        // 16-bit WAV on disk; AVAudioFile converts the float buffers appended below.
        guard let fileFormat = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: sampleRate, channels: 1, interleaved: true),
              let bufferFormat = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 1) else { throw RecorderError.noInputDevice }
        preservesFiles = true
        chunkStore.liveSink = liveSink
        try chunkStore.begin(format: fileFormat, directoryURL: directoryURL)
        externalFormat = bufferFormat
        externalFrames = 0
        inputLevel = 0
        inputLevels = Array(repeating: 0.04, count: inputLevels.count)
        isRecording = true
        startedAt = Date()
        peakLevel = 0
    }

    /// Appends signed 16-bit little-endian mono PCM from the phone.
    func appendExternal(pcm16 data: Data) {
        guard isRecording, let format = externalFormat else { return }
        let frames = data.count / 2
        guard frames > 0, let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames)),
              let channel = buffer.floatChannelData?[0] else { return }
        data.withUnsafeBytes { raw in
            for index in 0..<frames {
                let sample = Int16(littleEndian: raw.loadUnaligned(fromByteOffset: index * 2, as: Int16.self))
                channel[index] = Float(sample) / 32_768
            }
        }
        buffer.frameLength = AVAudioFrameCount(frames)
        externalFrames += frames
        // Already on the main actor, so update the meter (and the quiet-capture peak) directly.
        receiveMeterLevel(Self.level(from: buffer))
        chunkStore.append(buffer)
    }

    var isRecordingExternal: Bool { isRecording && externalFormat != nil }

    private static func guarded<T>(_ body: () throws -> T) throws -> T {
        var result: Result<T, Error>?
        do { try ObjCTry.perform { result = Result { try body() } } }
        catch { throw RecorderError.audioEngine(error.localizedDescription) }
        guard let result else { throw RecorderError.noInputDevice }
        return try result.get()
    }

    func stop() throws -> RecordedAudio {
        guard isRecording else { throw RecorderError.notRecording }
        let capturedDuration = duration
        isRecording = false
        let files = chunkStore.finish()
        stopEngine()
        inputLevel = 0
        inputLevels = Array(repeating: 0.04, count: inputLevels.count)
        startedAt = nil

        if files.hadWriteError {
            if !preservesFiles { try? FileManager.default.removeItem(at: files.directoryURL) }
            throw RecorderError.audioWriteFailed
        }
        guard !files.chunkURLs.isEmpty else {
            if !preservesFiles { try? FileManager.default.removeItem(at: files.directoryURL) }
            throw RecorderError.emptyRecording
        }
        return RecordedAudio(
            chunkURLs: files.chunkURLs,
            directoryURL: files.directoryURL,
            duration: capturedDuration
        )
    }

    func cancel() {
        isRecording = false
        chunkStore.cancel()
        stopEngine()
        inputLevel = 0
        inputLevels = Array(repeating: 0.04, count: inputLevels.count)
        startedAt = nil
    }

    private func stopEngine() {
        stopFollowingDevices()
        deviceNotice = nil
        activeDeviceName = nil
        boundDeviceID = nil
        boundFormat = nil
        storeFormat = nil
        lostSince = nil
        stallRestarts = 0
        pendingForce = false
        pendingStall = false
        if externalFormat != nil {
            externalFormat = nil
            return
        }
        teardownEngine()
    }

    private func receiveMeterLevel(_ level: Float) {
        guard isRecording else {
            if inputLevel != 0 {
                inputLevel = 0
                inputLevels = Array(repeating: 0.04, count: inputLevels.count)
            }
            return
        }

        peakLevel = max(peakLevel, level)
        let smoothed = (inputLevel * 0.35) + (level * 0.65)
        inputLevel = smoothed
        inputLevels = Array(inputLevels.dropFirst()) + [smoothed]
    }

    private static func level(from buffer: AVAudioPCMBuffer) -> Float {
        guard
            let channelData = buffer.floatChannelData,
            buffer.frameLength > 0
        else {
            return 0
        }

        let samples = channelData[0]
        let frameCount = Int(buffer.frameLength)
        var sum: Float = 0
        for index in 0..<frameCount {
            let sample = samples[index]
            sum += sample * sample
        }

        let rms = sqrt(sum / Float(frameCount))
        return min(1, max(0, (rms - 0.003) * 18))
    }

    deinit {
        if let configurationObserver { NotificationCenter.default.removeObserver(configurationObserver) }
        for (address, block) in hardwareListeners {
            var address = address
            AudioObjectRemovePropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, .main, block)
        }
    }

    private func requestPermission() async -> Bool {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: return true
        case .denied, .restricted: return false
        case .notDetermined:
            return await withCheckedContinuation { continuation in
                AVCaptureDevice.requestAccess(for: .audio) { granted in
                    continuation.resume(returning: granted)
                }
            }
        @unknown default: return false
        }
    }
}


/// When the microphone tap last delivered audio. Written on the audio thread, read on the main thread.
final class BufferClock: @unchecked Sendable {
    private let lock = NSLock()
    private var last = Date()
    private var delivered = false

    func tick() { lock.lock(); last = Date(); delivered = true; lock.unlock() }
    /// A new engine: restart the clock and wait for its first buffer.
    func reset() { lock.lock(); last = Date(); delivered = false; lock.unlock() }
    var hasDelivered: Bool { lock.lock(); defer { lock.unlock() }; return delivered }
    var secondsSinceLastBuffer: TimeInterval { lock.lock(); defer { lock.unlock() }; return Date().timeIntervalSince(last) }
}

enum RecorderError: LocalizedError {
    case microphonePermissionDenied
    case noInputDevice
    case notRecording
    case emptyRecording
    case audioWriteFailed
    case audioEngine(String)

    var errorDescription: String? {
        switch self {
        case .microphonePermissionDenied: return "Microphone access is required for dictation."
        case .noInputDevice: return "No microphone input is available."
        case .notRecording: return "There is no active recording."
        case .emptyRecording: return "Nothing was recorded. Start again and speak for a moment."
        case .audioWriteFailed: return "OpenScribe could not store the recording."
        case .audioEngine(let reason): return "The microphone could not start. Try again, or choose another microphone in Settings.\n\n\(reason)"
        }
    }
}
