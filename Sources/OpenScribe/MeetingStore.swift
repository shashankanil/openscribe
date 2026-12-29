import AVFoundation
import Combine
import Foundation

@MainActor
final class MeetingStore: ObservableObject {
    @Published private(set) var meetings: [MeetingRecord] = []
    @Published private(set) var storageError: String?
    let root: URL
    /// Empty failed starts removed while loading, so their day-note entries can go too.
    private(set) var discarded: [UUID] = []
    /// A meeting was deleted here on purpose.
    var onDeleted: ((UUID) -> Void)?

    init(root: URL? = nil) {
        self.root = root ?? AppPaths.root.appendingPathComponent("Meetings")
        do {
            try FileManager.default.createDirectory(at: self.root, withIntermediateDirectories: true)
            for directory in try FileManager.default.contentsOfDirectory(at: self.root, includingPropertiesForKeys: nil) {
                guard UUID(uuidString: directory.lastPathComponent) != nil else { continue }
                do {
                    var record = try JSONDecoder().decode(MeetingRecord.self, from: Data(contentsOf: directory.appendingPathComponent("meeting.json")))
                    guard record.id.uuidString == directory.lastPathComponent else { continue }
                    if Self.isEmptyFailedStart(record, directory: directory) {
                        if (try? FileManager.default.removeItem(at: directory)) != nil { discarded.append(record.id) }
                        continue
                    }
                    if [.recording, .paused, .transcribing, .summarizing].contains(record.status) {
                        record.status = .interrupted
                        record.lastError = "Interrupted session. Saved audio and completed transcript sections are available for recovery."
                    }
                    meetings.append(record)
                } catch { storageError = "A meeting could not be loaded. Its files have been preserved: \(error.localizedDescription)" }
            }
            meetings.sort { $0.createdAt > $1.createdAt }
        } catch { storageError = error.localizedDescription }
    }

    /// A start that failed before any audio existed (for example, screen recording was refused): the folder
    /// holds only meeting.json and the record has nothing a person wrote or recorded.
    nonisolated static func isEmptyFailedStart(_ record: MeetingRecord, directory: URL) -> Bool {
        record.status == .failed && isEmptyStart(record, directory: directory)
    }

    /// Nothing was recorded or written: no transcript, notes or summary, and no file but meeting.json
    /// anywhere in the folder (a source may have created empty folders before failing).
    nonisolated static func isEmptyStart(_ record: MeetingRecord, directory: URL) -> Bool {
        guard record.segments.isEmpty, record.duration == 0,
              (record.userNotes ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              record.summary == nil, record.agentSummary == nil, record.editedSummary == nil,
              let files = FileManager.default.enumerator(at: directory, includingPropertiesForKeys: [.isRegularFileKey]) else { return false }
        for case let url as URL in files where !["meeting.json", ".DS_Store"].contains(url.lastPathComponent) {
            if (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) != false { return false }
        }
        return true
    }

    /// Whether any audio was saved for the meeting.
    func hasAudio(_ id: UUID) -> Bool {
        guard let files = FileManager.default.enumerator(at: directory(for: id), includingPropertiesForKeys: nil) else { return false }
        for case let url as URL in files where url.pathExtension == "wav" { return true }
        return false
    }

    /// Where the saved audio ends on the meeting's timeline. After an interruption it can run past the
    /// saved duration, which is only updated as sections are transcribed.
    func recordedEnd(_ id: UUID) -> TimeInterval {
        guard let files = FileManager.default.enumerator(at: directory(for: id), includingPropertiesForKeys: nil) else { return 0 }
        var end: TimeInterval = 0
        for case let url as URL in files where url.pathExtension == "wav" {
            let descriptor = try? JSONDecoder().decode(AudioChunkDescriptor.self, from: Data(contentsOf: url.appendingPathExtension("json")))
            var duration = descriptor?.duration ?? 0
            // The section that was still open when recording stopped has no saved duration yet.
            if duration <= 0, let audio = try? AVAudioFile(forReading: url) { duration = Double(audio.length) / audio.processingFormat.sampleRate }
            end = max(end, (descriptor?.start ?? 0) + duration)
        }
        return end
    }

    func directory(for id: UUID) -> URL { root.appendingPathComponent(id.uuidString, isDirectory: true) }
    func record(_ id: UUID) -> MeetingRecord? { meetings.first { $0.id == id } }

    func rename(_ id: UUID, to draft: String?) {
        guard let title = draft?.trimmingCharacters(in: .whitespacesAndNewlines), !title.isEmpty else { return }
        edit(id, \.title, text: title)
        edit(id, \.titleSource, text: .manual)
        edit(id, \.autoTitle, text: nil)
        flush(id)
    }

    // Both windows share the latest edits. Only their disk writes are delayed.
    private var pending: [UUID: Task<Void, Never>] = [:]

    func edit<Value: Equatable>(_ id: UUID, _ field: WritableKeyPath<MeetingRecord, Value>, text: Value) {
        guard let index = meetings.firstIndex(where: { $0.id == id }), meetings[index][keyPath: field] != text else { return }
        meetings[index][keyPath: field] = text
        pending[id]?.cancel()
        pending[id] = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: .milliseconds(350)) } catch { return }
            self?.flush(id)
        }
    }

    func flush(_ id: UUID) {
        guard pending[id] != nil, let current = record(id) else { return }
        // save publishes storageError on failure and leaves the edit available for retry.
        try? save(current)
    }

    func flushAll() { for id in Array(pending.keys) { flush(id) } }

    func save(_ record: MeetingRecord) throws {
        let directory = directory(for: record.id)
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let data = try JSONEncoder().encode(record)
            try data.write(to: directory.appendingPathComponent("meeting.json"), options: .atomic)
            if let index = meetings.firstIndex(where: { $0.id == record.id }) { meetings[index] = record }
            else { meetings.insert(record, at: 0) }
            pending.removeValue(forKey: record.id)?.cancel()
            storageError = nil
        } catch {
            storageError = "Meeting changes could not be saved: \(error.localizedDescription)"
            throw error
        }
    }

    func audioURL(meetingID: UUID, relativePath: String) -> URL? {
        let base = directory(for: meetingID).standardizedFileURL.resolvingSymlinksInPath()
        let url = base.appendingPathComponent(relativePath).standardizedFileURL.resolvingSymlinksInPath()
        guard url.path.hasPrefix(base.path + "/"), url.pathExtension == "wav" else { return nil }
        return url
    }

    func audioChunks(for id: UUID) throws -> [MeetingSegment] { try audioInventory(for: id).chunks }

    func audioInventory(for id: UUID, finalizedOnly: Bool = false, excluding: Set<String> = []) throws -> (chunks: [MeetingSegment], unreadable: Int) {
        let base = directory(for: id).standardizedFileURL.resolvingSymlinksInPath()
        guard let iterator = FileManager.default.enumerator(at: base, includingPropertiesForKeys: nil) else { return ([], 0) }
        var unreadable = 0
        var chunks: [MeetingSegment] = []
        for case let url as URL in iterator where url.pathExtension == "wav" {
            let canonical = url.standardizedFileURL.resolvingSymlinksInPath()
            guard canonical.path.hasPrefix(base.path + "/") else { continue }
            let relative = String(canonical.path.dropFirst(base.path.count + 1))
            if excluding.contains(relative) { continue }
            let metadata = try? JSONDecoder().decode(AudioChunkDescriptor.self, from: Data(contentsOf: url.appendingPathExtension("json")))
            if finalizedOnly && (metadata?.duration ?? 0) <= 0 { continue }
            guard let safeURL = audioURL(meetingID: id, relativePath: relative) else { continue }
            // A crash can leave the final open WAV unreadable; retain it and recover the closed chunks.
            guard let audio = try? AVAudioFile(forReading: safeURL), audio.length > 0 else { unreadable += 1; continue }
            let parts = relative.split(separator: "/")
            guard parts.count == 3, ["microphone", "system"].contains(String(parts[1])) else { continue }
            let duration = Double(audio.length) / audio.processingFormat.sampleRate
            chunks.append(MeetingSegment(id: relative, track: String(parts[1]), start: metadata?.start ?? 0, duration: duration, text: ""))
        }
        return (chunks.sorted { $0.start == $1.start ? $0.id < $1.id : $0.start < $1.start }, unreadable)
    }

    func delete(_ id: UUID) throws {
        try FileManager.default.removeItem(at: directory(for: id))
        pending.removeValue(forKey: id)?.cancel()
        meetings.removeAll { $0.id == id }
        onDeleted?(id)
    }
}
