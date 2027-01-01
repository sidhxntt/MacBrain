import Foundation
import XCTest
@testable import MacBrain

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

    func testOnlineModelsAreNotListed() async throws {
        let client = OllamaClient(baseURL: URL(string: "http://127.0.0.1:11434")!, session: mockSession())
        MockOllamaURLProtocol.handler = { _ in
            Self.response(body: #"{"models":[{"name":"qwen3:8b"},{"name":"gpt-oss:120b-cloud"},{"name":"gemma4:cloud"},{"name":"my-alias:latest","remote_model":"gpt-oss:120b","remote_host":"https://ollama.com:443"}]}"#)
        }

        let models = try await client.models()

        XCTAssertEqual(models.map(\.name), ["qwen3:8b"])
    }

    func testNothingIsSentToAnOnlineModel() async throws {
        let client = OllamaClient(baseURL: URL(string: "http://127.0.0.1:11434")!, session: mockSession())
        MockOllamaURLProtocol.handler = { _ in
            XCTFail("A request was sent for an online model.")
            return Self.response(body: "{}")
        }

        for name in ["gemma4:cloud", "gpt-oss:120b-cloud", " Gemma4:CLOUD "] {
            do {
                for try await _ in client.streamChat(model: name, messages: [.init(role: .user, content: "Hi")]) {}
                XCTFail("\(name) was asked.")
            } catch {
                XCTAssertEqual((error as? OllamaClientError)?.isOnlineModelRefusal, true, name)
            }
            do {
                _ = try await client.embeddings(model: name, input: ["Hi"])
                XCTFail("\(name) was asked.")
            } catch {
                XCTAssertEqual((error as? OllamaClientError)?.isOnlineModelRefusal, true, name)
            }
        }
    }

    func testLocalModelNamesAreNotTakenForOnlineOnes() {
        for name in ["qwen3:8b", "nomic-embed-text", "someone/word-cloud", "cloud", "cloud:7b"] {
            XCTAssertFalse(OllamaClient.isCloudModel(name), name)
        }
    }

    func testModelDigestsAreAskedOnceAndReadFromTheTagsResponse() async throws {
        let client = OllamaClient(baseURL: URL(string: "http://127.0.0.1:11434")!, session: mockSession())
        MockOllamaURLProtocol.handler = { _ in
            Self.response(body: #"{"models":[{"name":"nomic-embed-text:latest","digest":"0a1b"},{"name":"qwen3:8b"}]}"#)
        }

        let digests = try await client.modelDigests()

        XCTAssertEqual(digests["nomic-embed-text"], "0a1b")
        XCTAssertNil(digests["qwen3:8b"])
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
        XCTAssertTrue(payload.contains("\"num_predict\":1024"))
        XCTAssertTrue(payload.contains("\"num_ctx\":8192"))
    }

    func testStreamingChatAsksForNoThinkingAndNeverSurfacesThinkingText() async throws {
        let client = OllamaClient(baseURL: URL(string: "http://127.0.0.1:11434")!, session: mockSession())
        let sentBody = SentBody()
        MockOllamaURLProtocol.handler = { request in
            sentBody.set(Self.body(of: request))
            // A model that reasons anyway reports it in `thinking`, apart
            // from the visible `content`.
            return Self.response(body: """
            {"message":{"role":"assistant","content":"","thinking":"The user wants a greeting."},"done":false}
            {"message":{"role":"assistant","content":"Hello"},"done":true}
            """)
        }

        var tokens: [String] = []
        for try await token in client.streamChat(model: "qwen3:8b", messages: [.user("Hi")]) {
            tokens.append(token)
        }

        XCTAssertEqual(tokens.joined(), "Hello")
        let body = try XCTUnwrap(sentBody.value)
        XCTAssertTrue(body.contains("\"think\":false"), "Thinking tokens would be spent from num_predict.")
        XCTAssertTrue(body.contains("\"num_predict\":1024"))
    }

    /// With `truncate` or `shift` on, Ollama drops the start of a prompt that
    /// does not fit (the grounded instructions and first sources) and answers
    /// anyway. Off, it refuses with HTTP 400, which the responder handles.
    func testChatRequestNeverLetsOllamaCutThePrompt() async throws {
        let client = OllamaClient(baseURL: URL(string: "http://127.0.0.1:11434")!, session: mockSession())
        let sentBody = SentBody()
        MockOllamaURLProtocol.handler = { request in
            sentBody.set(Self.body(of: request))
            return Self.response(
                status: 400,
                body: #"{"error":"the prompt is longer than the context length currently available to the model; shorten the prompt"}"#
            )
        }

        do {
            for try await _ in client.streamChat(model: "qwen3:8b", messages: [.user("Hi")]) {}
            XCTFail("Expected the refusal")
        } catch let error as OllamaClientError {
            XCTAssertTrue(error.isContextOverflow)
            XCTAssertNil(error.reportedPromptTokens)
        }

        let body = try XCTUnwrap(sentBody.value)
        XCTAssertTrue(body.contains("\"truncate\":false"))
        XCTAssertTrue(body.contains("\"shift\":false"))
    }

    func testChatEventsReportHowTheAnswerEnded() async throws {
        let client = OllamaClient(baseURL: URL(string: "http://127.0.0.1:11434")!, session: mockSession())
        let timeout = SentBody()
        MockOllamaURLProtocol.handler = { request in
            timeout.set(String(request.timeoutInterval))
            return Self.response(body: """
            {"message":{"role":"assistant","content":"Cut "},"done":false}
            {"message":{"role":"assistant","content":"off"},"done":false}
            {"message":{"role":"assistant","content":""},"done":true,"done_reason":"length","prompt_eval_count":7691,"eval_count":501}
            """)
        }

        var events = [ChatStreamEvent]()
        for try await event in client.streamChatEvents(model: "qwen3:8b", messages: [.user("Hi")]) {
            events.append(event)
        }

        XCTAssertEqual(events, [
            .token("Cut "),
            .token("off"),
            .finished(ChatCompletion(doneReason: "length", promptTokens: 7_691, answerTokens: 501)),
        ])
        guard case let .finished(completion) = events.last else { return XCTFail() }
        XCTAssertTrue(completion.wasCut)
        XCTAssertTrue(completion.filledWindow(8_192))
        XCTAssertFalse(ChatCompletion(doneReason: "length", promptTokens: 3_000, answerTokens: 1_024).filledWindow(8_192))
        XCTAssertFalse(ChatCompletion(doneReason: "stop", promptTokens: 7_691, answerTokens: 501).wasCut)
        // Loading the model and reading a long prompt happen before the first
        // line: the connection must wait at least as long as the watchdog.
        XCTAssertGreaterThanOrEqual(Double(try XCTUnwrap(timeout.value)) ?? 0, 75)
    }

    func testContextOverflowIsRecognisedWithTheSizeItReports() {
        let sized = OllamaClientError.server(
            status: 400,
            message: "request (9480 tokens) exceeds the available context size (8192 tokens), try increasing it"
        )

        XCTAssertTrue(sized.isContextOverflow)
        XCTAssertEqual(sized.reportedPromptTokens, 9_480)
        XCTAssertFalse(OllamaClientError.server(status: 400, message: "invalid model name").isContextOverflow)
        XCTAssertFalse(OllamaClientError.server(status: 500, message: "context canceled").isContextOverflow)
        XCTAssertFalse(OllamaClientError.timedOut.isContextOverflow)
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

        let vectors = try await client.embeddings(model: "nomic-embed-text", input: ["MacBrain"])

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
            _ = try await client.embeddings(model: "nomic-embed-text", input: ["MacBrain"], retriesTransientFailures: false)
            XCTFail("Expected Ollama server failure")
        } catch let error as OllamaClientError {
            XCTAssertEqual(error, .server(status: 500, message: "do embedding request: EOF"))
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
        XCTAssertEqual(attempts, 1)

        // The interactive path keeps its two quick retries.
        attempts = 0
        _ = try? await client.embeddings(model: "nomic-embed-text", input: ["MacBrain"])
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
            _ = try await provider.embeddingsOnce(model: "nomic-embed-text", input: ["MacBrain"])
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
            _ = try await client.embeddings(model: "nomic-embed-text", input: ["MacBrain"], retriesTransientFailures: false)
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
            _ = try await client.embeddings(model: "nomic-embed-text", input: ["MacBrain"], retriesTransientFailures: false)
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

        _ = try await OllamaProvider(client: client).embeddingsOnce(model: "nomic-embed-text", input: ["MacBrain"])
        _ = try await OllamaProvider(client: client).embeddings(model: "nomic-embed-text", input: ["MacBrain"])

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

    /// The request body as text. `URLProtocol` hands it over as a stream.
    private static func body(of request: URLRequest) -> String? {
        if let data = request.httpBody { return String(data: data, encoding: .utf8) }
        guard let stream = request.httpBodyStream else { return nil }
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4_096)
        while stream.hasBytesAvailable {
            let count = stream.read(&buffer, maxLength: buffer.count)
            guard count > 0 else { break }
            data.append(buffer, count: count)
        }
        return String(data: data, encoding: .utf8)
    }
}

private final class SentBody: @unchecked Sendable {
    private let lock = NSLock()
    private var body: String?

    var value: String? { lock.withLock { body } }
    func set(_ body: String?) { lock.withLock { self.body = body } }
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

private extension OllamaClientError {
    var isOnlineModelRefusal: Bool {
        if case .server(status: 403, _) = self { true } else { false }
    }
}
