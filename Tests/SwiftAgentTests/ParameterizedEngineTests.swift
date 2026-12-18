import Foundation
import Testing
@testable import SwiftAgentKit

@Suite("Engine Utilities") struct ParameterizedEngineTests {
    @Test(
        "Sensitive environment keys are detected",
        arguments: [
            ("OPENAI_API_KEY", true), ("ANTHROPIC_API_KEY", true), ("GEMINI_API_KEY", true), ("AWS_SECRET_ACCESS_KEY", true),
            ("GH_TOKEN", true), ("DATABASE_URL", true), ("MY_SERVICE_PASSWORD", true), ("PATH", false), ("HOME", false),
            ("SWIFT_AGENT_INTEGRATION_TESTS", false),
        ]) func sensitiveEnvironmentKeys(key: String, expected: Bool)
    { #expect(Sandbox.isSensitiveEnvironmentKey(key) == expected) }

    @Test(
        "OpenAI HTTP 400 stream_options retry heuristic",
        arguments: [
            ("OpenAI HTTP 400: Unknown parameter: stream_options", true), ("OpenAI HTTP 400: extra_forbidden", true),
            ("OpenAI HTTP 400: unrecognized field", true), ("OpenAI HTTP 400: model does not exist", false),
            ("OpenAI HTTP 429: stream_options", false),
        ]) func openAIStreamOptionsRetryHeuristic(message: String, expected: Bool)
    { #expect(OpenAIAdapter.shouldRetryWithoutStreamOptions(for: AgentError.message(message)) == expected) }

    @Test("Token usage summary formats cached and uncached counts") func tokenUsageFormatting() {
        let plain = TokenUsage(inputTokens: 100, outputTokens: 25, turns: 2)
        #expect(plain.formattedSummary == "2 turn(s), 100 input / 25 output tokens")
        let cached = TokenUsage(inputTokens: 1000, outputTokens: 200, turns: 4, cachedInputTokens: 750)
        #expect(cached.formattedSummary == "4 turn(s), 1000 input (750 cached) / 200 output tokens")
    }

    @Test("Endpoint URL resolution preserves query parameters") func endpointURLResolution() throws {
        let base = try HTTPTransport.validateBaseURL("https://generativelanguage.googleapis.com/v1beta", provider: "Gemini")
        let resolved = try HTTPTransport.resolveEndpointURL(
            base: base, endpoint: "models/gemini-2.5-pro:streamGenerateContent?alt=sse")
        #expect(
            resolved.absoluteString
                == "https://generativelanguage.googleapis.com/v1beta/models/gemini-2.5-pro:streamGenerateContent?alt=sse")
    }
}
