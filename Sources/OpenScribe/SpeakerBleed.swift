import Accelerate
import AVFoundation
import Foundation

/// Whether the microphone heard the speakers during a section.
///
/// Without headphones, whatever system audio plays reaches the microphone a few tens of milliseconds
/// later, so the microphone's loudness follows the other side's. With headphones the two tracks are
/// unrelated. This is measured from the recorded audio, so `MeetingEcho` can remove even a short
/// echoed question, which text alone can't tell apart from the user repeating it.
enum SpeakerBleed {
    /// Loudness correlation above which the speakers are clearly audible to the microphone. Speakers in
    /// the room score 0.6–0.9; unrelated speech around 0.1, rarely reaching 0.5.
    static let audible = 0.5
    /// Loudness is compared in 10 ms frames.
    static let framesPerSecond = 100.0
    /// System audio leads the microphone by the room's delay (20–40 ms on a MacBook); capture may also
    /// shift either track slightly.
    static let lags = -10...40

    struct Track: Sendable {
        let url: URL
        let start: TimeInterval
    }

    /// The strongest loudness correlation between the microphone section and the system audio around it,
    /// or nil when there's too little of both to judge. `envelopes` reuses files already measured.
    static func score(microphone: Track, system: [Track], envelopes: inout [URL: [Double]]) -> Double? {
        func load(_ url: URL) -> [Double]? {
            if let known = envelopes[url] { return known.isEmpty ? nil : known }
            let measured = envelope(url)
            envelopes[url] = measured ?? []
            return measured
        }
        guard let mic = load(microphone.url) else { return nil }
        return score(microphone: mic, start: microphone.start,
                     system: system.compactMap { track in load(track.url).map { (envelope: $0, start: track.start) } })
    }

    static func score(microphone: Track, system: [Track]) -> Double? {
        var envelopes: [URL: [Double]] = [:]
        return score(microphone: microphone, system: system, envelopes: &envelopes)
    }

    static func score(microphone mic: [Double], start: TimeInterval, system: [(envelope: [Double], start: TimeInterval)]) -> Double? {
        guard mic.count >= 300 else { return nil }
        let pad = 0.5
        let shift = Int(pad * framesPerSecond)
        let count = mic.count + 2 * shift
        var other = [Double](repeating: .nan, count: count)
        for track in system {
            let offset = Int(((track.start - (start - pad)) * framesPerSecond).rounded())
            for index in track.envelope.indices where offset + index >= 0 && offset + index < count {
                other[offset + index] = track.envelope[index]
            }
        }
        // Judge only while the other side is making sound: silence on both tracks says nothing.
        var present = other.filter { !$0.isNaN }
        guard present.count >= 300 else { return nil }
        present.sort()
        let loud = present[present.count / 2]
        var best: Double?
        var xs = [Double](), ys = [Double]()
        xs.reserveCapacity(mic.count)
        ys.reserveCapacity(mic.count)
        for lag in lags {
            xs.removeAll(keepingCapacity: true)
            ys.removeAll(keepingCapacity: true)
            for index in mic.indices {
                let at = index + shift - lag
                guard at >= 0, at < count else { continue }
                let heard = other[at]
                if heard > loud { xs.append(heard); ys.append(mic[index]) }
            }
            guard xs.count >= 100, let r = correlation(xs, ys) else { continue }
            best = max(best ?? r, r)
        }
        return best
    }

    /// Log energy of each 10 ms frame, channels mixed.
    static func envelope(_ url: URL) -> [Double]? {
        guard let file = try? AVAudioFile(forReading: url), file.length > 0,
              let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length)),
              (try? file.read(into: buffer)) != nil, let channels = buffer.floatChannelData else { return nil }
        let hop = max(1, Int(file.processingFormat.sampleRate / framesPerSecond))
        let channelCount = Int(buffer.format.channelCount)
        let length = Int(buffer.frameLength)
        let frames = length / hop
        guard channelCount > 0, frames > 0 else { return nil }
        var mixed = [Float](repeating: 0, count: length)
        for channel in 0..<channelCount { vDSP_vadd(mixed, 1, channels[channel], 1, &mixed, 1, vDSP_Length(length)) }
        var scale = 1 / Float(channelCount)
        vDSP_vsmul(mixed, 1, &scale, &mixed, 1, vDSP_Length(length))
        var values = [Double](repeating: 0, count: frames)
        mixed.withUnsafeBufferPointer { samples in
            for frame in 0..<frames {
                var power: Float = 0
                vDSP_svesq(samples.baseAddress! + frame * hop, 1, &power, vDSP_Length(hop))
                values[frame] = log(Double(power) / Double(hop) + 1e-12)
            }
        }
        return values
    }

    private static func correlation(_ xs: [Double], _ ys: [Double]) -> Double? {
        let n = Double(xs.count)
        var meanX = 0.0, meanY = 0.0
        vDSP_meanvD(xs, 1, &meanX, vDSP_Length(xs.count))
        vDSP_meanvD(ys, 1, &meanY, vDSP_Length(ys.count))
        var covariance = 0.0, varianceX = 0.0, varianceY = 0.0
        for index in xs.indices {
            let a = xs[index] - meanX, b = ys[index] - meanY
            covariance += a * b
            varianceX += a * a
            varianceY += b * b
        }
        guard n > 1, varianceX > 0, varianceY > 0 else { return nil }
        return covariance / (varianceX * varianceY).squareRoot()
    }
}
