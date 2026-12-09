import AVFoundation
import Foundation
import ScreenCaptureKit
import XCTest
@testable import OpenScribe

/// Meetings keep recording through device changes: the microphone follows the chosen or default
/// input, sections switch format with the device, and only some capture errors are final.
final class CaptureResilienceTests: XCTestCase {
    private let builtIn = MicrophoneDevice(id: "BuiltInMicrophoneDevice", name: "MacBook Pro Microphone", deviceID: 10)
    private let airPods = MicrophoneDevice(id: "AA-BB-CC:input", name: "AirPods Pro", deviceID: 42)
    private let usb = MicrophoneDevice(id: "USB-Mic", name: "Yeti", deviceID: 77)

    func testChosenMicrophoneWinsWhileConnected() {
        let device = MicrophoneDevice.resolve(requestedUID: usb.id, available: [builtIn, airPods, usb], defaultID: airPods.deviceID)
        XCTAssertEqual(device?.deviceID, usb.deviceID)
    }

    func testMissingChosenMicrophoneFallsBackToDefault() {
        let device = MicrophoneDevice.resolve(requestedUID: usb.id, available: [builtIn, airPods], defaultID: airPods.deviceID)
        XCTAssertEqual(device?.deviceID, airPods.deviceID)
    }

    func testSystemDefaultFollowsTheCurrentDefaultInput() {
        XCTAssertEqual(MicrophoneDevice.resolve(requestedUID: "", available: [builtIn, airPods], defaultID: builtIn.deviceID)?.deviceID, builtIn.deviceID)
        XCTAssertEqual(MicrophoneDevice.resolve(requestedUID: "", available: [builtIn, airPods], defaultID: airPods.deviceID)?.deviceID, airPods.deviceID)
    }

    func testDefaultNotYetListedIsStillUsed() {
        let device = MicrophoneDevice.resolve(requestedUID: "", available: [builtIn], defaultID: 99)
        XCTAssertEqual(device?.deviceID, 99)
    }

    func testNoDefaultUsesAnyConnectedMicrophone() {
        XCTAssertEqual(MicrophoneDevice.resolve(requestedUID: "", available: [usb], defaultID: nil)?.deviceID, usb.deviceID)
        XCTAssertNil(MicrophoneDevice.resolve(requestedUID: "", available: [], defaultID: nil))
    }

    func testChunkStoreContinuesInANewFormatAfterADeviceSwitch() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("openscribe-switch-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let wide = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2))
        let headset = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1))
        let store = AudioChunkStore(chunkDuration: 15)
        try store.begin(format: wide, directoryURL: directory)
        store.append(try buffer(wide, seconds: 1), at: 0)
        store.changeFormat(headset)
        store.append(try buffer(headset, seconds: 1), at: 1.3)
        let result = store.finish()

        XCTAssertFalse(result.hadWriteError)
        XCTAssertEqual(result.chunkURLs.map(\.lastPathComponent), ["chunk-00000.wav", "chunk-00001.wav"])
        let first = try AVAudioFile(forReading: result.chunkURLs[0])
        let second = try AVAudioFile(forReading: result.chunkURLs[1])
        XCTAssertEqual(first.fileFormat.sampleRate, 48_000)
        XCTAssertEqual(second.fileFormat.sampleRate, 16_000)
        XCTAssertEqual(second.fileFormat.channelCount, 1)
        XCTAssertEqual(second.length, 16_000)
        // The second section keeps its place on the meeting timeline.
        let descriptor = try JSONDecoder().decode(AudioChunkDescriptor.self, from: Data(contentsOf: result.chunkURLs[1].appendingPathExtension("json")))
        XCTAssertEqual(descriptor.start, 1.3, accuracy: 0.001)
    }

    func testOnlyUserChoicesAndStorageFailuresEndSystemAudio() {
        func scError(_ code: SCStreamError.Code) -> Error { NSError(domain: SCStreamErrorDomain, code: code.rawValue) }
        XCTAssertTrue(SystemAudioRecorder.isFinal(scError(.userStopped)))
        XCTAssertTrue(SystemAudioRecorder.isFinal(scError(.userDeclined)))
        XCTAssertTrue(SystemAudioRecorder.isFinal(RecorderError.audioWriteFailed))
        // Display changes, AirPlay, locking the screen and other apps sharing are all recoverable.
        // -3821: SCStreamError.systemStoppedStream (macOS 15 SDK name).
        XCTAssertFalse(SystemAudioRecorder.isFinal(NSError(domain: SCStreamErrorDomain, code: -3821)))
        XCTAssertFalse(SystemAudioRecorder.isFinal(scError(.noDisplayList)))
        XCTAssertFalse(SystemAudioRecorder.isFinal(scError(.failedApplicationConnectionInterrupted)))
        XCTAssertFalse(SystemAudioRecorder.isFinal(NSError(domain: NSOSStatusErrorDomain, code: -1)))
    }

    private func buffer(_ format: AVAudioFormat, seconds: Double) throws -> AVAudioPCMBuffer {
        let frames = AVAudioFrameCount(format.sampleRate * seconds)
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames))
        buffer.frameLength = frames
        for channel in 0..<Int(format.channelCount) {
            if let data = buffer.floatChannelData?[channel] { for index in 0..<Int(frames) { data[index] = 0.05 } }
        }
        return buffer
    }
}
