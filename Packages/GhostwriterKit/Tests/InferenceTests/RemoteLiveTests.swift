import Foundation
import Testing
@testable import Inference

/// Sends real requests, so it runs only when asked: set `GW_LIVE_API` (openAIChat, openAICompletions or
/// anthropic), `GW_LIVE_MODEL`, and when needed `GW_LIVE_BASE_URL` and `GW_LIVE_KEY`. For example, with Ollama:
/// `GW_LIVE_API=openAIChat GW_LIVE_BASE_URL=http://localhost:11434/v1 GW_LIVE_MODEL=llama3.2 swift test --filter RemoteLive`
@Suite(.enabled(if: ProcessInfo.processInfo.environment["GW_LIVE_API"] != nil))
struct RemoteLiveTests {
    private static let header = "I am typing on my Mac. My text comes last; before it is some context, which may or may not be relevant.\n\nApp: Mail\n\n"
    /// The labels the app's prompts stop at (`BuiltPrompt.stopStrings`), for the ones these prompts use.
    private static let stops = ["What I am writing:", "What I am writing, up to my cursor:", "Text that comes right after my cursor:", "\n\n---\n"]

    private func engine() throws -> RemoteEngine {
        let environment = ProcessInfo.processInfo.environment
        let api = try #require(environment["GW_LIVE_API"].flatMap(RemoteAPI.init(rawValue:)))
        let endpoint = try RemoteEndpoint(
            api: api, baseURL: environment["GW_LIVE_BASE_URL"] ?? api.defaultBaseURL, model: environment["GW_LIVE_MODEL"] ?? "",
            apiKey: environment["GW_LIVE_KEY"] ?? ""
        )
        return RemoteEngine(endpoint: endpoint, debounce: .zero)
    }

    private func suggest(_ request: CompletionRequest, with engine: RemoteEngine, label: String) async throws -> String? {
        let started = ContinuousClock.now
        var request = request
        request.stopStrings = Self.stops
        let text = try await engine.complete(request, onPartial: nil).first?.text
        print("[live] \(label) (\(started.duration(to: .now).milliseconds) ms): \(text.map { "\"\($0)\"" } ?? "none")")
        return text
    }

    @Test func continuesAtASpace() async throws {
        let request = CompletionRequest(
            prompt: Self.header + "What I am writing:\n\nThanks for sending the slides. I will review them and ", maxWords: 8
        )
        let text = try #require(try await suggest(request, with: engine(), label: "after a space"))
        #expect(text.first?.isWhitespace == false)
    }

    @Test func restoresTheSpaceAfterAComma() async throws {
        let request = CompletionRequest(prompt: Self.header + "What I am writing:\n\nHi Sam,", maxWords: 8)
        // A small model may give nothing usable here; an answer must keep the space after the comma.
        guard let text = try await suggest(request, with: engine(), label: "after a comma") else { return }
        #expect(text.hasPrefix(" ") || text.hasPrefix("\n"))
    }

    @Test func answersInsideAWord() async throws {
        let request = CompletionRequest(
            prompt: Self.header + "What I am writing:\n\nCould you send me the latest ", partialWord: "vers", maxWords: 8
        )
        // A text model may also end the word here, so any answer, or none, is fine; it must not fail.
        _ = try await suggest(request, with: engine(), label: "inside \"vers\"")
    }

    @Test func answersMidLine() async throws {
        let request = CompletionRequest(
            prompt: Self.header + "Text that comes right after my cursor:\nbefore Friday.\n\nWhat I am writing, up to my cursor:\n\nPlease send the report ",
            textAfter: "before Friday.", maxWords: 6
        )
        _ = try await suggest(request, with: engine(), label: "mid-line")
    }

    @Test func writesADraft() async throws {
        let request = CompletionRequest(
            prompt: Self.header + "What I am writing:\n\nHi team,\n\nQuick update on the launch: ", maxWords: 80, mode: .draft
        )
        let text = try #require(try await suggest(request, with: engine(), label: "draft"))
        #expect(TextRules.wordUnits(text) > 3)
    }

    @Test func passesTheSettingsCheck() async throws {
        let text = try await engine().check()
        print("[live] check: \"\(text)\"")
        #expect(!text.isEmpty)
    }
}
