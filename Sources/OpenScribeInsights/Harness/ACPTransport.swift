import Foundation
#if canImport(Glibc)
import Glibc
#endif

/// A newline-delimited JSON-RPC byte stream to an agent (Agent Client Protocol over stdio).
/// Kept as a protocol so tests drive the connection with scripted agents instead of real processes.
public protocol ACPTransport: AnyObject, Sendable {
    /// Each element is one complete line (without the trailing newline). The stream finishes when
    /// the agent closes stdout, and throws `ACPError.closed` with the exit status if it is known.
    var lines: AsyncThrowingStream<String, Error> { get }
    func send(_ line: String) throws
    /// Stops the agent. Safe to call more than once.
    func terminate()
}

/// How to start an agent process. Resolved by an `AgentLocator`; never a shell command line.
public struct AgentLaunchSpec: Equatable, Sendable {
    public var executable: URL
    public var arguments: [String]
    public var environment: [String: String]
    public var workingDirectory: URL?

    public init(executable: URL, arguments: [String] = [], environment: [String: String] = [:], workingDirectory: URL? = nil) {
        self.executable = executable
        self.arguments = arguments
        self.environment = environment
        self.workingDirectory = workingDirectory
    }
}

/// Spawns the agent with `Process` and frames its stdout into lines.
/// stdout carries only protocol messages; stderr is drained continuously (a full pipe would stall the
/// agent) and its tail is kept for diagnostics.
public final class ProcessTransport: ACPTransport, @unchecked Sendable {
    public let lines: AsyncThrowingStream<String, Error>
    private let continuation: AsyncThrowingStream<String, Error>.Continuation
    private let process = Process()
    private let stdin = Pipe()
    private let stdout = Pipe()
    private let stderr = Pipe()
    private let lock = NSLock()
    private var stderrTail = Data()
    private var terminated = false
    private static let stderrLimit = 8_192

    public init(_ spec: AgentLaunchSpec) throws {
        (lines, continuation) = AsyncThrowingStream<String, Error>.makeStream(bufferingPolicy: .unbounded)
        process.executableURL = spec.executable
        process.arguments = spec.arguments
        process.environment = spec.environment
        if let directory = spec.workingDirectory { process.currentDirectoryURL = directory }
        process.standardInput = stdin
        process.standardOutput = stdout
        process.standardError = stderr
        process.terminationHandler = { [weak self] process in self?.finish(status: process.terminationStatus) }
        do {
            try process.run()
        } catch {
            continuation.finish(throwing: ACPError.launchFailed(error.localizedDescription))
            throw ACPError.launchFailed(error.localizedDescription)
        }
        startReading()
    }

    public var stderrText: String {
        lock.lock(); defer { lock.unlock() }
        return String(decoding: stderrTail, as: UTF8.self)
    }

    public func send(_ line: String) throws {
        lock.lock()
        let closed = terminated
        lock.unlock()
        guard !closed, process.isRunning else { throw ACPError.closed(exitCode: nil, stderr: stderrText) }
        precondition(!line.contains("\n"), "ACP messages must be single-line JSON")
        do {
            try stdin.fileHandleForWriting.write(contentsOf: Data((line + "\n").utf8))
        } catch {
            throw ACPError.closed(exitCode: nil, stderr: stderrText)
        }
    }

    public func terminate() {
        lock.lock()
        let already = terminated
        terminated = true
        lock.unlock()
        guard !already else { return }
        try? stdin.fileHandleForWriting.close()
        if process.isRunning { process.terminate() }
        // An agent that ignores SIGTERM must not outlive the session (no orphaned children).
        let pid = process.processIdentifier
        DispatchQueue.global().asyncAfter(deadline: .now() + 2) { [process] in
            if process.isRunning { kill(pid, SIGKILL) }
        }
    }

    deinit { terminate() }

    private func startReading() {
        let out = stdout.fileHandleForReading
        let continuation = self.continuation
        Thread.detachNewThread {
            var buffer = Data()
            while true {
                let chunk = out.availableData
                if chunk.isEmpty { break }
                buffer.append(chunk)
                while let newline = buffer.firstIndex(of: 0x0A) {
                    let lineData = buffer[buffer.startIndex..<newline]
                    buffer.removeSubrange(buffer.startIndex...newline)
                    let line = String(decoding: lineData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
                    if !line.isEmpty { continuation.yield(line) }
                }
            }
        }
        let err = stderr.fileHandleForReading
        Thread.detachNewThread { [weak self] in
            while true {
                let chunk = err.availableData
                if chunk.isEmpty { break }
                guard let self else { continue }
                self.lock.lock()
                self.stderrTail.append(chunk)
                if self.stderrTail.count > Self.stderrLimit { self.stderrTail = self.stderrTail.suffix(Self.stderrLimit) }
                self.lock.unlock()
            }
        }
    }

    private func finish(status: Int32) {
        // Give the reader a moment to deliver the final lines before reporting the exit.
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.2) { [weak self] in
            guard let self else { return }
            self.continuation.finish(throwing: ACPError.closed(exitCode: status, stderr: self.stderrText))
        }
    }
}
