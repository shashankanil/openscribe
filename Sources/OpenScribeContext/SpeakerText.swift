import Foundation

/// From version 2 on, a summary writes speakers as ids ("{S2} will call the provider"), so a name appears
/// only once the user accepts it. This fills in the text for reading.
public enum SpeakerText {
    /// What to call each voice: its accepted name, "You" for the only microphone voice, otherwise "Speaker 2".
    /// S2 is always Speaker 2; microphone voices are numbered after the others.
    public static func labels(_ voices: [(id: String, name: String?)]) -> [String: String] {
        func number(_ id: String) -> Int? { Int(id.dropFirst()) }
        let microphones = Set(voices.map(\.id).filter { $0.hasPrefix("M") && number($0) != nil })
        let others = voices.compactMap { $0.id.hasPrefix("S") ? number($0.id) : nil }.max() ?? 0
        var labels: [String: String] = [:]
        for (id, name) in voices {
            if let name, !name.isEmpty { labels[id] = name }
            else if labels[id] != nil { continue }
            else if microphones == [id] { labels[id] = "You" }
            else if let number = number(id) { labels[id] = "Speaker \(id.hasPrefix("M") ? others + number : number)" }
        }
        return labels
    }

    /// Takes and returns the JSON of `insights.json`. Version 1 comes back unchanged.
    public static func resolve(_ insights: JSONValue) -> JSONValue {
        guard (insights["schemaVersion"]?.intValue ?? 1) >= 2, case .object(var root) = insights else { return insights }
        let accepted = root["talkTime"]?.arrayValue ?? [], suggested = root["speakers"]?.arrayValue ?? []
        let labels = labels(accepted.compactMap { voice in voice["speakerId"]?.stringValue.map { ($0, voice["name"]?.stringValue) } }
            + suggested.compactMap { voice in voice["speakerId"]?.stringValue.map { ($0, nil) } })

        func fill(_ text: String) -> String {
            text.replacing(#/\{([MS]\d+|Microphone|System audio)\}/#) { labels[String($0.1)] ?? String($0.1) }
        }
        func walk(_ value: JSONValue, key: String = "") -> JSONValue {
            switch value {
            case .string(let text):
                // These fields hold a bare id.
                return .string(["owner", "raisedBy", "madeBy", "speaker"].contains(key) ? labels[text] ?? fill(text) : fill(text))
            case .array(let items): return .array(items.map { walk($0, key: key) })
            case .object(var object):
                if let owner = object["ownerSpeakerId"]?.stringValue, labels[owner] != nil { object["owner"] = .string(owner) }
                return .object(Dictionary(uniqueKeysWithValues: object.map { ($0, walk($1, key: $0)) }))
            default: return value
            }
        }
        // Names and their evidence are shown next to the ids they belong to.
        for (key, value) in root where key != "speakers" && key != "talkTime" { root[key] = walk(value, key: key) }
        return .object(root)
    }
}
