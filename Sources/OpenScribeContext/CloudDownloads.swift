import Foundation

/// Where the documents downloaded from other devices are. Every account has a folder of its own in `CloudLibrary/`, and
/// only the current account's is ever listed. The app and `openscribe-mcp` are separate processes, so both find the
/// current one here: the sync state names its folders, and that file is replaced in one step.
public enum CloudDownloads {
    /// Stands for `CloudLibrary/` itself in `downloads`, where files were before accounts had folders.
    public static let shared = ""
    /// Files that were in `CloudLibrary/` when nothing said whose they are. Never listed.
    public static let unknown = "unknown"

    private struct State: Decodable {
        struct Account: Decodable {}
        var account: Account?
        /// Missing in a file from before accounts had folders. Then everything in `CloudLibrary/` is this account's.
        var downloads: [String]?
    }

    public static func root(_ profile: URL) -> URL { profile.appendingPathComponent(ContextLibrary.cloudFolder, isDirectory: true) }

    public static func folder(_ name: String, in profile: URL) -> URL {
        name == shared ? root(profile) : root(profile).appendingPathComponent(name, isDirectory: true)
    }

    /// The current account's documents, one JSON file each. Nothing when the state can't be read or names no account:
    /// then nobody knows whose they are.
    public static func files(in profile: URL) -> [URL] {
        guard let data = try? Data(contentsOf: profile.appendingPathComponent(ContextLibrary.cloudStateFile)),
              let state = try? JSONDecoder().decode(State.self, from: data), state.account != nil else { return [] }
        var found: [String: URL] = [:]
        // The first folder is where the others are being moved to, so it's read last: a file that moves meanwhile is still found.
        for name in (state.downloads ?? [shared]).reversed() where isName(name) {
            for url in documents(in: folder(name, in: profile)) {
                if let other = found[url.lastPathComponent], modified(other) > modified(url) { continue }
                found[url.lastPathComponent] = url
            }
        }
        return Array(found.values)
    }

    /// Moves every document from one folder into another. Each one moves in a single step, so stopping halfway loses
    /// nothing and doing it again finishes it. When both folders have a document, the newer file stays.
    public static func move(from: String, to: String, in profile: URL) throws {
        let source = folder(from, in: profile), target = folder(to, in: profile)
        let files = documents(in: source)
        if !files.isEmpty {
            try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
            for file in files {
                let destination = target.appendingPathComponent(file.lastPathComponent)
                if modified(destination) > modified(file) {
                    try FileManager.default.removeItem(at: file)
                } else if rename(file.path, destination.path) != 0 {
                    throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                }
            }
        }
        if from != shared { rmdir(source.path) } // Only when nothing else is in it.
    }

    public static func hasDocuments(in name: String, of profile: URL) -> Bool { !documents(in: folder(name, in: profile)).isEmpty }

    private static func documents(in folder: URL) -> [URL] {
        ((try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.isDirectoryKey])) ?? []).filter {
            $0.pathExtension == "json" && (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) != true
        }
    }

    /// A folder in `CloudLibrary/` and nothing outside it.
    private static func isName(_ name: String) -> Bool {
        name == shared || name != unknown && name.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber) }
    }

    private static func modified(_ url: URL) -> Date {
        (try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date ?? .distantPast
    }
}
