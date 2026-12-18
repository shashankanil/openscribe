import AVFoundation
import AudioToolbox
import Combine
import CoreAudio
import Foundation
import OpenScribeObjC

/// How quickly `AudioRecorder` notices and works around a failing microphone. Tests shorten these.
struct MicrophoneRecoveryTiming {
    /// Silence from a device that was delivering audio, before it counts as stalled.
    var stallInterval: TimeInterval = 2.5
    /// A freshly opened device gets longer (Bluetooth headsets take seconds to switch into call mode),
    /// doubling for each restart that never delivered anything, up to `freshDeviceMax`.
    var freshDeviceGrace: TimeInterval = 6
    var freshDeviceMax: TimeInterval = 30
    var watchdogTick: TimeInterval = 1
    /// Device notifications arrive in bursts; wait this long for them to settle.
    var settle: TimeInterval = 0.4
    /// Delivering audio this long makes a device trusted again (its past failures are forgotten).
    var trustedAfter: TimeInterval = 10
    /// Waits between rounds of attempts while no microphone works: `retryStep` × attempt, capped.
    var retryStep: TimeInterval = 0.25
    var retryMax: TimeInterval = 2
    /// Dictation gives up this long after losing its microphone; meetings wait indefinitely.
    var dictationGrace: TimeInterval = 3
    /// More than `burstLimit` restarts within `burstWindow` slow further restarts down, so devices
    /// that keep posting configuration changes can't spin the recorder.
    var burstLimit = 4
    var burstWindow: TimeInterval = 10
    var burstDelay: TimeInterval = 1.5
}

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

    /// Meetings keep waiting for a microphone indefinitely (and start waiting when none works yet);
    /// dictation gives up after a short grace period.
    var waitsForDevice = false
    /// Called when the recording cannot continue: storage failed, or (when `waitsForDevice` is false)
    /// no microphone came back in time.
    var onInterruption: ((Error) -> Void)?
    /// Called on the main actor when the recording moves to another microphone (its name), or loses
    /// one (nil). Lets the owner tell the user without observing the meter-rate published values.
    var onDeviceChange: ((String?) -> Void)?

    private let engine: MicrophoneEngine
    private let catalog: MicrophoneCatalog
    private let permission: () async -> Bool
    let timing: MicrophoneRecoveryTiming
    private let chunkStore = AudioChunkStore()
    private var startedAt: Date?
    private var preservesFiles = false
    /// Set while recording from `appendExternal` rather than the audio engine.
    private var externalFormat: AVAudioFormat?
    private var externalFrames = 0

    // Device following: what the user asked for, and what is actually running.
    private var requestedDeviceUID = ""
    private var timelineOrigin: TimeInterval?
    private var boundDeviceID: AudioDeviceID?
    private var boundFormat: AVAudioFormat?
    private var boundAt: Date?
    /// The format the chunk store is writing, which can differ from `boundFormat` after a failed restart.
    private var storeFormat: AVAudioFormat?
    /// When the microphone was first found missing in the current outage; dictation gives up shortly after.
    private var lostSince: Date?
    /// Restarts in a row for a device that never delivered audio; each one waits longer.
    private var stallRestarts = 0
    private var failover = MicrophoneFailover()
    private var recentRestarts: [Date] = []
    private var recoveryTask: Task<Void, Never>?
    private var watchdogTask: Task<Void, Never>?
    private var stopObservingDevices: (() -> Void)?
    private let bufferClock = BufferClock()

    var duration: TimeInterval {
        // Network audio arrives in bursts, so phone recordings are measured by the samples received.
        if let externalFormat { return Double(externalFrames) / externalFormat.sampleRate }
        guard let startedAt else { return 0 }
        return Date().timeIntervalSince(startedAt)
    }

    convenience init() {
        self.init(engine: AVMicrophoneEngine(), catalog: .system, permission: { await AudioRecorder.requestSystemPermission() })
    }

    init(engine: MicrophoneEngine, catalog: MicrophoneCatalog, permission: @escaping () async -> Bool,
         timing: MicrophoneRecoveryTiming = MicrophoneRecoveryTiming()) {
        self.engine = engine
        self.catalog = catalog
        self.permission = permission
        self.timing = timing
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
        let granted = await permission()
        try Task.checkCancellation()
        guard granted else { throw RecorderError.microphonePermissionDenied }
        guard !isRecording else { return }

        preservesFiles = directoryURL != nil
        requestedDeviceUID = deviceUID
        self.timelineOrigin = timelineOrigin
        failover.reset()
        recentRestarts = []
        let directory = directoryURL ?? FileManager.default.temporaryDirectory
            .appendingPathComponent("openscribe-recording-\(UUID().uuidString)", isDirectory: true)
        chunkStore.liveSink = liveSink
        // Nothing is written until audio arrives, so a provisional format is fine; the first device to
        // open replaces it. A storage problem here is not a device problem: report it as it is.
        guard let provisional = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1) else { throw RecorderError.noInputDevice }
        try chunkStore.begin(format: provisional, directoryURL: directory)
        storeFormat = provisional
        inputLevel = 0
        inputLevels = Array(repeating: 0.04, count: inputLevels.count)
        isRecording = true
        startedAt = Date()
        peakLevel = 0
        lostSince = nil
        stallRestarts = 0

        // The chosen microphone when it works, otherwise the default, the built-in one, then other hardware.
        var lastError: Error = RecorderError.noInputDevice
        for device in candidates() {
            do { try activate(device); break }
            catch {
                lastError = error
                failover.penalize(device.deviceID)
                NSLog("OpenScribe microphone %@ could not start: %@", device.name, error.localizedDescription)
            }
        }
        guard boundDeviceID != nil else {
            guard waitsForDevice else {
                isRecording = false
                chunkStore.cancel()
                stopEngine()
                startedAt = nil
                throw lastError
            }
            // A meeting starts anyway and picks up a microphone as soon as one works.
            markLost(announce: true)
            startFollowingDevices()
            scheduleRecovery(force: true, delay: timing.settle)
            return
        }
        startFollowingDevices()
    }

    private func candidates() -> [MicrophoneDevice] {
        failover.candidates(requestedUID: requestedDeviceUID, available: catalog.available(), defaultID: catalog.defaultID())
    }

    // MARK: - Engine

    /// Opens `device`, points the chunk store at its format and starts delivering into it.
    private func activate(_ device: MicrophoneDevice) throws {
        recentRestarts.append(Date())
        let format: AVAudioFormat
        do {
            format = try engine.open(deviceID: device.deviceID, onConfigurationChange: { [weak self] in
                self?.scheduleRecovery(force: true)
            })
        } catch { engine.close(); throw error }
        // One WAV section holds one format; a different microphone may use another sample rate.
        if storeFormat.map({ !$0.isEqual(format) }) ?? true {
            chunkStore.changeFormat(format)
            storeFormat = format
        }
        let state = chunkStore
        let origin = timelineOrigin
        let clock = bufferClock
        bufferClock.reset()
        do {
            try engine.start(format: format) { buffer, hostSeconds in
                clock.tick()
                state.updateMeter(AudioRecorder.level(from: buffer))
                state.append(buffer, at: origin.map { hostSeconds - $0 })
            }
        } catch { engine.close(); throw error }
        bind(device, format: format)
    }

    private func bind(_ device: MicrophoneDevice, format: AVAudioFormat) {
        let changed = boundDeviceID != nil && boundDeviceID != device.deviceID
        let wasLost = deviceNotice != nil
        if boundDeviceID != device.deviceID { stallRestarts = 0 }
        boundDeviceID = device.deviceID
        boundFormat = format
        boundAt = Date()
        activeDeviceName = device.name
        deviceNotice = nil
        lostSince = nil
        if changed || wasLost { onDeviceChange?(device.name) }
    }

    /// Starts (or continues) timing an outage, and tells the user once it is clearly one.
    private func markLost(announce: Bool) {
        lostSince = lostSince ?? Date()
        guard announce, deviceNotice == nil else { return }
        boundDeviceID = nil
        boundFormat = nil
        deviceNotice = "Microphone disconnected. Recording resumes when one is available."
        activeDeviceName = nil
        onDeviceChange?(nil)
    }

    // MARK: - Following device changes

    private func startFollowingDevices() {
        stopFollowingDevices()
        stopObservingDevices = catalog.observe { [weak self] in self?.scheduleRecovery(force: false) }
        // A device can go silent without telling anyone (a Bluetooth link dropping, a USB hub resetting).
        let tick = timing.watchdogTick
        watchdogTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: UInt64(tick * 1_000_000_000))
                guard let self, !Task.isCancelled else { return }
                self.checkForStall()
            }
        }
    }

    private func checkForStall() {
        guard isRecording, externalFormat == nil, recoveryTask == nil, let bound = boundDeviceID else { return }
        let sinceBound = boundAt.map { Date().timeIntervalSince($0) } ?? 0
        if bufferClock.hasDelivered {
            stallRestarts = 0
            if sinceBound > timing.trustedAfter, bufferClock.secondsSinceLastBuffer <= timing.stallInterval { failover.clear(bound) }
        }
        guard bufferClock.secondsSinceLastBuffer > stallThreshold else { return }
        // A device that never delivered, or stopped again soon after opening, rests so another one is
        // tried; one that worked for a while and went quiet is simply restarted first.
        if !bufferClock.hasDelivered || sinceBound <= timing.trustedAfter { failover.penalize(bound) }
        // Lengthens the wait for the *next* engine; this one is restarted regardless.
        if !bufferClock.hasDelivered { stallRestarts += 1 }
        scheduleRecovery(force: true, delay: 0, stalled: true)
    }

    private func stopFollowingDevices() {
        stopObservingDevices?()
        stopObservingDevices = nil
        watchdogTask?.cancel()
        watchdogTask = nil
        recoveryTask?.cancel()
        recoveryTask = nil
    }

    /// Device notifications arrive in bursts (a Bluetooth headset connecting changes the device list,
    /// the default input and the default output within a second), so wait for them to settle.
    /// `force` restarts even when the same device is still selected, e.g. after its format changed.
    /// `stalled` restarts unconditionally: the watchdog already found the device silent.
    private func scheduleRecovery(force: Bool, delay: TimeInterval? = nil, stalled: Bool = false) {
        guard isRecording, externalFormat == nil else { return }
        let forced = force || pendingForce
        let stall = stalled || pendingStall
        pendingForce = forced
        pendingStall = stall
        var delay = delay ?? timing.settle
        // A device that keeps reconfiguring itself must not spin the recorder.
        recentRestarts.removeAll { Date().timeIntervalSince($0) > timing.burstWindow }
        if recentRestarts.count > timing.burstLimit { delay = max(delay, timing.burstDelay) }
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

    /// How long without audio counts as stalled. A device that never delivers anything (a virtual
    /// microphone whose app isn't running) is retried less and less often.
    private var stallThreshold: TimeInterval {
        bufferClock.hasDelivered ? timing.stallInterval
            : min(timing.freshDeviceMax, timing.freshDeviceGrace * pow(2, Double(min(stallRestarts, 3))))
    }

    private var isHealthy: Bool { engine.isRunning && bufferClock.secondsSinceLastBuffer <= stallThreshold }

    private func recover(force: Bool, stalled: Bool = false) async {
        var attempt = 0
        while isRecording, externalFormat == nil, !Task.isCancelled {
            let candidates = self.candidates()
            // Nothing better to move to and the current device is fine: a notification about some other device.
            if attempt == 0, !stalled, let best = candidates.first, best.deviceID == boundDeviceID, isHealthy,
               !force || formatUnchanged { return }
            for device in candidates {
                guard isRecording, !Task.isCancelled else { return }
                do {
                    try activate(device)
                    return
                } catch {
                    failover.penalize(device.deviceID)
                    NSLog("OpenScribe microphone restart on %@ failed: %@", device.name, error.localizedDescription)
                }
            }
            // A device that is present but not ready yet usually starts on the next try; don't cry wolf.
            markLost(announce: candidates.isEmpty || attempt >= 3)
            if !waitsForDevice, let lostSince, Date().timeIntervalSince(lostSince) > timing.dictationGrace {
                onInterruption?(RecorderError.noInputDevice)
                return
            }
            attempt += 1
            let wait = min(timing.retryMax, timing.retryStep * Double(attempt))
            try? await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000))
        }
    }

    /// A configuration change that left the running engine's input format alone needs no restart.
    /// Bluetooth headsets post one when their microphone is first opened, which would otherwise loop.
    private var formatUnchanged: Bool {
        guard let boundFormat, let current = engine.inputFormat else { return false }
        return current.isEqual(boundFormat)
    }

    /// What AVAudioEngine posts when a device it uses changes; used by `--capture-smoke`.
    func simulateConfigurationChange() {
        engine.simulateConfigurationChange()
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
        receiveMeterLevel(AudioRecorder.level(from: buffer))
        chunkStore.append(buffer)
    }

    var isRecordingExternal: Bool { isRecording && externalFormat != nil }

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
        boundAt = nil
        storeFormat = nil
        lostSince = nil
        stallRestarts = 0
        pendingForce = false
        pendingStall = false
        if externalFormat != nil {
            externalFormat = nil
            return
        }
        engine.close()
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

    nonisolated static func level(from buffer: AVAudioPCMBuffer) -> Float {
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
        stopObservingDevices?()
    }

    static func requestSystemPermission() async -> Bool {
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
