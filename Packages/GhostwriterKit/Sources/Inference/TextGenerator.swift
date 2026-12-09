/// Writes inline suggestions and drafts: the model on this Mac (`CompletionEngine`) or one behind an API
/// (`RemoteEngine`).
public protocol TextGenerator: AnyObject, Sendable {
    func suggestions(for request: CompletionRequest) -> SuggestionSubscription
    func complete(_ request: CompletionRequest, onPartial: (@Sendable (String) -> Void)?) async throws -> [Candidate]
    func cancel()
}

extension CompletionEngine: TextGenerator {}
