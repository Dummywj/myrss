#if os(macOS)
import Darwin
import Foundation
import Testing
@testable import MyRSSKit

private struct FileStoreFixture {
    let root: URL
    let url: URL
    var store: FileTokenStore { FileTokenStore(url: url) }
    init() throws {
        root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("myrss-files-\(UUID())")
        url = root.appendingPathComponent("MyRSS/credentials.json")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    }
    func close() { try? FileManager.default.removeItem(at: root) }
}

@Suite("Private macOS file credentials")
struct FileTokenStoreTests {
    @Test func missingFileIsUnconfiguredAndSaveSurvivesNewInstances() throws {
        let f = try FileStoreFixture(); defer { f.close() }
        #expect(try f.store.readToken() == nil)
        try f.store.saveToken("fake-file-token")
        #expect(try f.store.readToken() == "fake-file-token")
        let file = try FileManager.default.attributesOfItem(atPath: f.url.path)
        let directory = try FileManager.default.attributesOfItem(atPath: f.url.deletingLastPathComponent().path)
        #expect((file[.posixPermissions] as? NSNumber)?.intValue == 0o600)
        #expect((directory[.posixPermissions] as? NSNumber)?.intValue == 0o700)
        #expect(try FileManager.default.contentsOfDirectory(atPath: f.url.deletingLastPathComponent().path) == ["credentials.json"])
        try f.store.saveToken("fake-replacement")
        #expect(try f.store.readToken() == "fake-replacement")
        try f.store.deleteToken(); try f.store.deleteToken()
        #expect(try f.store.readToken() == nil)
    }

    @Test func rejectsSymlinkFileAndDirectoryWithoutTouchingTarget() throws {
        let f = try FileStoreFixture(); defer { f.close() }
        let other = f.root.appendingPathComponent("other")
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: false)
        let target = other.appendingPathComponent("target")
        try Data("fake-target".utf8).write(to: target)
        try FileManager.default.createSymbolicLink(at: f.url.deletingLastPathComponent(), withDestinationURL: other)
        #expect(throws: (any Error).self) { try f.store.saveToken("fake-token") }
        #expect(throws: (any Error).self) { try f.store.readToken() }
        try FileManager.default.removeItem(at: f.url.deletingLastPathComponent())
        try FileManager.default.createDirectory(at: f.url.deletingLastPathComponent(), withIntermediateDirectories: false)
        try FileManager.default.createSymbolicLink(at: f.url, withDestinationURL: target)
        #expect(throws: (any Error).self) { try f.store.readToken() }
        #expect(throws: (any Error).self) { try f.store.saveToken("fake-token") }
        #expect(throws: (any Error).self) { try f.store.deleteToken() }
        #expect(try String(contentsOf: target, encoding: .utf8) == "fake-target")
    }

    @Test func rejectsPublicPermissionsHardlinksAndNonregularFiles() throws {
        let f = try FileStoreFixture(); defer { f.close() }
        try f.store.saveToken("fake-token")
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: f.url.path)
        #expect(throws: (any Error).self) { try f.store.readToken() }
        #expect(throws: (any Error).self) { try f.store.saveToken("fake-new-token") }
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: f.url.path)
        let linked = f.root.appendingPathComponent("linked")
        try FileManager.default.linkItem(at: f.url, to: linked)
        #expect(throws: (any Error).self) { try f.store.readToken() }
        try FileManager.default.removeItem(at: f.url)
        #expect(mkfifo(f.url.path, 0o600) == 0)
        #expect(throws: (any Error).self) { try f.store.readToken() }
        #expect(throws: (any Error).self) { try f.store.deleteToken() }
    }

    @Test func invalidContentsNeverAppearInErrorMessages() throws {
        let f = try FileStoreFixture(); defer { f.close() }
        try f.store.saveToken("fake-token")
        for invalid in ["fake-secret-that-is-not-json", #"{"version":2,"token":"fake-secret"}"#, #"{"version":1,"token":""}"#] {
            try Data(invalid.utf8).write(to: f.url)
            do { _ = try f.store.readToken(); Issue.record("Invalid credentials were accepted") }
            catch { #expect(!error.localizedDescription.contains("fake-secret")) }
        }
    }

    @Test func concurrentAtomicReplacementsNeverExposePartialJSON() async throws {
        let f = try FileStoreFixture(); defer { f.close() }
        try f.store.saveToken("fake-initial")
        try await withThrowingTaskGroup(of: Void.self) { group in
            for index in 0..<20 {
                group.addTask {
                    try f.store.saveToken("fake-\(index)")
                    let token = try f.store.readToken()
                    let read = try #require(token)
                    #expect(read.hasPrefix("fake-"))
                }
            }
            try await group.waitForAll()
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: f.url.deletingLastPathComponent().path) == ["credentials.json"])
    }
}
#endif
