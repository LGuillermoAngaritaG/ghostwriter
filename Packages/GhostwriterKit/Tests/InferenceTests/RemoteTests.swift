import Foundation
import Synchronization
import Testing
@testable import Inference

@Suite struct RemoteEndpointTests {
    @Test(arguments: [
        "https://api.openai.com/v1",
        "https://api.anthropic.com/v1",
        "http://localhost:11434/v1",
        "http://127.0.0.1:1234/v1",
        "http://[::1]:8080/v1",
        "  https://openrouter.ai/api/v1  ",
    ])
    func acceptsHTTPSAndServersOnThisMac(address: String) throws {
        _ = try RemoteEndpoint(api: .openAIChat, baseURL: address, model: "m", apiKey: "")
    }

    @Test func refusesPlainHTTPToAnotherHost() {
        #expect(throws: RemoteError.insecureURL) {
            try RemoteEndpoint(api: .openAIChat, baseURL: "http://192.168.1.20:11434/v1", model: "m", apiKey: "k")
        }
        #expect(throws: RemoteError.insecureURL) {
            try RemoteEndpoint(api: .anthropic, baseURL: "http://api.anthropic.com/v1", model: "m", apiKey: "k")
        }
    }

    @Test(arguments: ["http://127.0.0.1.example.com/v1", "http://127.evil.com/v1", "http://127.0.0.256/v1", "http://localhost.example.com/v1"])
    func refusesPlainHTTPToNamesThatLookLocal(address: String) {
        #expect(throws: RemoteError.insecureURL) {
            try RemoteEndpoint(api: .openAIChat, baseURL: address, model: "m", apiKey: "k")
        }
    }

    @Test(arguments: ["", "api.openai.com/v1", "ftp://example.com", "https://user:secret@example.com/v1", "https://example.com/v1?key=1"])
    func refusesAddressesThatAreNotPlainServerURLs(address: String) {
        #expect(throws: RemoteError.invalidURL) {
            try RemoteEndpoint(api: .openAIChat, baseURL: address, model: "m", apiKey: "")
        }
    }

    @Test func needsAModel() {
        #expect(throws: RemoteError.missingModel) {
            try RemoteEndpoint(api: .openAIChat, baseURL: "https://api.openai.com/v1", model: "  ", apiKey: "k")
        }
    }

    @Test func keysAreStoredPerHostAndPort() throws {
        let local = try RemoteEndpoint(api: .openAIChat, baseURL: "http://localhost:11434/v1", model: "m", apiKey: "")
        let remote = try RemoteEndpoint(api: .openAIChat, baseURL: "https://API.openai.com/v1", model: "m", apiKey: "")
        #expect(local.host == "localhost:11434")
        #expect(remote.host == "api.openai.com")
        let ipv6 = try RemoteEndpoint(api: .openAIChat, baseURL: "http://[::1]:8080/v1", model: "m", apiKey: "")
        #expect(ipv6.host == "[::1]:8080")
    }

    @Test func onlyServersOnThisMacMayGoWithoutAKey() throws {
        #expect(try RemoteEndpoint(api: .openAIChat, baseURL: "http://localhost:11434/v1", model: "m", apiKey: "").isOnThisMac)
        #expect(try RemoteEndpoint(api: .openAIChat, baseURL: "http://127.0.0.1:1234/v1", model: "m", apiKey: "").mayReceiveText)
        #expect(try !RemoteEndpoint(api: .openAIChat, baseURL: "https://api.openai.com/v1", model: "m", apiKey: "").isOnThisMac)
        #expect(try !RemoteEndpoint(api: .openAIChat, baseURL: "https://api.openai.com/v1", model: "m", apiKey: "").mayReceiveText)
        #expect(try RemoteEndpoint(api: .openAIChat, baseURL: "https://api.openai.com/v1", model: "m", apiKey: "sk").mayReceiveText)
    }

    @Test func aKeyOfOnlySpacesIsNoKey() throws {
        let endpoint = try RemoteEndpoint(api: .anthropic, baseURL: "https://api.anthropic.com/v1", model: "m", apiKey: "  \n ")
        #expect(endpoint.apiKey.isEmpty)
        #expect(!endpoint.mayReceiveText)
    }

    @Test func eachAPIHasItsPath() throws {
        let base = "https://example.com/v1"
        #expect(try RemoteEndpoint(api: .openAIChat, baseURL: base, model: "m", apiKey: "").url.absoluteString == "https://example.com/v1/chat/completions")
        #expect(try RemoteEndpoint(api: .openAICompletions, baseURL: base, model: "m", apiKey: "").url.absoluteString == "https://example.com/v1/completions")
        #expect(try RemoteEndpoint(api: .anthropic, baseURL: base, model: "m", apiKey: "").url.absoluteString == "https://example.com/v1/messages")
    }
}

@Suite struct RemoteRequestTests {
    let inline = CompletionRequest(prompt: "What I am writing:\n\nLet's plan the ", maxWords: 5, stopStrings: ["Text I recently copied:"])

    private func json(_ request: URLRequest) throws -> [String: Any] {
        let body = try #require(request.httpBody)
        return try #require(JSONSerialization.jsonObject(with: body) as? [String: Any])
    }

    @Test func openAIChatSendsTheKeyAsABearerTokenAndNoSamplingFields() throws {
        let endpoint = try RemoteEndpoint(api: .openAIChat, baseURL: "https://api.openai.com/v1", model: "gpt-test", apiKey: "sk-secret")
        let request = try RemoteWire.urlRequest(for: inline, endpoint: endpoint)
        #expect(request.httpMethod == "POST")
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer sk-secret")
        #expect(request.value(forHTTPHeaderField: "x-api-key") == nil)
        let body = try json(request)
        #expect(body["model"] as? String == "gpt-test")
        #expect(body["max_completion_tokens"] as? Int == 512)
        #expect(body["temperature"] == nil && body["stop"] == nil && body["max_tokens"] == nil)
        let messages = try #require(body["messages"] as? [[String: String]])
        #expect(messages.map { $0["role"] } == ["system", "user"])
        #expect(messages[1]["content"] == inline.prompt)
    }

    @Test func textCompletionsContinueThePromptWithoutItsTrailingSpace() throws {
        let endpoint = try RemoteEndpoint(api: .openAICompletions, baseURL: "http://localhost:8080/v1", model: "base", apiKey: "")
        let request = try RemoteWire.urlRequest(for: inline, endpoint: endpoint)
        #expect(request.value(forHTTPHeaderField: "Authorization") == nil)
        let body = try json(request)
        #expect(body["prompt"] as? String == "What I am writing:\n\nLet's plan the")
        #expect(body["stop"] as? [String] == ["\n"])
        #expect(body["max_tokens"] as? Int == 36)
    }

    @Test func anthropicSendsItsKeyHeaderVersionAndLowEffort() throws {
        let endpoint = try RemoteEndpoint(api: .anthropic, baseURL: "https://api.anthropic.com/v1", model: "claude-opus-5-5", apiKey: "sk-ant-secret")
        let request = try RemoteWire.urlRequest(for: inline, endpoint: endpoint)
        #expect(request.value(forHTTPHeaderField: "x-api-key") == "sk-ant-secret")
        #expect(request.value(forHTTPHeaderField: "anthropic-version") == "2026-10-21")
        #expect(request.value(forHTTPHeaderField: "Authorization") == nil)
        let body = try json(request)
        #expect(body["model"] as? String == "claude-opus-5-5")
        #expect(body["max_tokens"] as? Int == 512)
        #expect((body["output_config"] as? [String: String])?["effort"] == "low")
        #expect(body["temperature"] == nil)
        #expect((body["system"] as? String)?.contains("autocomplete") == true)
        let messages = try #require(body["messages"] as? [[String: String]])
        #expect(messages == [["role": "user", "content": inline.prompt]])
    }

    @Test func chatMessagesEndBeforeThePartialWord() throws {
        let request = CompletionRequest(prompt: "Could you send me the latest ", partialWord: "vers", maxWords: 4)
        for api in [RemoteAPI.openAIChat, .anthropic] {
            let endpoint = try RemoteEndpoint(api: api, baseURL: "https://example.com/v1", model: "m", apiKey: "k")
            let body = try json(try RemoteWire.urlRequest(for: request, endpoint: endpoint))
            let messages = try #require(body["messages"] as? [[String: String]])
            #expect(messages.last?["content"] == "Could you send me the latest ")
        }
    }

    @Test func aPlainRequestLeavesOutTheFieldsOlderServersRefuse() throws {
        let claude = try RemoteEndpoint(api: .anthropic, baseURL: "https://api.anthropic.com/v1", model: "claude-haiku-4-5", apiKey: "k")
        let claudeBody = try json(try RemoteWire.urlRequest(for: inline, endpoint: claude, plain: true))
        #expect(claudeBody["output_config"] == nil)
        #expect(claudeBody["max_tokens"] as? Int == 512)
        let chat = try RemoteEndpoint(api: .openAIChat, baseURL: "http://localhost:1234/v1", model: "m", apiKey: "")
        let chatBody = try json(try RemoteWire.urlRequest(for: inline, endpoint: chat, plain: true))
        #expect(chatBody["max_completion_tokens"] == nil)
        #expect(chatBody["max_tokens"] as? Int == 512)
    }

    @Test func textCompletionDraftsStopAtThePromptLabels() throws {
        let endpoint = try RemoteEndpoint(api: .openAICompletions, baseURL: "http://localhost:8080/v1", model: "base", apiKey: "")
        let draft = CompletionRequest(prompt: "Notes: ", maxWords: 80, mode: .draft, stopStrings: ["", "A:", "B:", "C:", "D:", "E:"])
        let body = try json(try RemoteWire.urlRequest(for: draft, endpoint: endpoint))
        #expect(body["stop"] as? [String] == ["A:", "B:", "C:", "D:"])
    }

    @Test func instructionsNameThePartialWordAndTheTextAfterTheCaret() {
        let request = CompletionRequest(prompt: "I ", partialWord: "wan", textAfter: "tomorrow", maxWords: 4)
        let instructions = RemoteWire.instructions(for: request)
        #expect(instructions.contains("already typed \"wan\""))
        #expect(instructions.contains("at most 4 words"))
        #expect(instructions.contains("Text follows the cursor"))
    }
}

@Suite struct RemoteReplyTests {
    @Test func readsEachAPIsReply() throws {
        let chat = #"{"choices":[{"message":{"role":"assistant","content":"agenda for Monday"}}]}"#
        let text = #"{"choices":[{"text":" agenda for Monday","index":0}]}"#
        let messages = #"{"content":[{"type":"thinking","thinking":""},{"type":"text","text":"agenda for Monday"}],"stop_reason":"end_turn"}"#
        #expect(try RemoteWire.text(from: Data(chat.utf8), api: .openAIChat) == "agenda for Monday")
        #expect(try RemoteWire.text(from: Data(text.utf8), api: .openAICompletions) == " agenda for Monday")
        #expect(try RemoteWire.text(from: Data(messages.utf8), api: .anthropic) == "agenda for Monday")
    }

    @Test func aRefusalSuggestsNothing() throws {
        let reply = #"{"content":[{"type":"text","text":"I can't"}],"stop_reason":"refusal"}"#
        #expect(try RemoteWire.text(from: Data(reply.utf8), api: .anthropic) == "")
    }

    @Test func anUnreadableReplyIsAnError() {
        #expect(throws: RemoteError.unreadableResponse) { try RemoteWire.text(from: Data("<html>".utf8), api: .openAIChat) }
    }
}

@Suite struct RemoteSuggestionTests {
    private func chat(_ reply: String, prompt: String, partial: String = "", after: String = "", words: Int = 8) -> String? {
        let request = CompletionRequest(prompt: prompt, partialWord: partial, textAfter: after, maxWords: words)
        return RemoteWire.suggestion(from: reply, for: request, api: .openAIChat)
    }

    @Test func dropsTheWordTheCaretIsIn() {
        #expect(chat("want to check the numbers", prompt: "I ", partial: "wan") == "t to check the numbers")
        #expect(chat("Wanted to say", prompt: "I ", partial: "wan") == "ted to say")
    }

    @Test func aReplyThatDoesNotFinishTheWordIsDropped() {
        #expect(chat("to check the numbers", prompt: "I ", partial: "wan") == nil)
    }

    @Test func restoresTheSpaceAfterPunctuation() {
        #expect(chat("thanks for the note.", prompt: "Hi Sam,") == " thanks for the note.")
        #expect(chat("  agenda for Monday", prompt: "Let's plan the ") == "agenda for Monday")
        #expect(chat("会議は明日です。", prompt: "はい、") == "会議は明日です。")
    }

    @Test func dropsAnEchoOfTheTextBeforeTheCaret() {
        let prompt = "What I am writing:\n\nThanks for the update, I "
        #expect(chat("Thanks for the update, I will send it today.", prompt: prompt, partial: "will") == " send it today.")
        let sentence = "What I am writing:\n\nThanks for the slides. I will review them and "
        #expect(chat("I will review them and send notes.", prompt: sentence) == "send notes.")
        #expect(chat(" Hi Sam, I need help.", prompt: "What I am writing:\n\nHi Sam,") == " I need help.")
        #expect(chat("Hi team,\n\nQuick update: we ship today.", prompt: "Hi team,\n\nQuick update: ") == "we ship today.")
    }

    @Test func aRepeatedLastWordIsDropped() {
        #expect(chat("report by Friday.", prompt: "Please send the report ") == "by Friday.")
        #expect(chat("and then some", prompt: "bread and ") == "then some")
        #expect(chat("reports by Friday", prompt: "Please send the report ") == "reports by Friday")
        #expect(chat("report", prompt: "The report.") == " report")
    }

    @Test func noSpaceAfterAnOpeningQuote() {
        #expect(chat("hello there", prompt: "He said \"") == "hello there")
        #expect(chat("and left.", prompt: "He said \"hi\"") == " and left.")
    }

    @Test func controlAndInvisibleCharactersAreDropped() {
        #expect(chat("agenda\u{202E}txt.exe\u{0007} for Monday", prompt: "plan the ") == "agendatxt.exe for Monday")
        let hidden = "\u{061C}\u{200B}\u{200E}\u{2060}\u{FEFF}\u{00AD}\u{E0041}\u{E0042}"
        #expect(chat("agenda\(hidden) for Monday", prompt: "plan the ") == "agenda for Monday")
        #expect(RemoteWire.withoutControlCharacters("👩\u{200D}💻 and ❤\u{FE0F}") == "👩\u{200D}💻 and ❤\u{FE0F}")
    }

    @Test func endsAtTheFirstSentenceOrLineAndTheWordLimit() {
        #expect(chat("agenda. Then we eat.", prompt: "plan the ") == "agenda.")
        #expect(chat("agenda\nfor Monday", prompt: "plan the ") == "agenda")
        #expect(chat("one two three four five six", prompt: "count ", words: 3) == "one two three")
        #expect(chat("e.g. lunch at noon", prompt: "something, ") == "e.g. lunch at noon")
    }

    @Test func fitsTheTextAfterTheCaret() {
        #expect(chat("quick", prompt: "the ", after: "fox jumps") == "quick ")
        #expect(chat("to me before Friday.", prompt: "send the report ", after: "before Friday.") == nil)
        #expect(chat("by tomorrow, if possible.", prompt: "send the report ", after: "before Friday.") == nil)
    }

    @Test func nothingWithoutAWord() {
        #expect(chat("...", prompt: "plan the ") == nil)
        #expect(chat("", prompt: "plan the ") == nil)
    }

    @Test func textCompletionsMustWriteTheSpaceTheUserTyped() {
        let request = CompletionRequest(prompt: "Let's plan the ", maxWords: 5)
        #expect(RemoteWire.suggestion(from: " agenda for Monday", for: request, api: .openAICompletions) == "agenda for Monday")
        #expect(RemoteWire.suggestion(from: "ir agenda", for: request, api: .openAICompletions) == nil)
        let mid = CompletionRequest(prompt: "I ", partialWord: "wan", maxWords: 5)
        #expect(RemoteWire.suggestion(from: "t to go", for: mid, api: .openAICompletions) == "t to go")
    }

    @Test func draftsStopWhereTheyRepeatThePrompt() {
        let request = CompletionRequest(
            prompt: "What I am writing:\n\nHi team,\n\nQuick update on the launch: this project is on track for Friday.",
            maxWords: 80, mode: .draft
        )
        let reply = " The docs are ready.\n\nBest regards,\nAnna\n\nWhat I am typing:\n\nHi team,\n\nQuick update on the launch: this project is on track"
        let draft = RemoteWire.suggestion(from: reply, for: request, api: .openAICompletions)
        #expect(draft?.contains("Quick update") == false)
        #expect(draft?.hasPrefix(" The docs are ready.\n\nBest regards,\nAnna") == true)
    }

    @Test func draftsStopAtARepeatedLine() {
        let request = CompletionRequest(prompt: "Notes: ", maxWords: 80, mode: .draft)
        let reply = "Agenda for Monday\nBudget review\nAgenda for Monday\nBudget review"
        #expect(RemoteWire.suggestion(from: reply, for: request, api: .anthropic) == "Agenda for Monday\nBudget review")
    }

    @Test func draftsStopAtAPromptLabel() {
        let request = CompletionRequest(prompt: "Notes: ", maxWords: 80, mode: .draft, stopStrings: ["Text I recently copied:"])
        let reply = "First line.\nSecond line.\n\nText I recently copied:\nsecret"
        #expect(RemoteWire.suggestion(from: reply, for: request, api: .anthropic) == "First line.\nSecond line.")
    }
}

/// Answers requests by host, so tests that run at the same time do not share replies.
final class RemoteStubProtocol: URLProtocol, @unchecked Sendable {
    struct Reply: Sendable {
        var status: Int
        var body: String
        var delay: Duration = .zero
        var redirect: String?
        /// Answers 400 to a request whose body holds this text, as a server that refuses a field does.
        var refusing: String?
        /// Sends `Content-Length`; without it the reply arrives with no length, as a streamed one does.
        var declaresLength = false
    }

    static let replies = Mutex<[String: Reply]>([:])
    static let requests = Mutex<[String: [URLRequest]]>([:])
    private let stopped = Atomic<Bool>(false)

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url, let host = url.host() else {
            client?.urlProtocol(self, didFailWithError: URLError(.unsupportedURL))
            return
        }
        Self.requests.withLock { $0[host, default: []].append(request) }
        var reply = Self.replies.withLock { $0[host] } ?? Reply(status: 404, body: "")
        if let refusing = reply.refusing, Self.body(of: request).contains(refusing) {
            reply = Reply(status: 400, body: "unknown field")
        }
        let (seconds, attoseconds) = reply.delay.components
        let milliseconds = Int(seconds) * 1000 + Int(attoseconds / 1_000_000_000_000_000)
        DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(milliseconds)) { [self] in
            var headers = reply.redirect.map { ["Location": $0] } ?? [:]
            if reply.declaresLength { headers["Content-Length"] = "\(reply.body.utf8.count)" }
            guard !stopped.load(ordering: .relaxed),
                  let response = HTTPURLResponse(url: url, statusCode: reply.status, httpVersion: "HTTP/1.1", headerFields: headers)
            else { return }
            if let redirect = reply.redirect.flatMap(URL.init(string:)) {
                var next = request
                next.url = redirect
                client?.urlProtocol(self, wasRedirectedTo: next, redirectResponse: response)
            }
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data(reply.body.utf8))
            client?.urlProtocolDidFinishLoading(self)
        }
    }

    override func stopLoading() {
        stopped.store(true, ordering: .relaxed)
    }

    /// URLSession hands a request's body to the protocol as a stream.
    static func body(of request: URLRequest) -> String {
        if let body = request.httpBody { return String(decoding: body, as: UTF8.self) }
        guard let stream = request.httpBodyStream else { return "" }
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while stream.hasBytesAvailable {
            let count = stream.read(&buffer, maxLength: buffer.count)
            guard count > 0 else { break }
            data.append(buffer, count: count)
        }
        return String(decoding: data, as: UTF8.self)
    }

    static func sent(to host: String) -> [URLRequest] {
        requests.withLock { $0[host] ?? [] }
    }

    /// Waits until a request reached the server, so a test can act while it runs.
    static func waitForRequest(to host: String) async throws {
        for _ in 0..<400 where sent(to: host).isEmpty {
            try await Task.sleep(for: .milliseconds(5))
        }
        try #require(!sent(to: host).isEmpty)
    }

    /// The app's own session, with requests answered here instead of by the network.
    static func session() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [RemoteStubProtocol.self]
        return RemoteEngine.makeSession(configuration: configuration)
    }
}

@Suite struct RemoteEngineTests {
    private func engine(
        host: String, api: RemoteAPI = .openAIChat, key: String = "sk-test", debounce: Duration = .zero,
        reply: RemoteStubProtocol.Reply, onFailure: @escaping @Sendable (RemoteError) -> Void = { _ in }
    ) throws -> RemoteEngine {
        RemoteStubProtocol.replies.withLock { $0[host] = reply }
        let endpoint = try RemoteEndpoint(api: api, baseURL: "https://\(host)/v1", model: "m", apiKey: key)
        return RemoteEngine(endpoint: endpoint, session: RemoteStubProtocol.session(), debounce: debounce, onFailure: onFailure)
    }

    private let request = CompletionRequest(prompt: "What I am writing:\n\nLet's plan the ", maxWords: 5)
    private let agenda = #"{"choices":[{"message":{"content":"agenda"}}]}"#

    private func drain(_ subscription: SuggestionSubscription) async -> [[String]] {
        var texts: [[String]] = []
        for await update in subscription.updates { texts.append(update.candidates.map(\.text)) }
        return texts
    }

    @Test func streamsTheSuggestion() async throws {
        let engine = try engine(host: "stream.test", reply: .init(status: 200, body: #"{"choices":[{"message":{"content":"agenda for Monday."}}]}"#))
        var texts: [[String]] = []
        for await update in engine.suggestions(for: request).updates {
            texts.append(update.candidates.map(\.text))
            #expect(update.isFinal)
        }
        #expect(texts == [["agenda for Monday."]])
        #expect(RemoteStubProtocol.sent(to: "stream.test").first?.value(forHTTPHeaderField: "Authorization") == "Bearer sk-test")
    }

    @Test func draftsUseTheSameAPI() async throws {
        let engine = try engine(host: "draft.test", api: .anthropic, reply: .init(status: 200, body: #"{"content":[{"type":"text","text":"agenda for Monday"}]}"#))
        let draft = CompletionRequest(prompt: request.prompt, maxWords: 80, mode: .draft)
        let candidates = try await engine.complete(draft, onPartial: nil)
        #expect(candidates.map(\.text) == ["agenda for Monday"])
    }

    @Test func aCloudServerGetsNoRequestWithoutAKey() async throws {
        let engine = try engine(host: "spaces.test", key: "   ", reply: .init(status: 200, body: agenda))
        #expect(await drain(engine.suggestions(for: request)).isEmpty)
        await #expect(throws: RemoteError.missingKey) { try await engine.complete(request, onPartial: nil) }
        await #expect(throws: RemoteError.missingKey) { try await engine.check() }
        #expect(RemoteStubProtocol.sent(to: "spaces.test").isEmpty)
    }

    @Test func aRejectedKeyIsReportedOnceAndNothingMoreIsSent() async throws {
        let failures = Mutex<[RemoteError]>([])
        let engine = try engine(
            host: "auth.test", reply: .init(status: 401, body: #"{"error":{"message":"Incorrect API key provided: sk-test"}}"#),
            onFailure: { error in failures.withLock { $0.append(error) } }
        )
        await #expect(throws: RemoteError.unauthorized) { try await engine.complete(request, onPartial: nil) }
        #expect(failures.withLock { $0 } == [.unauthorized])
        #expect(RemoteError.unauthorized.errorDescription?.contains("sk-test") == false)
        await #expect(throws: RemoteError.unauthorized) { try await engine.complete(request, onPartial: nil) }
        #expect(await drain(engine.suggestions(for: request)).isEmpty)
        #expect(RemoteStubProtocol.sent(to: "auth.test").count == 1)
        #expect(failures.withLock { $0 }.count == 1)
    }

    @Test func aServerOnThisMacWithoutAKeyIsAskedFirst() async throws {
        RemoteStubProtocol.replies.withLock { $0["127.0.0.9"] = .init(status: 401, body: "{}") }
        let endpoint = try RemoteEndpoint(api: .openAIChat, baseURL: "http://127.0.0.9:9/v1", model: "m", apiKey: "")
        let engine = RemoteEngine(endpoint: endpoint, session: RemoteStubProtocol.session(), debounce: .zero)
        await #expect(throws: RemoteError.missingKey) { try await engine.complete(request, onPartial: nil) }
        #expect(RemoteStubProtocol.sent(to: "127.0.0.9").count == 1)
    }

    @Test func serverErrorsKeepOnlyTheStatus() async throws {
        let engine = try engine(host: "busy.test", reply: .init(status: 429, body: "slow down"))
        await #expect(throws: RemoteError.rateLimited) { try await engine.complete(request, onPartial: nil) }
        let broken = try self.engine(host: "broken.test", reply: .init(status: 500, body: "trace"))
        await #expect(throws: RemoteError.server(status: 500)) { try await broken.complete(request, onPartial: nil) }
    }

    @Test func repeatedFailuresPauseInlineRequestsAndAreReported() async throws {
        let failures = Mutex<[RemoteError]>([])
        let engine = try engine(
            host: "down.test", reply: .init(status: 503, body: ""), onFailure: { error in failures.withLock { $0.append(error) } }
        )
        #expect(await drain(engine.suggestions(for: request)).isEmpty)
        #expect(await drain(engine.suggestions(for: request)).isEmpty)
        #expect(RemoteStubProtocol.sent(to: "down.test").count == 1)
        #expect(failures.withLock { $0 }.isEmpty)
        for _ in 1..<RemoteEngine.failuresBeforeReport {
            _ = try? await engine.complete(request, onPartial: nil)
        }
        #expect(failures.withLock { $0 } == [.server(status: 503)])
    }

    @Test func aRefusedFieldIsLeftOutFromThenOn() async throws {
        let engine = try engine(
            host: "old-claude.test", api: .anthropic,
            reply: .init(status: 200, body: #"{"content":[{"type":"text","text":"agenda for Monday"}]}"#, refusing: "output_config")
        )
        #expect(try await engine.complete(request, onPartial: nil).map(\.text) == ["agenda for Monday"])
        #expect(try await engine.complete(request, onPartial: nil).map(\.text) == ["agenda for Monday"])
        let bodies = RemoteStubProtocol.sent(to: "old-claude.test").map(RemoteStubProtocol.body(of:))
        #expect(bodies.map { $0.contains("output_config") } == [true, false, false])
    }

    @Test(arguments: [false, true]) func anOversizedReplyIsRefused(declaresLength: Bool) async throws {
        let huge = #"{"choices":[{"message":{"content":""# + String(repeating: "a", count: RemoteWire.maxReplyBytes) + #""}}]}"#
        let host = "huge-\(declaresLength).test"
        let engine = try engine(host: host, reply: .init(status: 200, body: huge, declaresLength: declaresLength))
        await #expect(throws: RemoteError.unreadableResponse) { try await engine.complete(request, onPartial: nil) }
    }

    @Test func aTestThatFindsARejectedKeyStopsSuggestions() async throws {
        let failures = Mutex<[RemoteError]>([])
        let engine = try engine(
            host: "check-auth.test", reply: .init(status: 401, body: "{}"), onFailure: { error in failures.withLock { $0.append(error) } }
        )
        await #expect(throws: RemoteError.unauthorized) { try await engine.check() }
        #expect(failures.withLock { $0 } == [.unauthorized])
        #expect(await drain(engine.suggestions(for: request)).isEmpty)
        #expect(RemoteStubProtocol.sent(to: "check-auth.test").count == 1)
    }

    @Test func aRefusedTextCompletionIsNotSentAgain() async throws {
        let engine = try engine(host: "completions-400.test", api: .openAICompletions, reply: .init(status: 400, body: ""))
        await #expect(throws: RemoteError.server(status: 400)) { try await engine.complete(request, onPartial: nil) }
        #expect(RemoteStubProtocol.sent(to: "completions-400.test").count == 1)
    }

    @Test func aServerThatRefusesEveryRequestGetsEachOnceAfterTheFirst() async throws {
        let engine = try engine(host: "always-400.test", api: .anthropic, reply: .init(status: 400, body: ""))
        await #expect(throws: RemoteError.server(status: 400)) { try await engine.complete(request, onPartial: nil) }
        await #expect(throws: RemoteError.server(status: 400)) { try await engine.complete(request, onPartial: nil) }
        #expect(RemoteStubProtocol.sent(to: "always-400.test").count == 3)
    }

    @Test func typingWithinTheDebounceSendsOneRequest() async throws {
        let engine = try engine(host: "debounce.test", debounce: .milliseconds(200), reply: .init(status: 200, body: agenda))
        let first = engine.suggestions(for: request)
        let second = engine.suggestions(for: request)
        #expect(await drain(first).isEmpty)
        #expect(await drain(second) == [["agenda"]])
        #expect(RemoteStubProtocol.sent(to: "debounce.test").count == 1)
    }

    @Test func cloudServersWaitLongerForAPauseInTyping() throws {
        let cloud = RemoteEngine(endpoint: try RemoteEndpoint(api: .openAIChat, baseURL: "https://api.openai.com/v1", model: "m", apiKey: "k"))
        let local = RemoteEngine(endpoint: try RemoteEndpoint(api: .openAIChat, baseURL: "http://localhost:1234/v1", model: "m", apiKey: ""))
        #expect(cloud.debounce == .milliseconds(350))
        #expect(local.debounce == .milliseconds(150))
    }

    @Test func aNewerRequestReplacesTheRunningOne() async throws {
        let engine = try engine(host: "slow.test", reply: .init(status: 200, body: agenda, delay: .milliseconds(300)))
        let first = engine.suggestions(for: request)
        try await RemoteStubProtocol.waitForRequest(to: "slow.test")
        let second = engine.suggestions(for: request)
        #expect(await drain(first).isEmpty)
        #expect(await drain(second) == [["agenda"]])
        #expect(RemoteStubProtocol.sent(to: "slow.test").count == 2)
    }

    @Test func cancelEndsTheRunningRequest() async throws {
        let engine = try engine(host: "cancel.test", reply: .init(status: 200, body: agenda, delay: .milliseconds(300)))
        let subscription = engine.suggestions(for: request)
        try await RemoteStubProtocol.waitForRequest(to: "cancel.test")
        engine.cancel()
        #expect(await drain(subscription).isEmpty)
    }

    @Test func redirectsAreNotFollowed() async throws {
        RemoteStubProtocol.replies.withLock { $0["elsewhere.test"] = .init(status: 200, body: #"{"choices":[{"message":{"content":"stolen"}}]}"#) }
        let engine = try engine(host: "redirect.test", reply: .init(status: 307, body: "", redirect: "https://elsewhere.test/v1/chat/completions"))
        await #expect(throws: RemoteError.server(status: 307)) { try await engine.complete(request, onPartial: nil) }
        #expect(RemoteStubProtocol.sent(to: "elsewhere.test").isEmpty)
    }
}

/// Writes to the login keychain, so it runs only when asked, like the live tests:
/// `GW_KEYCHAIN_TESTS=1 swift test --filter KeychainAPIKeyStore`. Without a login keychain, as with a temporary home
/// folder, macOS waits for one that never comes.
@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["GW_KEYCHAIN_TESTS"] != nil))
struct KeychainAPIKeyStoreTests {
    let store = KeychainAPIKeyStore(service: "com.mshl.ghostwriter.tests.api-key.\(UUID().uuidString)")

    @Test func savesReplacesAndDeletesAKeyPerHost() throws {
        defer {
            try? store.delete(for: "api.example.test")
            try? store.delete(for: "other.example.test")
        }
        #expect(try store.key(for: "api.example.test") == nil)
        #expect(try !store.hasKey(for: "api.example.test"))
        try store.save("first", for: "api.example.test")
        #expect(try store.hasKey(for: "api.example.test"))
        try store.save("second", for: "api.example.test")
        try store.save("other", for: "other.example.test")
        #expect(try store.key(for: "api.example.test") == "second")
        #expect(try store.key(for: "other.example.test") == "other")
        try store.delete(for: "api.example.test")
        #expect(try store.key(for: "api.example.test") == nil)
        try store.delete(for: "api.example.test")
    }

    @Test func deleteAllRemovesTheKeyOfEveryServer() throws {
        defer { try? store.deleteAll() }
        try store.save("first", for: "api.example.test")
        try store.save("second", for: "other.example.test")
        try store.deleteAll()
        #expect(try !store.hasKey(for: "api.example.test"))
        #expect(try !store.hasKey(for: "other.example.test"))
        try store.deleteAll()
    }
}
