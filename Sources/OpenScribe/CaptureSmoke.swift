import AVFoundation
import CoreAudio
import CoreMedia
import Foundation

/// `--capture-smoke`: records the microphone as a meeting does while the audio hardware changes under it,
/// and checks that recording carries on. It adds a temporary input device (an aggregate of the current
/// microphone), makes it the default, removes it as if unplugged, and simulates the engine reset an output
/// switch causes. The previous default input is restored. Prints `capture-success …` or `capture-failure …`.
@MainActor
enum CaptureSmoke {
    static func run() async -> Int32 {
        setvbuf(stdout, nil, _IONBF, 0)
        // Never raise a permission prompt from a smoke test; it would wait for someone to answer.
        guard AVCaptureDevice.authorizationStatus(for: .audio) == .authorized else {
            print("capture-failure microphone access not granted to this build (status \(AVCaptureDevice.authorizationStatus(for: .audio).rawValue))")
            return 2
        }
        let originalDefault = MicrophoneDevice.defaultDeviceID()
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("openscribe-capture-smoke-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let recorder = AudioRecorder()
        recorder.waitsForDevice = true
        var switches: [String] = []
        recorder.onDeviceChange = { name in switches.append(name ?? "(lost)") }
        var interrupted: Error?
        recorder.onInterruption = { interrupted = $0 }
        var aggregate: AudioDeviceID?
        var removed = false
        func finish(_ line: String, _ code: Int32) -> Int32 {
            if let aggregate, !removed { AudioHardwareDestroyAggregateDevice(aggregate) }
            if let originalDefault { setDefaultInput(originalDefault) }
            print(line)
            fflush(stdout)
            return code
        }

        let began = Date()
        do {
            try await recorder.start(directoryURL: directory, timelineOrigin: CMClockGetTime(CMClockGetHostTimeClock()).seconds)
        } catch { return finish("capture-failure start: \(error.localizedDescription)", 1) }
        let first = recorder.activeDeviceName ?? "?"
        print("recording from \(first)")
        // Run two independent microphone clients as the meeting and push-to-talk paths do.
        let dictation = AudioRecorder()
        do {
            try await dictation.start(directoryURL: directory.appendingPathComponent("dictation"))
            await pause(2)
            let sample = try dictation.stop()
            guard sample.duration > 1, !sample.chunkURLs.isEmpty, recorder.isRecording else {
                return finish("capture-failure concurrent dictation lost audio", 1)
            }
            print("concurrent dictation saved audio, meeting still running")
        } catch { return finish("capture-failure concurrent dictation: \(error.localizedDescription)", 1) }

        guard let source = MicrophoneDevice.resolve(requestedUID: ""), !source.id.isEmpty else {
            return finish("capture-failure the default microphone isn't in the device list", 1)
        }
        aggregate = makeAggregate(of: source.id)
        guard let aggregate else { return finish("capture-failure could not add a test input device", 1) }
        setDefaultInput(aggregate)
        await pause(2.5)
        print("after new default input: \(recorder.activeDeviceName ?? "nil") switches=\(switches)")
        guard MicrophoneDevice.defaultDeviceID() == aggregate, recorder.activeDeviceName == "OpenScribe Capture Test" else {
            return finish("capture-failure did not follow the new default input (now \(recorder.activeDeviceName ?? "nil"))", 1)
        }

        // Unplug it: the default falls back to the previous microphone.
        AudioHardwareDestroyAggregateDevice(aggregate)
        removed = true
        await pause(3)
        print("after removing it: \(recorder.activeDeviceName ?? "nil") switches=\(switches)")
        guard recorder.isRecording, recorder.activeDeviceName != nil, recorder.activeDeviceName != "OpenScribe Capture Test" else {
            return finish("capture-failure did not recover after the input device was removed", 1)
        }

        // An output switch (headphones, a screen-sharing app's audio device) resets the engine.
        recorder.simulateConfigurationChange()
        await pause(2.5)
        print("after engine reset: \(recorder.activeDeviceName ?? "nil")")

        let elapsed = Date().timeIntervalSince(began)
        let audio: RecordedAudio
        do { audio = try recorder.stop() } catch { return finish("capture-failure stop: \(error.localizedDescription)", 1) }
        if let interrupted { return finish("capture-failure interrupted: \(interrupted.localizedDescription)", 1) }
        var recorded: TimeInterval = 0
        var sections: [String] = []
        for url in audio.chunkURLs {
            guard let file = try? AVAudioFile(forReading: url) else { continue }
            let seconds = Double(file.length) / file.fileFormat.sampleRate
            recorded += seconds
            let start = (try? JSONDecoder().decode(AudioChunkDescriptor.self, from: Data(contentsOf: url.appendingPathExtension("json"))))?.start ?? -1
            sections.append(String(format: "%@@%.2fs %.2fs %.0fHz", url.lastPathComponent, start, seconds, file.fileFormat.sampleRate))
        }
        print(sections.joined(separator: "\n"))
        let coverage = recorded / elapsed
        let line = String(format: "recorded %.1fs of %.1fs (%.0f%%) in %d sections; switches=%@", recorded, elapsed, coverage * 100, audio.chunkURLs.count, switches.description)
        // Each switch costs a fraction of a second; anything far below full coverage means capture stopped.
        return coverage > 0.85 ? finish("capture-success " + line, 0) : finish("capture-failure " + line, 1)
    }

    private static func pause(_ seconds: Double) async { try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000)) }

    private static func setDefaultInput(_ id: AudioDeviceID) {
        var id = id
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultInputDevice, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        AudioObjectSetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, UInt32(MemoryLayout<AudioDeviceID>.size), &id)
    }

    private static func makeAggregate(of uid: String) -> AudioDeviceID? {
        let description: [String: Any] = [
            kAudioAggregateDeviceNameKey: "OpenScribe Capture Test",
            kAudioAggregateDeviceUIDKey: "org.open-source.openscribe.capture-test.\(UUID().uuidString)",
            kAudioAggregateDeviceSubDeviceListKey: [[kAudioSubDeviceUIDKey: uid]],
            kAudioAggregateDeviceMainSubDeviceKey: uid,
        ]
        var id: AudioDeviceID = 0
        guard AudioHardwareCreateAggregateDevice(description as CFDictionary, &id) == noErr, id != 0 else { return nil }
        return id
    }
}
