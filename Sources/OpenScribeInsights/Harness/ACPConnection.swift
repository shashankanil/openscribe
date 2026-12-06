import Foundation
import OpenScribeContext

public enum ACPError: Error, Equatable, Sendable {
    /// A JSON-RPC error object from the agent.
    case rpc(code: Int, message: String, data: JSONValue?)
    /// No response within the deadline for `method`.
    case timeout(method: String)
    /// The agent's stdout closed (process exited or crashed).
    case closed(exitCode: Int32?, stderr: String)
    /// The agent process could not be started at all.
    case launchFailed(String)
    case malformed(String)
    case cancelled

    /// ACP reserves -32000 for "authentication required"; agents also phrase it in the message.
    public var isAuthenticationRequired: Bool {
        if case .rpc(let code, let message, let data) = self {
            if code == -32000 { return true }
            let text = (message + " " + (data?.serialized() ?? "")).lowercased()
            return ["auth", "log in", "login", "logged in", "sign in", "signed in", "credential"].contains { text.contains($0) }
        }
        return false
    }
}

/// JSON-RPC 2.0 over an `ACPTransport`: correlates replies to requests by id, delivers notifications,
/// and answers the agent's own requests (permissions, file reads) through `requestHandler`.
public actor ACPConnection {
    public typealias NotificationHandler = @Sendable (_ method: String, _ params: JSONValue?) -> Void
    public typealias RequestHandler = @Sendable (_ method: String, _ params: JSONValue?) async throws -> JSONValue

    private let transport: any ACPTransport
    private var nextID = 1
    private var pending: [Int: CheckedContinuation<JSONValue, Error>] = [:]
    private var closedError: ACPError?
    private var readTask: Task<Void, Never>?
    private var notificationHandler: NotificationHandler?
    private var requestHandler: RequestHandler?

    public init(transport: any ACPTransport) {
        self.transport = transport
    }

    public func start(notifications: NotificationHandler? = nil, requests: RequestHandler? = nil) {
        notificationHandler = notifications
        requestHandler = requests
        guard readTask == nil else { return }
        let lines = transport.lines
        readTask = Task { [weak self] in
            do {
                for try await line in lines { await self?.receive(line) }
                await self?.close(with: .closed(exitCode: nil, stderr: ""))
            } catch let error as ACPError {
                await self?.close(with: error)
            } catch {
                await self?.close(with: .closed(exitCode: nil, stderr: error.localizedDescription))
            }
        }
    }

    public var isClosed: Bool { closedError != nil }
    public var closeReason: ACPError? { closedError }

    /// Sends a request and waits for its result. A timeout leaves the connection open; the caller decides.
    public func request(_ method: String, params: JSONValue? = nil, timeout: TimeInterval) async throws -> JSONValue {
        if let closedError { throw closedError }
        let id = nextID
        nextID += 1
        var message: [String: JSONValue] = ["jsonrpc": "2.0", "id": .int(id), "method": .string(method)]
        if let params { message["params"] = params }
        let line = JSONValue.object(message).serialized()
        let timer = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(max(0.01, timeout) * 1_000_000_000))
            if !Task.isCancelled { await self?.fail(id: id, with: .timeout(method: method)) }
        }
        defer { timer.cancel() }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                pending[id] = continuation
                do { try transport.send(line) } catch {
                    pending[id] = nil
                    continuation.resume(throwing: (error as? ACPError) ?? .closed(exitCode: nil, stderr: error.localizedDescription))
                }
            }
        } onCancel: {
            Task { [weak self] in await self?.fail(id: id, with: .cancelled) }
        }
    }

    public func notify(_ method: String, params: JSONValue? = nil) throws {
        if let closedError { throw closedError }
        var message: [String: JSONValue] = ["jsonrpc": "2.0", "method": .string(method)]
        if let params { message["params"] = params }
        try transport.send(JSONValue.object(message).serialized())
    }

    public func shutdown() {
        transport.terminate()
        close(with: .closed(exitCode: nil, stderr: "shut down by OpenScribe"))
    }

    // MARK: - Incoming

    private func receive(_ line: String) async {
        guard let data = line.data(using: .utf8), let message = try? JSONDecoder().decode(JSONValue.self, from: data),
              case .object(let object) = message else { return } // Agents may log stray non-JSON; ignore it.
        let method = object["method"]?.stringValue
        let id = object["id"]
        if let method, let id, !id.isNull {
            await answer(id: id, method: method, params: object["params"])
        } else if let method {
            notificationHandler?(method, object["params"])
        } else if let intID = id?.intValue, let continuation = pending.removeValue(forKey: intID) {
            if let error = object["error"]?.objectValue {
                continuation.resume(throwing: ACPError.rpc(code: error["code"]?.intValue ?? 0,
                                                           message: error["message"]?.stringValue ?? "Unknown error",
                                                           data: error["data"]))
            } else {
                continuation.resume(returning: object["result"] ?? .null)
            }
        }
    }

    private func answer(id: JSONValue, method: String, params: JSONValue?) async {
        var reply: [String: JSONValue] = ["jsonrpc": "2.0", "id": id]
        if let handler = requestHandler {
            do {
                reply["result"] = try await handler(method, params)
            } catch let ACPError.rpc(code, message, data) {
                reply["error"] = ["code": .int(code), "message": .string(message), "data": data ?? .null]
            } catch {
                reply["error"] = ["code": -32603, "message": .string(error.localizedDescription)]
            }
        } else {
            reply["error"] = ["code": -32601, "message": .string("Method not found: \(method)")]
        }
        try? transport.send(JSONValue.object(reply).serialized())
    }

    private func fail(id: Int, with error: ACPError) {
        pending.removeValue(forKey: id)?.resume(throwing: error)
    }

    private func close(with error: ACPError) {
        guard closedError == nil else { return }
        closedError = error
        let waiting = pending
        pending.removeAll()
        for continuation in waiting.values { continuation.resume(throwing: error) }
    }
}
