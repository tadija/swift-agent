import Synchronization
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
        XCTAssertEqual(response["capabilities"]?.arrayValue?.compactMap(\.stringValue), ["tools"])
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
        XCTAssertEqual(result["ok"]?.boolValue, true)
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
        XCTAssertEqual(result["done"]?.boolValue, true)
        XCTAssertEqual(result["prompt_eval_count"]?.intValue, 120)
        XCTAssertEqual(result["eval_count"]?.intValue, 45)
        let message = try XCTUnwrap(result["message"]?.objectValue)
        XCTAssertEqual(message["content"]?.stringValue, "Hello world!")
        XCTAssertEqual(message["thinking"]?.stringValue, "Think ")
        XCTAssertEqual(message["tool_calls"]?.arrayValue?.count, 1)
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

    func testPostAnthropicSSEStreamAccumulatesTextToolUseAndUsage() async throws {
        let collected = Mutex<[String]>([])
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockURLProtocol.self]
        MockURLProtocol.handler = { request, client, stub in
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
        }
        let result = try await ExecutionContext.$onOutput.withValue({ part in collected.withLock { $0.append(part) } }) {
            try await HTTPTransport.postAnthropicSSEStream(
                provider: "Anthropic", host: "http://127.0.0.1:8080/v1", endpoint: "messages", body: ["stream": true],
                timeout: 5, configuration: config, headers: ["anthropic-version": "2023-06-01"], maxRetries: 0)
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
        XCTAssertEqual(jsonResult["ok"]?.boolValue, true)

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
        XCTAssertEqual(ndjsonResult["message"]?["content"]?.stringValue, "ok")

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
        let sseChoices = try XCTUnwrap(sseResult["choices"]?.arrayValue)
        XCTAssertEqual(sseChoices.first?["message"]?["content"]?.stringValue, "ok")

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
        let fallbackChoices = try XCTUnwrap(fallbackResult["choices"]?.arrayValue)
        XCTAssertEqual(fallbackChoices.first?["message"]?["content"]?.stringValue, "ok")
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
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockURLProtocol.self]

        let ollamaCollected = Mutex<[String]>([])
        MockURLProtocol.handler = { request, client, stub in
            client.urlProtocol(
                stub, didReceive: HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!,
                cacheStoragePolicy: .notAllowed)
            for chunk in [
                #"{"done":false,"message":{"role":"assistant","content":"Hel"}}"# + "\n",
                #"{"done":true,"message":{"role":"assistant","content":"lo"}}"# + "\n",
            ] { client.urlProtocol(stub, didLoad: Data(chunk.utf8)) }
            client.urlProtocolDidFinishLoading(stub)
        }
        _ = try await ExecutionContext.$onOutput.withValue({ part in ollamaCollected.withLock { $0.append(part) } }) {
            try await HTTPTransport.postNDJSONStream(
                provider: "Ollama", host: "http://127.0.0.1:11434", endpoint: "api/chat", body: ["stream": true], timeout: 5,
                configuration: config, maxRetries: 0)
        }
        XCTAssertEqual(ollamaCollected.withLock { $0 }, ["Hel", "lo"])

        let openaiCollected = Mutex<[String]>([])
        MockURLProtocol.handler = { request, client, stub in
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
        }
        _ = try await ExecutionContext.$onOutput.withValue({ part in openaiCollected.withLock { $0.append(part) } }) {
            try await HTTPTransport.postOpenAISSEStream(
                provider: "OpenAI", host: "http://127.0.0.1:8080/v1", endpoint: "chat/completions", body: ["stream": true],
                timeout: 5, configuration: config, maxRetries: 0)
        }
        XCTAssertEqual(openaiCollected.withLock { $0 }, ["Stream ", "live"])

        // Verify CancellationNotifier cancels stalled HTTP requests promptly without waiting for timeout.
        MockURLProtocol.handler = { _, _, _ in }
        let notifier = CancellationNotifier()
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.05) { notifier.cancel() }
        let start = ProcessInfo.processInfo.systemUptime
        await assertThrowsAsync {
            try await ExecutionContext.$cancellationNotifier.withValue(notifier) {
                _ = try await HTTPTransport.post(
                    provider: "Ollama", host: "http://127.0.0.1:11434", endpoint: "api/chat", body: [:], timeout: 10,
                    configuration: config, maxRetries: 0)
            }
        }
        XCTAssertLessThan(ProcessInfo.processInfo.systemUptime - start, 2.0)
    }

    func testTransientTransportErrorsRetryAndOversizedResponseAborts() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockURLProtocol.self]
        let attempts = Mutex(0)
        MockURLProtocol.handler = { request, client, stub in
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
        }
        let result = try await HTTPTransport.post(
            provider: "OpenAI", host: "http://127.0.0.1:8080/v1", endpoint: "chat/completions", body: [:], timeout: 5,
            configuration: config, maxRetries: 3, baseDelay: 0.01)
        XCTAssertEqual(attempts.withLock { $0 }, 3)
        XCTAssertEqual(result["recovered"]?.boolValue, true)

        // Verify oversized JSON response is rejected incrementally before decoding.
        MockURLProtocol.handler = { request, client, stub in
            client.urlProtocol(
                stub, didReceive: HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!,
                cacheStoragePolicy: .notAllowed)
            let chunk = Data(repeating: UInt8(ascii: "a"), count: 1_048_576)
            for _ in 0..<5 { client.urlProtocol(stub, didLoad: chunk) }
            client.urlProtocolDidFinishLoading(stub)
        }
        await assertThrowsAsync {
            try await HTTPTransport.post(
                provider: "Ollama", host: "http://127.0.0.1:11434", endpoint: "api/show", body: [:], timeout: 5,
                configuration: config, maxRetries: 0)
        } verify: { error in
            XCTAssertTrue(String(describing: error).contains("size limit"), "\(error)")
        }
    }

    func testAnthropicSSEPreservesThinkingAndRedactedThinkingBlocks() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockURLProtocol.self]
        MockURLProtocol.handler = { request, client, stub in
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
        }
        let result = try await HTTPTransport.postAnthropicSSEStream(
            provider: "Anthropic", host: "http://127.0.0.1:8080/v1", endpoint: "messages", body: ["stream": true], timeout: 5,
            configuration: config, maxRetries: 0)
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

    func testPostGeminiSSEStreamAccumulatesTextFunctionCallsAndCachedUsage() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockURLProtocol.self]
        MockURLProtocol.handler = { request, client, stub in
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
        }
        let result = try await HTTPTransport.postGeminiSSEStream(
            provider: "Gemini", host: "https://generativelanguage.googleapis.com/v1beta",
            endpoint: "models/gemini-2.5-pro:streamGenerateContent?alt=sse", body: [:], timeout: 5, configuration: config,
            maxRetries: 0)
        let parts = try XCTUnwrap(result["candidates"]?.arrayValue?.first?["content"]?["parts"]?.arrayValue)
        XCTAssertEqual(parts.count, 2)
        XCTAssertEqual(parts[0]["text"]?.stringValue, "Inspecting workspace")
        XCTAssertEqual(parts[1]["functionCall"]?["name"]?.stringValue, "read_file")
        XCTAssertEqual(result["usageMetadata"]?["promptTokenCount"]?.intValue, 500)
        XCTAssertEqual(result["usageMetadata"]?["candidatesTokenCount"]?.intValue, 40)
        XCTAssertEqual(result["usageMetadata"]?["cachedContentTokenCount"]?.intValue, 350)
    }
}

private final class MockURLProtocol: URLProtocol {
    nonisolated(unsafe) static var handler: ((URLRequest, URLProtocolClient, MockURLProtocol) -> Void)?
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() { if let client { Self.handler?(request, client, self) } }
    override func stopLoading() {}
}
