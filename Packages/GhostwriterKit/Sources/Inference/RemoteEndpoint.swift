import Foundation

/// The wire format of a server that writes suggestions instead of the model on this Mac.
public enum RemoteAPI: String, Sendable, Hashable, CaseIterable {
    /// `POST {base}/chat/completions`: OpenAI and the many servers that copy its chat format.
    case openAIChat
    /// `POST {base}/completions`: plain text continuation, for base models on llama.cpp, vLLM, Ollama and others.
    case openAICompletions
    /// `POST {base}/messages`: the Claude API.
    case anthropic

    public var defaultBaseURL: String {
        switch self {
        case .openAIChat, .openAICompletions: "https://api.openai.com/v1"
        case .anthropic: "https://api.anthropic.com/v1"
        }
    }

    var path: String {
        switch self {
        case .openAIChat: "chat/completions"
        case .openAICompletions: "completions"
        case .anthropic: "messages"
        }
    }
}

public struct RemoteEndpoint: Sendable, Hashable {
    public let api: RemoteAPI
    public let baseURL: URL
    public let model: String
    /// Empty for servers that take no key, such as one on this Mac.
    public let apiKey: String

    /// Checks the address before any key or text is sent: HTTPS, or plain HTTP only to this Mac.
    public init(api: RemoteAPI, baseURL: String, model: String, apiKey: String) throws(RemoteError) {
        let model = model.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !model.isEmpty else { throw .missingModel }
        self.api = api
        self.baseURL = try Self.validated(baseURL)
        self.model = model
        self.apiKey = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public var url: URL { baseURL.appending(path: api.path) }

    /// The key is stored per host, so a key is only ever sent to the server it was saved for.
    public var host: String { Self.hostKey(of: baseURL) }

    /// A server on this Mac may take no key.
    public var isOnThisMac: Bool { Self.isLoopback(baseURL.host() ?? "") }

    /// Any server that is not on this Mac gets no request, and so none of the user's text, until it has a key.
    public var mayReceiveText: Bool { !apiKey.isEmpty || isOnThisMac }

    public static func validated(_ text: String) throws(RemoteError) -> URL {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmed), let scheme = url.scheme?.lowercased(), let host = url.host(), !host.isEmpty,
              url.user() == nil, url.password() == nil, url.query() == nil, url.fragment() == nil
        else { throw .invalidURL }
        switch scheme {
        case "https":
            return url
        case "http" where isLoopback(host):
            return url
        case "http":
            throw .insecureURL
        default:
            throw .invalidURL
        }
    }

    public static func hostKey(of url: URL) -> String {
        var host = url.host()?.lowercased() ?? ""
        if host.contains(":"), !host.hasPrefix("[") { host = "[\(host)]" }
        return url.port.map { "\(host):\($0)" } ?? host
    }

    static func isLoopback(_ host: String) -> Bool {
        let host = host.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        if host == "localhost" || host == "::1" { return true }
        // Only a real 127.x.x.x address: a name such as 127.0.0.1.example.com is not this Mac.
        let parts = host.split(separator: ".", omittingEmptySubsequences: false)
        return parts.count == 4 && parts[0] == "127"
            && parts.allSatisfy { part in part.allSatisfy { $0.isASCII && $0.isNumber } && UInt8(part) != nil }
    }
}

public enum RemoteError: Error, LocalizedError, Equatable {
    case missingModel
    case invalidURL
    case insecureURL
    case missingKey
    case unauthorized
    case notFound
    case rateLimited
    case server(status: Int)
    case unreadableResponse
    case unreachable

    /// Failures that only the user can fix in Settings. Trying again with the same settings cannot help.
    public var needsUser: Bool {
        switch self {
        case .missingModel, .invalidURL, .insecureURL, .missingKey, .unauthorized, .notFound: true
        case .rateLimited, .server, .unreadableResponse, .unreachable: false
        }
    }

    /// Never includes the server's own error text: it can echo part of the key or of the prompt.
    public var errorDescription: String? {
        switch self {
        case .missingModel: "Enter the name of a model."
        case .invalidURL: "The server address is not a valid URL."
        case .insecureURL: "The server address must use HTTPS, unless the server runs on this Mac."
        case .missingKey: "Enter an API key for this server."
        case .unauthorized: "The server rejected the API key."
        case .notFound: "The server does not know this model or address."
        case .rateLimited: "The server is limiting requests. Try again in a moment."
        case .server(let status): "The server returned an error (HTTP \(status))."
        case .unreadableResponse: "The server's answer could not be read."
        case .unreachable: "The server could not be reached."
        }
    }
}
