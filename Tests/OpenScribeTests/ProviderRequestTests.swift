import Foundation
import XCTest
@testable import OpenScribe

/// Every built-in provider's request shape and reply handling, against canned replies on a private session.
/// No network, no real keys, no recorded content: keys and text below are placeholders.
final class ProviderRequestTests: XCTestCase {
    private var session: URLSession!

    override func setUp() {
        super.setUp()
        StubProtocol.reset()
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubProtocol.self]
        session = URLSession(configuration: configuration)
    }

    override func tearDown() {
        session.invalidateAndCancel()
        StubProtocol.reset()
        super.tearDown()
    }

    private var client: ProviderClient { ProviderClient(session: session) }

    private func writing(_ provider: LanguageModelProvider, model: String? = nil, base: String? = nil) -> AppSettings {
        var settings = AppSettings()
        settings.languageModelProvider = provider
        settings.languageModelBaseURL = base ?? "https://\(provider.rawValue.lowercased()).test.invalid"
        settings.languageModel = model ?? provider.defaultModel
        return settings
    }

    /// The JSON body of the request at `index` (default: the first).
    private func body(_ index: Int = 0) -> [String: Any] {
        (try? JSONSerialization.jsonObject(with: StubProtocol.body(at: index))) as? [String: Any] ?? [:]
    }

    // MARK: Anthropic

    func testAnthropicCleanupSendsNoSamplingParametersAndReadsTextAfterThinking() async throws {
        StubProtocol.replies = [.json(200, #"""
        {"id":"msg_test","type":"message","role":"assistant","model":"claude-haiku-5-5",
         "content":[{"type":"thinking","thinking":"","signature":"sig"},{"type":"text","text":"Polished "},{"type":"text","text":"text."}],
         "stop_reason":"end_turn","stop_details":null}
        """#)]
        // A base typed with the version must not produce /v1/v1/messages.
        let settings = writing(.anthropic, model: "claude-haiku-5-5", base: "https://anthropic.test.invalid/v1/")
        let result = try await client.generate("placeholder", system: "edit", settings: settings, apiKey: "test-key")

        XCTAssertEqual(result, "Polished text.")
        let request = try XCTUnwrap(StubProtocol.requests.first)
        XCTAssertEqual(request.url?.absoluteString, "https://anthropic.test.invalid/v1/messages")
        XCTAssertEqual(request.value(forHTTPHeaderField: "x-api-key"), "test-key")
        XCTAssertEqual(request.value(forHTTPHeaderField: "anthropic-version"), "2023-06-01")
        XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"))
        let payload = body()
        XCTAssertNil(payload["temperature"], "Claude 4.7 and later reject a custom temperature with a 400")
        XCTAssertNil(payload["top_p"])
        XCTAssertNil(payload["thinking"], "Current models think by default; disabling it is a 400 on several")
        XCTAssertEqual(payload["model"] as? String, "claude-haiku-5-5")
        XCTAssertEqual(payload["max_tokens"] as? Int, 16000)
        XCTAssertEqual(payload["system"] as? String, "edit")
        XCTAssertEqual((payload["output_config"] as? [String: Any])?["effort"] as? String, "low")
    }

    func testAnthropicEffortOnlyForModelsThatAcceptIt() {
        for model in ["claude-haiku-5-5", "claude-opus-5-5", "claude-sonnet-5-5", "claude-fable-5-2", "claude-opus-4-5-20251101", "claude-sonnet-4-6"] {
            XCTAssertNotNil(ProviderClient.anthropicPayload(text: "t", system: "s", model: model)["output_config"], model)
        }
        for model in ["claude-haiku-4-5", "claude-haiku-4-5-20251001", "claude-sonnet-4-5", "my-proxy-model", "claude-mythos-preview"] {
            XCTAssertNil(ProviderClient.anthropicPayload(text: "t", system: "s", model: model)["output_config"], model)
        }
    }

    func testAnthropicRefusalAndTruncationKeepTheOriginal() {
        let refusal = Data(#"{"content":[],"stop_reason":"refusal","stop_details":{"type":"refusal","category":"cyber","explanation":null}}"#.utf8)
        XCTAssertThrowsError(try ProviderClient.anthropicText(refusal)) {
            XCTAssertTrue($0.localizedDescription.contains("declined"), $0.localizedDescription)
            XCTAssertTrue($0.localizedDescription.contains("cyber"))
        }
        let truncated = Data(#"{"content":[{"type":"text","text":"Half an edi"}],"stop_reason":"max_tokens"}"#.utf8)
        XCTAssertThrowsError(try ProviderClient.anthropicText(truncated))
        let onlyThinking = Data(#"{"content":[{"type":"thinking","thinking":""}],"stop_reason":"end_turn"}"#.utf8)
        XCTAssertThrowsError(try ProviderClient.anthropicText(onlyThinking))
    }

    func testAnthropicErrorsShowTheProviderMessage() async {
        StubProtocol.replies = [.json(404, #"{"type":"error","error":{"type":"not_found_error","message":"model: claude-3-5-haiku-latest"}}"#)]
        do {
            _ = try await client.generate("placeholder", system: "edit", settings: writing(.anthropic), apiKey: "test-key")
            XCTFail("Expected an error")
        } catch let ProviderClient.ClientError.http(status, message) {
            XCTAssertEqual(status, 404)
            XCTAssertEqual(message, "model: claude-3-5-haiku-latest")
        } catch { XCTFail("\(error)") }
    }

    // MARK: OpenAI-style chat (OpenAI, OpenRouter, Groq, custom)

    func testOpenAIReasoningModelsGetNoTemperature() async throws {
        StubProtocol.replies = [.json(200, #"{"choices":[{"message":{"role":"assistant","content":" Clean. "},"finish_reason":"stop"}]}"#)]
        let result = try await client.generate("placeholder", system: "edit", settings: writing(.openAI, model: "gpt-6-luna"), apiKey: "test-key")
        XCTAssertEqual(result, "Clean.")
        let request = try XCTUnwrap(StubProtocol.requests.first)
        XCTAssertEqual(request.url?.absoluteString, "https://openai.test.invalid/chat/completions")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer test-key")
        let payload = body()
        XCTAssertNil(payload["temperature"])
        XCTAssertEqual(payload["model"] as? String, "gpt-6-luna")
        let messages = payload["messages"] as? [[String: String]]
        XCTAssertEqual(messages?.map { $0["role"] ?? "" }, ["system", "user"])
    }

    func testOlderChatModelsKeepTheLowTemperature() async throws {
        StubProtocol.replies = [.json(200, #"{"choices":[{"message":{"content":"Clean."}}]}"#)]
        _ = try await client.generate("placeholder", system: "edit", settings: writing(.groq, model: "openai/gpt-oss-120b"), apiKey: "test-key")
        XCTAssertEqual(body()["temperature"] as? Double, 0.15)
    }

    func testTemperatureRejectionRetriesOnceAtTheDefault() async throws {
        StubProtocol.replies = [
            .json(400, #"{"error":{"message":"Unsupported value: 'temperature' does not support 0.15 with this model.","type":"invalid_request_error","param":"temperature","code":"unsupported_value"}}"#),
            .json(200, #"{"choices":[{"message":{"content":"Clean."}}]}"#),
        ]
        let result = try await client.generate("placeholder", system: "edit",
                                                settings: writing(.custom, model: "local-model", base: "https://custom.test.invalid/v1"), apiKey: "test-key")
        XCTAssertEqual(result, "Clean.")
        XCTAssertEqual(StubProtocol.requests.count, 2)
        XCTAssertEqual(body(0)["temperature"] as? Double, 0.15)
        XCTAssertNil(body(1)["temperature"])
    }

    func testOtherBadRequestsAreNotRetried() async {
        StubProtocol.replies = [.json(400, #"{"error":{"message":"model not found"}}"#)]
        do {
            _ = try await client.generate("placeholder", system: "edit", settings: writing(.groq, model: "gone"), apiKey: "test-key")
            XCTFail("Expected an error")
        } catch {}
        XCTAssertEqual(StubProtocol.requests.count, 1)
    }

    func testOpenRouterSendsAttributionAndDropsTemperatureForNewClaude() async throws {
        StubProtocol.replies = [.json(200, #"{"choices":[{"message":{"content":"Clean."}}]}"#)]
        _ = try await client.generate("placeholder", system: "edit", settings: writing(.openRouter, model: "anthropic/claude-opus-4.7"), apiKey: "test-key")
        let request = try XCTUnwrap(StubProtocol.requests.first)
        XCTAssertEqual(request.value(forHTTPHeaderField: "X-Title"), "OpenScribe")
        XCTAssertEqual(request.value(forHTTPHeaderField: "HTTP-Referer"), "https://openscribe.local")
        XCTAssertNil(body()["temperature"])
    }

    func testChatRefusalsAndCutOffRepliesAreErrors() {
        XCTAssertThrowsError(try ProviderClient.chatCompletionText(Data(#"{"choices":[{"message":{"content":null,"refusal":"no"}}]}"#.utf8)))
        XCTAssertThrowsError(try ProviderClient.chatCompletionText(Data(#"{"choices":[{"message":{"content":"Half"},"finish_reason":"length"}]}"#.utf8)))
        XCTAssertThrowsError(try ProviderClient.chatCompletionText(Data(#"{"choices":[]}"#.utf8)))
    }

    // MARK: Google Gemini

    func testGeminiSendsTheKeyInAHeaderAndSkipsThoughts() async throws {
        StubProtocol.replies = [.json(200, #"""
        {"candidates":[{"content":{"role":"model","parts":[{"text":"thinking...","thought":true},{"text":"Clean "},{"text":"text.","thoughtSignature":"abc"}]},"finishReason":"STOP"}]}
        """#)]
        let settings = writing(.google, model: "gemini-3.6-flash", base: "https://google.test.invalid/v1beta")
        let result = try await client.generate("placeholder", system: "edit", settings: settings, apiKey: "test-key")
        XCTAssertEqual(result, "Clean text.")
        let request = try XCTUnwrap(StubProtocol.requests.first)
        XCTAssertEqual(request.url?.absoluteString, "https://google.test.invalid/v1beta/models/gemini-3.6-flash:generateContent")
        XCTAssertEqual(request.value(forHTTPHeaderField: "x-goog-api-key"), "test-key")
        XCTAssertFalse(request.url?.absoluteString.contains("test-key") ?? true, "The key must not be in the URL")
        let payload = body()
        XCTAssertNil(payload["generationConfig"])
        XCTAssertNotNil(payload["systemInstruction"])
        XCTAssertNotNil(payload["contents"])
    }

    func testGeminiBlockedPromptsAreErrors() {
        XCTAssertThrowsError(try ProviderClient.geminiText(Data(#"{"candidates":[{"content":{"parts":[{"text":"Half"}]},"finishReason":"SAFETY"}]}"#.utf8)))
        XCTAssertThrowsError(try ProviderClient.geminiText(Data(#"{"promptFeedback":{"blockReason":"SAFETY"}}"#.utf8))) {
            XCTAssertTrue($0.localizedDescription.contains("SAFETY"))
        }
        XCTAssertThrowsError(try ProviderClient.geminiText(Data(#"{"candidates":[{"content":{"parts":[{"text":"Half"}]},"finishReason":"MAX_TOKENS"}]}"#.utf8)))
    }

    func testMissingKeyFailsBeforeAnyRequest() async {
        do {
            _ = try await client.cleanMeetingTranscript("placeholder", settings: writing(.anthropic), apiKey: "  ")
            XCTFail("Expected an error")
        } catch {}
        XCTAssertTrue(StubProtocol.requests.isEmpty)
    }

    // MARK: Model lists

    func testAnthropicModelListToleratesAVersionedBase() async throws {
        StubProtocol.replies = [.json(200, #"{"data":[{"type":"model","id":"claude-haiku-5-5","display_name":"Claude Haiku 5.5"}],"has_more":false,"last_id":"claude-haiku-5-5"}"#)]
        let models = try await ProviderModelCatalog.fetch(purpose: .languageModel, providerID: "anthropic", title: "Anthropic",
                                                          endpoint: "https://anthropic.test.invalid/v1", apiKey: "test-key", session: session)
        XCTAssertEqual(models.map(\.id), ["claude-haiku-5-5"])
        let request = try XCTUnwrap(StubProtocol.requests.first)
        XCTAssertEqual(request.url?.path, "/v1/models")
        XCTAssertEqual(request.value(forHTTPHeaderField: "x-api-key"), "test-key")
        XCTAssertEqual(request.value(forHTTPHeaderField: "anthropic-version"), "2023-06-01")
    }

    func testRejectedKeysAreReportedAsRejected() async {
        StubProtocol.replies = [.json(401, #"{"type":"error","error":{"type":"authentication_error","message":"invalid x-api-key"}}"#)]
        do {
            _ = try await ProviderModelCatalog.fetch(purpose: .languageModel, providerID: "anthropic", title: "Anthropic",
                                                     endpoint: "https://anthropic.test.invalid", apiKey: "bad", session: session)
            XCTFail("Expected an error")
        } catch { XCTAssertEqual(error as? ProviderModelCatalog.CatalogError, .rejected("Anthropic")) }
    }

    func testGoogleModelListUsesTheHeaderKey() async throws {
        StubProtocol.replies = [.json(200, #"{"models":[{"name":"models/gemini-3.6-flash","supportedGenerationMethods":["generateContent"]}]}"#)]
        let models = try await ProviderModelCatalog.fetch(purpose: .languageModel, providerID: "google", title: "Google Gemini",
                                                          endpoint: "https://google.test.invalid/v1beta/", apiKey: "test-key", session: session)
        XCTAssertEqual(models.map(\.id), ["gemini-3.6-flash"])
        let request = try XCTUnwrap(StubProtocol.requests.first)
        XCTAssertEqual(request.url?.path, "/v1beta/models")
        XCTAssertEqual(request.value(forHTTPHeaderField: "x-goog-api-key"), "test-key")
    }

    // MARK: Speech

    private func speech(_ provider: SpeechProvider, model: String? = nil) -> AppSettings {
        var settings = AppSettings()
        settings.speechProvider = provider
        settings.speechBaseURL = "https://\(provider.rawValue.lowercased()).test.invalid/v1"
        settings.speechModel = model ?? provider.defaultModel
        settings.customVocabulary = ["Kenpath"]
        return settings
    }

    private func audioFile() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("openscribe-stub-\(UUID().uuidString).wav")
        try Data(repeating: 0, count: 64).write(to: url)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    func testOpenAIStyleTranscriptionPostsMultipart() async throws {
        for provider in [SpeechProvider.openAI, .groq, .mistral, .custom] {
            StubProtocol.reset()
            StubProtocol.replies = [.json(200, #"{"text":" heard "}"#)]
            let text = try await client.transcribe(audioFile: try audioFile(), settings: speech(provider, model: "test-model"), apiKey: "test-key")
            XCTAssertEqual(text, "heard", provider.rawValue)
            let request = try XCTUnwrap(StubProtocol.requests.first)
            XCTAssertEqual(request.url?.path, "/v1/audio/transcriptions", provider.rawValue)
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer test-key")
            XCTAssertTrue(request.value(forHTTPHeaderField: "Content-Type")?.hasPrefix("multipart/form-data; boundary=") ?? false)
        }
    }

    func testOpenRouterTranscriptionWithHintsSendsJSON() async throws {
        StubProtocol.replies = [.json(200, #"{"text":"heard"}"#)]
        _ = try await client.transcribe(audioFile: try audioFile(), settings: speech(.openRouter), apiKey: "test-key")
        let request = try XCTUnwrap(StubProtocol.requests.first)
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer test-key")
        let payload = body()
        XCTAssertEqual(payload["model"] as? String, SpeechProvider.openRouter.defaultModel)
        XCTAssertEqual((payload["input_audio"] as? [String: Any])?["format"] as? String, "wav")
        let options = (payload["provider"] as? [String: Any])?["options"] as? [String: Any]
        XCTAssertEqual((options?["mistral"] as? [String: Any])?["context_bias"] as? String, "Kenpath")
    }

    func testDeepgramUsesTokenAuthAndKeyTerms() async throws {
        StubProtocol.replies = [.json(200, #"{"results":{"channels":[{"alternatives":[{"transcript":"heard"}]}]}}"#)]
        let text = try await client.transcribe(audioFile: try audioFile(), settings: speech(.deepgram), apiKey: "test-key")
        XCTAssertEqual(text, "heard")
        let request = try XCTUnwrap(StubProtocol.requests.first)
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Token test-key")
        let items = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?.queryItems ?? []
        XCTAssertTrue(items.contains(URLQueryItem(name: "model", value: "nova-3")))
        XCTAssertTrue(items.contains(URLQueryItem(name: "keyterm", value: "Kenpath")))
    }

    func testDeepgramWordTimesFollowTheText() async throws {
        StubProtocol.replies = [.json(200, #"{"results":{"channels":[{"alternatives":[{"transcript":"It cost $5 million.","words":[{"word":"it","punctuated_word":"It","start":0.5},{"word":"cost","punctuated_word":"cost","start":0.812},{"word":"five million","punctuated_word":"$5 million.","start":1.2}]}]}]}}"#)]
        let heard = try await client.hearReliably(audioFile: try audioFile(), settings: speech(.deepgram), apiKey: "test-key")
        XCTAssertEqual(heard.text, "It cost $5 million.")
        XCTAssertEqual(heard.starts(for: heard.text), [0.5, 0.81, 1.2, 1.2])
        XCTAssertEqual(heard.starts(for: "It costs $5 million."), [0.5, 0.81, 1.2, 1.2], "A corrected word keeps its time")
        XCTAssertNil(heard.starts(for: "Something else entirely was written"))
        XCTAssertNil(ProviderClient.Heard(text: "No times").starts(for: "No times"))
        StubProtocol.replies = [.json(200, #"{"results":{"channels":[{"alternatives":[{"transcript":"Ready? Secret plan.","words":[{"word":"Ready?","start":0},{"word":"Secret"},{"word":"plan.","start":8}]}]}]}}"#)]
        let partial = try await client.hearReliably(audioFile: try audioFile(), settings: speech(.deepgram), apiKey: "test-key")
        XCTAssertNil(partial.starts(for: partial.text), "a word without a time would be looked for in the wrong place")
    }

    func testAssemblyAIUploadsCreatesAndPolls() async throws {
        StubProtocol.replies = [
            .json(200, #"{"upload_url":"https://assemblyai.test.invalid/upload/1"}"#),
            .json(200, #"{"id":"job-1","status":"queued"}"#),
            .json(200, #"{"id":"job-1","status":"completed","text":"heard"}"#),
        ]
        let text = try await client.transcribe(audioFile: try audioFile(), settings: speech(.assemblyAI), apiKey: "test-key")
        XCTAssertEqual(text, "heard")
        XCTAssertEqual(StubProtocol.requests.map { $0.url?.path ?? "" }, ["/v1/upload", "/v1/transcript", "/v1/transcript/job-1"])
        XCTAssertTrue(StubProtocol.requests.allSatisfy { $0.value(forHTTPHeaderField: "Authorization") == "test-key" })
        let job = body(1)
        XCTAssertEqual(job["speech_model"] as? String, "best")
        XCTAssertEqual(job["word_boost"] as? [String], ["Kenpath"])
    }

    func testSpeechKeyCheckMapsStatuses() async {
        StubProtocol.replies = [.json(401, "{}"), .json(200, "{}")]
        let rejected = await client.verify(settings: speech(.deepgram), key: "bad")
        XCTAssertEqual(rejected, .unauthorized(status: 401))
        let accepted = await client.verify(settings: speech(.openAI), key: "good")
        XCTAssertEqual(accepted, .ok)
        XCTAssertEqual(StubProtocol.requests.map { $0.url?.path ?? "" }, ["/v1/projects", "/v1/models"])
    }
}

/// Answers each request with the next canned reply, recording what was sent.
private final class StubProtocol: URLProtocol {
    struct Reply { let status: Int; let body: Data
        static func json(_ status: Int, _ text: String) -> Reply { Reply(status: status, body: Data(text.utf8)) }
    }
    private static let lock = NSLock()
    nonisolated(unsafe) private static var _replies: [Reply] = []
    nonisolated(unsafe) private static var _requests: [URLRequest] = []

    static var replies: [Reply] {
        get { lock.lock(); defer { lock.unlock() }; return _replies }
        set { lock.lock(); _replies = newValue; lock.unlock() }
    }
    static var requests: [URLRequest] { lock.lock(); defer { lock.unlock() }; return _requests }
    static func reset() { lock.lock(); _replies = []; _requests = []; recorded = [:]; lock.unlock() }

    nonisolated(unsafe) private static var recorded: [Int: Data] = [:]
    /// The body as sent: URLSession hands protocols a stream rather than `httpBody`.
    static func body(at index: Int) -> Data {
        lock.lock(); defer { lock.unlock() }
        return recorded[index] ?? Data()
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        var data = request.httpBody ?? Data()
        if data.isEmpty, let stream = request.httpBodyStream {
            stream.open()
            var buffer = [UInt8](repeating: 0, count: 16 * 1024)
            while stream.hasBytesAvailable {
                let count = stream.read(&buffer, maxLength: buffer.count)
                if count <= 0 { break }
                data.append(buffer, count: count)
            }
            stream.close()
        }
        Self.lock.lock()
        Self._requests.append(request)
        Self.recorded[Self._requests.count - 1] = data
        let reply = Self._replies.isEmpty ? Reply.json(500, #"{"error":{"message":"no stub"}}"#) : Self._replies.removeFirst()
        Self.lock.unlock()
        let response = HTTPURLResponse(url: request.url!, statusCode: reply.status, httpVersion: "HTTP/1.1",
                                       headerFields: ["Content-Type": "application/json"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: reply.body)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
