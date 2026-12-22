import Synchronization
import XCTest
@testable import SwiftAgentKit

#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif

final class OllamaHTTPTests: XCTestCase {
    func testLANEndpointAndJSONRequest() async throws {
        try await MockURLProtocol.withSession { request, client, stub in
            XCTAssertEqual(request.url?.absoluteString, "http://192.168.1.50:11434/api/show")
            XCTAssertEqual(request.httpMethod, "POST")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Content-Type"), "application/json")
            let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            client.urlProtocol(stub, didReceive: response, cacheStoragePolicy: .notAllowed)
            client.urlProtocol(stub, didLoad: Data("{\"capabilities\":[\"tools\"]}".utf8))
            client.urlProtocolDidFinishLoading(stub)
        } body: { mock in
            let response = try await HTTPTransport.post(
                provider: "Ollama", host: "http://192.168.1.50:11434", endpoint: "api/show", body: ["model": "fixture"],
                timeout: 2, configuration: mock.makeConfiguration(), maxRetries: 0)
            XCTAssertEqual(response["capabilities"]?.arrayValue?.compactMap(\.stringValue), ["tools"])
        }
    }

    func testHTTPErrorsUseProviderNameAndDoNotRetryClientErrors() async throws {
        for (status, body) in [(404, "{\"error\":\"model not found\"}"), (200, "Service is running"), (200, "[]")] {
            let calls = Mutex(0)
            try await MockURLProtocol.withSession { request, client, stub in
                calls.withLock { $0 += 1 }
                client.urlProtocol(
                    stub,
                    didReceive: HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!,
                    cacheStoragePolicy: .notAllowed)
                client.urlProtocol(stub, didLoad: Data(body.utf8))
                client.urlProtocolDidFinishLoading(stub)
            } body: { mock in
                await assertThrowsAsync {
                    try await HTTPTransport.post(
                        provider: "OpenAI", host: "http://localhost:8080/v1", endpoint: "chat/completions", body: [:],
                        timeout: 2, configuration: mock.makeConfiguration(), maxRetries: 2, baseDelay: 0.01)
                } verify: { error in
                    let message = String(describing: error)
                    XCTAssertTrue(message.contains("OpenAI"), message)
                    XCTAssertFalse(message.contains("Ollama"), message)
                }
            }
            XCTAssertEqual(calls.withLock { $0 }, 1)
        }
    }

    func testTransient429And503ResponsesRetryWithBackoff() async throws {
        let attempts = Mutex(0)
        try await MockURLProtocol.withSession { request, client, stub in
            let current = attempts.withLock { count -> Int in
                count += 1
                return count
            }
            if current < 3 {
                let status = current == 1 ? 429 : 503
                let headers = current == 1 ? ["Retry-After": "0"] : nil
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
        } body: { mock in
            let result = try await HTTPTransport.post(
                provider: "OpenAI", host: "http://127.0.0.1:8080/v1", endpoint: "chat/completions", body: [:], timeout: 5,
                configuration: mock.makeConfiguration(), maxRetries: 3, baseDelay: 0.01)
            XCTAssertEqual(attempts.withLock { $0 }, 3)
            XCTAssertEqual(result["ok"]?.boolValue, true)
        }
    }

    func testStalledRequestsRespectTimeoutAndCancellation() async throws {
        try await MockURLProtocol.withSession { _, _, _ in
        } body: { mock in
            let start = ProcessInfo.processInfo.systemUptime
            await assertThrowsAsync {
                try await HTTPTransport.post(
                    provider: "Ollama", host: "http://localhost:11434", endpoint: "api/chat", body: [:], timeout: 0.1,
                    configuration: mock.makeConfiguration(), maxRetries: 0)
            }
            XCTAssertLessThan(ProcessInfo.processInfo.systemUptime - start, 2)
            let cancelStart = ProcessInfo.processInfo.systemUptime
            let task = Task<Void, Error> {
                _ = try await HTTPTransport.post(
                    provider: "Ollama", host: "http://localhost:11434", endpoint: "api/chat", body: [:], timeout: 10,
                    configuration: mock.makeConfiguration(), maxRetries: 0)
            }
            try await Task.sleep(nanoseconds: 50_000_000)
            task.cancel()
            await assertThrowsAsync { try await task.value }
            XCTAssertLessThan(ProcessInfo.processInfo.systemUptime - cancelStart, 2)
        }
    }

    func testPostNDJSONStreamAccumulatesChunksToolCallsAndUsage() async throws {
        try await MockURLProtocol.withSession { request, client, stub in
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
        } body: { mock in
            let result = try await HTTPTransport.postNDJSONStream(
                provider: "Ollama", host: "http://127.0.0.1:11434", endpoint: "api/chat", body: ["stream": true], timeout: 5,
                configuration: mock.makeConfiguration(), maxRetries: 0)
            XCTAssertEqual(result["done"]?.boolValue, true)
            XCTAssertEqual(result["prompt_eval_count"]?.intValue, 120)
            XCTAssertEqual(result["eval_count"]?.intValue, 45)
            let message = try XCTUnwrap(result["message"]?.objectValue)
            XCTAssertEqual(message["content"]?.stringValue, "Hello world!")
            XCTAssertEqual(message["thinking"]?.stringValue, "Think ")
            XCTAssertEqual(message["tool_calls"]?.arrayValue?.count, 1)
        }
    }

    func testPostOpenAISSEStreamAccumulatesContentToolCallDeltasAndUsage() async throws {
        try await MockURLProtocol.withSession { request, client, stub in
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
        } body: { mock in
            let result = try await HTTPTransport.postOpenAISSEStream(
                provider: "OpenAI", host: "http://127.0.0.1:8080/v1", endpoint: "chat/completions", body: ["stream": true],
                timeout: 5, configuration: mock.makeConfiguration(), maxRetries: 0)
            let choices = try XCTUnwrap(result["choices"]?.arrayValue)
            let message = try XCTUnwrap(choices.first?["message"]?.objectValue)
            XCTAssertEqual(message["content"]?.stringValue, "Inspecting file")
            let calls = try XCTUnwrap(message["tool_calls"]?.arrayValue)
            XCTAssertEqual(calls.count, 1)
            XCTAssertEqual(calls[0]["id"]?.stringValue, "call_42")
            let fn = try XCTUnwrap(calls[0]["function"]?.objectValue)
            XCTAssertEqual(fn["name"]?.stringValue, "read_file")
            XCTAssertEqual(fn["arguments"]?.stringValue, #"{"path":"value.txt"}"#)
            let usage = try XCTUnwrap(result["usage"]?.objectValue)
            XCTAssertEqual(usage["prompt_tokens"]?.intValue, 210)
            XCTAssertEqual(usage["completion_tokens"]?.intValue, 34)
        }
    }

    func testPostAnthropicSSEStreamAccumulatesTextToolUseAndUsage() async throws {
        let collected = Mutex<[String]>([])
        try await MockURLProtocol.withSession { request, client, stub in
            XCTAssertEqual(request.url?.absoluteString, "http://127.0.0.1:8080/v1/messages")
            XCTAssertEqual(request.value(forHTTPHeaderField: "anthropic-version"), "2023-06-01")
            let response = HTTPURLResponse(
                url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "text/event-stream"])!
            client.urlProtocol(stub, didReceive: response, cacheStoragePolicy: .notAllowed)
            let chunks = [
                "event: message_start\ndata: " + #"{"type":"message_start","message":{"usage":{"input_tokens":180}}}"# + "\n\n",
                "event: content_block_start\ndata: "
                    + #"{"type":"content_block_start","index":0,"content_block":{"type":"text","text":""}}"# + "\n\n",
                "event: content_block_delta\ndata: "
                    + #"{"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"Checking "}}"# + "\n\n",
                "event: content_block_delta\ndata: "
                    + #"{"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"file"}}"# + "\n\n",
                "event: content_block_start\ndata: "
                    + #"{"type":"content_block_start","index":1,"content_block":{"type":"tool_use","id":"toolu_1","name":"read_file","input":{}}}"#
                    + "\n\n",
                "event: content_block_delta\ndata: "
                    + #"{"type":"content_block_delta","index":1,"delta":{"type":"input_json_delta","partial_json":"{\"path\":"}}"#
                    + "\n\n",
                "event: content_block_delta\ndata: "
                    + #"{"type":"content_block_delta","index":1,"delta":{"type":"input_json_delta","partial_json":"\"value.txt\"}"}}"#
                    + "\n\n",
                "event: message_delta\ndata: " + #"{"type":"message_delta","usage":{"output_tokens":42}}"# + "\n\n",
                "event: message_stop\ndata: " + #"{"type":"message_stop"}"# + "\n\n",
            ]
            for chunk in chunks { client.urlProtocol(stub, didLoad: Data(chunk.utf8)) }
            client.urlProtocolDidFinishLoading(stub)
        } body: { mock in
            let result = try await ExecutionContext.$onOutput.withValue({ part in collected.withLock { $0.append(part) } }) {
                try await HTTPTransport.postAnthropicSSEStream(
                    provider: "Anthropic", host: "http://127.0.0.1:8080/v1", endpoint: "messages", body: ["stream": true],
                    timeout: 5, configuration: mock.makeConfiguration(), headers: ["anthropic-version": "2023-06-01"],
                    maxRetries: 0)
            }
            XCTAssertEqual(collected.withLock { $0 }, ["Checking ", "file"])
            let content = try XCTUnwrap(result["content"]?.arrayValue)
            XCTAssertEqual(content.count, 2)
            XCTAssertEqual(content[0]["text"]?.stringValue, "Checking file")
            XCTAssertEqual(content[1]["id"]?.stringValue, "toolu_1")
            XCTAssertEqual(content[1]["name"]?.stringValue, "read_file")
            XCTAssertEqual(content[1]["input"]?["path"]?.stringValue, "value.txt")
            XCTAssertEqual(result["usage"]?["input_tokens"]?.intValue, 180)
            XCTAssertEqual(result["usage"]?["output_tokens"]?.intValue, 42)
        }
    }

    func testNullErrorFieldsAreIgnoredAcrossJSONAndStreamingResponses() async throws {
        try await MockURLProtocol.withSession { request, client, stub in
            client.urlProtocol(
                stub, didReceive: HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!,
                cacheStoragePolicy: .notAllowed)
            client.urlProtocol(stub, didLoad: Data(#"{"ok":true,"error":null}"#.utf8))
            client.urlProtocolDidFinishLoading(stub)
        } body: { mock in
            let jsonResult = try await HTTPTransport.post(
                provider: "Ollama", host: "http://127.0.0.1:11434", endpoint: "api/show", body: [:], timeout: 2,
                configuration: mock.makeConfiguration(), maxRetries: 0)
            XCTAssertEqual(jsonResult["ok"]?.boolValue, true)
        }

        try await MockURLProtocol.withSession { request, client, stub in
            client.urlProtocol(
                stub, didReceive: HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!,
                cacheStoragePolicy: .notAllowed)
            let chunk = #"{"done":true,"error":null,"message":{"role":"assistant","content":"ok"}}"# + "\n"
            client.urlProtocol(stub, didLoad: Data(chunk.utf8))
            client.urlProtocolDidFinishLoading(stub)
        } body: { mock in
            let ndjsonResult = try await HTTPTransport.postNDJSONStream(
                provider: "Ollama", host: "http://127.0.0.1:11434", endpoint: "api/chat", body: ["stream": true], timeout: 2,
                configuration: mock.makeConfiguration(), maxRetries: 0)
            XCTAssertEqual(ndjsonResult["message"]?["content"]?.stringValue, "ok")
        }

        try await MockURLProtocol.withSession { request, client, stub in
            let response = HTTPURLResponse(
                url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "text/event-stream"])!
            client.urlProtocol(stub, didReceive: response, cacheStoragePolicy: .notAllowed)
            let body = "data: " + #"{"error":null,"choices":[{"delta":{"content":"ok"}}]}"# + "\n\ndata: [DONE]\n\n"
            client.urlProtocol(stub, didLoad: Data(body.utf8))
            client.urlProtocolDidFinishLoading(stub)
        } body: { mock in
            let sseResult = try await HTTPTransport.postOpenAISSEStream(
                provider: "OpenAI", host: "http://127.0.0.1:8080/v1", endpoint: "chat/completions", body: ["stream": true],
                timeout: 2, configuration: mock.makeConfiguration(), maxRetries: 0)
            let sseChoices = try XCTUnwrap(sseResult["choices"]?.arrayValue)
            XCTAssertEqual(sseChoices.first?["message"]?["content"]?.stringValue, "ok")
        }

        try await MockURLProtocol.withSession { request, client, stub in
            let response = HTTPURLResponse(
                url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!
            client.urlProtocol(stub, didReceive: response, cacheStoragePolicy: .notAllowed)
            let body = #"{"error":null,"choices":[{"message":{"role":"assistant","content":"ok","tool_calls":null}}]}"#
            client.urlProtocol(stub, didLoad: Data(body.utf8))
            client.urlProtocolDidFinishLoading(stub)
        } body: { mock in
            let fallbackResult = try await HTTPTransport.postOpenAISSEStream(
                provider: "OpenAI", host: "http://127.0.0.1:8080/v1", endpoint: "chat/completions", body: ["stream": true],
                timeout: 2, configuration: mock.makeConfiguration(), maxRetries: 0)
            let fallbackChoices = try XCTUnwrap(fallbackResult["choices"]?.arrayValue)
            XCTAssertEqual(fallbackChoices.first?["message"]?["content"]?.stringValue, "ok")
        }
    }

    func testStreamLineBufferSplitsChunksUTF8AndEnforcesLimit() {
        var buffer = StreamLineBuffer(maxBytes: 64)
        // Multi-byte UTF-8 emoji split across chunks + CRLF + trailing partial line.
        let bytes = Array("line1\r\nhello 🌍\nlast".utf8)
        let split = bytes.count / 2
        var lines = buffer.append(Data(bytes[..<split]))
        lines += buffer.append(Data(bytes[split...]))
        if let tail = buffer.finish() { lines.append(tail) }
        XCTAssertEqual(lines, ["line1", "hello 🌍", "last"])
        XCTAssertFalse(buffer.exceededLimit)

        var capped = StreamLineBuffer(maxBytes: 10)
        XCTAssertEqual(capped.append(Data("12345\n".utf8)), ["12345"])
        XCTAssertEqual(capped.append(Data("678901\n".utf8)), [])
        XCTAssertTrue(capped.exceededLimit)
        XCTAssertNil(capped.finish())
    }

    func testStreamingForwardsTextDeltasToExecutionContextOnOutputAndHonorsCancellationNotifier() async throws {
        let ollamaCollected = Mutex<[String]>([])
        try await MockURLProtocol.withSession { request, client, stub in
            client.urlProtocol(
                stub, didReceive: HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!,
                cacheStoragePolicy: .notAllowed)
            for chunk in [
                #"{"done":false,"message":{"role":"assistant","content":"Hel"}}"# + "\n",
                #"{"done":true,"message":{"role":"assistant","content":"lo"}}"# + "\n",
            ] { client.urlProtocol(stub, didLoad: Data(chunk.utf8)) }
            client.urlProtocolDidFinishLoading(stub)
        } body: { mock in
            _ = try await ExecutionContext.$onOutput.withValue({ part in ollamaCollected.withLock { $0.append(part) } }) {
                try await HTTPTransport.postNDJSONStream(
                    provider: "Ollama", host: "http://127.0.0.1:11434", endpoint: "api/chat", body: ["stream": true],
                    timeout: 5, configuration: mock.makeConfiguration(), maxRetries: 0)
            }
        }
        XCTAssertEqual(ollamaCollected.withLock { $0 }, ["Hel", "lo"])

        let openaiCollected = Mutex<[String]>([])
        try await MockURLProtocol.withSession { request, client, stub in
            client.urlProtocol(
                stub,
                didReceive: HTTPURLResponse(
                    url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "text/event-stream"])!,
                cacheStoragePolicy: .notAllowed)
            for chunk in [
                "data: " + #"{"choices":[{"delta":{"content":"Stream "}}]}"# + "\n\n",
                "data: " + #"{"choices":[{"delta":{"content":"live"}}]}"# + "\n\n", "data: [DONE]\n\n",
            ] { client.urlProtocol(stub, didLoad: Data(chunk.utf8)) }
            client.urlProtocolDidFinishLoading(stub)
        } body: { mock in
            _ = try await ExecutionContext.$onOutput.withValue({ part in openaiCollected.withLock { $0.append(part) } }) {
                try await HTTPTransport.postOpenAISSEStream(
                    provider: "OpenAI", host: "http://127.0.0.1:8080/v1", endpoint: "chat/completions", body: ["stream": true],
                    timeout: 5, configuration: mock.makeConfiguration(), maxRetries: 0)
            }
        }
        XCTAssertEqual(openaiCollected.withLock { $0 }, ["Stream ", "live"])

        // Verify CancellationNotifier cancels stalled HTTP requests promptly without waiting for timeout.
        try await MockURLProtocol.withSession { _, _, _ in
        } body: { mock in
            let notifier = CancellationNotifier()
            DispatchQueue.global().asyncAfter(deadline: .now() + 0.05) { notifier.cancel() }
            let start = ProcessInfo.processInfo.systemUptime
            await assertThrowsAsync {
                try await ExecutionContext.$cancellationNotifier.withValue(notifier) {
                    _ = try await HTTPTransport.post(
                        provider: "Ollama", host: "http://127.0.0.1:11434", endpoint: "api/chat", body: [:], timeout: 10,
                        configuration: mock.makeConfiguration(), maxRetries: 0)
                }
            }
            XCTAssertLessThan(ProcessInfo.processInfo.systemUptime - start, 2.0)
        }
    }

    func testTransientTransportErrorsRetryAndOversizedResponseAborts() async throws {
        let attempts = Mutex(0)
        try await MockURLProtocol.withSession { request, client, stub in
            let current = attempts.withLock { count -> Int in
                count += 1
                return count
            }
            if current < 3 {
                client.urlProtocol(stub, didFailWithError: URLError(.networkConnectionLost))
                return
            }
            client.urlProtocol(
                stub, didReceive: HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!,
                cacheStoragePolicy: .notAllowed)
            client.urlProtocol(stub, didLoad: Data(#"{"recovered":true}"#.utf8))
            client.urlProtocolDidFinishLoading(stub)
        } body: { mock in
            let result = try await HTTPTransport.post(
                provider: "OpenAI", host: "http://127.0.0.1:8080/v1", endpoint: "chat/completions", body: [:], timeout: 5,
                configuration: mock.makeConfiguration(), maxRetries: 3, baseDelay: 0.01)
            XCTAssertEqual(attempts.withLock { $0 }, 3)
            XCTAssertEqual(result["recovered"]?.boolValue, true)
        }

        // Verify oversized JSON response is rejected incrementally before decoding.
        try await MockURLProtocol.withSession { request, client, stub in
            client.urlProtocol(
                stub, didReceive: HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!,
                cacheStoragePolicy: .notAllowed)
            let chunk = Data(repeating: UInt8(ascii: "a"), count: 1_048_576)
            for _ in 0..<5 { client.urlProtocol(stub, didLoad: chunk) }
            client.urlProtocolDidFinishLoading(stub)
        } body: { mock in
            await assertThrowsAsync {
                try await HTTPTransport.post(
                    provider: "Ollama", host: "http://127.0.0.1:11434", endpoint: "api/show", body: [:], timeout: 5,
                    configuration: mock.makeConfiguration(), maxRetries: 0)
            } verify: { error in
                XCTAssertTrue(String(describing: error).contains("size limit"), "\(error)")
            }
        }
    }

    func testAnthropicSSEPreservesThinkingAndRedactedThinkingBlocks() async throws {
        try await MockURLProtocol.withSession { request, client, stub in
            let response = HTTPURLResponse(
                url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "text/event-stream"])!
            client.urlProtocol(stub, didReceive: response, cacheStoragePolicy: .notAllowed)
            let chunks = [
                "event: message_start\ndata: " + #"{"type":"message_start","message":{"usage":{"input_tokens":50}}}"# + "\n\n",
                "event: content_block_start\ndata: "
                    + #"{"type":"content_block_start","index":0,"content_block":{"type":"thinking","thinking":""}}"# + "\n\n",
                "event: content_block_delta\ndata: "
                    + #"{"type":"content_block_delta","index":0,"delta":{"type":"thinking_delta","thinking":"Step 1"}}"#
                    + "\n\n",
                "event: content_block_delta\ndata: "
                    + #"{"type":"content_block_delta","index":0,"delta":{"type":"signature_delta","signature":"sig_abc"}}"#
                    + "\n\n",
                "event: content_block_start\ndata: "
                    + #"{"type":"content_block_start","index":1,"content_block":{"type":"redacted_thinking","data":"opaque"}}"#
                    + "\n\n",
                "event: content_block_start\ndata: "
                    + #"{"type":"content_block_start","index":2,"content_block":{"type":"text","text":"Answer"}}"# + "\n\n",
                "event: message_delta\ndata: " + #"{"type":"message_delta","usage":{"output_tokens":12}}"# + "\n\n",
                "event: message_stop\ndata: " + #"{"type":"message_stop"}"# + "\n\n",
            ]
            for chunk in chunks { client.urlProtocol(stub, didLoad: Data(chunk.utf8)) }
            client.urlProtocolDidFinishLoading(stub)
        } body: { mock in
            let result = try await HTTPTransport.postAnthropicSSEStream(
                provider: "Anthropic", host: "http://127.0.0.1:8080/v1", endpoint: "messages", body: ["stream": true],
                timeout: 5, configuration: mock.makeConfiguration(), maxRetries: 0)
            let content = try XCTUnwrap(result["content"]?.arrayValue)
            XCTAssertEqual(content.count, 3)
            XCTAssertEqual(content[0]["type"]?.stringValue, "thinking")
            XCTAssertEqual(content[0]["thinking"]?.stringValue, "Step 1")
            XCTAssertEqual(content[0]["signature"]?.stringValue, "sig_abc")
            XCTAssertEqual(content[1]["type"]?.stringValue, "redacted_thinking")
            XCTAssertEqual(content[1]["data"]?.stringValue, "opaque")
            XCTAssertEqual(content[2]["text"]?.stringValue, "Answer")
            XCTAssertTrue(
                OpenAIAdapter.shouldRetryWithoutStreamOptions(
                    for: AgentError.message("OpenAI HTTP 400: Unknown parameter: stream_options")))
            XCTAssertTrue(
                OpenAIAdapter.shouldRetryWithoutStreamOptions(for: AgentError.message("OpenAI HTTP 400: extra_forbidden")))
            XCTAssertFalse(
                OpenAIAdapter.shouldRetryWithoutStreamOptions(for: AgentError.message("OpenAI HTTP 400: model not found")))
            XCTAssertFalse(
                OpenAIAdapter.shouldRetryWithoutStreamOptions(for: AgentError.message("OpenAI HTTP 500: stream_options")))
        }
    }

    func testPostGeminiSSEStreamAccumulatesTextFunctionCallsAndCachedUsage() async throws {
        try await MockURLProtocol.withSession { request, client, stub in
            XCTAssertEqual(
                request.url?.absoluteString,
                "https://generativelanguage.googleapis.com/v1beta/models/gemini-2.5-pro:streamGenerateContent?alt=sse")
            let response = HTTPURLResponse(
                url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "text/event-stream"])!
            client.urlProtocol(stub, didReceive: response, cacheStoragePolicy: .notAllowed)
            let chunks = [
                #"data: {"candidates":[{"content":{"role":"model","parts":[{"text":"Inspecting "}]}}]}"# + "\n",
                #"data: {"candidates":[{"content":{"role":"model","parts":[{"text":"workspace"},{"functionCall":{"id":"g1","name":"read_file","args":{"path":"README.md"}}}]}}],"usageMetadata":{"promptTokenCount":500,"candidatesTokenCount":40,"cachedContentTokenCount":350}}"#
                    + "\n",
            ]
            for chunk in chunks { client.urlProtocol(stub, didLoad: Data(chunk.utf8)) }
            client.urlProtocolDidFinishLoading(stub)
        } body: { mock in
            let result = try await HTTPTransport.postGeminiSSEStream(
                provider: "Gemini", host: "https://generativelanguage.googleapis.com/v1beta",
                endpoint: "models/gemini-2.5-pro:streamGenerateContent?alt=sse", body: [:], timeout: 5,
                configuration: mock.makeConfiguration(), maxRetries: 0)
            let parts = try XCTUnwrap(result["candidates"]?.arrayValue?.first?["content"]?["parts"]?.arrayValue)
            XCTAssertEqual(parts.count, 2)
            XCTAssertEqual(parts[0]["text"]?.stringValue, "Inspecting workspace")
            XCTAssertEqual(parts[1]["functionCall"]?["name"]?.stringValue, "read_file")
            XCTAssertEqual(result["usageMetadata"]?["promptTokenCount"]?.intValue, 500)
            XCTAssertEqual(result["usageMetadata"]?["candidatesTokenCount"]?.intValue, 40)
            XCTAssertEqual(result["usageMetadata"]?["cachedContentTokenCount"]?.intValue, 350)
        }
    }

    func testPostGeminiSSEStreamSuppressesThoughtPartsFromOutputAndAdapterResult() async throws {
        let collected = Mutex<[String]>([])
        let sseChunks = [
            #"data: {"candidates":[{"content":{"role":"model","parts":[{"text":"Think step 1","thought":true}]}}]}"# + "\n",
            #"data: {"candidates":[{"content":{"role":"model","parts":[{"text":"Think step 2","thought":true,"thoughtSignature":"sig_t"}]}}]}"#
                + "\n", #"data: {"candidates":[{"content":{"role":"model","parts":[{"text":"Update "}]}}]}"# + "\n",
            #"data: {"candidates":[{"content":{"role":"model","parts":[{"text":"fixture"}]}}]}"# + "\n",
            #"data: {"candidates":[{"content":{"role":"model","parts":[{"text":" carefully","thoughtSignature":"sig_final"}]}}],"usageMetadata":{"promptTokenCount":120,"candidatesTokenCount":30}}"#
                + "\n",
        ]
        try await MockURLProtocol.withSession { request, client, stub in
            let response = HTTPURLResponse(
                url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "text/event-stream"])!
            client.urlProtocol(stub, didReceive: response, cacheStoragePolicy: .notAllowed)
            for chunk in sseChunks { client.urlProtocol(stub, didLoad: Data(chunk.utf8)) }
            client.urlProtocolDidFinishLoading(stub)
        } body: { mock in
            let result = try await ExecutionContext.$onOutput.withValue({ part in collected.withLock { $0.append(part) } }) {
                try await HTTPTransport.postGeminiSSEStream(
                    provider: "Gemini", host: "https://generativelanguage.googleapis.com/v1beta",
                    endpoint: "models/gemini-2.5-pro:streamGenerateContent?alt=sse", body: [:], timeout: 5,
                    configuration: mock.makeConfiguration(), maxRetries: 0)
            }
            XCTAssertEqual(collected.withLock { $0 }, ["Update ", "fixture", " carefully"])
            let parts = try XCTUnwrap(result["candidates"]?.arrayValue?.first?["content"]?["parts"]?.arrayValue)
            XCTAssertEqual(parts.count, 4)
            XCTAssertEqual(parts[0]["thought"]?.boolValue, true)
            XCTAssertEqual(parts[0]["text"]?.stringValue, "Think step 1")
            XCTAssertEqual(parts[1]["thought"]?.boolValue, true)
            XCTAssertEqual(parts[1]["thoughtSignature"]?.stringValue, "sig_t")
            XCTAssertEqual(parts[2]["text"]?.stringValue, "Update fixture")
            XCTAssertNil(parts[2]["thought"])
            XCTAssertEqual(parts[3]["text"]?.stringValue, " carefully")
            XCTAssertEqual(parts[3]["thoughtSignature"]?.stringValue, "sig_final")

            // Verify GeminiAdapter excludes thought: true parts from its final output when consuming the streamed response.
            var agentConfig = Configuration(agent: .testAgent)
            agentConfig.providers.gemini.model = "gemini-2.5-pro"
            var adapter = GeminiAdapter(configuration: agentConfig)
            adapter.request = { endpoint, body, timeout in
                try await HTTPTransport.postGeminiSSEStream(
                    provider: "Gemini", host: "https://generativelanguage.googleapis.com/v1beta", endpoint: endpoint,
                    body: body, timeout: timeout, configuration: mock.makeConfiguration(), maxRetries: 0)
            }
            let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("swag-gemini-sse-" + UUID().uuidString)
            try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: tempDir) }
            let adapterOutput = Mutex<[String]>([])
            let runResult = try await ExecutionContext.$onOutput.withValue({ part in adapterOutput.withLock { $0.append(part) }
                }) { try await adapter.run(prompt: "summarize", cwd: tempDir, timeout: 5) }
            XCTAssertEqual(runResult.status, 0)
            XCTAssertEqual(runResult.output, "Update fixture carefully")
            XCTAssertFalse(runResult.transcript?.contains("Think step") ?? false)
            XCTAssertFalse(adapterOutput.withLock { $0.joined() }.contains("Think step"))
        }
    }

    func testRetryAfterParsesDelaySecondsAndRFC7231HTTPDates() async throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(secondsFromGMT: 0))
        let now = try XCTUnwrap(
            calendar.date(from: DateComponents(year: 2026, month: 12, day: 22, hour: 8, minute: 0, second: 0)))

        // Numeric delay-seconds (with 30s cap and invalid rejection).
        XCTAssertEqual(HTTPTransport.parseRetryAfter("0", now: now), 0)
        XCTAssertEqual(HTTPTransport.parseRetryAfter("2.5", now: now), 2.5)
        XCTAssertEqual(HTTPTransport.parseRetryAfter("120", now: now), 30)
        XCTAssertNil(HTTPTransport.parseRetryAfter("-1", now: now))
        XCTAssertNil(HTTPTransport.parseRetryAfter("NaN", now: now))
        XCTAssertNil(HTTPTransport.parseRetryAfter("", now: now))
        XCTAssertNil(HTTPTransport.parseRetryAfter("not-a-date", now: now))

        // IMF-fixdate (RFC 7231 / RFC 1123): future, capped, past, and UTC variant.
        XCTAssertEqual(HTTPTransport.parseRetryAfter("Tue, 22 Dec 2026 08:00:04 GMT", now: now), 4)
        XCTAssertEqual(HTTPTransport.parseRetryAfter("Tue, 22 Dec 2026 08:02:00 GMT", now: now), 30)
        XCTAssertEqual(HTTPTransport.parseRetryAfter("Tue, 22 Dec 2026 07:59:50 GMT", now: now), 0)
        XCTAssertEqual(HTTPTransport.parseRetryAfter("Tue, 22 Dec 2026 08:00:07 UTC", now: now), 7)

        // Obsolete RFC 850 format (including RFC 7231 50-year two-digit year pivot).
        XCTAssertEqual(HTTPTransport.parseRetryAfter("Tuesday, 22-Dec-26 08:00:05 GMT", now: now), 5)
        XCTAssertEqual(HTTPTransport.parseRetryAfter("Sunday, 06-Nov-94 08:49:37 GMT", now: now), 0)
        let parsed94 = try XCTUnwrap(HTTPTransport.parseHTTPDate("Sunday, 06-Nov-94 08:49:37 GMT", referenceDate: now))
        XCTAssertEqual(calendar.component(.year, from: parsed94), 1994)
        let parsed76 = try XCTUnwrap(HTTPTransport.parseHTTPDate("Sunday, 06-Nov-76 08:49:37 GMT", referenceDate: now))
        XCTAssertEqual(calendar.component(.year, from: parsed76), 2076)
        let parsed77 = try XCTUnwrap(HTTPTransport.parseHTTPDate("Sunday, 06-Nov-77 08:49:37 GMT", referenceDate: now))
        XCTAssertEqual(calendar.component(.year, from: parsed77), 1977)

        // ANSI C asctime() format (single and double space before day).
        XCTAssertEqual(HTTPTransport.parseRetryAfter("Tue Dec 22 08:00:06 2026", now: now), 6)
        let asctimeDoubleSpace = try XCTUnwrap(HTTPTransport.parseHTTPDate("Sun Nov  6 08:49:37 1994", referenceDate: now))
        XCTAssertEqual(
            calendar.dateComponents([.year, .month, .day], from: asctimeDoubleSpace),
            DateComponents(year: 1994, month: 11, day: 6))

        // Invalid calendar dates and malformed headers are rejected.
        for bad in [
            "Wed, 31 Feb 2026 07:28:00 GMT", "Mon, 29 Feb 2025 00:00:00 GMT", "Foo, 22 Dec 2026 08:00:04 GMT",
            "Tue, 22 Dec 2026 25:00:00 GMT", "Tue, 22 Dec 2026 08:00:04 PST",
        ] { XCTAssertNil(HTTPTransport.parseRetryAfter(bad, now: now), bad) }

        // HTTPURLResponse header lookup and end-to-end 429 retry with HTTP-date Retry-After.
        let response = HTTPURLResponse(
            url: URL(string: "http://127.0.0.1:8080/v1/chat")!, statusCode: 429, httpVersion: nil,
            headerFields: ["Retry-After": "Tue, 22 Dec 2026 08:00:09 GMT"])!
        XCTAssertEqual(HTTPTransport.retryAfterDelay(from: response, now: now), 9)

        let attempts = Mutex(0)
        try await MockURLProtocol.withSession { request, client, stub in
            let attempt = attempts.withLock { count -> Int in
                count += 1
                return count
            }
            if attempt == 1 {
                let retryResponse = HTTPURLResponse(
                    url: request.url!, statusCode: 429, httpVersion: nil,
                    headerFields: ["Retry-After": "Wed, 21 Oct 2015 07:28:00 GMT"])!
                client.urlProtocol(stub, didReceive: retryResponse, cacheStoragePolicy: .notAllowed)
                client.urlProtocol(stub, didLoad: Data(#"{"error":"rate limited"}"#.utf8))
                client.urlProtocolDidFinishLoading(stub)
                return
            }
            let ok = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            client.urlProtocol(stub, didReceive: ok, cacheStoragePolicy: .notAllowed)
            client.urlProtocol(stub, didLoad: Data(#"{"ok":true}"#.utf8))
            client.urlProtocolDidFinishLoading(stub)
        } body: { mock in
            let retried = try await HTTPTransport.post(
                provider: "OpenAI", host: "http://127.0.0.1:8080/v1", endpoint: "chat/completions", body: [:], timeout: 5,
                configuration: mock.makeConfiguration(), maxRetries: 2, baseDelay: 5.0)
            XCTAssertEqual(attempts.withLock { $0 }, 2)
            XCTAssertEqual(retried["ok"]?.boolValue, true)
        }
    }

    func testPooledSessionReusedAcrossSequentialConcurrentOversizedAndCancelledFetchData() async throws {
        let defaultA = HTTPTransport.makeSession(for: nil)
        let defaultB = HTTPTransport.makeSession(for: nil)
        XCTAssertTrue(defaultA.session === defaultB.session)
        XCTAssertFalse(defaultA.shouldInvalidate)

        try await MockURLProtocol.withSession { request, client, stub in
            let path = request.url?.path ?? ""
            if path == "/stall" { return }
            let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            client.urlProtocol(stub, didReceive: response, cacheStoragePolicy: .notAllowed)
            if path == "/oversized" {
                client.urlProtocol(stub, didLoad: Data(repeating: UInt8(ascii: "x"), count: 128))
            } else {
                client.urlProtocol(stub, didLoad: Data("body:\(path)".utf8))
            }
            client.urlProtocolDidFinishLoading(stub)
        } body: { mock in
            let pooled = HTTPTransport.makeSession(for: mock.makeConfiguration())
            XCTAssertTrue(pooled.shouldInvalidate)
            defer { pooled.invalidateIfNeeded() }

            // Sequential requests reuse the same pooled session.
            let (firstData, _) = try await HTTPTransport.fetchData(
                pooledSession: pooled, request: URLRequest(url: URL(string: "http://127.0.0.1:8080/one")!))
            let (secondData, _) = try await HTTPTransport.fetchData(
                pooledSession: pooled, request: URLRequest(url: URL(string: "http://127.0.0.1:8080/two")!))
            XCTAssertEqual(String(decoding: firstData, as: UTF8.self), "body:/one")
            XCTAssertEqual(String(decoding: secondData, as: UTF8.self), "body:/two")

            // Concurrent requests multiplex cleanly on the same pooled session without cross-talk.
            let paths = ["/a", "/b", "/c", "/d"]
            let results = try await withThrowingTaskGroup(of: (String, String).self) { group in
                for path in paths {
                    group.addTask {
                        let (data, _) = try await HTTPTransport.fetchData(
                            pooledSession: pooled, request: URLRequest(url: URL(string: "http://127.0.0.1:8080\(path)")!))
                        return (path, String(decoding: data, as: UTF8.self))
                    }
                }
                var map: [String: String] = [:]
                for try await (path, body) in group { map[path] = body }
                return map
            }
            for path in paths { XCTAssertEqual(results[path], "body:\(path)") }

            // Oversized abort and cancellation leave the pooled session healthy for subsequent requests.
            await assertThrowsAsync {
                _ = try await HTTPTransport.fetchData(
                    pooledSession: pooled, request: URLRequest(url: URL(string: "http://127.0.0.1:8080/oversized")!),
                    maxBytes: 32)
            } verify: { error in
                XCTAssertTrue(String(describing: error).contains("size limit"), "\(error)")
            }

            let stalled = Task {
                _ = try await HTTPTransport.fetchData(
                    pooledSession: pooled, request: URLRequest(url: URL(string: "http://127.0.0.1:8080/stall")!))
            }
            try await Task.sleep(nanoseconds: 30_000_000)
            stalled.cancel()
            await assertThrowsAsync { try await stalled.value }

            let (afterData, _) = try await HTTPTransport.fetchData(
                pooledSession: pooled, request: URLRequest(url: URL(string: "http://127.0.0.1:8080/after")!))
            XCTAssertEqual(String(decoding: afterData, as: UTF8.self), "body:/after")
        }
    }

    func testAnthropicAndGeminiSSEFallbackAndRetryWithHTTPDateRetryAfter() async throws {
        let anthropicAttempts = Mutex(0)
        try await MockURLProtocol.withSession { request, client, stub in
            let attempt = anthropicAttempts.withLock { c -> Int in
                c += 1
                return c
            }
            if attempt == 1 {
                let response = HTTPURLResponse(
                    url: request.url!, statusCode: 429, httpVersion: nil,
                    headerFields: ["Content-Type": "application/json", "Retry-After": "Wed, 21 Oct 2015 07:28:00 GMT"])!
                client.urlProtocol(stub, didReceive: response, cacheStoragePolicy: .notAllowed)
                client.urlProtocol(stub, didLoad: Data(#"{"error":{"message":"overloaded"}}"#.utf8))
                client.urlProtocolDidFinishLoading(stub)
                return
            }
            let response = HTTPURLResponse(
                url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!
            client.urlProtocol(stub, didReceive: response, cacheStoragePolicy: .notAllowed)
            client.urlProtocol(
                stub, didLoad: Data(#"{"role":"assistant","content":[{"type":"text","text":"Non-SSE JSON"}]}"#.utf8))
            client.urlProtocolDidFinishLoading(stub)
        } body: { mock in
            let anthropicResult = try await HTTPTransport.postAnthropicSSEStream(
                provider: "Anthropic", host: "http://127.0.0.1:8080/v1", endpoint: "messages", body: ["stream": true],
                timeout: 5, configuration: mock.makeConfiguration(), maxRetries: 2, baseDelay: 5.0)
            XCTAssertEqual(anthropicAttempts.withLock { $0 }, 2)
            XCTAssertEqual(anthropicResult["content"]?.arrayValue?.first?["text"]?.stringValue, "Non-SSE JSON")
        }

        try await MockURLProtocol.withSession { request, client, stub in
            let response = HTTPURLResponse(
                url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!
            client.urlProtocol(stub, didReceive: response, cacheStoragePolicy: .notAllowed)
            client.urlProtocol(
                stub,
                didLoad: Data(#"{"candidates":[{"content":{"role":"model","parts":[{"text":"Gemini JSON fallback"}]}}]}"#.utf8))
            client.urlProtocolDidFinishLoading(stub)
        } body: { mock in
            let geminiResult = try await HTTPTransport.postGeminiSSEStream(
                provider: "Gemini", host: "http://127.0.0.1:8080/v1beta",
                endpoint: "models/gemini-2.5-pro:streamGenerateContent?alt=sse", body: [:], timeout: 5,
                configuration: mock.makeConfiguration(), maxRetries: 0)
            XCTAssertEqual(
                geminiResult["candidates"]?.arrayValue?.first?["content"]?["parts"]?.arrayValue?.first?["text"]?.stringValue,
                "Gemini JSON fallback")
        }
    }

    func testParallelMockSessionsIsolateSameEndpointAndRespectHeaderPrecedence() async throws {
        // Launch concurrent isolated sessions against the exact same URL across JSON and SSE endpoints.
        let results = try await withThrowingTaskGroup(of: (Int, String, String).self) { group in
            for index in 0..<8 {
                group.addTask {
                    try await MockURLProtocol.withSession { request, client, stub in
                        XCTAssertNil(request.value(forHTTPHeaderField: MockURLProtocol.sessionHeader))
                        XCTAssertEqual(request.value(forHTTPHeaderField: "X-Caller-Header"), "request-\(index)")
                        XCTAssertEqual(request.value(forHTTPHeaderField: "X-Session-Only"), "session-\(index)")
                        let isSSE = request.value(forHTTPHeaderField: "Accept") == "text/event-stream"
                        let headers = isSSE ? ["Content-Type": "text/event-stream"] : nil
                        let response = HTTPURLResponse(
                            url: request.url!, statusCode: 200, httpVersion: nil, headerFields: headers)!
                        client.urlProtocol(stub, didReceive: response, cacheStoragePolicy: .notAllowed)
                        if isSSE {
                            let payload =
                                "data: " + #"{"choices":[{"delta":{"content":"sse-\#(index)"}}]}"# + "\n\ndata: [DONE]\n\n"
                            client.urlProtocol(stub, didLoad: Data(payload.utf8))
                        } else {
                            client.urlProtocol(stub, didLoad: Data(#"{"worker":"json-\#(index)"}"#.utf8))
                        }
                        client.urlProtocolDidFinishLoading(stub)
                    } body: { mock in
                        let config = mock.makeConfiguration(additionalHeaders: [
                            "X-Caller-Header": "session-default", "X-Session-Only": "session-\(index)",
                        ])
                        let json = try await HTTPTransport.post(
                            provider: "OpenAI", host: "http://127.0.0.1:8080/v1", endpoint: "chat/completions", body: [:],
                            timeout: 5, configuration: config, headers: ["X-Caller-Header": "request-\(index)"], maxRetries: 0)
                        let sse = try await HTTPTransport.postOpenAISSEStream(
                            provider: "OpenAI", host: "http://127.0.0.1:8080/v1", endpoint: "chat/completions",
                            body: ["stream": true], timeout: 5, configuration: config,
                            headers: ["X-Caller-Header": "request-\(index)"], maxRetries: 0)
                        let jsonWorker = json["worker"]?.stringValue ?? ""
                        let sseContent = sse["choices"]?.arrayValue?.first?["message"]?["content"]?.stringValue ?? ""
                        return (index, jsonWorker, sseContent)
                    }
                }
            }
            var map: [Int: (String, String)] = [:]
            for try await (index, jsonWorker, sseContent) in group { map[index] = (jsonWorker, sseContent) }
            return map
        }
        XCTAssertEqual(results.count, 8)
        for index in 0..<8 {
            XCTAssertEqual(results[index]?.0, "json-\(index)")
            XCTAssertEqual(results[index]?.1, "sse-\(index)")
        }

        // Verify an unregistered session fails cleanly without hitting any other active session's handler.
        let activeCalls = Mutex(0)
        try await MockURLProtocol.withSession { request, client, stub in
            activeCalls.withLock { $0 += 1 }
            let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            client.urlProtocol(stub, didReceive: response, cacheStoragePolicy: .notAllowed)
            client.urlProtocol(stub, didLoad: Data(#"{"ok":true}"#.utf8))
            client.urlProtocolDidFinishLoading(stub)
        } body: { _ in
            let unroutedConfig = URLSessionConfiguration.ephemeral
            unroutedConfig.protocolClasses = [MockURLProtocol.self]
            await assertThrowsAsync {
                _ = try await HTTPTransport.post(
                    provider: "OpenAI", host: "http://127.0.0.1:8080/v1", endpoint: "chat/completions", body: [:], timeout: 2,
                    configuration: unroutedConfig, maxRetries: 0)
            }
            XCTAssertEqual(activeCalls.withLock { $0 }, 0)
        }
    }
}

private struct MockSession: Sendable {
    let id: String

    func makeConfiguration(additionalHeaders: [String: String] = [:]) -> URLSessionConfiguration {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockURLProtocol.self]
        var headers: [AnyHashable: Any] = additionalHeaders
        headers[MockURLProtocol.sessionHeader] = id
        config.httpAdditionalHeaders = headers
        return config
    }
}

private final class MockURLProtocol: URLProtocol {
    typealias Handler = @Sendable (URLRequest, any URLProtocolClient, MockURLProtocol) -> Void
    static let sessionHeader = "X-MockURLProtocol-Session"
    private static let handlers = Mutex<[String: Handler]>([:])

    static func withSession<T>(_ handler: @escaping Handler, body: (MockSession) async throws -> T) async throws -> T {
        let id = UUID().uuidString
        handlers.withLock { $0[id] = handler }
        defer { handlers.withLock { _ = $0.removeValue(forKey: id) } }
        return try await body(MockSession(id: id))
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let client else { return }
        guard let sessionID = request.value(forHTTPHeaderField: Self.sessionHeader),
            let handler = Self.handlers.withLock({ $0[sessionID] })
        else {
            client.urlProtocol(self, didFailWithError: URLError(.unsupportedURL))
            return
        }
        var cleanedRequest = request
        cleanedRequest.setValue(nil, forHTTPHeaderField: Self.sessionHeader)
        handler(cleanedRequest, client, self)
    }

    override func stopLoading() {}
}
