import Foundation

public enum AgentInstallError: Error, Equatable, LocalizedError, Sendable {
    /// No `npm` (and so no Node.js) on this Mac.
    case nodeMissing
    /// Node.js is there but older than the adapter supports.
    case nodeTooOld(found: String, needed: Int)
    /// npm ran but the install failed; carries the end of its output.
    case failed(String)

    public var errorDescription: String? {
        switch self {
        case .nodeMissing:
            return "Claude Code’s adapter needs Node.js \(AgentInstaller.minimumNodeMajor) or later. Install it from nodejs.org (or run `brew install node`), then try again."
        case .nodeTooOld(let found, let needed):
            return "Node.js \(found) is too old for Claude Code’s adapter, which needs \(needed) or later. Update Node.js, then try again."
        case .failed(let detail):
            return detail.isEmpty ? "The adapter couldn’t be installed." : "The adapter couldn’t be installed: \(detail)"
        }
    }
}

/// Installs an npm-distributed ACP adapter (Claude Code's `@agentclientprotocol/claude-agent-acp`) into a
/// folder OpenScribe owns, so setting up AI summaries needs no Terminal. The harness already looks in
/// `<directory>/node_modules/.bin` first. Nothing is installed globally and no admin rights are needed.
public struct AgentInstaller: Sendable {
    public static let minimumNodeMajor = 22

    public typealias Runner = @Sendable (_ spec: AgentLaunchSpec) async throws -> (status: Int32, output: String)

    public var locator: AgentLocator
    /// The npm prefix, e.g. `~/Library/Application Support/WhisperFlow/Agents`.
    public var directory: URL
    public var run: Runner

    public init(locator: AgentLocator = AgentLocator(), directory: URL, run: @escaping Runner = AgentInstaller.runProcess) {
        self.locator = locator
        self.directory = directory
        self.run = run
    }

    public var binDirectory: URL { directory.appendingPathComponent("node_modules/.bin", isDirectory: true) }

    /// Installs (or updates) `package` and checks that `executable` is then found.
    public func install(package: String, executable: String) async throws {
        guard var npm = locator.nodeAgent("npm") else { throw AgentInstallError.nodeMissing }
        let nodeDirectory = (npm.environment["PATH"] ?? "").split(separator: ":").map(String.init)
            .first { locator.isExecutable("\($0)/node") }
        guard let nodeDirectory else { throw AgentInstallError.nodeMissing }
        let nodeSpec = AgentLaunchSpec(executable: URL(fileURLWithPath: "\(nodeDirectory)/node"), arguments: ["--version"], environment: npm.environment)
        let version = try await run(nodeSpec).output.trimmingCharacters(in: .whitespacesAndNewlines)
        if let major = Self.major(version), major < Self.minimumNodeMajor {
            throw AgentInstallError.nodeTooOld(found: version, needed: Self.minimumNodeMajor)
        }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        npm.arguments = ["install", "--prefix", directory.path, "--no-audit", "--no-fund", "--loglevel=error", "\(package)@latest"]
        npm.workingDirectory = directory
        let result = try await run(npm)
        guard result.status == 0 else { throw AgentInstallError.failed(Self.tail(result.output)) }
        guard locator.find(executable, extra: [binDirectory.path]) != nil else {
            throw AgentInstallError.failed("npm finished but \(executable) wasn’t found.")
        }
    }

    /// "v22.11.0" → 22.
    static func major(_ version: String) -> Int? {
        Int(version.trimmingCharacters(in: CharacterSet(charactersIn: "v \n")).split(separator: ".").first ?? "")
    }

    static func tail(_ output: String) -> String {
        let lines = output.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        return lines.suffix(3).joined(separator: " ")
    }

    /// Runs a command to completion and returns its exit status with stdout and stderr combined.
    public static let runProcess: Runner = { spec in
        try await withCheckedThrowingContinuation { continuation in
            let process = Process()
            process.executableURL = spec.executable
            process.arguments = spec.arguments
            process.environment = spec.environment
            if let directory = spec.workingDirectory { process.currentDirectoryURL = directory }
            let pipe = Pipe()
            process.standardOutput = pipe
            process.standardError = pipe
            process.standardInput = FileHandle.nullDevice
            let output = OutputBuffer()
            let reader = pipe.fileHandleForReading
            let done = DispatchGroup()
            done.enter()
            Thread.detachNewThread {
                while true {
                    let chunk = reader.availableData
                    if chunk.isEmpty { break }
                    output.append(chunk)
                }
                done.leave()
            }
            process.terminationHandler = { process in
                done.notify(queue: .global()) { continuation.resume(returning: (process.terminationStatus, output.text)) }
            }
            do { try process.run() } catch {
                try? pipe.fileHandleForWriting.close()
                continuation.resume(throwing: AgentInstallError.failed(error.localizedDescription))
            }
        }
    }
}

private final class OutputBuffer: @unchecked Sendable {
    private let lock = NSLock()
    private var data = Data()
    func append(_ chunk: Data) { lock.lock(); data.append(chunk); if data.count > 65_536 { data = data.suffix(65_536) }; lock.unlock() }
    var text: String { lock.lock(); defer { lock.unlock() }; return String(decoding: data, as: UTF8.self) }
}
