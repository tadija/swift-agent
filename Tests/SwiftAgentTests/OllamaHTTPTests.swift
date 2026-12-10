import XCTest
@testable import SwiftAgentKit

#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif

final class OllamaHTTPTests: XCTestCase {
    override func invokeTest() { ExecutionContext.$isRequested.withValue({ CLISignals.requested != 0 }) { super.invokeTest() } }
    override func tearDown() {
        OllamaURLProtocol.handler = nil
        CLISignals.requested = 0
        super.tearDown()
    }

    func testLANEndpointAndJSONRequest() throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [OllamaURLProtocol.self]
        OllamaURLProtocol.handler = { request, client, stub in
            XCTAssertEqual(request.url?.absoluteString, "http://192.168.1.50:11434/api/show")
            XCTAssertEqual(request.httpMethod, "POST")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Content-Type"), "application/json")
            let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            client.urlProtocol(stub, didReceive: response, cacheStoragePolicy: .notAllowed)
            client.urlProtocol(stub, didLoad: Data("{\"capabilities\":[\"tools\"]}".utf8))
            client.urlProtocolDidFinishLoading(stub)
        }
        let response = try OllamaHTTP.post(
            host: "http://192.168.1.50:11434", endpoint: "api/show", body: ["model": "fixture"], timeout: 2,
            configuration: config)
        XCTAssertEqual(response["capabilities"] as? [String], ["tools"])
    }

    func testHTTPErrorsAndInvalidJSONAreReported() throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [OllamaURLProtocol.self]
        for (status, body) in [(404, "{\"error\":\"model not found\"}"), (200, "Ollama is running"), (200, "[]")] {
            OllamaURLProtocol.handler = { request, client, stub in
                client.urlProtocol(
                    stub,
                    didReceive: HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!,
                    cacheStoragePolicy: .notAllowed)
                client.urlProtocol(stub, didLoad: Data(body.utf8))
                client.urlProtocolDidFinishLoading(stub)
            }
            XCTAssertThrowsError(
                try OllamaHTTP.post(
                    host: "http://localhost:11434", endpoint: "api/chat", body: [:], timeout: 2, configuration: config))
        }
    }

    func testStalledRequestsRespectTimeoutAndCancellation() throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [OllamaURLProtocol.self]
        OllamaURLProtocol.handler = { _, _, _ in }
        let start = ProcessInfo.processInfo.systemUptime
        XCTAssertThrowsError(
            try OllamaHTTP.post(
                host: "http://localhost:11434", endpoint: "api/chat", body: [:], timeout: 0.1, configuration: config))
        XCTAssertLessThan(ProcessInfo.processInfo.systemUptime - start, 2)
        CLISignals.requested = 1
        XCTAssertThrowsError(
            try OllamaHTTP.post(
                host: "http://localhost:11434", endpoint: "api/chat", body: [:], timeout: 10, configuration: config))
        XCTAssertLessThan(ProcessInfo.processInfo.systemUptime - start, 2)
    }

    func testPostStreamAccumulatesNDJSONChunksAndToolCalls() throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [OllamaURLProtocol.self]
        OllamaURLProtocol.handler = { request, client, stub in
            XCTAssertEqual(request.url?.absoluteString, "http://127.0.0.1:11434/api/chat")
            let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            client.urlProtocol(stub, didReceive: response, cacheStoragePolicy: .notAllowed)
            let chunks = [
                #"{"done":false,"message":{"role":"assistant","thinking":"Think ","content":"Hello "}}"# + "\n",
                #"{"done":false,"message":{"role":"assistant","content":"world","tool_calls":[{"function":{"name":"list_files","arguments":{}}}]}}"#
                    + "\n", #"{"done":true,"message":{"role":"assistant","content":"!"}}"# + "\n",
            ]
            for chunk in chunks { client.urlProtocol(stub, didLoad: Data(chunk.utf8)) }
            client.urlProtocolDidFinishLoading(stub)
        }
        let result = try OllamaHTTP.postStream(
            host: "http://127.0.0.1:11434", endpoint: "api/chat", body: ["stream": true], timeout: 5, configuration: config)
        XCTAssertEqual(result["done"] as? Bool, true)
        let message = try XCTUnwrap(result["message"] as? [String: Any])
        XCTAssertEqual(message["content"] as? String, "Hello world!")
        XCTAssertEqual(message["thinking"] as? String, "Think ")
        XCTAssertEqual((message["tool_calls"] as? [[String: Any]])?.count, 1)
    }
}

private final class OllamaURLProtocol: URLProtocol {
    nonisolated(unsafe) static var handler: ((URLRequest, URLProtocolClient, OllamaURLProtocol) -> Void)?
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() { if let client { Self.handler?(request, client, self) } }
    override func stopLoading() {}
}
