import Foundation

// Models mirror contracts/http-api.openapi.json. IDs are opaque strings.
// String enums that the server may extend are open structs so unknown values decode.

public struct Page<Item: Decodable & Sendable>: Decodable, Sendable {
    public let items: [Item]
    public let nextCursor: String?

    enum CodingKeys: String, CodingKey {
        case items
        case nextCursor = "next_cursor"
    }
}

extension Page: Equatable where Item: Equatable {}

public struct Me: Codable, Sendable, Equatable {
    public let id: String
}

public struct HealthStatus: Codable, Sendable, Equatable {
    public let status: String
}

public struct ErrorInfo: Codable, Sendable, Equatable, Hashable {
    public let code: String
    public let message: String
}

// MARK: - Groups

public struct FeedGroup: Codable, Sendable, Equatable, Hashable, Identifiable {
    public let id: String
    public let name: String
    public let parentId: String?
    public let managed: Bool

    enum CodingKeys: String, CodingKey {
        case id, name, managed
        case parentId = "parent_id"
    }

    init(id: String, name: String, parentId: String?, managed: Bool = false) {
        self.id = id
        self.name = name
        self.parentId = parentId
        self.managed = managed
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        name = try c.decode(String.self, forKey: .name)
        parentId = try c.decodeIfPresent(String.self, forKey: .parentId)
        managed = try c.decodeIfPresent(Bool.self, forKey: .managed) ?? false
    }
}

public struct GroupCreate: Encodable, Sendable {
    public var name: String
    public var parentId: String?

    public init(name: String, parentId: String? = nil) {
        self.name = name
        self.parentId = parentId
    }

    enum CodingKeys: String, CodingKey {
        case name
        case parentId = "parent_id"
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(name, forKey: .name)
        if let parentId { try c.encode(parentId, forKey: .parentId) } else { try c.encodeNil(forKey: .parentId) }
    }
}

public struct GroupPatch: Encodable, Sendable, Equatable {
    public var name: PatchField<String> = .unchanged
    public var parentId: PatchField<String?> = .unchanged

    public init(name: PatchField<String> = .unchanged, parentId: PatchField<String?> = .unchanged) {
        self.name = name
        self.parentId = parentId
    }

    public var isEmpty: Bool { !name.isSet && !parentId.isSet }

    enum CodingKeys: String, CodingKey {
        case name
        case parentId = "parent_id"
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(name, forKey: .name)
        try c.encode(parentId, forKey: .parentId)
    }
}

// MARK: - Subscriptions

public struct RefreshStatus: RawRepresentable, Codable, Sendable, Hashable {
    public let rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue }
    public init(from decoder: Decoder) throws { rawValue = try decoder.singleValueContainer().decode(String.self) }
    public func encode(to encoder: Encoder) throws { var c = encoder.singleValueContainer(); try c.encode(rawValue) }

    public static let neverFetched = RefreshStatus(rawValue: "never_fetched")
    public static let ok = RefreshStatus(rawValue: "ok")
    public static let error = RefreshStatus(rawValue: "error")
    public static let requiresLogin = RefreshStatus(rawValue: "requires_login")
    public static let requiresAttention = RefreshStatus(rawValue: "requires_attention")
}

public struct Subscription: Codable, Sendable, Equatable, Hashable, Identifiable {
    public let id: String
    public let feedId: String
    public let feedUrl: String
    public let displayTitle: String
    public let groupId: String?
    public let paused: Bool
    public var unreadCount: Int
    public let refreshStatus: RefreshStatus
    public let lastAttemptAt: Date?
    public let lastSuccessAt: Date?
    public let nextRefreshAt: Date
    public let lastError: ErrorInfo?
    public let managed: Bool

    enum CodingKeys: String, CodingKey {
        case id, paused, managed
        case feedId = "feed_id"
        case feedUrl = "feed_url"
        case displayTitle = "display_title"
        case groupId = "group_id"
        case unreadCount = "unread_count"
        case refreshStatus = "refresh_status"
        case lastAttemptAt = "last_attempt_at"
        case lastSuccessAt = "last_success_at"
        case nextRefreshAt = "next_refresh_at"
        case lastError = "last_error"
    }

    init(id: String, feedId: String, feedUrl: String, displayTitle: String, groupId: String?, paused: Bool,
         unreadCount: Int, refreshStatus: RefreshStatus, lastAttemptAt: Date?, lastSuccessAt: Date?,
         nextRefreshAt: Date, lastError: ErrorInfo?, managed: Bool = false) {
        self.id = id
        self.feedId = feedId
        self.feedUrl = feedUrl
        self.displayTitle = displayTitle
        self.groupId = groupId
        self.paused = paused
        self.unreadCount = unreadCount
        self.refreshStatus = refreshStatus
        self.lastAttemptAt = lastAttemptAt
        self.lastSuccessAt = lastSuccessAt
        self.nextRefreshAt = nextRefreshAt
        self.lastError = lastError
        self.managed = managed
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        feedId = try c.decode(String.self, forKey: .feedId)
        feedUrl = try c.decode(String.self, forKey: .feedUrl)
        displayTitle = try c.decode(String.self, forKey: .displayTitle)
        groupId = try c.decodeIfPresent(String.self, forKey: .groupId)
        paused = try c.decode(Bool.self, forKey: .paused)
        unreadCount = try c.decode(Int.self, forKey: .unreadCount)
        refreshStatus = try c.decode(RefreshStatus.self, forKey: .refreshStatus)
        lastAttemptAt = try c.decodeIfPresent(Date.self, forKey: .lastAttemptAt)
        lastSuccessAt = try c.decodeIfPresent(Date.self, forKey: .lastSuccessAt)
        nextRefreshAt = try c.decode(Date.self, forKey: .nextRefreshAt)
        lastError = try c.decodeIfPresent(ErrorInfo.self, forKey: .lastError)
        managed = try c.decodeIfPresent(Bool.self, forKey: .managed) ?? false
    }
}

public struct SubscriptionCreated: Decodable, Sendable, Equatable {
    public let subscription: Subscription
    public let initialRefreshJobId: String?

    enum CodingKeys: String, CodingKey {
        case initialRefreshJobId = "initial_refresh_job_id"
    }

    public init(from decoder: Decoder) throws {
        subscription = try Subscription(from: decoder)
        initialRefreshJobId = try decoder.container(keyedBy: CodingKeys.self)
            .decodeIfPresent(String.self, forKey: .initialRefreshJobId)
    }
}

public struct SubscriptionCreate: Encodable, Sendable {
    public var feedUrl: String
    public var displayTitle: String?
    public var groupId: String?

    public init(feedUrl: String, displayTitle: String? = nil, groupId: String? = nil) {
        self.feedUrl = feedUrl
        self.displayTitle = displayTitle
        self.groupId = groupId
    }

    enum CodingKeys: String, CodingKey {
        case feedUrl = "feed_url"
        case displayTitle = "display_title"
        case groupId = "group_id"
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(feedUrl, forKey: .feedUrl)
        try c.encodeIfPresent(displayTitle, forKey: .displayTitle)
        try c.encodeIfPresent(groupId, forKey: .groupId)
    }
}

public struct SubscriptionPatch: Encodable, Sendable, Equatable {
    public var displayTitle: PatchField<String> = .unchanged
    public var groupId: PatchField<String?> = .unchanged
    public var paused: PatchField<Bool> = .unchanged

    public init(
        displayTitle: PatchField<String> = .unchanged,
        groupId: PatchField<String?> = .unchanged,
        paused: PatchField<Bool> = .unchanged
    ) {
        self.displayTitle = displayTitle
        self.groupId = groupId
        self.paused = paused
    }

    public var isEmpty: Bool { !displayTitle.isSet && !groupId.isSet && !paused.isSet }

    enum CodingKeys: String, CodingKey {
        case paused
        case displayTitle = "display_title"
        case groupId = "group_id"
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(displayTitle, forKey: .displayTitle)
        try c.encode(groupId, forKey: .groupId)
        try c.encode(paused, forKey: .paused)
    }
}

// MARK: - Jobs

public struct JobType: RawRepresentable, Codable, Sendable, Hashable {
    public let rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue }
    public init(from decoder: Decoder) throws { rawValue = try decoder.singleValueContainer().decode(String.self) }
    public func encode(to encoder: Encoder) throws { var c = encoder.singleValueContainer(); try c.encode(rawValue) }

    public static let opmlImport = JobType(rawValue: "opml_import")
    public static let refresh = JobType(rawValue: "refresh")
}

public struct JobStatus: RawRepresentable, Codable, Sendable, Hashable {
    public let rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue }
    public init(from decoder: Decoder) throws { rawValue = try decoder.singleValueContainer().decode(String.self) }
    public func encode(to encoder: Encoder) throws { var c = encoder.singleValueContainer(); try c.encode(rawValue) }

    public static let queued = JobStatus(rawValue: "queued")
    public static let running = JobStatus(rawValue: "running")
    public static let succeeded = JobStatus(rawValue: "succeeded")
    public static let partialFailed = JobStatus(rawValue: "partial_failed")
    public static let failed = JobStatus(rawValue: "failed")

    /// Only known terminal states stop polling; unknown values are treated as still in progress.
    public var isTerminal: Bool { self == .succeeded || self == .partialFailed || self == .failed }
}

public struct JobRef: Codable, Sendable, Equatable {
    public let id: String
    public let type: JobType
    public let status: JobStatus
    public let pollAfterSeconds: Int?

    public init(id: String, type: JobType, status: JobStatus = .queued, pollAfterSeconds: Int? = nil) {
        self.id = id
        self.type = type
        self.status = status
        self.pollAfterSeconds = pollAfterSeconds
    }

    enum CodingKeys: String, CodingKey {
        case id, type, status
        case pollAfterSeconds = "poll_after_seconds"
    }
}

public struct JobProgress: Codable, Sendable, Equatable {
    public let total: Int
    public let completed: Int
    public let succeeded: Int
    public let failed: Int
}

public struct Job: Codable, Sendable, Equatable, Identifiable {
    public let id: String
    public let type: JobType
    public let trigger: String
    public let status: JobStatus
    public let progress: JobProgress
    public let result: JSONValue
    public let error: ErrorInfo?
    public let createdAt: Date
    public let startedAt: Date?
    public let finishedAt: Date?
    public let pollAfterSeconds: Int?

    enum CodingKeys: String, CodingKey {
        case id, type, trigger, status, progress, result, error
        case createdAt = "created_at"
        case startedAt = "started_at"
        case finishedAt = "finished_at"
        case pollAfterSeconds = "poll_after_seconds"
    }
}

public struct JobItem: Codable, Sendable, Equatable, Identifiable {
    public let id: String
    public let subscriptionId: String?
    public let sourceIndex: Int?
    public let status: JobStatus
    public let outcome: String?
    public let newArticles: Int
    public let error: ErrorInfo?

    enum CodingKeys: String, CodingKey {
        case id, status, outcome, error
        case subscriptionId = "subscription_id"
        case sourceIndex = "source_index"
        case newArticles = "new_articles"
    }
}

// MARK: - Articles

public struct RemoteReadingPosition: Codable, Sendable, Equatable, Hashable {
    public var fraction: Double
    public var blockIndex: Int
    public var blockOffset: Double
    public var blockCount: Int
    public var contentLength: Int
    public var savedAt: Date

    public init(_ position: ReadingPosition) {
        fraction = position.fraction
        blockIndex = position.blockIndex
        blockOffset = position.blockOffset
        blockCount = position.blockCount
        contentLength = position.contentLength
        savedAt = position.savedAt
    }

    public var readingPosition: ReadingPosition {
        ReadingPosition(fraction: fraction, blockIndex: blockIndex, blockOffset: blockOffset,
                        blockCount: blockCount, contentLength: contentLength, savedAt: savedAt)
    }

    enum CodingKeys: String, CodingKey {
        case fraction
        case blockIndex = "block_index"
        case blockOffset = "block_offset"
        case blockCount = "block_count"
        case contentLength = "content_length"
        case savedAt = "saved_at"
    }
}

public struct Article: Codable, Sendable, Equatable, Hashable, Identifiable {
    public let id: String
    public let feedId: String
    public let subscriptionId: String?
    public let title: String
    public let titleZh: String?
    public let summaryZh: String?
    public let url: String?
    public let author: String?
    public let publishedAt: Date?
    public let firstSeenAt: Date
    public let summary: String
    public var isRead: Bool
    public var isStarred: Bool
    public let coverImageURL: String?
    public let contentHtml: String?
    public let mediaKind: String?
    public let platform: String?
    public let contentType: String?
    public let contentTypeLabel: String?
    public let contentExtent: String?
    public let readingPosition: ReadingPosition?

    enum CodingKeys: String, CodingKey {
        case id, title, url, author, summary
        case titleZh = "title_zh"
        case summaryZh = "summary_zh"
        case feedId = "feed_id"
        case subscriptionId = "subscription_id"
        case publishedAt = "published_at"
        case firstSeenAt = "first_seen_at"
        case isRead = "is_read"
        case isStarred = "is_starred"
        case coverImageURL = "cover_image_url"
        case contentHtml = "content_html"
        case mediaKind = "media_kind"
        case platform
        case contentType = "content_type"
        case contentTypeLabel = "content_type_label"
        case contentExtent = "content_extent"
        case readingPosition = "reading_position"
    }
}

public enum ArticlePresentation {
    public static func displayTitle(for article: Article, showTranslation: Bool) -> String {
        if showTranslation, let translated = article.titleZh?.trimmingCharacters(in: .whitespacesAndNewlines), !translated.isEmpty {
            return translated
        }
        return article.title
    }

    public static func displaySummary(for article: Article, showTranslation: Bool) -> String {
        if showTranslation, let translated = article.summaryZh?.trimmingCharacters(in: .whitespacesAndNewlines), !translated.isEmpty {
            return translated
        }
        return article.summary
    }

    public static func listByline(sourceTitle: String?, author: String?) -> String? {
        let sourceTitle = sourceTitle?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let author = author?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

        guard !sourceTitle.isEmpty else { return author.isEmpty ? nil : author }
        guard !author.isEmpty, sourceTitle.caseInsensitiveCompare(author) != .orderedSame else { return sourceTitle }
        return "\(sourceTitle) · \(author)"
    }

    public static func readerMetaLine(sourceTitle: String?, author: String?, publishedAtText: String? = nil) -> String {
        [listByline(sourceTitle: sourceTitle, author: author), publishedAtText?.trimmingCharacters(in: .whitespacesAndNewlines)]
            .compactMap { $0 }
            .filter { !$0.isEmpty }
            .joined(separator: " · ")
    }

    package static func readerTranslationModel(_ translation: ArticleTranslation?, showingTranslation: Bool) -> String? {
        guard showingTranslation,
              let model = translation?.model?.trimmingCharacters(in: .whitespacesAndNewlines),
              !model.isEmpty else { return nil }
        return model
    }

    public static func readerHeaderModel(detail: ArticleDetail?, showingTranslation: Bool) -> String? {
        if let translated = readerTranslationModel(detail?.translation, showingTranslation: showingTranslation) {
            return translated
        }
        guard let generated = detail?.generationModel?.trimmingCharacters(in: .whitespacesAndNewlines),
              !generated.isEmpty else { return nil }
        return generated
    }

    public static func isVideo(_ article: Article) -> Bool {
        if let kind = article.mediaKind { return kind == "video" }
        return ["bilibili", "youtube", "tiktok", "douyin"].contains(article.platform?.lowercased() ?? "")
    }

    public static func coverURL(for article: Article) -> String? {
        if isVideo(article) { return valid(article.coverImageURL) }
        return valid(article.coverImageURL) ?? ArticleHTML.firstImageURL(in: article.contentHtml)
    }

    public static func coverThumbnailURL(for article: Article) -> String? {
        guard let source = coverURL(for: article) else { return nil }
        return ImageVariants.url(source, width: isVideo(article) ? 480 : 240)
    }

    public static func typeBadge(for article: Article) -> String? {
        let host = ArticleHTML.browserURL(article.url)?.host?.lowercased() ?? ""
        guard article.platform?.lowercased() == "zhihu" || host == "zhihu.com" || host.hasSuffix(".zhihu.com") else { return nil }
        if let label = article.contentTypeLabel, !label.isEmpty { return label }
        let type = (article.contentType ?? "").lowercased()
        let map = ["pin": "想法", "idea": "想法", "moment": "动态", "activity": "动态", "answer": "回答", "article": "文章", "question": "问题", "video": "视频", "column": "专栏", "post": "动态", "audio": "音频", "other": "其他",
                   "upvote": "赞同", "voteup": "赞同", "vote_up": "赞同", "agree": "赞同"]
        if let mapped = map[type] { return mapped }
        if let type = article.contentType, !type.isEmpty { return type }
        let path = ArticleHTML.browserURL(article.url)?.path ?? ""
        if path.contains("/answer/") { return "回答" }
        if path.contains("/pin/") { return "想法" }
        if path.contains("/zvideo/") { return "视频" }
        if host == "zhuanlan.zhihu.com", path.hasPrefix("/p/") { return "文章" }
        return "动态"
    }

    public static func sourceURL(for article: Article) -> URL? {
        if let url = ArticleHTML.browserURL(article.url) { return url }
        guard article.contentType?.lowercased() == "github-digest" else { return nil }
        return URL(string: "https://github.com/trending?since=weekly")
    }

    public static func hasDistinctTranslation(detail: ArticleDetail) -> Bool {
        guard let chinese = detail.availableChineseHTML else { return false }
        let whitespace = CharacterSet.whitespacesAndNewlines
        let original = (detail.contentHtml ?? detail.article.contentHtml ?? "").trimmingCharacters(in: whitespace)
        if chinese.trimmingCharacters(in: whitespace) != original { return true }
        let title = detail.article.title.trimmingCharacters(in: whitespace)
        return displayTitle(for: detail.article, showTranslation: true).trimmingCharacters(in: whitespace) != title
    }

    public static func readerHTML(detail: ArticleDetail, showTranslation: Bool = false) -> String? {
        if showTranslation, let html = detail.availableChineseHTML { return html }
        if let html = detail.contentHtml, !html.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return html }
        if let html = detail.article.contentHtml, !html.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return html }
        return nil
    }

    private static func valid(_ value: String?) -> String? {
        guard let value, ArticleHTML.isServerImagePath(value) || ArticleHTML.browserURL(value) != nil else { return nil }
        return value
    }
}

public struct ArticleDetail: Decodable, Sendable, Equatable {
    public var article: Article
    public let contentHtml: String?
    public let contentText: String?
    public let aiSummaryHtml: String?
    public let contentSource: String
    public let contentHtmlZh: String?
    /// Server revision of the article content, when the API provides one. Older servers omit it.
    public let updatedAt: String?
    public var availableChineseHTML: String? {
        guard let html = contentHtmlZh, !html.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return html
    }
    /// Translation indices refer to `data-block-index` attributes in this detail's content HTML.
    public let translation: ArticleTranslation?
    /// Model name that generated native content (e.g. `column-lesson`), when provided by the server.
    public let generationModel: String?

    enum CodingKeys: String, CodingKey {
        case contentHtml = "content_html"
        case contentHtmlZh = "content_html_zh"
        case contentText = "content_text"
        case aiSummaryHtml = "ai_summary_html"
        case contentSource = "content_source"
        case updatedAt = "updated_at"
        case translation
        case generationModel = "generation_model"
    }

    public init(from decoder: Decoder) throws {
        article = try Article(from: decoder)
        let c = try decoder.container(keyedBy: CodingKeys.self)
        contentHtml = try c.decodeIfPresent(String.self, forKey: .contentHtml)
        contentHtmlZh = try c.decodeIfPresent(String.self, forKey: .contentHtmlZh)
        contentText = try c.decodeIfPresent(String.self, forKey: .contentText)
        aiSummaryHtml = try c.decodeIfPresent(String.self, forKey: .aiSummaryHtml)
        updatedAt = try c.decodeIfPresent(String.self, forKey: .updatedAt)
        contentSource = try c.decode(String.self, forKey: .contentSource)
        translation = try c.decodeIfPresent(ArticleTranslation.self, forKey: .translation)
        generationModel = try c.decodeIfPresent(String.self, forKey: .generationModel)
    }
}

public struct ArticleTranslation: Decodable, Sendable, Equatable {
    public enum Status: String, Decodable, Sendable { case done, partial, failed, pending }
    public let lang: String
    public let status: Status
    public let blocks: [TranslationBlock]
    public let model: String?

    init(lang: String, status: Status, blocks: [TranslationBlock], model: String? = nil) {
        self.lang = lang
        self.status = status
        self.blocks = blocks
        self.model = model
    }
}

public struct TranslationBlock: Decodable, Sendable, Equatable {
    public let index: Int
    public let sourceText: String
    public let translatedText: String?

    enum CodingKeys: String, CodingKey {
        case index
        case sourceText = "source_text"
        case translatedText = "translated_text"
    }

    public init(index: Int, sourceText: String, translatedText: String?) {
        self.index = index
        self.sourceText = sourceText
        self.translatedText = translatedText
    }

}

public struct ArticleStatePatch: Encodable, Sendable, Equatable {
    public var isRead: Bool?
    public var isStarred: Bool?

    public init(isRead: Bool? = nil, isStarred: Bool? = nil) {
        self.isRead = isRead
        self.isStarred = isStarred
    }

    enum CodingKeys: String, CodingKey {
        case isRead = "is_read"
        case isStarred = "is_starred"
    }

    // Server rejects null for these fields, so absent means unchanged.
    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encodeIfPresent(isRead, forKey: .isRead)
        try c.encodeIfPresent(isStarred, forKey: .isStarred)
    }
}

public struct ArticleState: Codable, Sendable, Equatable {
    public let articleId: String
    public let isRead: Bool
    public let isStarred: Bool
    public let updatedAt: Date

    enum CodingKeys: String, CodingKey {
        case articleId = "article_id"
        case isRead = "is_read"
        case isStarred = "is_starred"
        case updatedAt = "updated_at"
    }
}

// MARK: - Settings

public struct ScheduleSettings: Codable, Sendable, Equatable {
    public var refreshEnabled: Bool
    public var dailyRefreshTime: String
    public var timezone: String

    enum CodingKeys: String, CodingKey {
        case timezone
        case refreshEnabled = "refresh_enabled"
        case dailyRefreshTime = "daily_refresh_time"
    }
}

public struct ScheduleSettingsPatch: Encodable, Sendable, Equatable {
    public var refreshEnabled: Bool?
    public var dailyRefreshTime: String?
    public var timezone: String?

    public init(refreshEnabled: Bool? = nil, dailyRefreshTime: String? = nil, timezone: String? = nil) {
        self.refreshEnabled = refreshEnabled
        self.dailyRefreshTime = dailyRefreshTime
        self.timezone = timezone
    }

    public var isEmpty: Bool { refreshEnabled == nil && dailyRefreshTime == nil && timezone == nil }

    enum CodingKeys: String, CodingKey {
        case timezone
        case refreshEnabled = "refresh_enabled"
        case dailyRefreshTime = "daily_refresh_time"
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encodeIfPresent(refreshEnabled, forKey: .refreshEnabled)
        try c.encodeIfPresent(dailyRefreshTime, forKey: .dailyRefreshTime)
        try c.encodeIfPresent(timezone, forKey: .timezone)
    }
}
