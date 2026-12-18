import AVFoundation
import AudioToolbox
import CoreAudio
import Foundation
import OpenScribeObjC

/// The audio hardware under `AudioRecorder`: opens one input device at a time and delivers its buffers.
/// `AVMicrophoneEngine` is the real one; tests substitute a fake to drive device failures.
@MainActor
protocol MicrophoneEngine: AnyObject {
    /// Closes whatever was open and opens `deviceID`, returning its input format.
    /// `onConfigurationChange` fires when the device (or the output it shares a clock with) changes under it.
    func open(deviceID: AudioDeviceID, onConfigurationChange: @escaping @MainActor () -> Void) throws -> AVAudioFormat
    /// Starts delivering buffers, each with its host time in seconds. Called on an audio thread.
    func start(format: AVAudioFormat, onBuffer: @escaping @Sendable (AVAudioPCMBuffer, TimeInterval) -> Void) throws
    func close()
    var isRunning: Bool { get }
    /// The open device's current input format, to tell a real format change from a spurious notification.
    var inputFormat: AVAudioFormat? { get }
    /// What AVAudioEngine does when a device it uses changes; used by `--capture-smoke`.
    func simulateConfigurationChange()
}

@MainActor
final class AVMicrophoneEngine: MicrophoneEngine {
    private var engine = AVAudioEngine()
    private var tapInstalled = false
    private var configurationObserver: NSObjectProtocol?

    /// A fresh engine bound to `deviceID`. After a device change an old AVAudioEngine can be left in a
    /// state it never leaves, so every (re)start builds a new one.
    func open(deviceID: AudioDeviceID, onConfigurationChange: @escaping @MainActor () -> Void) throws -> AVAudioFormat {
        close()
        let engine = AVAudioEngine()
        self.engine = engine
        // Fires when any device the engine touches changes: the input, the output, or their formats.
        // Headphones, Bluetooth and screen-sharing apps all switch devices mid-meeting.
        configurationObserver = NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main) { _ in
            MainActor.assumeIsolated { onConfigurationChange() }
        }
        // Device changes can make AVAudioEngine raise Objective-C exceptions; surface them as errors.
        let input: AVAudioInputNode = try AudioGuard.run { engine.inputNode }
        var id = deviceID
        guard let unit = input.audioUnit,
              AudioUnitSetProperty(unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0,
                                   &id, UInt32(MemoryLayout.size(ofValue: id))) == noErr else { throw RecorderError.noInputDevice }
        let format = try AudioGuard.run { input.outputFormat(forBus: 0) }
        guard format.sampleRate > 0, format.channelCount > 0 else { throw RecorderError.noInputDevice }
        return format
    }

    func start(format: AVAudioFormat, onBuffer: @escaping @Sendable (AVAudioPCMBuffer, TimeInterval) -> Void) throws {
        let engine = engine
        tapInstalled = true
        try AudioGuard.run {
            engine.inputNode.installTap(onBus: 0, bufferSize: 1024, format: format) { buffer, time in
                onBuffer(buffer, AVAudioTime.seconds(forHostTime: time.hostTime))
            }
        }
        try AudioGuard.run {
            engine.prepare()
            try engine.start()
        }
    }

    func close() {
        if let configurationObserver { NotificationCenter.default.removeObserver(configurationObserver) }
        configurationObserver = nil
        let engine = engine
        let tapInstalled = tapInstalled
        try? ObjCTry.perform {
            if engine.isRunning { engine.stop() }
            if tapInstalled { engine.inputNode.removeTap(onBus: 0) }
            engine.reset()
        }
        self.tapInstalled = false
    }

    var isRunning: Bool { engine.isRunning }

    var inputFormat: AVAudioFormat? { try? AudioGuard.run { engine.inputNode.outputFormat(forBus: 0) } }

    func simulateConfigurationChange() {
        // The engine stops itself before posting it.
        let engine = engine
        try? ObjCTry.perform { engine.stop() }
        NotificationCenter.default.post(name: .AVAudioEngineConfigurationChange, object: engine)
    }

    deinit {
        if let configurationObserver { NotificationCenter.default.removeObserver(configurationObserver) }
    }
}

enum AudioGuard {
    /// Runs `body`, turning Objective-C exceptions from AVFoundation into Swift errors.
    static func run<T>(_ body: () throws -> T) throws -> T {
        var result: Result<T, Error>?
        do { try ObjCTry.perform { result = Result { try body() } } }
        catch { throw RecorderError.audioEngine(error.localizedDescription) }
        guard let result else { throw RecorderError.noInputDevice }
        return try result.get()
    }
}
