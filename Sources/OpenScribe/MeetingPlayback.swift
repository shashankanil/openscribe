import AVFoundation
import Combine
import Foundation
import OpenScribeInsights

/// Jump-to-audio: plays the whole meeting (both tracks mixed) from any moment, so a topic, decision or
/// action item can start playback at its timestamp. Chunk files stay where they are; the composition
/// only references them.
enum MeetingAudioComposer {
    static func composition(meetingDirectory: URL, segments: [MeetingSegment]) async throws -> AVComposition {
        let composition = AVMutableComposition()
        let base = meetingDirectory.standardizedFileURL.resolvingSymlinksInPath()
        for (_, chunks) in Dictionary(grouping: segments, by: \.track).sorted(by: { $0.key < $1.key }) {
            guard let track = composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid) else { continue }
            var end = CMTime.zero
            var seen = Set<String>()
            for chunk in chunks.sorted(by: { $0.start < $1.start }) where seen.insert(chunk.id).inserted {
                let url = base.appendingPathComponent(chunk.id).standardizedFileURL
                guard url.path.hasPrefix(base.path + "/"), FileManager.default.fileExists(atPath: url.path) else { continue }
                let asset = AVURLAsset(url: url)
                guard let source = try? await asset.loadTracks(withMediaType: .audio).first,
                      let duration = try? await asset.load(.duration), duration.seconds > 0 else { continue }
                let start = CMTime(seconds: chunk.start, preferredTimescale: 48_000)
                if start > end {
                    track.insertEmptyTimeRange(CMTimeRange(start: end, end: start))
                    end = start
                }
                try track.insertTimeRange(CMTimeRange(start: .zero, duration: duration), of: source, at: end)
                end = end + duration
            }
        }
        guard composition.tracks(withMediaType: .audio).contains(where: { !$0.segments.isEmpty }) else {
            throw MeetingPlaybackError.noAudio
        }
        return composition
    }
}

enum MeetingPlaybackError: LocalizedError, Equatable {
    case noAudio
    var errorDescription: String? { "The recording for this meeting is no longer on this Mac." }
}

/// One shared player for meeting audio. `MeetingPlayerBar` observes it.
@MainActor
final class MeetingPlayback: ObservableObject {
    @Published private(set) var meetingID: UUID?
    @Published private(set) var isPlaying = false
    @Published private(set) var position: Double = 0
    @Published private(set) var duration: Double = 0
    @Published var error: String?

    private var player: AVPlayer?
    private var timeObserver: Any?
    private let store: MeetingStore

    init(store: MeetingStore) { self.store = store }

    /// Starts the meeting's audio at `time` seconds, building the composition on first use.
    func play(meetingID: UUID, from time: Double) async {
        do {
            if self.meetingID != meetingID || player == nil {
                guard let record = store.record(meetingID) else { throw MeetingPlaybackError.noAudio }
                let composition = try await MeetingAudioComposer.composition(meetingDirectory: store.directory(for: meetingID), segments: record.segments)
                stop()
                let next = AVPlayer(playerItem: AVPlayerItem(asset: composition))
                timeObserver = next.addPeriodicTimeObserver(forInterval: CMTime(seconds: 0.25, preferredTimescale: 600), queue: .main) { [weak self] time in
                    MainActor.assumeIsolated {
                        guard let self else { return }
                        self.position = time.seconds
                        self.isPlaying = (self.player?.rate ?? 0) > 0
                    }
                }
                player = next
                self.meetingID = meetingID
                duration = composition.duration.seconds.isFinite ? composition.duration.seconds : record.duration
            }
            // Start a moment early so the first words aren't clipped.
            await player?.seek(to: CMTime(seconds: max(0, time - 1), preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
            player?.play()
            isPlaying = true
            error = nil
        } catch {
            self.error = error.localizedDescription
        }
    }

    func play(_ link: MeetingDeepLink) async {
        guard let id = UUID(uuidString: link.meetingID) else { return }
        await play(meetingID: id, from: link.time ?? 0)
    }

    func pause() { player?.pause(); isPlaying = false }

    func toggle() {
        guard let player else { return }
        if isPlaying { pause() } else { player.play(); isPlaying = true }
    }

    func seek(to time: Double) {
        guard let player else { return }
        let target = min(max(0, time), max(duration, 0))
        position = target
        player.seek(to: CMTime(seconds: target, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
    }

    func skip(_ seconds: Double) { seek(to: position + seconds) }

    func stop() {
        if let timeObserver { player?.removeTimeObserver(timeObserver) }
        timeObserver = nil
        player?.pause()
        player = nil
        meetingID = nil
        isPlaying = false
        position = 0
        duration = 0
    }
}
