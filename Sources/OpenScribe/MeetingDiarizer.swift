import AVFoundation
import FluidAudio
import Foundation
import OpenScribeInsights

/// Who spoke when, on this Mac. Each track (microphone, system audio) is rebuilt as one 16 kHz mono file
/// with its chunks at their real offsets, then run through FluidAudio's offline diarizer. Speakers are
/// renamed M1, M2… (microphone) and S1, S2… (system audio). Audio never leaves the Mac.
///
/// The models (pyannote segmentation + WeSpeaker embeddings, Apache-2.0/MIT) download once from
/// Hugging Face into FluidAudio's cache the first time a meeting is summarized.
actor MeetingDiarizer {
    struct Output: Sendable {
        var turns: [SpeakerTurn] = []
        /// Speaker id → mean voice embedding, for voiceprint matching.
        var embeddings: [String: [Float]] = [:]
        /// Loudest track's level per second of the meeting, in dBFS.
        var loudness: [Double] = []
    }

    typealias Chunk = (relative: String, start: Double, duration: Double, track: String)

    private static let sampleRate = 16_000.0
    private var manager: OfflineDiarizerManager?

    func diarize(meetingDirectory: URL, chunks: [Chunk]) async throws -> Output {
        var output = Output()
        let manager = try await preparedManager()
        for (track, prefix) in [("microphone", "M"), ("system", "S")] {
            let trackChunks = chunks.filter { $0.track == track }.sorted { $0.start < $1.start }
            guard !trackChunks.isEmpty else { continue }
            let wav = FileManager.default.temporaryDirectory.appendingPathComponent("openscribe-diarize-\(UUID().uuidString).wav")
            defer { try? FileManager.default.removeItem(at: wav) }
            let levels = try Self.render(trackChunks, base: meetingDirectory, to: wav)
            output.loudness = Self.louder(output.loudness, levels)
            guard levels.contains(where: { $0 > -60 }) else { continue } // silent track
            let result = try await manager.process(wav)
            var names: [String: String] = [:]
            var sums: [String: (vector: [Float], weight: Float)] = [:]
            for segment in result.segments.sorted(by: { $0.startTimeSeconds < $1.startTimeSeconds }) {
                let id = names[segment.speakerId] ?? {
                    let next = "\(prefix)\(names.count + 1)"
                    names[segment.speakerId] = next
                    return next
                }()
                output.turns.append(SpeakerTurn(speakerId: id, track: track, start: Double(segment.startTimeSeconds), end: Double(segment.endTimeSeconds)))
                let weight = max(0.1, segment.durationSeconds)
                if var sum = sums[id], sum.vector.count == segment.embedding.count {
                    for index in sum.vector.indices { sum.vector[index] += segment.embedding[index] * weight }
                    sum.weight += weight
                    sums[id] = sum
                } else if sums[id] == nil, !segment.embedding.isEmpty {
                    sums[id] = (segment.embedding.map { $0 * weight }, weight)
                }
            }
            // Prefer the diarizer's own per-speaker centroid when it gives one.
            for (raw, id) in names {
                if let centroid = result.speakerDatabase?[raw], !centroid.isEmpty {
                    output.embeddings[id] = centroid
                } else if let sum = sums[id] {
                    output.embeddings[id] = sum.vector.map { $0 / sum.weight }
                }
            }
        }
        output.turns.sort { $0.start < $1.start }
        return output
    }

    private func preparedManager() async throws -> OfflineDiarizerManager {
        if let manager { return manager }
        let created = OfflineDiarizerManager()
        try await created.prepareModels()
        manager = created
        return created
    }

    /// Writes the chunks into one mono 16 kHz file, silence in the gaps, and returns dBFS per second.
    private static func render(_ chunks: [Chunk], base: URL, to url: URL) throws -> [Double] {
        guard let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sampleRate, channels: 1, interleaved: false) else {
            throw CocoaError(.featureUnsupported)
        }
        let output = try AVAudioFile(forWriting: url, settings: format.settings, commonFormat: .pcmFormatFloat32, interleaved: false)
        var written: AVAudioFramePosition = 0
        var levels: [Double] = []
        var levelSum = 0.0, levelCount = 0

        func append(_ buffer: AVAudioPCMBuffer, from offset: Int = 0) throws {
            guard let samples = buffer.floatChannelData?[0] else { return }
            let count = Int(buffer.frameLength)
            guard offset < count else { return }
            for index in offset..<count {
                levelSum += Double(samples[index] * samples[index]); levelCount += 1
                if levelCount == Int(sampleRate) { levels.append(decibels(levelSum / sampleRate)); levelSum = 0; levelCount = 0 }
            }
            if offset > 0 {
                guard let tail = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(count - offset)) else { return }
                tail.frameLength = AVAudioFrameCount(count - offset)
                tail.floatChannelData![0].update(from: samples + offset, count: count - offset)
                try output.write(from: tail)
            } else {
                try output.write(from: buffer)
            }
            written += AVAudioFramePosition(count - offset)
        }

        func silence(until frame: AVAudioFramePosition) throws {
            while written < frame {
                let length = AVAudioFrameCount(min(frame - written, AVAudioFramePosition(sampleRate)))
                guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: length) else { return }
                buffer.frameLength = length
                buffer.floatChannelData![0].initialize(repeating: 0, count: Int(length))
                try append(buffer)
            }
        }

        for chunk in chunks {
            let source = base.appendingPathComponent(chunk.relative)
            guard let file = try? AVAudioFile(forReading: source), file.length > 0,
                  let converted = convert(file, to: format) else { continue }
            let target = AVAudioFramePosition((chunk.start * sampleRate).rounded())
            try silence(until: target)
            // Chunks can overlap by a few milliseconds; drop the overlap rather than drift.
            try append(converted, from: Int(max(0, written - target)))
        }
        if levelCount > 0 { levels.append(decibels(levelSum / Double(levelCount))) }
        return levels
    }

    private static func convert(_ file: AVAudioFile, to format: AVAudioFormat) -> AVAudioPCMBuffer? {
        let input = file.processingFormat
        guard let source = AVAudioPCMBuffer(pcmFormat: input, frameCapacity: AVAudioFrameCount(file.length)),
              (try? file.read(into: source)) != nil,
              let converter = AVAudioConverter(from: input, to: format) else { return nil }
        let capacity = AVAudioFrameCount(Double(source.frameLength) * format.sampleRate / input.sampleRate) + 1024
        guard let result = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: capacity) else { return nil }
        var fed = false
        var error: NSError?
        converter.convert(to: result, error: &error) { _, status in
            if fed { status.pointee = .endOfStream; return nil }
            fed = true
            status.pointee = .haveData
            return source
        }
        return error == nil ? result : nil
    }

    private static func decibels(_ meanSquare: Double) -> Double { meanSquare > 0 ? max(-100, 10 * log10(meanSquare)) : -100 }

    private static func louder(_ a: [Double], _ b: [Double]) -> [Double] {
        (0..<max(a.count, b.count)).map { max($0 < a.count ? a[$0] : -100, $0 < b.count ? b[$0] : -100) }
    }
}
