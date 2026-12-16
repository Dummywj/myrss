import Foundation

enum OfflineArticleSearch {
    static func search(query: String, articles: [String: Article], details: [String: ArticleDetail],
                       disk: ArticleDiskCache?, subscriptionIDs: Set<String>?, state: ArticleSearchStateFilter,
                       sort: ArticleSearchSort) async throws -> [ArticleSearchHit] {
        let phrase = compact(query)
        let tokens = phrase.split(separator: " ").map(String.init)
        var hits: [ArticleSearchHit] = []
        var visited = Set<String>()

        if let disk {
            for name in await disk.store.allEntryNames() {
                try Task.checkCancellation()
                guard let entry = await disk.store.entry(named: name),
                      let detail = try? JSONCoding.decoder().decode(ArticleDetail.self, from: entry.data) else { continue }
                let id = detail.article.id
                visited.insert(id)
                let article = articles[id] ?? detail.article
                if let hit = match(article, memory: details[id], disk: detail, phrase: phrase, tokens: tokens,
                                   subscriptionIDs: subscriptionIDs, state: state) {
                    hits.append(hit)
                }
            }
        }
        for (id, article) in articles where !visited.contains(id) {
            try Task.checkCancellation()
            if let hit = match(article, memory: details[id], disk: nil, phrase: phrase, tokens: tokens,
                               subscriptionIDs: subscriptionIDs, state: state) {
                hits.append(hit)
            }
        }
        return hits.sorted {
            if sort == .relevance, $0.score != $1.score { return $0.score > $1.score }
            return Article.readingOrder($0.article, $1.article)
        }
    }

    private static func match(_ article: Article, memory: ArticleDetail?, disk: ArticleDetail?, phrase: String,
                              tokens: [String], subscriptionIDs: Set<String>?,
                              state: ArticleSearchStateFilter) -> ArticleSearchHit? {
        guard state.matches(article) else { return nil }
        if let subscriptionIDs, article.subscriptionId.map(subscriptionIDs.contains) != true { return nil }

        let fields: [(ArticleSearchMatchSource, String?)] = [
            (.title, article.titleZh), (.title, article.title),
            (.summary, article.summaryZh.map(ArticleContent.plainText)),
            (.summary, ArticleContent.plainText(article.summary)),
            (.body, memory?.contentText ?? disk?.contentText),
            (.body, (memory?.aiSummaryHtml ?? disk?.aiSummaryHtml).map(ArticleContent.plainText)),
            (.body, (memory?.contentHtml ?? disk?.contentHtml ?? article.contentHtml).map(ArticleContent.plainText))
        ]
        var matchedTokens = Set<String>()
        var best: (source: ArticleSearchMatchSource, text: String, first: String.Index, score: Double)?
        for (source, value) in fields {
            guard let value, !value.isEmpty else { continue }
            let text = compact(value)
            let phraseMatch = text.range(of: phrase, options: .caseInsensitive)
            let matches = tokens.compactMap { token in
                text.range(of: token, options: .caseInsensitive).map { (token, $0.lowerBound) }
            }
            guard let first = phraseMatch?.lowerBound ?? matches.map(\.1).min() else { continue }
            matchedTokens.formUnion(matches.map(\.0))
            let weight: Double = source == .title ? 3 : source == .summary ? 2 : 1
            let score = weight + Double(matches.count) + (phraseMatch != nil ? 4 : 0)
            if score > (best?.score ?? 0) { best = (source, text, first, score) }
        }
        guard let best, matchedTokens.count == Set(tokens).count else { return nil }
        let start = best.text.index(best.first, offsetBy: -20, limitedBy: best.text.startIndex) ?? best.text.startIndex
        let end = best.text.index(best.first, offsetBy: 100, limitedBy: best.text.endIndex) ?? best.text.endIndex
        let snippet = (start == best.text.startIndex ? "" : "…") + best.text[start..<end]
            + (end == best.text.endIndex ? "" : "…")
        var seen = Set<String>()
        let highlights = ([phrase] + tokens).filter {
            snippet.range(of: $0, options: .caseInsensitive) != nil && seen.insert($0.lowercased()).inserted
        }
        return ArticleSearchHit(article: article, snippet: snippet, highlights: highlights,
                                matchSource: best.source, score: best.score)
    }

    private static func compact(_ text: String) -> String {
        text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }
}
