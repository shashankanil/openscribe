import Foundation

/// Voice embeddings of people the user has named, kept only on this Mac. Diarization produces one
/// embedding per voice; a close match (cosine similarity) to a stored person names that voice in later
/// meetings without asking again.
public struct VoiceprintLibrary: Codable, Equatable, Sendable {
    public struct Person: Codable, Equatable, Sendable {
        public var name: String
        public var email: String?
        /// Running mean of the confirmed embeddings, L2-normalized.
        public var embedding: [Float]
        public var samples: Int
        public var updatedAt: Date
    }

    public var people: [Person] = []
    public init() {}

    public static let matchThreshold: Float = 0.72
    /// A match must also beat the runner-up by this margin, so two similar voices aren't confused.
    public static let margin: Float = 0.05

    public func match(_ embedding: [Float]) -> (name: String, score: Float)? {
        let probe = Self.normalized(embedding)
        let scored = people.map { ($0.name, Self.cosine(probe, $0.embedding)) }.sorted { $0.1 > $1.1 }
        guard let best = scored.first, best.1 >= Self.matchThreshold else { return nil }
        if scored.count > 1, best.1 - scored[1].1 < Self.margin { return nil }
        return (best.0, best.1)
    }

    /// Records the user's confirmation that `embedding` is `name`.
    public mutating func confirm(name: String, email: String? = nil, embedding: [Float], now: Date = Date()) {
        let vector = Self.normalized(embedding)
        guard !vector.isEmpty else { return }
        if let index = people.firstIndex(where: { $0.name.caseInsensitiveCompare(name) == .orderedSame }), people[index].embedding.count == vector.count {
            let n = Float(people[index].samples)
            let merged = zip(people[index].embedding, vector).map { ($0 * n + $1) / (n + 1) }
            people[index].embedding = Self.normalized(merged)
            people[index].samples += 1
            people[index].updatedAt = now
            if let email { people[index].email = email }
        } else {
            people.removeAll { $0.name.caseInsensitiveCompare(name) == .orderedSame }
            people.append(Person(name: name, email: email, embedding: vector, samples: 1, updatedAt: now))
        }
    }

    public mutating func forget(_ name: String) { people.removeAll { $0.name.caseInsensitiveCompare(name) == .orderedSame } }

    /// Names voices from a meeting: stored voiceprints first, each person used at most once.
    public func name(voices: [String: [Float]]) -> [String: (name: String, score: Float)] {
        var candidates: [(voice: String, name: String, score: Float)] = []
        for (voice, embedding) in voices {
            let probe = Self.normalized(embedding)
            for person in people { candidates.append((voice, person.name, Self.cosine(probe, person.embedding))) }
        }
        var result: [String: (String, Float)] = [:]
        var usedPeople = Set<String>()
        for candidate in candidates.sorted(by: { $0.score > $1.score }) where candidate.score >= Self.matchThreshold {
            guard result[candidate.voice] == nil, !usedPeople.contains(candidate.name) else { continue }
            let rivals = candidates.filter { $0.voice == candidate.voice && $0.name != candidate.name }.map(\.score).max() ?? -1
            guard candidate.score - rivals >= Self.margin else { continue }
            result[candidate.voice] = (candidate.name, candidate.score)
            usedPeople.insert(candidate.name)
        }
        return result
    }

    static func normalized(_ vector: [Float]) -> [Float] {
        let length = vector.reduce(0) { $0 + $1 * $1 }.squareRoot()
        return length > 0 ? vector.map { $0 / length } : []
    }

    static func cosine(_ a: [Float], _ b: [Float]) -> Float {
        guard a.count == b.count, !a.isEmpty else { return -1 }
        return zip(a, b).reduce(0) { $0 + $1.0 * $1.1 }
    }
}

public final class VoiceprintStore: @unchecked Sendable {
    public let url: URL
    private let lock = NSLock()
    public init(root: URL) { url = root.appendingPathComponent("MeetingMemory", isDirectory: true).appendingPathComponent("voiceprints.json") }

    public func load() -> VoiceprintLibrary {
        lock.lock(); defer { lock.unlock() }
        guard let data = try? Data(contentsOf: url) else { return VoiceprintLibrary() }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return (try? decoder.decode(VoiceprintLibrary.self, from: data)) ?? VoiceprintLibrary()
    }

    public func update(_ change: (inout VoiceprintLibrary) -> Void) throws {
        lock.lock(); defer { lock.unlock() }
        var library: VoiceprintLibrary = {
            guard let data = try? Data(contentsOf: url) else { return VoiceprintLibrary() }
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            return (try? decoder.decode(VoiceprintLibrary.self, from: data)) ?? VoiceprintLibrary()
        }()
        change(&library)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try encoder.encode(library).write(to: url, options: .atomic)
        #if !os(Linux)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        #endif
    }

    /// Deletes every stored voiceprint (privacy control).
    public func eraseAll() throws {
        lock.lock(); defer { lock.unlock() }
        if FileManager.default.fileExists(atPath: url.path) { try FileManager.default.removeItem(at: url) }
    }
}
