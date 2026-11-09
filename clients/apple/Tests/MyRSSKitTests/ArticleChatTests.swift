import Foundation
import Testing
@testable import MyRSSKit

private let chatUser = #"{"id":"u1","role":"user","content":"为什么？","created_at":"2026-11-09T00:00:00Z"}"#
private let chatAnswer = #"{"id":"a1","role":"assistant","content":"**回答**","created_at":"2026-11-09T00:00:01.123Z"}"#

@Suite("Article chat contract")
struct ArticleChatAPITests {
    @Test func historyAskAndClear() async throws {
        let fixture = HTTPFixture { request in
            #expect(request.url?.path == "/api/v1/articles/article-1/chat")
            #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer test-token")
            switch request.httpMethod {
            case "POST":
                #expect(request.timeoutInterval == 135)
                #expect(request.value(forHTTPHeaderField: "Content-Type") == "application/json")
                let body = try JSONSerialization.jsonObject(with: request.httpBody!) as! [String: String]
                #expect(body == ["question": "为什么？"])
                return json(200, "{\"question\":\(chatUser),\"answer\":\(chatAnswer)}")
            case "DELETE": return (204, [:], Data())
            default: return json(200, "{\"messages\":[\(chatUser),\(chatAnswer)]}")
            }
        }
        defer { fixture.close() }
        let history = try await fixture.client.chatHistory(articleID: "article-1")
        #expect(history.map(\.id) == ["u1", "a1"])
        let result = try await fixture.client.askArticle(articleID: "article-1", question: "为什么？")
        #expect(result.answer.content == "**回答**")
        try await fixture.client.clearChat(articleID: "article-1")
        #expect(fixture.requests.count == 3)
    }

    @Test(arguments: [(429, "chat_budget_exceeded"), (503, "chat_unavailable"), (504, "chat_timeout")])
    func errorsAreNotAutomaticallyResent(status: Int, code: String) async throws {
        let fixture = HTTPFixture { _ in json(status, problem(status, code: code, detail: "error")) }
        defer { fixture.close() }
        do {
            _ = try await fixture.client.askArticle(articleID: "a1", question: "问题")
            Issue.record("Expected HTTP error")
        } catch let error as APIError {
            #expect(error.status == status)
            #expect(error.code == code)
            #expect(ArticleChatModel.message(for: error).contains(status == 429 ? "额度" : status == 503 ? "不可用" : "超时"))
        }
        #expect(fixture.requests.count == 1)
    }
}

private actor ChatServiceStub: ArticleChatService {
    var history: [ChatMessage] = []
    var questions: [String] = []
    var failure: APIError?
    var clears = 0
    var suspended: CheckedContinuation<ChatExchange, any Error>?
    var shouldSuspend = false
    func setFailure(_ value: APIError?) { failure = value }
    func suspendNext() { shouldSuspend = true }
    func chatHistory(articleID: String) async throws -> [ChatMessage] { history }
    func askArticle(articleID: String, question: String) async throws -> ChatExchange {
        questions.append(question)
        if shouldSuspend {
            return try await withCheckedThrowingContinuation { suspended = $0 }
        }
        let user = try JSONCoding.decoder().decode(ChatMessage.self, from: Data(chatUser.utf8))
        history.append(user)
        if let failure { throw failure }
        let result = try exchange()
        history.append(result.answer)
        return result
    }
    func clearChat(articleID: String) async throws {
        if let failure { throw failure }
        clears += 1; history = []
    }
    func exchange() throws -> ChatExchange {
        try JSONCoding.decoder().decode(ChatExchange.self, from: Data("{\"question\":\(chatUser),\"answer\":\(chatAnswer)}".utf8))
    }
    func finish() throws { suspended?.resume(returning: try exchange()); suspended = nil }
    var isSuspended: Bool { suspended != nil }
}

@MainActor @Suite("Article chat state machine")
struct ArticleChatModelTests {
    @Test func validationSendRetryAndClear() async throws {
        let service = ChatServiceStub()
        let model = ArticleChatModel(articleID: "a1", service: service)
        model.draft = "问题"
        #expect(!model.canSend)
        await model.load()
        #expect(model.hasLoaded && model.canSend)
        model.draft = String(repeating: "字", count: 2001)
        #expect(!model.canSend)
        await model.send()
        #expect(await service.questions.isEmpty)
        model.draft = "  为什么？  "
        await service.setFailure(.server(status: 504, ProblemDetails(code: "chat_timeout")))
        await model.send()
        #expect(model.phase == .idle)
        #expect(model.draft.isEmpty)
        #expect(model.retryQuestion == "为什么？")
        #expect(model.messages.count == 1) // Reconciled stored question from 5xx.
        #expect(model.errorMessage?.contains("超时") == true)
        await service.setFailure(nil)
        await model.send(retry: true)
        #expect(model.retryQuestion == nil && model.messages.count == 3)
        await service.setFailure(.offline)
        await model.clear()
        #expect(model.messages.count == 3) // Failed delete preserves conversation.
        await service.setFailure(nil)
        await model.clear()
        #expect(model.messages.isEmpty && model.retryQuestion == nil)
        #expect(await service.clears == 1)
    }

    @Test func cancellationDiscardsLateResponseAndKeepsQuestion() async throws {
        let service = ChatServiceStub()
        let first = ArticleChatModel(articleID: "a1", service: service)
        let second = ArticleChatModel(articleID: "a2", service: ChatServiceStub())
        await first.load()
        await service.suspendNext()
        first.draft = "为什么？"
        let task = Task { await first.send() }
        while !(await service.isSuspended) { await Task.yield() }
        #expect(first.phase == .sending && first.pendingQuestion == "为什么？")
        await first.send() // A repeated send while waiting must be ignored.
        task.cancel(); first.cancel()
        await second.load()
        try await service.finish()
        await task.value
        #expect(first.messages.isEmpty && first.phase == .idle)
        #expect(first.retryQuestion == "为什么？")
        #expect(second.messages.isEmpty && second.draft.isEmpty && second.retryQuestion == nil)
        #expect(await service.questions.count == 1)
    }
}

@Suite("Simulated answer reveal")
struct ChatAnswerRevealTests {
    @Test func paceUnicodeAndDurationCeiling() {
        let content = String(repeating: "你👨‍👩‍👧‍👦", count: 60)
        var reveal = ChatAnswerReveal(messageID: "a1", content: content)
        #expect(reveal.duration == 2)
        #expect(reveal.visibleContent.isEmpty)
        reveal.advance(elapsed: 0.5)
        #expect(reveal.visibleContent == String(content.prefix(30)))
        reveal.advance(elapsed: 0.25)
        #expect(reveal.visibleCount == 30) // Never run the reveal backward.
        reveal.advance(elapsed: 2)
        #expect(reveal.isComplete && reveal.visibleContent == content)
        var long = ChatAnswerReveal(messageID: "long", content: String(repeating: "字", count: 12000))
        #expect(long.duration == 4)
        long.advance(elapsed: 4)
        #expect(long.isComplete)
        #expect(ChatAnswerReveal(messageID: "empty", content: "").isComplete)
    }
}

extension ArticleChatModelTests {
    @Test func revealsOnlyNewAnswersAndCanFinishInstantly() async throws {
        let service = ChatServiceStub()
        let model = ArticleChatModel(articleID: "a1", service: service)
        await model.load()
        model.draft = "为什么？"
        await model.send()
        let answer = try #require(model.messages.last)
        #expect(model.reveal?.messageID == answer.id)
        #expect(model.displayedContent(for: answer).isEmpty)
        model.advanceReveal(elapsed: 0.05)
        #expect(!model.displayedContent(for: answer).isEmpty)
        #expect(model.displayedContent(for: answer) != answer.content)
        model.finishReveal() // Clicking/tapping the answer bubble.
        #expect(model.displayedContent(for: answer) == answer.content)
        await model.load()
        #expect(model.reveal == nil)
        #expect(model.displayedContent(for: answer) == answer.content) // History is already complete.
        model.draft = "为什么？"
        await model.send(reduceMotion: true)
        #expect(model.reveal == nil)
        model.draft = "为什么？"
        await model.send()
        #expect(model.reveal != nil)
        model.advanceReveal(elapsed: 4)
        #expect(model.reveal == nil)
    }

    @Test func sendingNextQuestionFinishesPreviousReveal() async throws {
        let service = ChatServiceStub()
        let model = ArticleChatModel(articleID: "a1", service: service)
        await model.load()
        model.draft = "为什么？"
        await model.send()
        #expect(model.reveal != nil)
        let answer = try #require(model.messages.last)
        await service.suspendNext()
        model.draft = "下一个问题"
        let task = Task { await model.send() }
        while !(await service.isSuspended) { await Task.yield() }
        #expect(model.reveal == nil)
        #expect(model.displayedContent(for: answer) == answer.content)
        #expect(model.phase == .sending)
        task.cancel(); model.cancel()
        try await service.finish()
        await task.value
        #expect(model.reveal == nil) // A late cancelled response cannot start an animation.
    }

    @Test func injectedClockDrivesFramesWithoutWallTime() async throws {
        let model = ArticleChatModel(articleID: "a1", service: ChatServiceStub())
        await model.load()
        model.draft = "为什么？"
        await model.send()
        let answer = try #require(model.messages.last)
        var frames: [String] = []
        let clock = ScriptedRevealClock(times: [0.06, 0.09, 1]) {
            frames.append(model.displayedContent(for: answer))
        }
        await model.animateReveal(clock: clock)
        #expect(clock.frameCount == 3)
        #expect(frames.first == "")
        #expect(frames[1] == String(answer.content.prefix(3)))
        #expect(frames[2] == String(answer.content.prefix(5)))
        #expect(model.reveal == nil)
        #expect(model.displayedContent(for: answer) == answer.content)
    }

    @Test(arguments: [false, true])
    func finishOrCloseStopsScheduledReveal(close: Bool) async throws {
        let model = ArticleChatModel(articleID: "a1", service: ChatServiceStub())
        await model.load()
        model.draft = "为什么？"
        await model.send()
        let answer = try #require(model.messages.last)
        let clock = ScriptedRevealClock(times: [0.05]) {
            if close { model.cancel() } else { model.finishReveal() }
        }
        await model.animateReveal(clock: clock)
        #expect(clock.frameCount == 1)
        #expect(model.reveal == nil)
        #expect(model.displayedContent(for: answer) == answer.content)
    }

    @Test func oldScheduledFrameCannotAdvanceReplacementReveal() async throws {
        let model = ArticleChatModel(articleID: "a1", service: ChatServiceStub())
        await model.load()
        model.draft = "为什么？"
        await model.send()
        let oldID = model.reveal?.id
        let clock = ScriptedRevealClock(times: [1]) {
            model.draft = "新问题"
            await model.send()
        }
        await model.animateReveal(clock: clock)
        #expect(model.reveal != nil && model.reveal?.id != oldID)
        #expect(model.reveal?.visibleCount == 0)
    }

    @Test func failureRemovesThinkingWithoutStartingReveal() async throws {
        let service = ChatServiceStub()
        let model = ArticleChatModel(articleID: "a1", service: service)
        await model.load()
        await service.setFailure(.server(status: 503, ProblemDetails(code: "chat_unavailable")))
        model.draft = "为什么？"
        await model.send()
        #expect(model.pendingQuestion == nil && model.reveal == nil)
        #expect(model.errorMessage?.contains("不可用") == true)
        #expect(model.retryQuestion == "为什么？")
    }
}

@MainActor private final class ScriptedRevealClock: ChatRevealClock {
    var elapsed: TimeInterval = 100 // Verify the driver measures relative time.
    private let times: [TimeInterval]
    private let beforeFrame: @MainActor () async -> Void
    private(set) var frameCount = 0

    init(times: [TimeInterval], beforeFrame: @escaping @MainActor () async -> Void) {
        self.times = times
        self.beforeFrame = beforeFrame
    }

    func nextFrame() async throws {
        guard frameCount < times.count else {
            Issue.record("Unexpected extra scheduled frame")
            throw CancellationError()
        }
        await beforeFrame()
        elapsed = 100 + times[frameCount]
        frameCount += 1
    }
}
