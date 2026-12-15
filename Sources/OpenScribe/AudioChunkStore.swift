import Accelerate
import AVFoundation
import Foundation

struct RecordedAudio {
    let chunkURLs: [URL]
    let directoryURL: URL
    let duration: TimeInterval

    func cleanup() {
        try? FileManager.default.removeItem(at: directoryURL)
    }
}

struct AudioCaptureFiles {
    let chunkURLs: [URL]
    let directoryURL: URL
    let hadWriteError: Bool
}

final class AudioChunkStore: @unchecked Sendable {
    private let lock = NSLock()
    private let chunkDuration: TimeInterval

    private var directoryURL: URL?
    private var formatSettings: [String: Any] = [:]
    private var chunkFrameLimit: AVAudioFramePosition = 1
    private var currentFile: AVAudioFile?
    private var currentURL: URL?
    private var sampleRate: Double = 1
    private var currentStart: TimeInterval = 0
    private var nextStart: TimeInterval = 0
    private var currentFrameCount: AVAudioFramePosition = 0
    private var quietFrames = 0
    private var heardAudio = false
    private var nextChunkIndex = 0
    private var chunkURLs: [URL] = []
    private var isActive = false
    private var hadWriteError = false
    private var lastMeterDelivery = Date.distantPast

    var liveSink: LiveAudioSink?
    var onLevel: ((Float) -> Void)?
    var onError: ((Error) -> Void)?

    init(chunkDuration: TimeInterval = 15) {
        self.chunkDuration = max(1, chunkDuration)
    }

    func begin(format: AVAudioFormat, directoryURL: URL) throws {
        lock.lock()
        defer { lock.unlock() }

        try FileManager.default.createDirectory(
            at: directoryURL,
            withIntermediateDirectories: true
        )
        self.directoryURL = directoryURL
        formatSettings = format.settings
        formatSettings[AVLinearPCMIsNonInterleaved] = false
        sampleRate = format.sampleRate
        nextStart = 0
        chunkFrameLimit = AVAudioFramePosition(max(1, Int64(format.sampleRate * chunkDuration)))
        currentFile = nil
        currentURL = nil
        currentFrameCount = 0
        nextChunkIndex = 0
        chunkURLs = []
        hadWriteError = false
        isActive = true
        lastMeterDelivery = .distantPast
    }

    /// Continues the same recording in a new audio format, e.g. after switching to a microphone with a
    /// different sample rate. The open section is closed, since one WAV file holds one format; later
    /// sections keep the same folder, numbering and timeline.
    func changeFormat(_ format: AVAudioFormat) {
        lock.lock()
        defer { lock.unlock() }
        guard isActive else { return }
        var settings = format.settings
        settings[AVLinearPCMIsNonInterleaved] = false
        closeCurrentChunkLocked()
        formatSettings = settings
        sampleRate = format.sampleRate
        chunkFrameLimit = AVAudioFramePosition(max(1, Int64(format.sampleRate * chunkDuration)))
    }

    func append(_ buffer: AVAudioPCMBuffer, at timestamp: TimeInterval? = nil) {
        lock.lock()
        defer { lock.unlock() }

        guard isActive else { return }
        if let timestamp {
            if currentFile != nil, abs(timestamp - (currentStart + Double(currentFrameCount) / sampleRate)) > 0.25 {
                closeCurrentChunkLocked()
            }
            if currentFile == nil { nextStart = max(0, timestamp) }
        }
        if currentFile == nil {
            do {
                try openNextChunkLocked()
            } catch {
                hadWriteError = true
                isActive = false
                onError?(error)
                NSLog("OpenScribe audio chunk creation error: %@", error.localizedDescription)
                return
            }
        }

        guard currentFile != nil else { return }
        do {
            try currentFile?.write(from: buffer)
            if let currentURL { liveSink?.append(buffer, url: currentURL) }
            currentFrameCount += AVAudioFramePosition(buffer.frameLength)
            // Dictation can end a section at a pause. Timestamped meeting tracks need the full
            // window for MeetingEcho to distinguish speaker echo from a short repeated reply.
            if currentFrameCount >= chunkFrameLimit || (timestamp == nil && atPause(buffer)) {
                closeCurrentChunkLocked()
            }
        } catch {
            hadWriteError = true
            isActive = false
            onError?(error)
            NSLog("OpenScribe audio write error: %@", error.localizedDescription)
        }
    }

    private func atPause(_ buffer: AVAudioPCMBuffer) -> Bool {
        guard buffer.frameLength > 0, (!heardAudio || Double(currentFrameCount) >= sampleRate * 7),
              let channels = buffer.floatChannelData else { return false }
        let interleaved = buffer.format.isInterleaved
        let count = Int(buffer.format.channelCount)
        for channel in 0..<(interleaved ? 1 : count) {
            var rms: Float = 0
            vDSP_rmsqv(channels[channel], 1, &rms, vDSP_Length(Int(buffer.frameLength) * (interleaved ? count : 1)))
            if rms > 0.004 {
                heardAudio = true
                quietFrames = 0
                return false
            }
        }
        guard heardAudio else { return false }
        quietFrames += Int(buffer.frameLength)
        return Double(quietFrames) >= 0.32 * sampleRate
    }

    func finish() -> AudioCaptureFiles {
        lock.lock()
        defer { lock.unlock() }

        isActive = false
        closeCurrentChunkLocked()
        let result = AudioCaptureFiles(
            chunkURLs: chunkURLs,
            directoryURL: directoryURL ?? FileManager.default.temporaryDirectory,
            hadWriteError: hadWriteError
        )
        resetLocked()
        return result
    }

    func cancel() {
        lock.lock()
        isActive = false
        closeCurrentChunkLocked()
        let directory = directoryURL
        resetLocked()
        lock.unlock()

        if let directory {
            try? FileManager.default.removeItem(at: directory)
        }
    }

    func updateMeter(_ level: Float) {
        lock.lock()
        defer { lock.unlock() }

        let now = Date()
        guard now.timeIntervalSince(lastMeterDelivery) >= 0.03 else { return }
        lastMeterDelivery = now
        onLevel?(level)
    }

    private func openNextChunkLocked() throws {
        guard let directoryURL else { return }
        let filename = String(format: "chunk-%05d.wav", nextChunkIndex)
        let url = directoryURL.appendingPathComponent(filename)
        currentFile = try AVAudioFile(forWriting: url, settings: formatSettings)
        currentURL = url
        quietFrames = 0
        heardAudio = false
        currentStart = nextStart
        let descriptor = AudioChunkDescriptor(filename: filename, start: currentStart, duration: 0)
        try JSONEncoder().encode(descriptor).write(to: url.appendingPathExtension("json"), options: .atomic)
        currentFrameCount = 0
        nextChunkIndex += 1
    }

    private func closeCurrentChunkLocked() {
        // Close the WAV before publishing nonzero duration as its completion marker.
        currentFile = nil
        if let currentURL {
            if currentFrameCount > 0 {
                liveSink?.close(currentURL)
                chunkURLs.append(currentURL)
                let descriptor = AudioChunkDescriptor(filename: currentURL.lastPathComponent, start: currentStart,
                                                       duration: Double(currentFrameCount) / sampleRate)
                do {
                    try JSONEncoder().encode(descriptor).write(to: currentURL.appendingPathExtension("json"), options: .atomic)
                } catch { hadWriteError = true; onError?(error) }
                nextStart = currentStart + descriptor.duration
            } else {
                try? FileManager.default.removeItem(at: currentURL)
            }
        }
        currentFile = nil
        currentURL = nil
        currentFrameCount = 0
    }

    private func resetLocked() {
        directoryURL = nil
        formatSettings = [:]
        chunkFrameLimit = 1
        currentFile = nil
        currentURL = nil
        currentFrameCount = 0
        nextChunkIndex = 0
        chunkURLs = []
        hadWriteError = false
        isActive = false
        lastMeterDelivery = .distantPast
    }
}
