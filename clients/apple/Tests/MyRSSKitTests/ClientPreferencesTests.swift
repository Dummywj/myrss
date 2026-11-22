import Foundation
import Testing
@testable import MyRSSKit

private func preferenceQuery(_ request: URLRequest, _ name: String) -> String? {
    request.url.flatMap { URLComponents(url: $0, resolvingAgainstBaseURL: false) }?.queryItems?.first {
        $0.name == name
    }?.value
}

@Suite("Client preferences")
@MainActor
struct ClientPreferencesTests {
    private func makeDefaults() -> (UserDefaults, String) {
        let name = "app.myrss.client-preferences.\(UUID().uuidString)"
        return (UserDefaults(suiteName: name)!, name)
    }

    @Test func unreadOnlyPersistsAndInitialRequestsUseTheStoredFilter() async {
        let (defaults, suiteName) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let preferences = ClientPreferences(defaults: defaults)
        preferences.unreadOnly = true
        let relaunched = ClientPreferences(defaults: defaults)
        #expect(relaunched.unreadOnly)

        let fixture = ArticleHTTPFixture { _ in
            (200, ["Content-Type": "application/json"], Data(articlePage([]).utf8))
        }
        defer { fixture.close() }
        let model = ArticlesModel(client: fixture.client, preferences: relaunched)
        #expect(model.filter == ArticleFilter(unreadOnly: true))
        await model.reload()
        #expect(fixture.requests.count == 1)
        #expect(fixture.requests.first.flatMap { preferenceQuery($0, "is_read") } == "false")
    }

    @Test func unreadOnlyUpdatesDefaultsImmediatelyAndSurvivesRelaunch() async {
        let (defaults, suiteName) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let preferences = ClientPreferences(defaults: defaults)
        let fixture = ArticleHTTPFixture { _ in
            (200, ["Content-Type": "application/json"], Data(articlePage([]).utf8))
        }
        defer { fixture.close() }
        let model = ArticlesModel(client: fixture.client, preferences: preferences)
        await model.setFilter(ArticleFilter(unreadOnly: true))
        #expect(defaults.bool(forKey: "myrss.prefs.unreadOnly"))
        await model.setFilter(ArticleFilter(unreadOnly: false))
        #expect(!defaults.bool(forKey: "myrss.prefs.unreadOnly"))
        await model.setFilter(ArticleFilter(unreadOnly: true))
        #expect(ClientPreferences(defaults: defaults).unreadOnly)
    }

    @Test func collapsedGroupsPersistAndUnknownGroupsStartExpanded() {
        let (defaults, suiteName) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let preferences = ClientPreferences(defaults: defaults)
        #expect(preferences.isGroupExpanded("unknown"))
        preferences.setGroupExpanded("group-1", false)
        #expect(!preferences.isGroupExpanded("group-1"))
        let relaunched = ClientPreferences(defaults: defaults)
        #expect(!relaunched.isGroupExpanded("group-1"))
        relaunched.setGroupExpanded("group-1", true)
        #expect(relaunched.isGroupExpanded("group-1"))
        #expect(ClientPreferences(defaults: defaults).isGroupExpanded("group-1"))
    }

    @Test func lastScopeRoundTripsAndCorruptValuesFallBackToAll() {
        let (defaults, suiteName) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let scopes: [ArticleScope] = [.all, .starred, .group("g1"), .subscription("s1")]
        for scope in scopes {
            let preferences = ClientPreferences(defaults: defaults)
            preferences.lastScope = scope
            #expect(ClientPreferences(defaults: defaults).lastScope == scope)
        }
        defaults.set(Data(#"{"kind":"future","id":"x"}"#.utf8), forKey: "myrss.prefs.lastScope")
        #expect(ClientPreferences(defaults: defaults).lastScope == .all)
        defaults.set(Data("corrupt".utf8), forKey: "myrss.prefs.lastScope")
        #expect(ClientPreferences(defaults: defaults).lastScope == .all)
    }

    @Test func clearingOfflineCacheLeavesClientPreferencesUntouched() async {
        let (defaults, suiteName) = makeDefaults()
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("myrss-prefs-\(UUID().uuidString)")
        defer {
            defaults.removePersistentDomain(forName: suiteName)
            try? FileManager.default.removeItem(at: directory)
        }
        let preferences = ClientPreferences(defaults: defaults)
        preferences.unreadOnly = true
        preferences.setGroupExpanded("g1", false)
        preferences.lastScope = .subscription("s1")

        let store = OfflineStore(directory: directory)
        let client = APIClient(endpoint: testEndpoint, token: "test-token")
        let library = LibraryModel(client: client, offlineStore: store)
        let articles = ArticlesModel(client: client, library: library, offlineStore: store)
        let cache = OfflineCacheManager(client: client, offlineStore: store, articles: articles,
                                        library: library, defaults: defaults)
        await cache.clearCache()

        let relaunched = ClientPreferences(defaults: defaults)
        #expect(relaunched.unreadOnly)
        #expect(!relaunched.isGroupExpanded("g1"))
        #expect(relaunched.lastScope == .subscription("s1"))
    }
}
