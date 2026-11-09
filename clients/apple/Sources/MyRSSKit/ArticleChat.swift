import Foundation
import Observation

public struct ChatMessage: Decodable, Identifiable, Equatable, Sendable {
    public let id: String
    public let role: String
    public let content: String
    public let createdAt: Date
    enum CodingKeys: String, CodingKey { case id, role, content; case createdAt = "created_at" }
}

public struct ChatExchange: Decodable, Sendable {
    public let question: ChatMessage
    public let answer: ChatMessage
}

public protocol ArticleChatService: Sendable {
    func chatHistory(articleID: String) async throws -> [ChatMessage]
    func askArticle(articleID: String, question: String) async throws -> ChatExchange
    func clearChat(articleID: String) async throws
}

extension APIClient: ArticleChatService {
    public func chatHistory(articleID: String) async throws -> [ChatMessage] {
        struct History: Decodable { let messages: [ChatMessage] }
        let history: History = try await send(APIRequest(.get, "/api/v1/articles/\(articleID)/chat"))
        return history.messages
    }

    public func askArticle(articleID: String, question: String) async throws -> ChatExchange {
        struct Question: Encodable { let question: String }
        var request = try APIRequest.json(.post, "/api/v1/articles/\(articleID)/chat", body: Question(question: question))
        request.timeoutInterval = 135 // Allow the server's synchronous 120-second timeout to return its error.
        return try await send(request)
    }

    public func clearChat(articleID: String) async throws {
        _ = try await send(APIRequest(.delete, "/api/v1/articles/\(articleID)/chat"))
    }
}

extension ArticlesModel {
    public func chatModel(articleID: String) -> ArticleChatModel {
        ArticleChatModel(articleID: articleID, service: client)
    }
}

@MainActor @Observable
public final class ArticleChatModel {
    public enum Phase: Equatable { case idle, loading, sending, clearing }
    public let articleID: String
    public private(set) var messages: [ChatMessage] = []
    public var draft = ""
    public private(set) var phase: Phase = .idle
    public private(set) var errorMessage: String?
    public private(set) var retryQuestion: String?
    public private(set) var pendingQuestion: String?
    public private(set) var hasLoaded = false
    public private(set) var reveal: ChatAnswerReveal?
    @ObservationIgnored private let service: any ArticleChatService
    @ObservationIgnored private var generation = UUID()

    public init(articleID: String, service: any ArticleChatService) {
        self.articleID = articleID
        self.service = service
    }
    public var isBusy: Bool { phase != .idle }
    public var canSend: Bool {
        let question = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        return hasLoaded && !isBusy && !question.isEmpty && question.count <= 2000
    }

    public func load() async {
        guard !isBusy else { return }
        finishReveal()
        phase = .loading
        errorMessage = nil
        let ticket = generation
        defer { if ticket == generation { phase = .idle; pendingQuestion = nil } }
        do {
            let history = try await service.chatHistory(articleID: articleID)
            guard ticket == generation, !Task.isCancelled else { return }
            messages = history
            hasLoaded = true
            // A cancelled request may have stored its question before the connection closed.
            if let last = history.last, last.role == "user" { retryQuestion = last.content }
            else { retryQuestion = nil }
        } catch {
            guard ticket == generation, !Task.isCancelled else { return }
            errorMessage = Self.message(for: error)
        }
    }

    public func send(retry: Bool = false, reduceMotion: Bool = false) async {
        let question = (retry ? retryQuestion ?? "" : draft).trimmingCharacters(in: .whitespacesAndNewlines)
        guard hasLoaded, !isBusy, !question.isEmpty, question.count <= 2000 else { return }
        finishReveal()
        phase = .sending
        pendingQuestion = question
        retryQuestion = question
        errorMessage = nil
        if !retry { draft = "" }
        let ticket = generation
        defer { if ticket == generation { phase = .idle; pendingQuestion = nil } }
        do {
            let exchange = try await service.askArticle(articleID: articleID, question: question)
            guard ticket == generation, !Task.isCancelled else { return }
            messages.append(contentsOf: [exchange.question, exchange.answer])
            retryQuestion = nil
            if !reduceMotion && !exchange.answer.content.isEmpty {
                reveal = ChatAnswerReveal(messageID: exchange.answer.id, content: exchange.answer.content)
            }
        } catch {
            guard ticket == generation, !Task.isCancelled else { return }
            pendingQuestion = nil
            errorMessage = Self.message(for: error)
            // 5xx stores the question. Reconcile server IDs instead of inventing a duplicate local message.
            if let history = try? await service.chatHistory(articleID: articleID), ticket == generation, !Task.isCancelled {
                messages = history
            }
        }
    }

    public func clear() async {
        guard !isBusy else { return }
        finishReveal()
        phase = .clearing
        errorMessage = nil
        let ticket = generation
        defer { if ticket == generation { phase = .idle; pendingQuestion = nil } }
        do {
            try await service.clearChat(articleID: articleID)
            guard ticket == generation, !Task.isCancelled else { return }
            messages = []; retryQuestion = nil; draft = ""; hasLoaded = true
        } catch {
            guard ticket == generation, !Task.isCancelled else { return }
            errorMessage = Self.message(for: error)
        }
    }

    /// Invalidate in-flight completions, even when the transport ignores cancellation.
    public func cancel() {
        generation = UUID()
        finishReveal()
        phase = .idle
        pendingQuestion = nil
    }

    public func displayedContent(for message: ChatMessage) -> String {
        if let reveal, reveal.messageID == message.id { return reveal.visibleContent }
        return message.content
    }

    public func advanceReveal(elapsed: TimeInterval) {
        guard var next = reveal else { return }
        next.advance(elapsed: elapsed)
        reveal = next.isComplete ? nil : next
    }

    public func finishReveal() { reveal = nil }

    public func animateReveal(clock: any ChatRevealClock = ContinuousChatRevealClock()) async {
        guard let id = reveal?.id else { return }
        let start = clock.elapsed
        while reveal?.id == id && !Task.isCancelled {
            do { try await clock.nextFrame() } catch { return }
            // A suspended frame from an old answer must never advance its replacement.
            guard reveal?.id == id, !Task.isCancelled else { return }
            advanceReveal(elapsed: clock.elapsed - start)
        }
    }

    public nonisolated static func message(for error: Error) -> String {
        guard let api = error as? APIError else { return "对话请求失败，请重试。" }
        switch api.code {
        case "chat_budget_exceeded": return "今日 AI 对话额度已用完，请稍后重试。"
        case "chat_unavailable": return "AI 服务暂时不可用，请稍后重试。"
        case "chat_timeout": return "AI 回答超时，问题已保存，可以重试。"
        default: return api.localizedDescription
        }
    }
}
