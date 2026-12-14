import XCTest
@testable import SwiftAgentKit

#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif

final class OllamaHTTPTests: XCTestCase {
    override func tearDown() {
        MockURLProtocol.handler = nil
        CLISignals.requested = 0
        super.tearDown()
    }

    func testLANEndpointAndJSONRequest() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockURLProtocol.self]
        MockURLProtocol.handler = { request, client, stub in
            XCTAssertEqual(request.url?.absoluteString, "http://192.168.1.50:11434/api/show")
            XCTAssertEqual(request.httpMethod, "POST")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Content-Type"), "application/json")
            let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            client.urlProtocol(stub, didReceive: response, cacheStoragePolicy: .notAllowed)
            client.urlProtocol(stub, didLoad: Data("{\"capabilities\":[\"tools\"]}".utf8))
            client.urlProtocolDidFinishLoading(stub)
        }
        let response = try await HTTPTransport.post(
            provider: "Ollama", host: "http://192.168.1.50:11434", endpoint: "api/show", body: ["model": "fixture"], timeout: 2,
            configuration: config, maxRetries: 0)
        XCTAssertEqual(response["capabilities"] as? [String], ["tools"])
    }

    func testHTTPErrorsUseProviderNameAndDoNotRetryClientErrors() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockURLProtocol.self]
        for (status, body) in [(404, "{\"error\":\"model not found\"}"), (200, "Service is running"), (200, "[]")] {
            final class Counter: @unchecked Sendable { var value = 0 }
            let calls = Counter()
            MockURLProtocol.handler = { request, client, stub in
                calls.value += 1
                client.urlProtocol(
                    stub,
                    didReceive: HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!,
                    cacheStoragePolicy: .notAllowed)
                client.urlProtocol(stub, didLoad: Data(body.utf8))
                client.urlProtocolDidFinishLoading(stub)
            }
            await assertThrowsAsync {
                try await HTTPTransport.post(
                    provider: "OpenAI", host: "http://localhost:8080/v1", endpoint: "chat/completions", body: [:], timeout: 2,
                    configuration: config, maxRetries: 2, baseDelay: 0.01)
            } verify: { error in
                let message = String(describing: error)
                XCTAssertTrue(message.contains("OpenAI"), message)
                XCTAssertFalse(message.contains("Ollama"), message)
            }
            XCTAssertEqual(calls.value, 1)
        }
    }

    func testTransient429And503ResponsesRetryWithBackoff() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockURLProtocol.self]
        final class Counter: @unchecked Sendable { var value = 0 }
        let attempts = Counter()
        MockURLProtocol.handler = { request, client, stub in
            attempts.value += 1
            if attempts.value < 3 {
                let status = attempts.value == 1 ? 429 : 503
                let headers = attempts.value == 1 ? ["Retry-After": "0"] : nil
                client.urlProtocol(
                    stub,
                    didReceive: HTTPURLResponse(
                        url: request.url!, statusCode: status, httpVersion: nil, headerFields: headers)!,
                    cacheStoragePolicy: .notAllowed)
                client.urlProtocol(stub, didLoad: Data("{\"error\":\"busy\"}".utf8))
                client.urlProtocolDidFinishLoading(stub)
                return
            }
            client.urlProtocol(
                stub, didReceive: HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!,
                cacheStoragePolicy: .notAllowed)
            client.urlProtocol(stub, didLoad: Data("{\"ok\":true}".utf8))
            client.urlProtocolDidFinishLoading(stub)
        }
        let result = try await HTTPTransport.post(
            provider: "OpenAI", host: "http://127.0.0.1:8080/v1", endpoint: "chat/completions", body: [:], timeout: 5,
            configuration: config, maxRetries: 3, baseDelay: 0.01)
        XCTAssertEqual(attempts.value, 3)
        XCTAssertEqual(result["ok"] as? Bool, true)
    }

    func testStalledRequestsRespectTimeoutAndCancellation() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockURLProtocol.self]
        MockURLProtocol.handler = { _, _, _ in }
        let start = ProcessInfo.processInfo.systemUptime
        await assertThrowsAsync {
            try await HTTPTransport.post(
                provider: "Ollama", host: "http://localhost:11434", endpoint: "api/chat", body: [:], timeout: 0.1,
                configuration: config, maxRetries: 0)
        }
        XCTAssertLessThan(ProcessInfo.processInfo.systemUptime - start, 2)
        let cancelStart = ProcessInfo.processInfo.systemUptime
        let task = Task<Void, Error> {
            _ = try await HTTPTransport.post(
                provider: "Ollama", host: "http://localhost:11434", endpoint: "api/chat", body: [:], timeout: 10,
                configuration: config, maxRetries: 0)
        }
        try await Task.sleep(nanoseconds: 50_000_000)
        task.cancel()
        await assertThrowsAsync { try await task.value }
        XCTAssertLessThan(ProcessInfo.processInfo.systemUptime - cancelStart, 2)
    }

    func testPostNDJSONStreamAccumulatesChunksToolCallsAndUsage() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockURLProtocol.self]
        MockURLProtocol.handler = { request, client, stub in
            XCTAssertEqual(request.url?.absoluteString, "http://127.0.0.1:11434/api/chat")
            let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            client.urlProtocol(stub, didReceive: response, cacheStoragePolicy: .notAllowed)
            let chunks = [
                #"{"done":false,"message":{"role":"assistant","thinking":"Think ","content":"Hello "}}"# + "\n",
                #"{"done":false,"message":{"role":"assistant","content":"world","tool_calls":[{"function":{"name":"list_files","arguments":{}}}]}}"#
                    + "\n",
                #"{"done":true,"prompt_eval_count":120,"eval_count":45,"message":{"role":"assistant","content":"!"}}"# + "\n",
            ]
            for chunk in chunks { client.urlProtocol(stub, didLoad: Data(chunk.utf8)) }
            client.urlProtocolDidFinishLoading(stub)
        }
        let result = try await HTTPTransport.postNDJSONStream(
            provider: "Ollama", host: "http://127.0.0.1:11434", endpoint: "api/chat", body: ["stream": true], timeout: 5,
            configuration: config, maxRetries: 0)
        XCTAssertEqual(result["done"] as? Bool, true)
        XCTAssertEqual(result["prompt_eval_count"] as? Int, 120)
        XCTAssertEqual(result["eval_count"] as? Int, 45)
        let message = try XCTUnwrap(result["message"] as? [String: Any])
        XCTAssertEqual(message["content"] as? String, "Hello world!")
        XCTAssertEqual(message["thinking"] as? String, "Think ")
        XCTAssertEqual((message["tool_calls"] as? [[String: Any]])?.count, 1)
    }

    func testPostOpenAISSEStreamAccumulatesContentToolCallDeltasAndUsage() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockURLProtocol.self]
        MockURLProtocol.handler = { request, client, stub in
            XCTAssertEqual(request.url?.absoluteString, "http://127.0.0.1:8080/v1/chat/completions")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Accept"), "text/event-stream")
            let response = HTTPURLResponse(
                url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "text/event-stream"])!
            client.urlProtocol(stub, didReceive: response, cacheStoragePolicy: .notAllowed)
            let chunks = [
                "data: " + #"{"choices":[{"delta":{"content":"Inspecting "}}]}"# + "\n\n",
                "data: "
                    + #"{"choices":[{"delta":{"content":"file","tool_calls":[{"index":0,"id":"call_42","type":"function","function":{"name":"read_","arguments":"{\"path\":"}}]}}]}"#
                    + "\n\n",
                "data: "
                    + #"{"choices":[{"delta":{"tool_calls":[{"index":0,"function":{"name":"file","arguments":"\"value.txt\"}"}}]}}]}"#
                    + "\n\n", "data: " + #"{"choices":[],"usage":{"prompt_tokens":210,"completion_tokens":34}}"# + "\n\n",
                "data: [DONE]\n\n",
            ]
            for chunk in chunks { client.urlProtocol(stub, didLoad: Data(chunk.utf8)) }
            client.urlProtocolDidFinishLoading(stub)
        }
        let result = try await HTTPTransport.postOpenAISSEStream(
            provider: "OpenAI", host: "http://127.0.0.1:8080/v1", endpoint: "chat/completions", body: ["stream": true],
            timeout: 5, configuration: config, maxRetries: 0)
        let choices = try XCTUnwrap(result["choices"] as? [[String: Any]])
        let message = try XCTUnwrap(choices.first?["message"] as? [String: Any])
        XCTAssertEqual(message["content"] as? String, "Inspecting file")
        let calls = try XCTUnwrap(message["tool_calls"] as? [[String: Any]])
        XCTAssertEqual(calls.count, 1)
        XCTAssertEqual(calls[0]["id"] as? String, "call_42")
        let fn = try XCTUnwrap(calls[0]["function"] as? [String: Any])
        XCTAssertEqual(fn["name"] as? String, "read_file")
        XCTAssertEqual(fn["arguments"] as? String, #"{"path":"value.txt"}"#)
        let usage = try XCTUnwrap(result["usage"] as? [String: Any])
        XCTAssertEqual(usage["prompt_tokens"] as? Int, 210)
        XCTAssertEqual(usage["completion_tokens"] as? Int, 34)
    }

    func testNullErrorFieldsAreIgnoredAcrossJSONAndStreamingResponses() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockURLProtocol.self]

        MockURLProtocol.handler = { request, client, stub in
            client.urlProtocol(
                stub, didReceive: HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!,
                cacheStoragePolicy: .notAllowed)
            client.urlProtocol(stub, didLoad: Data(#"{"ok":true,"error":null}"#.utf8))
            client.urlProtocolDidFinishLoading(stub)
        }
        let jsonResult = try await HTTPTransport.post(
            provider: "Ollama", host: "http://127.0.0.1:11434", endpoint: "api/show", body: [:], timeout: 2,
            configuration: config, maxRetries: 0)
        XCTAssertEqual(jsonResult["ok"] as? Bool, true)

        MockURLProtocol.handler = { request, client, stub in
            client.urlProtocol(
                stub, didReceive: HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!,
                cacheStoragePolicy: .notAllowed)
            let chunk = #"{"done":true,"error":null,"message":{"role":"assistant","content":"ok"}}"# + "\n"
            client.urlProtocol(stub, didLoad: Data(chunk.utf8))
            client.urlProtocolDidFinishLoading(stub)
        }
        let ndjsonResult = try await HTTPTransport.postNDJSONStream(
            provider: "Ollama", host: "http://127.0.0.1:11434", endpoint: "api/chat", body: ["stream": true], timeout: 2,
            configuration: config, maxRetries: 0)
        XCTAssertEqual((ndjsonResult["message"] as? [String: Any])?["content"] as? String, "ok")

        MockURLProtocol.handler = { request, client, stub in
            let response = HTTPURLResponse(
                url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "text/event-stream"])!
            client.urlProtocol(stub, didReceive: response, cacheStoragePolicy: .notAllowed)
            let body = "data: " + #"{"error":null,"choices":[{"delta":{"content":"ok"}}]}"# + "\n\ndata: [DONE]\n\n"
            client.urlProtocol(stub, didLoad: Data(body.utf8))
            client.urlProtocolDidFinishLoading(stub)
        }
        let sseResult = try await HTTPTransport.postOpenAISSEStream(
            provider: "OpenAI", host: "http://127.0.0.1:8080/v1", endpoint: "chat/completions", body: ["stream": true],
            timeout: 2, configuration: config, maxRetries: 0)
        let sseChoices = try XCTUnwrap(sseResult["choices"] as? [[String: Any]])
        XCTAssertEqual((sseChoices.first?["message"] as? [String: Any])?["content"] as? String, "ok")

        MockURLProtocol.handler = { request, client, stub in
            let response = HTTPURLResponse(
                url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!
            client.urlProtocol(stub, didReceive: response, cacheStoragePolicy: .notAllowed)
            let body = #"{"error":null,"choices":[{"message":{"role":"assistant","content":"ok","tool_calls":null}}]}"#
            client.urlProtocol(stub, didLoad: Data(body.utf8))
            client.urlProtocolDidFinishLoading(stub)
        }
        let fallbackResult = try await HTTPTransport.postOpenAISSEStream(
            provider: "OpenAI", host: "http://127.0.0.1:8080/v1", endpoint: "chat/completions", body: ["stream": true],
            timeout: 2, configuration: config, maxRetries: 0)
        let fallbackChoices = try XCTUnwrap(fallbackResult["choices"] as? [[String: Any]])
        XCTAssertEqual((fallbackChoices.first?["message"] as? [String: Any])?["content"] as? String, "ok")
    }
}

private final class MockURLProtocol: URLProtocol {
    nonisolated(unsafe) static var handler: ((URLRequest, URLProtocolClient, MockURLProtocol) -> Void)?
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() { if let client { Self.handler?(request, client, self) } }
    override func stopLoading() {}
}
