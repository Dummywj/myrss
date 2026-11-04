#if os(macOS)
import Foundation
import Testing
@testable import MyRSSKit

@MainActor
struct LegacySettingsTests {
    @Test func readsOnlyAValidLegacyServerAddress() throws {
        let valid = try PropertyListSerialization.data(
            fromPropertyList: ["myrss.serverURL": "https://rss.example.com/api/v1"],
            format: .binary, options: 0)
        #expect(ConnectionModel.legacyServerURL(from: valid) == "https://rss.example.com")
        let invalid = try PropertyListSerialization.data(
            fromPropertyList: ["myrss.serverURL": "https://user:secret@rss.example.com"],
            format: .binary, options: 0)
        #expect(ConnectionModel.legacyServerURL(from: invalid) == nil)
    }
}
#endif
