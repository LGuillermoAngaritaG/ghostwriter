public protocol TokenCounting: Sendable {
    func countTokens(_ text: String) -> Int
}

/// About four bytes of UTF-8 per token, for prompt budgets when no local tokenizer is loaded. It overcounts
/// scripts with multi-byte characters, so sections come out shorter rather than longer than their budget.
public struct ApproximateTokenCounter: TokenCounting {
    public init() {}

    public func countTokens(_ text: String) -> Int {
        (text.utf8.count + 3) / 4
    }
}
