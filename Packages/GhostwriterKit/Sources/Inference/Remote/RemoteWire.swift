import Foundation

/// Builds the HTTP request for each API and turns the reply into the text to insert at the caret.
enum RemoteWire {
    static let anthropicVersion = "2026-10-21"

    static let chatInstructions = """
        You are the autocomplete in a text field. The user's message holds some context and then the text being \
        written, which ends at the cursor. Reply with only the text that comes next at the cursor, as the writer \
        would continue it, in the writer's language and tone. No quotes, no labels, no explanations, and do not \
        repeat text that comes before the cursor.
        """

    // MARK: Requests

    static func urlRequest(for request: CompletionRequest, endpoint: RemoteEndpoint) throws -> URLRequest {
        var urlRequest = URLRequest(url: endpoint.url, timeoutInterval: request.mode == .draft ? 60 : 15)
        urlRequest.httpMethod = "POST"
        urlRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
        urlRequest.setValue("application/json", forHTTPHeaderField: "Accept")
        if !endpoint.apiKey.isEmpty {
            switch endpoint.api {
            case .openAIChat, .openAICompletions:
                urlRequest.setValue("Bearer \(endpoint.apiKey)", forHTTPHeaderField: "Authorization")
            case .anthropic:
                urlRequest.setValue(endpoint.apiKey, forHTTPHeaderField: "x-api-key")
            }
        }
        if endpoint.api == .anthropic {
            urlRequest.setValue(anthropicVersion, forHTTPHeaderField: "anthropic-version")
        }
        urlRequest.httpBody = try JSONSerialization.data(withJSONObject: body(for: request, endpoint: endpoint), options: [.sortedKeys])
        return urlRequest
    }

    static func body(for request: CompletionRequest, endpoint: RemoteEndpoint) -> [String: Any] {
        switch endpoint.api {
        case .openAICompletions:
            var body: [String: Any] = [
                "model": endpoint.model,
                "prompt": continuationPrompt(for: request).prompt,
                "max_tokens": request.maxWords * 4 + 16,
            ]
            if request.mode == .inline { body["stop"] = ["\n"] }
            return body
        case .openAIChat:
            return [
                "model": endpoint.model,
                "messages": [
                    ["role": "system", "content": instructions(for: request)],
                    ["role": "user", "content": request.prompt],
                ],
                "max_completion_tokens": chatTokenLimit(for: request),
            ]
        case .anthropic:
            return [
                "model": endpoint.model,
                "system": instructions(for: request),
                "messages": [["role": "user", "content": request.prompt]],
                "max_tokens": chatTokenLimit(for: request),
                // Autocomplete needs an answer in well under a second; current models think less at low effort.
                "output_config": ["effort": "low"],
            ]
        }
    }

    /// Chat models may think before they answer, and thinking counts toward the limit.
    static func chatTokenLimit(for request: CompletionRequest) -> Int {
        request.mode == .draft ? 2048 : 512
    }

    static func instructions(for request: CompletionRequest) -> String {
        var lines = [chatInstructions]
        switch request.mode {
        case .inline:
            lines.append("Write at most \(request.maxWords) words, and stop at the end of the sentence or line.")
        case .draft:
            lines.append("Write the next sentence or paragraph, at most \(request.maxWords) words.")
        }
        if !request.partialWord.isEmpty {
            lines.append("The writer has already typed \"\(request.partialWord)\", the start of the next word: begin your reply with that word, completed.")
        }
        if !request.textAfter.isEmpty {
            lines.append("Text follows the cursor on the same line: your text must read well before it.")
        }
        return lines.joined(separator: "\n")
    }

    /// The text continuation API gets the prompt without its trailing spaces, so the model writes the space
    /// together with the next word, as its tokenizer expects.
    static func continuationPrompt(for request: CompletionRequest) -> (prompt: String, spaces: String) {
        TextRules.splitTrailingSpaces(request.prompt + request.partialWord)
    }

    // MARK: Responses

    static func text(from data: Data, api: RemoteAPI) throws(RemoteError) -> String {
        do {
            switch api {
            case .openAIChat:
                let reply = try JSONDecoder().decode(ChatReply.self, from: data)
                return reply.choices.first?.message.content ?? ""
            case .openAICompletions:
                let reply = try JSONDecoder().decode(CompletionReply.self, from: data)
                return reply.choices.first?.text ?? ""
            case .anthropic:
                let reply = try JSONDecoder().decode(MessageReply.self, from: data)
                guard reply.stop_reason != "refusal" else { return "" }
                return reply.content.filter { $0.type == "text" }.compactMap(\.text).joined()
            }
        } catch {
            throw .unreadableResponse
        }
    }

    private struct ChatReply: Decodable {
        struct Choice: Decodable {
            struct Message: Decodable { var content: String? }
            var message: Message
        }
        var choices: [Choice]
    }

    private struct CompletionReply: Decodable {
        struct Choice: Decodable { var text: String }
        var choices: [Choice]
    }

    private struct MessageReply: Decodable {
        struct Block: Decodable {
            var type: String
            var text: String?
        }
        var content: [Block]
        var stop_reason: String?
    }

    // MARK: Suggestion text

    /// The text to insert after the partial word, cut the way the local engine cuts its candidates; nil when the
    /// reply holds nothing usable.
    static func suggestion(from reply: String, for request: CompletionRequest, api: RemoteAPI) -> String? {
        let continuation = switch api {
        case .openAICompletions: textContinuation(reply, spaces: continuationPrompt(for: request).spaces)
        case .openAIChat, .anthropic: chatContinuation(reply, request: request)
        }
        guard var text = continuation else { return nil }
        if let stop = request.stopStrings.filter({ !$0.isEmpty }).compactMap({ text.range(of: $0)?.lowerBound }).min() {
            text = String(text[..<stop])
        }
        if request.mode == .inline {
            if let newline = text.firstIndex(where: \.isNewline) { text = String(text[..<newline]) }
            text = cutAtSentenceEnd(text)
        }
        text = TextRules.trimmingTrailingWhitespace(cut(text, toWords: request.maxWords))
        if !request.textAfter.isEmpty {
            // As in `MidLine`: a text that ends a sentence before a lowercase word, or repeats the words after the
            // caret, reads wrong once inserted.
            guard !TextRules.clashes(insertion: text, before: request.textAfter) else { return nil }
            text = TextRules.insertion(text, before: request.textAfter)
        }
        return TextRules.hasWordCharacter(text) ? text : nil
    }

    /// The text API continues the prompt itself. When the user's text ends with spaces, the reply must start with
    /// them; one that runs on from the last word instead would change a word the user finished.
    static func textContinuation(_ reply: String, spaces: String) -> String? {
        guard !spaces.isEmpty else { return reply }
        if reply.hasPrefix(spaces) { return String(reply.dropFirst(spaces.count)) }
        return reply.first?.isNewline == true ? reply : nil
    }

    /// Chat models answer in a message of their own, so the spacing at the caret is restored here, the word the
    /// caret is in is taken off the front, and an echo of the text before the caret is dropped. Their message ends
    /// before that word: given its first letters, some models wrote the whole word and others only the rest of it.
    static func chatContinuation(_ reply: String, request: CompletionRequest) -> String? {
        var text = Substring(reply).drop { $0.isWhitespace }
        if let echo = echoLength(of: text, textBefore: request.prompt + request.partialWord) {
            text = text.dropFirst(echo)
            if request.partialWord.isEmpty { text = text.drop { $0.isWhitespace } }
        } else if !request.partialWord.isEmpty {
            guard text.lowercased().hasPrefix(request.partialWord.lowercased()) else { return nil }
            text = text.dropFirst(request.partialWord.count)
        }
        guard request.partialWord.isEmpty, let last = request.prompt.last, let first = text.first else { return String(text) }
        let needsSpace = !last.isWhitespace && closingPunctuation.contains(last) && TextRules.isWordCharacter(first)
            && !TextRules.isCJK(first)
        return needsSpace ? " " + text : String(text)
    }

    /// The length of the longest end of the text before the caret, two words or more, that the reply repeats first.
    static func echoLength(of reply: Substring, textBefore: String) -> Int? {
        let tail = TextRules.trimmingTrailingWhitespace(String(textBefore.suffix(400)))
        for start in TextRules.wordStarts(tail) {
            let end = tail[start...]
            guard end.count >= 6, TextRules.wordUnits(String(end)) >= 2 else { return nil }
            if reply.hasPrefix(end) { return end.count }
        }
        return nil
    }

    private static let closingPunctuation: Set<Character> = [
        ",", ".", ";", ":", "!", "?", ")", "]", "}", "\"", "\u{201D}", "\u{2019}", "\u{2026}",
    ]

    /// Ends the text after its first finished sentence, as the local engine ends an inline candidate.
    static func cutAtSentenceEnd(_ text: String) -> String {
        var index = text.startIndex
        while index < text.endIndex {
            let next = text.index(after: index)
            let boundary = next == text.endIndex || text[next].isWhitespace || fullWidthTerminators.contains(text[index])
            if boundary {
                let prefix = String(text[..<next])
                if TextRules.hasWordCharacter(prefix), TextRules.sentenceEnd(of: prefix) == .definite { return prefix }
            }
            index = next
        }
        return text
    }

    private static let fullWidthTerminators: Set<Character> = ["\u{3002}", "\u{FF01}", "\u{FF1F}"]

    /// Keeps whole words up to `maxWords`, counting CJK characters as half a word like `TextRules.wordUnits`.
    static func cut(_ text: String, toWords maxWords: Int) -> String {
        for start in TextRules.wordStarts(text) where TextRules.wordUnits(String(text[..<start])) >= Double(maxWords) {
            return String(text[..<start])
        }
        return text
    }
}
