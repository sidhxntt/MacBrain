import Foundation
import XCTest
@testable import NotchBrain

final class OllamaClientTests: XCTestCase {
    override func setUp() {
        super.setUp()
        MockOllamaURLProtocol.handler = nil
        MockOllamaURLProtocol.delay = 0
    }

    func testModelsDecodesLocalTagsResponse() async throws {
        let client = OllamaClient(baseURL: URL(string: "http://127.0.0.1:11434")!, session: mockSession())
        MockOllamaURLProtocol.handler = { request in
            XCTAssertEqual(request.url?.path, "/api/tags")
            return Self.response(
                body: #"{"models":[{"name":"qwen3:8b","size":5200000000,"details":{"parameter_size":"8B","quantization_level":"Q4_K_M"}}]}"#
            )
        }

        let models = try await client.models()

        XCTAssertEqual(models.map(\.name), ["qwen3:8b"])
        XCTAssertEqual(models.first?.parameterSize, "8B")
        XCTAssertEqual(models.first?.quantization, "Q4_K_M")
    }

    func testModelsNormalizesOllamaLatestTagToRequestedModelName() async throws {
        let client = OllamaClient(baseURL: URL(string: "http://127.0.0.1:11434")!, session: mockSession())
        MockOllamaURLProtocol.handler = { _ in
            Self.response(body: #"{"models":[{"name":"nomic-embed-text:latest"}]}"#)
        }

        let models = try await client.models()

        XCTAssertEqual(models.map(\.name), ["nomic-embed-text"])
    }

    func testStreamingChatEmitsEachTokenInOrder() async throws {
        let client = OllamaClient(baseURL: URL(string: "http://127.0.0.1:11434")!, session: mockSession())
        MockOllamaURLProtocol.handler = { request in
            XCTAssertEqual(request.url?.path, "/api/chat")
            return Self.response(body: """
            {"message":{"role":"assistant","content":"Hello"},"done":false}
            {"message":{"role":"assistant","content":" world"},"done":true}
            """)
        }

        var tokens: [String] = []
        for try await token in client.streamChat(model: "qwen3:8b", messages: [.user("Hi")]) {
            tokens.append(token)
        }

        XCTAssertEqual(tokens, ["Hello", " world"])
    }

    func testStreamingChatStopsWhenNoVisibleTokenArrivesBeforeDeadline() async {
        let client = OllamaClient(
            baseURL: URL(string: "http://127.0.0.1:11434")!,
            session: mockSession(),
            firstTokenTimeout: .milliseconds(20)
        )
        MockOllamaURLProtocol.delay = 0.2
        MockOllamaURLProtocol.handler = { _ in
            Self.response(body: #"{"message":{"role":"assistant","content":"Too late"},"done":true}"#)
        }

        do {
            for try await _ in client.streamChat(model: "qwen3:8b", messages: [.user("Hi")]) {}
            XCTFail("Expected first-token timeout")
        } catch let error as OllamaClientError {
            XCTAssertEqual(error, .timedOut)
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }

    func testStreamingChatDisablesReasoningForResponsiveVisibleTokens() async throws {
        let request = OllamaChatRequest(
            model: "qwen3:8b",
            messages: [.user("Hi")],
            stream: true,
            think: false
        )

        let payload = try JSONEncoder().encode(request)

        XCTAssertTrue(try XCTUnwrap(String(data: payload, encoding: .utf8)).contains("\"think\":false"))
    }

    func testStreamingChatRequestKeepsLocalModelWarmWithDeterministicOptions() throws {
        let request = OllamaChatRequest(
            model: "qwen3:8b",
            messages: [.user("Hi")],
            stream: true,
            think: false
        )

        let payload = try XCTUnwrap(String(data: JSONEncoder().encode(request), encoding: .utf8))

        XCTAssertTrue(payload.contains("\"keep_alive\":\"30m\""))
        XCTAssertTrue(payload.contains("\"temperature\":0.2"))
        XCTAssertTrue(payload.contains("\"num_predict\":256"))
    }

    func testServerFailureExposesActionableError() async {
        let client = OllamaClient(baseURL: URL(string: "http://127.0.0.1:11434")!, session: mockSession())
        MockOllamaURLProtocol.handler = { _ in Self.response(status: 500, body: #"{"error":"model missing"}"#) }

        do {
            _ = try await client.models()
            XCTFail("Expected Ollama server failure")
        } catch let error as OllamaClientError {
            XCTAssertEqual(error, .server(status: 500, message: "model missing"))
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }

    func testEmbeddingsDecodesVectors() async throws {
        let client = OllamaClient(baseURL: URL(string: "http://127.0.0.1:11434")!, session: mockSession())
        MockOllamaURLProtocol.handler = { request in
            XCTAssertEqual(request.url?.path, "/api/embed")
            return Self.response(body: #"{"embeddings":[[0.25,0.5,-0.25]]}"#)
        }

        let vectors = try await client.embeddings(model: "nomic-embed-text", input: ["NotchBrain"])

        XCTAssertEqual(vectors, [[0.25, 0.5, -0.25]])
    }

    func testRetriesTransientLocalConnection() async throws {
        let client = OllamaClient(baseURL: URL(string: "http://127.0.0.1:11434")!, session: mockSession(), retryLimit: 1)
        var attempts = 0
        MockOllamaURLProtocol.handler = { _ in
            attempts += 1
            if attempts == 1 { throw URLError(.cannotConnectToHost) }
            return Self.response(body: #"{"models":[]}"#)
        }

        let models = try await client.models()

        XCTAssertTrue(models.isEmpty)
        XCTAssertEqual(attempts, 2)
    }

    func testEmbeddingsForIndexingSendExactlyOneRequestWhenTheRunnerFails() async {
        let client = OllamaClient(
            baseURL: URL(string: "http://127.0.0.1:11434")!,
            session: mockSession(),
            retryDelay: .milliseconds(1)
        )
        var attempts = 0
        MockOllamaURLProtocol.handler = { _ in
            attempts += 1
            return Self.response(status: 500, body: #"{"error":"do embedding request: EOF"}"#)
        }

        do {
            _ = try await client.embeddings(model: "nomic-embed-text", input: ["NotchBrain"], retriesTransientFailures: false)
            XCTFail("Expected Ollama server failure")
        } catch let error as OllamaClientError {
            XCTAssertEqual(error, .server(status: 500, message: "do embedding request: EOF"))
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
        XCTAssertEqual(attempts, 1)

        // The interactive path keeps its two quick retries.
        attempts = 0
        _ = try? await client.embeddings(model: "nomic-embed-text", input: ["NotchBrain"])
        XCTAssertEqual(attempts, 3)
    }

    func testProviderIndexingEmbeddingsDoNotRetryAnUnreachableOllama() async {
        let provider = OllamaProvider(client: OllamaClient(
            baseURL: URL(string: "http://127.0.0.1:11434")!,
            session: mockSession(),
            retryDelay: .milliseconds(1)
        ))
        var attempts = 0
        MockOllamaURLProtocol.handler = { _ in
            attempts += 1
            throw URLError(.cannotConnectToHost)
        }

        do {
            _ = try await provider.embeddingsOnce(model: "nomic-embed-text", input: ["NotchBrain"])
            XCTFail("Expected a connection failure")
        } catch let error as OllamaClientError {
            guard case .connection = error else { return XCTFail("Unexpected error: \(error)") }
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
        XCTAssertEqual(attempts, 1)
    }

    func testRequestThatTimesOutIsReportedAsTimedOutNotAsUnreachable() async {
        let client = OllamaClient(
            baseURL: URL(string: "http://127.0.0.1:11434")!,
            session: mockSession(),
            retryDelay: .milliseconds(1)
        )
        var attempts = 0
        MockOllamaURLProtocol.handler = { _ in
            attempts += 1
            throw URLError(.timedOut)
        }

        do {
            _ = try await client.embeddings(model: "nomic-embed-text", input: ["NotchBrain"], retriesTransientFailures: false)
            XCTFail("Expected a timeout")
        } catch let error as OllamaClientError {
            XCTAssertEqual(error, .timedOut)
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
        XCTAssertEqual(attempts, 1)

        // A refused connection is still a connection failure.
        MockOllamaURLProtocol.handler = { _ in throw URLError(.cannotConnectToHost) }
        do {
            _ = try await client.embeddings(model: "nomic-embed-text", input: ["NotchBrain"], retriesTransientFailures: false)
            XCTFail("Expected a connection failure")
        } catch let error as OllamaClientError {
            guard case .connection = error else { return XCTFail("Unexpected error: \(error)") }
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }

    func testIndexingEmbedRequestGetsTwoMinutesAndInteractiveRequestsThirtySeconds() async throws {
        let client = OllamaClient(baseURL: URL(string: "http://127.0.0.1:11434")!, session: mockSession())
        var timeouts: [TimeInterval] = []
        MockOllamaURLProtocol.handler = { request in
            timeouts.append(request.timeoutInterval)
            return Self.response(body: #"{"embeddings":[[0.5]]}"#)
        }

        _ = try await OllamaProvider(client: client).embeddingsOnce(model: "nomic-embed-text", input: ["NotchBrain"])
        _ = try await OllamaProvider(client: client).embeddings(model: "nomic-embed-text", input: ["NotchBrain"])

        XCTAssertEqual(timeouts, [120, 30])
    }

    func testEmbeddingRequestBoundsEveryInputAndKeepsItsBeginning() async throws {
        let client = OllamaClient(baseURL: URL(string: "http://127.0.0.1:11434")!, session: mockSession())
        let short = "A short passage"
        let long = "HEADER " + String(repeating: "é", count: 20_000)
        var sentInputs: [String] = []
        MockOllamaURLProtocol.handler = { request in
            let body = try XCTUnwrap(Self.bodyData(of: request))
            let object = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
            sentInputs = try XCTUnwrap(object["input"] as? [String])
            return Self.response(body: #"{"embeddings":[[0.5],[0.5]]}"#)
        }

        _ = try await client.embeddings(model: "nomic-embed-text", input: [short, long])

        XCTAssertEqual(sentInputs.count, 2)
        XCTAssertEqual(sentInputs[0], short)
        XCTAssertEqual(sentInputs[1].unicodeScalars.count, OllamaEmbeddingInput.maximumCharacterCount)
        XCTAssertTrue(sentInputs[1].hasPrefix("HEADER é"))
        XCTAssertLessThanOrEqual(OllamaEmbeddingInput.maximumCharacterCount, 6_000)
    }

    func testEmbeddingInputBoundLeavesTextAtTheLimitUntouched() {
        let limit = OllamaEmbeddingInput.maximumCharacterCount
        let atLimit = String(repeating: "a", count: limit)
        let multibyteUnderLimit = String(repeating: "界", count: limit - 1)

        XCTAssertEqual(OllamaEmbeddingInput.bounded(atLimit), atLimit)
        XCTAssertEqual(OllamaEmbeddingInput.bounded(multibyteUnderLimit), multibyteUnderLimit)
        XCTAssertEqual(OllamaEmbeddingInput.bounded(atLimit + "b"), atLimit)
        XCTAssertEqual(OllamaEmbeddingInput.bounded(""), "")
    }

    private static func bodyData(of request: URLRequest) -> Data? {
        if let body = request.httpBody { return body }
        guard let stream = request.httpBodyStream else { return nil }
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 16_384)
        while stream.hasBytesAvailable {
            let count = stream.read(&buffer, maxLength: buffer.count)
            guard count > 0 else { break }
            data.append(buffer, count: count)
        }
        return data
    }

    private func mockSession() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [MockOllamaURLProtocol.self]
        return URLSession(configuration: configuration)
    }

    private static func response(status: Int = 200, body: String) -> MockOllamaURLProtocol.Response {
        .init(status: status, body: Data(body.utf8))
    }
}

private final class MockOllamaURLProtocol: URLProtocol, @unchecked Sendable {
    struct Response: Sendable {
        let status: Int
        let body: Data
    }

    nonisolated(unsafe) static var handler: ((URLRequest) throws -> Response)?
    nonisolated(unsafe) static var delay: TimeInterval = 0

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let handler = Self.handler else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        let response: Response
        do {
            response = try handler(request)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
            return
        }
        if Self.delay > 0 {
            DispatchQueue.global().asyncAfter(deadline: .now() + Self.delay) { [weak self, response] in
                self?.complete(with: response)
            }
        } else {
            complete(with: response)
        }
    }

    private func complete(with response: Response) {
        let urlResponse = HTTPURLResponse(
            url: request.url!,
            statusCode: response.status,
            httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": "application/json"]
        )!
        client?.urlProtocol(self, didReceive: urlResponse, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: response.body)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
