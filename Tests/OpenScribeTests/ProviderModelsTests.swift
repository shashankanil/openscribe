import XCTest
@testable import OpenScribe

/// Each provider's model list format, and the filters that keep transcription and writing models apart.
final class ProviderModelsTests: XCTestCase {
    private func json(_ text: String) -> Data { Data(text.utf8) }

    func testOpenAIStyleListsAreSplitByPurpose() throws {
        let body = json(#"{"data":[{"id":"gpt-4o-mini"},{"id":"whisper-1"},{"id":"gpt-4o-mini-transcribe"},{"id":"text-embedding-3-small"},{"id":"tts-1"},{"id":"dall-e-3"},{"id":"gpt-5"}]}"#)
        XCTAssertEqual(try ProviderModelCatalog.parseOpenAIStyle(body, purpose: .speech, providerID: "openAI", title: "OpenAI").map(\.id),
                       ["gpt-4o-mini-transcribe", "whisper-1"])
        XCTAssertEqual(try ProviderModelCatalog.parseOpenAIStyle(body, purpose: .languageModel, providerID: "openAI", title: "OpenAI").map(\.id),
                       ["gpt-4o-mini", "gpt-5"])
    }

    func testCustomServersShowEverythingWhenNothingMatches() throws {
        let body = json(#"{"data":[{"id":"my-local-asr"},{"id":"another"}]}"#)
        XCTAssertEqual(try ProviderModelCatalog.parseOpenAIStyle(body, purpose: .speech, providerID: "custom", title: "Custom").map(\.id),
                       ["another", "my-local-asr"])
        XCTAssertEqual(try ProviderModelCatalog.parseOpenAIStyle(body, purpose: .speech, providerID: "groq", title: "Groq"), [])
    }

    func testOpenRouterFiltersByModality() throws {
        let body = json(#"""
        {"data":[
          {"id":"mistralai/voxtral-mini-transcribe","name":"Voxtral Mini","architecture":{"input_modalities":["audio"],"output_modalities":["text"]}},
          {"id":"openai/gpt-5","name":"GPT-5","architecture":{"input_modalities":["text","image"],"output_modalities":["text"]}},
          {"id":"some/image-gen","architecture":{"input_modalities":["text"],"output_modalities":["image"]}}
        ]}
        """#)
        // Transcription lists arrive pre-filtered by `output_modalities=transcription`, so all are kept.
        let transcription = json(#"{"data":[{"id":"mistralai/voxtral-mini-transcribe","name":"Voxtral Mini","architecture":{"input_modalities":["audio"],"output_modalities":["transcription"]}}]}"#)
        XCTAssertEqual(try ProviderModelCatalog.parseOpenRouter(transcription, purpose: .speech, title: "OpenRouter"),
                       [ProviderModel(id: "mistralai/voxtral-mini-transcribe", name: "Voxtral Mini")])
        XCTAssertEqual(try ProviderModelCatalog.parseOpenRouter(body, purpose: .languageModel, title: "OpenRouter").map(\.id), ["openai/gpt-5"])
    }

    func testDeepgramOffersFamiliesAndVariants() throws {
        let body = json(#"{"stt":[{"name":"general","canonical_name":"nova-3-general","architecture":"nova-3"},{"name":"medical","canonical_name":"nova-3-medical","architecture":"nova-3"},{"canonical_name":"nova-2-general","architecture":"nova-2"}],"tts":[]}"#)
        XCTAssertEqual(try ProviderModelCatalog.parseDeepgram(body, title: "Deepgram").map(\.id),
                       ["nova-2", "nova-2-general", "nova-3", "nova-3-general", "nova-3-medical"])
    }

    func testAnthropicPagesKeepDisplayNames() throws {
        let body = json(#"{"data":[{"type":"model","id":"claude-opus-5-5","display_name":"Claude Opus 5.5","created_at":"2026-10-01T00:00:00Z"}],"has_more":true,"first_id":"claude-opus-5-5","last_id":"claude-opus-5-5"}"#)
        let page = try ProviderModelCatalog.parseAnthropicPage(body, title: "Anthropic")
        XCTAssertEqual(page.models, [ProviderModel(id: "claude-opus-5-5", name: "Claude Opus 5.5")])
        XCTAssertTrue(page.hasMore)
        XCTAssertEqual(page.lastID, "claude-opus-5-5")
    }

    func testGoogleKeepsGeminiChatModels() throws {
        let body = json(#"""
        {"models":[
          {"name":"models/gemini-2.5-flash","displayName":"Gemini 2.5 Flash","supportedGenerationMethods":["generateContent","countTokens"]},
          {"name":"models/text-embedding-004","supportedGenerationMethods":["embedContent"]},
          {"name":"models/gemini-embedding-001","supportedGenerationMethods":["embedContent"]}
        ],"nextPageToken":""}
        """#)
        let page = try ProviderModelCatalog.parseGooglePage(body, title: "Google")
        XCTAssertEqual(page.models, [ProviderModel(id: "gemini-2.5-flash", name: "Gemini 2.5 Flash")])
        XCTAssertNil(page.nextPageToken, "An empty token means the last page")
    }

    func testUnreadableListsSayWhichProvider() {
        XCTAssertThrowsError(try ProviderModelCatalog.parseOpenAIStyle(json("<html>"), purpose: .speech, providerID: "groq", title: "Groq")) {
            XCTAssertEqual($0 as? ProviderModelCatalog.CatalogError, .unreadable("Groq"))
        }
    }

    // MARK: Model rules and saved settings

    func testClaudeVersionsParseEveryIDStyle() {
        XCTAssertEqual(LanguageModelRules.claudeVersion("claude-opus-4-5-20251101"), .init(family: "opus", major: 4, minor: 5))
        XCTAssertEqual(LanguageModelRules.claudeVersion("claude-haiku-5-5"), .init(family: "haiku", major: 5, minor: 5))
        XCTAssertEqual(LanguageModelRules.claudeVersion("claude-opus-4-20250514"), .init(family: "opus", major: 4, minor: 0))
        XCTAssertEqual(LanguageModelRules.claudeVersion("anthropic/claude-sonnet-4.6"), .init(family: "sonnet", major: 4, minor: 6))
        XCTAssertEqual(LanguageModelRules.claudeVersion("claude-fable-5"), .init(family: "fable", major: 5, minor: 0))
        XCTAssertNil(LanguageModelRules.claudeVersion("claude-3-5-haiku-latest"))
        XCTAssertNil(LanguageModelRules.claudeVersion("gpt-6-luna"))
    }

    func testTemperatureIsLeftOutOnlyForModelsThatRejectIt() {
        for model in ["gpt-6-luna", "gpt-5.6-luna", "openai/gpt-5", "o3-mini", "o4-mini", "anthropic/claude-opus-4.7", "claude-sonnet-5-5"] {
            XCTAssertFalse(LanguageModelRules.acceptsTemperature(model), model)
        }
        for model in ["gpt-4o-mini", "gpt-4.1", "openai/gpt-oss-120b", "llama-3.3-70b-versatile", "google/gemini-3.5-flash-lite",
                      "anthropic/claude-sonnet-4.6", "local-model", "mistralai/mistral-small"] {
            XCTAssertTrue(LanguageModelRules.acceptsTemperature(model), model)
        }
    }

    func testVersionedBasesAreTrimmedForProvidersThatAddTheirOwnVersion() {
        XCTAssertEqual(LanguageModelRules.apiRoot("https://api.anthropic.com/v1/", provider: .anthropic), "https://api.anthropic.com")
        XCTAssertEqual(LanguageModelRules.apiRoot("https://api.anthropic.com", provider: .anthropic), "https://api.anthropic.com")
        XCTAssertEqual(LanguageModelRules.apiRoot("https://generativelanguage.googleapis.com/v1beta", provider: .google),
                       "https://generativelanguage.googleapis.com")
        XCTAssertEqual(LanguageModelRules.apiRoot("https://api.openai.com/v1", provider: .openAI), "https://api.openai.com/v1")
    }

    func testBuiltInDefaultsAreCurrent() {
        for provider in LanguageModelProvider.allCases {
            XCTAssertNil(LanguageModelRules.replacement(forRetired: provider.defaultModel, provider: provider), provider.rawValue)
        }
        XCTAssertEqual(LanguageModelProvider.anthropic.defaultModel, "claude-haiku-5-5")
        XCTAssertEqual(LanguageModelProvider.google.defaultModel, "gemini-3.8-flash")
        XCTAssertEqual(LanguageModelProvider.groq.defaultModel, "openai/gpt-oss-120b")
        XCTAssertEqual(LanguageModelProvider.openAI.defaultModel, "gpt-6-luna")
        var draft = ProviderConnectionDraft(purpose: .languageModel, settings: AppSettings())
        draft.select("anthropic")
        XCTAssertEqual(draft.model, "claude-haiku-5-5")
        XCTAssertEqual(draft.endpoint, "https://api.anthropic.com")
    }

    private func decode(_ fields: String) throws -> AppSettings {
        try JSONDecoder().decode(AppSettings.self, from: Data("{\(fields)}".utf8))
    }

    func testSavedRetiredModelsMoveToCurrentOnes() throws {
        let anthropic = try decode(#""languageModelProvider":"anthropic","languageModelBaseURL":"https://api.anthropic.com","languageModel":"claude-3-5-haiku-latest","correctionModel":"claude-sonnet-4-20250514""#)
        XCTAssertEqual(anthropic.languageModel, "claude-haiku-5-5")
        XCTAssertEqual(anthropic.correctionModel, "claude-sonnet-5-5")
        XCTAssertEqual(try decode(#""languageModelProvider":"anthropic","languageModel":"claude-3-opus-latest""#).languageModel, "claude-opus-5-5")
        XCTAssertEqual(try decode(#""languageModelProvider":"google","languageModel":"gemini-2.0-flash""#).languageModel, "gemini-3.8-flash")
        XCTAssertEqual(try decode(#""languageModelProvider":"groq","languageModel":"llama-3.3-70b-versatile""#).languageModel, "openai/gpt-oss-120b")
        XCTAssertEqual(try decode(#""languageModelProvider":"groq","languageModel":"llama-3.1-8b-instant""#).languageModel, "openai/gpt-oss-20b")
    }

    func testWorkingAndCustomChoicesAreKept() throws {
        XCTAssertEqual(try decode(#""languageModelProvider":"anthropic","languageModel":"claude-haiku-4-5""#).languageModel, "claude-haiku-4-5")
        XCTAssertEqual(try decode(#""languageModelProvider":"openAI","languageModel":"gpt-4o-mini""#).languageModel, "gpt-4o-mini")
        XCTAssertEqual(try decode(#""languageModelProvider":"custom","languageModel":"claude-3-5-haiku-latest""#).languageModel, "claude-3-5-haiku-latest")
        XCTAssertEqual(try decode(#""languageModelProvider":"openRouter","languageModel":"anthropic/claude-3.5-haiku""#).languageModel, "anthropic/claude-3.5-haiku")
        XCTAssertEqual(try decode(#""languageModelProvider":"anthropic","languageModel":"claude-opus-5-5""#).correctionModel, "")
    }

    func testMigratingAModelKeepsTheSavedKeyReachable() throws {
        let saved = try decode(#""languageModelProvider":"anthropic","languageModelBaseURL":"https://api.anthropic.com","languageModel":"claude-3-5-haiku-latest""#)
        var before = saved
        before.languageModel = "claude-3-5-haiku-latest"
        // Keys are scoped by provider, endpoint and purpose, never by model, so the migrated settings find the same key.
        XCTAssertEqual(CredentialScope(.languageModel, settings: saved).account, CredentialScope(.languageModel, settings: before).account)
    }
}
