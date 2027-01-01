import Foundation

enum OllamaClientError: Error, Sendable, Equatable, LocalizedError {
    case connection(String)
    case server(status: Int, message: String)
    case malformedResponse
    case cancelled
    case timedOut

    var errorDescription: String? {
        switch self {
        case .connection:
            return "MacBrain could not reach Ollama at localhost:11434. Start Ollama, then try again."
        case let .server(_, message):
            return message.isEmpty ? "Ollama could not complete this request." : message
        case .malformedResponse:
            return "Ollama returned an unreadable local response."
        case .cancelled:
            return "Local generation was cancelled."
        case .timedOut:
            return "MacBrain did not receive a local response in time. Try again or choose a smaller model in Settings."
        }
    }
}

struct OllamaClient: Sendable {
    private let baseURL: URL
    private let session: URLSession
    private let retryLimit: Int
    private let retryDelay: Duration
    private let firstTokenTimeout: Duration

    /// - Parameter firstTokenTimeout: How long a chat may take to send its
    ///   first line. It covers loading the model and evaluating the whole
    ///   prompt: 6–7k tokens took 14 s warm on an M-series Mac, so a cold
    ///   load or a slower Mac needs well over that.
    init(
        baseURL: URL = URL(string: "http://127.0.0.1:11434")!,
        session: URLSession = .shared,
        retryLimit: Int = 2,
        retryDelay: Duration = .milliseconds(250),
        firstTokenTimeout: Duration = .seconds(60)
    ) {
        self.baseURL = baseURL
        self.session = session
        self.retryLimit = max(0, retryLimit)
        self.retryDelay = retryDelay
        self.firstTokenTimeout = firstTokenTimeout
    }

    /// Whether Ollama answers this name from its own servers. It does so for
    /// every `:cloud` and `-cloud` tag, installed or not, so such a name must
    /// never be sent: the question and its sources would leave the Mac.
    static func isCloudModel(_ name: String) -> Bool {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard let colon = name.lastIndex(of: ":") else { return false }
        let tag = name[name.index(after: colon)...]
        return !tag.contains("/") && (tag == "cloud" || tag.hasSuffix("-cloud"))
    }

    private func requireLocalModel(_ name: String) throws {
        guard !Self.isCloudModel(name) else {
            throw OllamaClientError.server(
                status: 403,
                message: "\(name) runs on Ollama’s servers, not on this Mac. Choose a local model in Settings."
            )
        }
    }

    func health() async throws {
        _ = try await request(path: "/api/version", method: "GET")
    }

    func models() async throws -> [InferenceModel] {
        try installedModels(from: await request(path: "/api/tags", method: "GET"))
    }

    /// The installed models' digests, asked once and given up quickly: a
    /// question or an indexing pass asks this on its way, and the last known
    /// digests serve when there is no reply.
    func modelDigests() async throws -> ModelDigests {
        let data = try await performRequest(path: "/api/tags", method: "GET", body: nil, retryLimit: 0, timeout: 2)
        return ModelDigests(try installedModels(from: data))
    }

    private func installedModels(from data: Data) throws -> [InferenceModel] {
        let response = try decode(OllamaTagsResponse.self, from: data)
        return response.models.filter { !$0.runsElsewhere }.map {
            InferenceModel(
                name: canonicalModelName($0.name),
                size: $0.size,
                parameterSize: $0.details?.parameterSize,
                quantization: $0.details?.quantizationLevel,
                digest: $0.digest
            )
        }
    }

    /// How long a request may go without a response.
    static let interactiveRequestTimeout: TimeInterval = 30
    /// A background embedding batch gets longer: nothing interactive waits on
    /// it, and a slow machine must still be able to finish a batch.
    static let indexingEmbedTimeout: TimeInterval = 120

    /// `retriesTransientFailures: false` sends the request exactly once. The
    /// indexing jobs use it: they own the retry policy (attempt cap and
    /// backoff), and a second request 250 ms after a crashed runner only hits
    /// the runner again while it restarts.
    func embeddings(
        model: String,
        input: [String],
        retriesTransientFailures: Bool = true,
        timeout: TimeInterval = OllamaClient.interactiveRequestTimeout
    ) async throws -> [[Float]] {
        try requireLocalModel(model)
        let data = try await request(
            path: "/api/embed",
            method: "POST",
            body: OllamaEmbeddingRequest(model: model, input: input.map(OllamaEmbeddingInput.bounded)),
            retryLimit: retriesTransientFailures ? retryLimit : 0,
            timeout: timeout
        )
        return try decode(OllamaEmbeddingResponse.self, from: data).embeddings
    }

    func streamChat(model: String, messages: [InferenceChatMessage]) -> AsyncThrowingStream<String, Error> {
        stream(
            model: model,
            path: "/api/chat",
            body: OllamaChatRequest(model: model, messages: messages, stream: true, think: false),
            firstTokenTimeout: firstTokenTimeout
        ) { data in
            try decode(OllamaChatEvent.self, from: data).message?.content ?? ""
        }
    }

    /// `streamChat` with how the answer ended, from the last line's
    /// `done_reason` and token counts.
    func streamChatEvents(model: String, messages: [InferenceChatMessage]) -> AsyncThrowingStream<ChatStreamEvent, Error> {
        let lines = stream(
            model: model,
            path: "/api/chat",
            body: OllamaChatRequest(model: model, messages: messages, stream: true, think: false),
            firstTokenTimeout: firstTokenTimeout
        ) { data in
            try decode(OllamaChatEvent.self, from: data)
        }
        return AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    var completion = ChatCompletion.unknown
                    for try await line in lines {
                        if let content = line.message?.content, !content.isEmpty {
                            continuation.yield(.token(content))
                        }
                        if line.done == true {
                            completion = ChatCompletion(
                                doneReason: line.doneReason,
                                promptTokens: line.promptEvalCount,
                                answerTokens: line.evalCount,
                                loadMilliseconds: line.loadDuration.map { Int($0 / 1_000_000) }
                            )
                        }
                    }
                    continuation.yield(.finished(completion))
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    /// One short, non-streamed chat reply, sent once (no retry) and given
    /// up after `timeout`: for a quick routing question asked of the chat
    /// model (`OllamaQuestionIntentClassifier`), not for answers.
    func chatOnce(
        model: String,
        messages: [InferenceChatMessage],
        options: OllamaChatOptions,
        keepAlive: String = OllamaChatRequest.chatKeepAlive,
        timeout: TimeInterval
    ) async throws -> String {
        try requireLocalModel(model)
        let data = try await request(
            path: "/api/chat",
            method: "POST",
            body: OllamaChatRequest(
                model: model,
                messages: messages,
                stream: false,
                think: false,
                keepAlive: keepAlive,
                options: options
            ),
            retryLimit: 0,
            timeout: timeout
        )
        return try decode(OllamaChatEvent.self, from: data).message?.content ?? ""
    }

    func pull(model: String) -> AsyncThrowingStream<OllamaPullProgress, Error> {
        stream(model: model, path: "/api/pull", body: OllamaPullRequest(name: model, stream: true), firstTokenTimeout: nil) { data in
            let event = try decode(OllamaPullEvent.self, from: data)
            return OllamaPullProgress(status: event.status, completed: event.completed, total: event.total)
        }
    }

    func unload(model: String) async throws {
        try requireLocalModel(model)
        _ = try await request(path: "/api/chat", method: "POST", body: OllamaUnloadRequest(model: model))
    }

    private func stream<Element: Sendable, Body: Encodable & Sendable>(
        model: String,
        path: String,
        body: Body,
        firstTokenTimeout: Duration?,
        transform: @escaping @Sendable (Data) throws -> Element
    ) -> AsyncThrowingStream<Element, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                let watchdog = FirstTokenWatchdog()
                let timeoutTask = firstTokenTimeout.map { timeout in
                    Task {
                        do {
                            try await Task.sleep(for: timeout)
                            guard !Task.isCancelled, await !watchdog.didReceiveToken() else { return }
                            await watchdog.markTimedOut()
                            continuation.finish(throwing: OllamaClientError.timedOut)
                        } catch {
                            // Cancellation means a local token arrived or the stream ended.
                        }
                    }
                }
                defer { timeoutTask?.cancel() }
                do {
                    try requireLocalModel(model)
                    try await streamRequest(
                        path: path,
                        body: body,
                        transform: transform,
                        continuation: continuation,
                        onFirstElement: { await watchdog.markReceivedToken() }
                    )
                    guard !(await watchdog.didTimeOut()) else { return }
                    continuation.finish()
                } catch is CancellationError {
                    continuation.finish(throwing: OllamaClientError.cancelled)
                } catch let error as OllamaClientError {
                    continuation.finish(throwing: error)
                } catch {
                    continuation.finish(throwing: OllamaClientError.connection(error.localizedDescription))
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    private func streamRequest<Element: Sendable, Body: Encodable & Sendable>(
        path: String,
        body: Body,
        transform: @escaping @Sendable (Data) throws -> Element,
        continuation: AsyncThrowingStream<Element, Error>.Continuation,
        onFirstElement: @escaping @Sendable () async -> Void
    ) async throws {
        let encodedBody = try JSONEncoder().encode(body)
        var request = makeRequest(path: path, method: "POST", body: encodedBody)
        // URLSession's timeout is the longest wait between bytes; before the
        // first line it must outlast the first-token watchdog.
        request.timeoutInterval = max(
            request.timeoutInterval,
            Double(firstTokenTimeout.components.seconds) + 15
        )

        for attempt in 0...retryLimit {
            do {
                let (bytes, response) = try await session.bytes(for: request)
                guard let http = response as? HTTPURLResponse else {
                    throw OllamaClientError.malformedResponse
                }

                guard (200..<300).contains(http.statusCode) else {
                    var errorData = Data()
                    for try await byte in bytes {
                        errorData.append(byte)
                    }
                    let message = (try? decode(OllamaErrorResponse.self, from: errorData).error) ?? ""
                    throw OllamaClientError.server(status: http.statusCode, message: message)
                }

                for try await line in bytes.lines where !line.isEmpty {
                    try Task.checkCancellation()
                    let element = try transform(Data(line.utf8))
                    await onFirstElement()
                    continuation.yield(element)
                }
                return
            } catch let error as OllamaClientError {
                if attempt < retryLimit, error.isTransient {
                    try await Task.sleep(for: retryDelay)
                    continue
                }
                throw error
            } catch is CancellationError {
                throw OllamaClientError.cancelled
            } catch {
                if attempt < retryLimit {
                    try await Task.sleep(for: retryDelay)
                    continue
                }
                throw OllamaClientError.connection(error.localizedDescription)
            }
        }

        throw OllamaClientError.connection("Ollama streaming request did not complete.")
    }

    private func request(path: String, method: String) async throws -> Data {
        try await performRequest(path: path, method: method, body: nil, retryLimit: retryLimit)
    }

    private func request<Body: Encodable & Sendable>(
        path: String,
        method: String,
        body: Body,
        retryLimit: Int? = nil,
        timeout: TimeInterval = OllamaClient.interactiveRequestTimeout
    ) async throws -> Data {
        let encodedBody = try JSONEncoder().encode(body)
        return try await performRequest(
            path: path,
            method: method,
            body: encodedBody,
            retryLimit: retryLimit ?? self.retryLimit,
            timeout: timeout
        )
    }

    private func performRequest(
        path: String,
        method: String,
        body: Data?,
        retryLimit: Int,
        timeout: TimeInterval = OllamaClient.interactiveRequestTimeout
    ) async throws -> Data {
        let request = makeRequest(path: path, method: method, body: body, timeout: timeout)

        for attempt in 0...retryLimit {
            do {
                let (data, response) = try await session.data(for: request)
                guard let http = response as? HTTPURLResponse else { throw OllamaClientError.malformedResponse }
                guard (200..<300).contains(http.statusCode) else {
                    let message = (try? decode(OllamaErrorResponse.self, from: data).error) ?? ""
                    throw OllamaClientError.server(status: http.statusCode, message: message)
                }
                return data
            } catch let error as OllamaClientError {
                if attempt < retryLimit, error.isTransient {
                    try await Task.sleep(for: retryDelay)
                    continue
                }
                throw error
            } catch is CancellationError {
                throw OllamaClientError.cancelled
            } catch {
                if attempt < retryLimit {
                    try await Task.sleep(for: retryDelay)
                    continue
                }
                // Ollama accepted the connection and did not answer in time.
                // That is not the same as Ollama not running, and callers
                // that retry need to tell the two apart.
                if (error as? URLError)?.code == .timedOut {
                    throw OllamaClientError.timedOut
                }
                throw OllamaClientError.connection(error.localizedDescription)
            }
        }
        throw OllamaClientError.connection("Ollama request did not complete.")
    }

    private func makeRequest(
        path: String,
        method: String,
        body: Data?,
        timeout: TimeInterval = OllamaClient.interactiveRequestTimeout
    ) -> URLRequest {
        var request = URLRequest(url: baseURL.appending(path: path))
        request.httpMethod = method
        request.timeoutInterval = timeout
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if let body {
            request.httpBody = body
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        return request
    }

    private func canonicalModelName(_ name: String) -> String {
        name.hasSuffix(":latest") ? String(name.dropLast(7)) : name
    }

    private func decode<Value: Decodable>(_ type: Value.Type, from data: Data) throws -> Value {
        do {
            return try JSONDecoder().decode(type, from: data)
        } catch {
            throw OllamaClientError.malformedResponse
        }
    }
}

private actor FirstTokenWatchdog {
    private var receivedToken = false
    private var timedOut = false

    func markReceivedToken() {
        receivedToken = true
    }

    func markTimedOut() {
        timedOut = true
    }

    func didReceiveToken() -> Bool { receivedToken }
    func didTimeOut() -> Bool { timedOut }
}

extension OllamaClientError {
    /// The model refused the prompt as longer than its context window. Only
    /// happens with `truncate` off; see `OllamaChatRequest`.
    var isContextOverflow: Bool {
        guard case let .server(status, message) = self, status == 400 else { return false }
        return message.localizedCaseInsensitiveContains("context")
    }

    /// The prompt's size in tokens, when the overflow error states it
    /// ("request (9480 tokens) exceeds the available context size").
    var reportedPromptTokens: Int? {
        guard isContextOverflow, case let .server(_, message) = self,
              let match = message.firstMatch(of: /\((\d+) tokens\)/)
        else { return nil }
        return Int(match.output.1)
    }
}

private extension OllamaClientError {
    var isTransient: Bool {
        switch self {
        case .connection: true
        case let .server(status, _): status >= 500
        case .malformedResponse, .cancelled, .timedOut: false
        }
    }
}

private struct OllamaTagsResponse: Decodable {
    let models: [OllamaModel]
}

private struct OllamaModel: Decodable {
    let name: String
    let size: Int64?
    let digest: String?
    let details: OllamaModelDetails?
    let remoteModel: String?
    let remoteHost: String?

    /// A model that only has a name here and runs on another computer.
    var runsElsewhere: Bool {
        remoteModel?.isEmpty == false || remoteHost?.isEmpty == false || OllamaClient.isCloudModel(name)
    }

    enum CodingKeys: String, CodingKey {
        case name, size, digest, details
        case remoteModel = "remote_model"
        case remoteHost = "remote_host"
    }
}

private struct OllamaModelDetails: Decodable {
    let parameterSize: String?
    let quantizationLevel: String?

    enum CodingKeys: String, CodingKey {
        case parameterSize = "parameter_size"
        case quantizationLevel = "quantization_level"
    }
}

private struct OllamaEmbeddingRequest: Encodable {
    let model: String
    let input: [String]
}

/// Bounds every text sent to `/api/embed`, at the point the request is built,
/// so one over-long input can never be the reason a request fails.
enum OllamaEmbeddingInput {
    /// nomic-embed-text runs with a 2,048-token context in Ollama. 6,000
    /// characters stays inside it for ordinary prose; denser text is cut again
    /// by Ollama, and a chunk the model still cannot embed is set aside by the
    /// indexing job without costing the chunks around it.
    static let maximumCharacterCount = 6_000

    /// `text` cut to at most `maximumCharacterCount` Unicode scalars, keeping
    /// its beginning (the part that carries any prefix or header).
    static func bounded(_ text: String) -> String {
        // UTF-8 length is at least the scalar count, so short text is not walked.
        guard text.utf8.count > maximumCharacterCount else { return text }
        var scalars = String.UnicodeScalarView()
        scalars.append(contentsOf: text.unicodeScalars.prefix(maximumCharacterCount))
        return String(scalars)
    }
}

private struct OllamaEmbeddingResponse: Decodable {
    let embeddings: [[Float]]
}

/// A chat request.
///
/// `truncate` and `shift` are always off. With either on, Ollama fits an
/// over-long conversation to the context window by silently discarding the
/// start of the prompt, which is the grounded instructions and the first
/// source blocks. Off, a prompt longer than the window fails with HTTP 400
/// (`OllamaClientError.isContextOverflow`) and an answer that reaches the end
/// of the window stops there (`done_reason` "length"). Checked against Ollama
/// 0.40.21 with qwen3:8b: a 9,400-token prompt returns 400 instead of 200
/// with its first half gone.
struct OllamaChatRequest: Encodable {
    let model: String
    let messages: [InferenceChatMessage]
    let stream: Bool
    let think: Bool
    let truncate = false
    let shift = false
    let keepAlive: String
    let options: OllamaChatOptions

    /// How long Ollama keeps the chat model loaded after a request.
    static let chatKeepAlive = "30m"

    init(
        model: String,
        messages: [InferenceChatMessage],
        stream: Bool,
        think: Bool,
        keepAlive: String = OllamaChatRequest.chatKeepAlive,
        options: OllamaChatOptions = .macBrainDefaults
    ) {
        self.model = model
        self.messages = messages
        self.stream = stream
        self.think = think
        self.keepAlive = keepAlive
        self.options = options
    }

    enum CodingKeys: String, CodingKey {
        case model, messages, stream, think, truncate, shift, options
        case keepAlive = "keep_alive"
    }
}

struct OllamaChatOptions: Encodable {
    let temperature: Double
    let numContext: Int
    let numPredict: Int

    /// The window and answer length come from `PromptBudgetPolicy`, which
    /// sizes the prompt to fit them.
    static let macBrainDefaults = Self(
        temperature: 0.2,
        numContext: PromptBudgetPolicy.standard.contextWindowTokens,
        numPredict: PromptBudgetPolicy.standard.answerTokens
    )

    enum CodingKeys: String, CodingKey {
        case temperature
        case numContext = "num_ctx"
        case numPredict = "num_predict"
    }
}

private struct OllamaChatEvent: Decodable, Sendable {
    let message: InferenceChatMessage?
    let done: Bool?
    let doneReason: String?
    let promptEvalCount: Int?
    let evalCount: Int?
    /// Nanoseconds.
    let loadDuration: Int64?

    enum CodingKeys: String, CodingKey {
        case message, done
        case loadDuration = "load_duration"
        case doneReason = "done_reason"
        case promptEvalCount = "prompt_eval_count"
        case evalCount = "eval_count"
    }
}

private struct OllamaPullRequest: Encodable {
    let name: String
    let stream: Bool
}

private struct OllamaUnloadRequest: Encodable {
    let model: String
    let messages: [InferenceChatMessage] = []
    let keepAlive = "0"
    let stream = false

    enum CodingKeys: String, CodingKey {
        case model, messages, stream
        case keepAlive = "keep_alive"
    }
}

private struct OllamaPullEvent: Decodable {
    let status: String
    let completed: Int64?
    let total: Int64?
}

private struct OllamaErrorResponse: Decodable {
    let error: String
}
