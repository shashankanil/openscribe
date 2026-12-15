import AVFoundation
import Foundation
import XCTest
@testable import OpenScribe

final class AudioChunkStoreTests: XCTestCase {
    func testChunkStoreRotatesRecordedAudioIntoBoundedFiles() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("openscribe-chunks-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 8_000, channels: 1))
        let store = AudioChunkStore(chunkDuration: 1)
        try store.begin(format: format, directoryURL: directory)

        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 8_000))
        buffer.frameLength = 8_000
        if let channel = buffer.floatChannelData?[0] {
            for index in 0..<8_000 {
                channel[index] = 0.1
            }
        }

        store.append(buffer)
        store.append(buffer)
        store.append(buffer)
        let result = store.finish()

        store.cancel()
        // Finishing transfers file ownership to the processing task.
        XCTAssertTrue(FileManager.default.fileExists(atPath: directory.path))
        XCTAssertFalse(result.hadWriteError)
        XCTAssertEqual(result.chunkURLs.count, 3)
        for url in result.chunkURLs {
            let file = try AVAudioFile(forReading: url)
            XCTAssertGreaterThan(file.length, 0)
            XCTAssertLessThanOrEqual(file.length, 8_000)
        }
    }

    func testPauseClosesSectionWithoutSplittingSpeechOrDroppingFrames() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 8000, channels: 2))
        let store = AudioChunkStore()
        try store.begin(format: format, directoryURL: directory)
        let meeting = AudioChunkStore()
        try meeting.begin(format: format, directoryURL: directory.appendingPathComponent("meeting"))
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 800))
        buffer.frameLength = 800
        buffer.floatChannelData![0].initialize(repeating: 0, count: 800)
        for i in 0..<90 {
            // Speech only on the second channel, followed by a short gap, a pause and more speech.
            let quiet = (72..<74).contains(i) || (80..<84).contains(i)
            buffer.floatChannelData![1].update(repeating: quiet ? 0 : 0.1, count: 800)
            store.append(buffer)
            meeting.append(buffer, at: Double(i) / 10)
        }
        XCTAssertEqual(meeting.finish().chunkURLs.count, 1, "Preserve the meeting echo window")
        let files = store.finish().chunkURLs
        XCTAssertEqual(try files.map { try AVAudioFile(forReading: $0).length }, [67_200, 4_800])
        let next = try JSONDecoder().decode(AudioChunkDescriptor.self, from: Data(contentsOf: try XCTUnwrap(files.last).appendingPathExtension("json")))
        XCTAssertEqual(next.start, 8.4, accuracy: 0.001)
    }

    func testCancelRemovesTemporaryChunkDirectory() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("openscribe-cancel-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 8_000, channels: 1))
        let store = AudioChunkStore()
        try store.begin(format: format, directoryURL: directory)
        XCTAssertTrue(FileManager.default.fileExists(atPath: directory.path))

        store.cancel()

        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.path))
    }
}
