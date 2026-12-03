#if os(macOS)
import Foundation
import SwiftUI
import Testing
@testable import MyRSSKit
@testable import MyRSSMacUI

@MainActor
struct MacNavigationStateTests {
    @Test func backAndForwardPreserveArticleWhileScopeReloads() async throws {
        let scopeA = LibrarySelection.group("group-a")
        let scopeB = LibrarySelection.subscription("sub-b")
        let emptyA = MacNavigationEntry(selection: scopeA, articleId: nil)
        let openA = MacNavigationEntry(selection: scopeA, articleId: "article-x")
        let emptyB = MacNavigationEntry(selection: scopeB, articleId: nil)
        let navigation = MacNavigationState(selection: scopeA)
        let gate = ArticleRequestGate()
        let fixture = ArticleHTTPFixture { request in
            let query = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?.queryItems
            let groupA = query?.contains(URLQueryItem(name: "group_id", value: "group-a")) == true
            if groupA && query?.contains(URLQueryItem(name: "is_read", value: "false")) == true {
                await gate.wait()
            }
            return json(200, articlePage([articleJSON(id: groupA ? "article-x" : "article-y")]))
        }
        defer { fixture.close(); Task { await gate.release() } }
        let model = ArticlesModel(client: fixture.client)
        let library = LibraryModel(client: fixture.client)
        let listA = ArticleListView(model: model, library: library, scope: .group("group-a"),
                                    selection: Binding(
                                        get: { navigation.current.selection == scopeA ? navigation.current.articleId : nil },
                                        set: { navigation.selectArticle($0, in: scopeA) }
                                    ))

        await model.setFilter(ArticleFilter(scope: .group("group-a")))
        let nativeSelection = listA.nativeSelection
        nativeSelection.wrappedValue = "article-x"
        #expect(navigation.current == openA)

        navigation.selectScope(scopeB)
        #expect(navigation.current == emptyB)
        nativeSelection.wrappedValue = "article-x"
        #expect(navigation.history.entries == [emptyA, openA, emptyB])
        await model.setFilter(ArticleFilter(scope: .subscription("sub-b"), unreadOnly: true))

        navigation.goBack()
        #expect(navigation.current == openA)
        #expect(nativeSelection.wrappedValue == nil)
        let reload = Task { await model.setFilter(ArticleFilter(scope: .group("group-a"), unreadOnly: true)) }
        await waitForArticleRequest { model.filter.scope == .group("group-a") && model.isLoading }
        try #require(model.articles.isEmpty)

        #expect(nativeSelection.wrappedValue == nil)
        nativeSelection.wrappedValue = nil
        #expect(navigation.current == openA)
        navigation.goForward()
        #expect(navigation.current == emptyB)
        navigation.goBack()
        nativeSelection.wrappedValue = nil
        #expect(navigation.current == openA)

        await gate.release()
        await reload.value
        #expect(nativeSelection.wrappedValue == "article-x")
        nativeSelection.wrappedValue = nil
        #expect(navigation.current == openA)
        navigation.goBack()
        #expect(navigation.current == emptyA)
        #expect(!navigation.history.canGoBack)
        navigation.goForward()
        #expect(navigation.current == openA)
        #expect(nativeSelection.wrappedValue == "article-x")
        #expect(navigation.history.entries == [emptyA, openA, emptyB])
    }
}
#endif
