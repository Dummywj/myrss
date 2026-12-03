import Foundation
import ImageIO
import Testing
import UniformTypeIdentifiers
@testable import MyRSSKit
import MyRSSSharedUI
#if os(macOS)
import AppKit
#elseif os(iOS)
import UIKit
#endif

@Suite("Reader image actions")
struct ReaderImageActionsTests {
    #if os(macOS)
    private static func decodeNativeImage(_ data: Data) -> NSImage? { NSImage(data: data) }
    #elseif os(iOS)
    private static func decodeNativeImage(_ data: Data) -> UIImage? { UIImage(data: data) }
    #endif

    private static let canonical = "/api/v1/images/photo.webp"
    private static let variant = canonical + "?w=480"
    private static let opaqueWebP = Data(base64Encoded: "UklGRiwAAABXRUJQVlA4TB8AAAAvAUAAAB8gEEjeHzqN+RcQFPwf3fxHZA/gBgwR/Q8BAA==")!
    private static let alphaWebP = Data(base64Encoded: "UklGRhwAAABXRUJQVlA4TA8AAAAvB8ABEAcQ/Y/+BCKi/wEA")!

    @Test(arguments: ["Debug", "Release"])
    func photosUsageDescription(configuration: String) throws {
        let directory = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Configuration")
        let plist = try Data(contentsOf: directory.appendingPathComponent("Info-\(configuration).plist"))
        let values = try #require(PropertyListSerialization.propertyList(from: plist, format: nil) as? [String: Any])
        #expect(values["NSPhotoLibraryAddUsageDescription"] as? String == "需要访问相册以保存文章中的图片。")
    }

    @Test func resolvesOriginalAndKeepsOnlyTheActualVariant() throws {
        var proxy = try #require(URLComponents(string: "myrss-image://proxy"))
        proxy.queryItems = [.init(name: "url", value: Self.variant + "&v=2"), .init(name: "w", value: "123")]
        #expect(ReaderImageActions.resolveSource(try #require(proxy.string)) == .init(
            canonicalSource: Self.canonical + "?v=2", fallbackVariantSource: Self.variant + "&v=2"))
        #expect(ReaderImageActions.resolveSource(Self.canonical) == .init(canonicalSource: Self.canonical, fallbackVariantSource: nil))
        #expect(ReaderImageActions.resolveSource("https://cdn.test/photo")?.canonicalSource == "https://cdn.test/photo")
        for raw in ["", " ", "myrss-image://proxy", "myrss-image://proxy?url=", "myrss-image://other?url=https://cdn.test/a.png",
                    "file:///a.png", "https://", "/api/v1/articles/abc", "/api/v1/images/", "javascript:alert(1)"] {
            #expect(ReaderImageActions.resolveSource(raw) == nil, "\(raw)")
        }
    }

    @Test func onlineLoadPrefersOriginalEvenIfVariantIsCached() async throws {
        let fixture = HTTPFixture { request in
            (200, ["Content-Type": "image/webp"], request.url?.query == nil ? Self.opaqueWebP : Self.alphaWebP)
        }
        defer { fixture.close() }
        _ = try await fixture.client.imageData(for: Self.variant)
        let (data, mime) = try await ReaderImageActions.loadImageData(client: fixture.client, source: Self.variant)
        #expect(data == Self.opaqueWebP)
        #expect(mime == "image/webp")
        #expect(fixture.requests.count == 2)
        #expect(fixture.requests.last?.url?.query == nil)
    }

    @Test func failedOriginalUsesVariantInMemory() async throws {
        let fixture = HTTPFixture { request in
            guard request.url?.query == "w=480" else { throw URLError(.notConnectedToInternet) }
            return (200, ["Content-Type": "image/webp"], Self.alphaWebP)
        }
        defer { fixture.close() }
        _ = try await fixture.client.imageData(for: Self.variant)
        let (data, _) = try await ReaderImageActions.loadImageData(client: fixture.client, source: Self.variant)
        #expect(data == Self.alphaWebP)
        #expect(fixture.requests.count == 2)
        #expect(fixture.requests.last?.url?.query == nil)
    }

    @Test func failedOriginalAndVariantUsePrecacheEntry() async throws {
        let fixture = HTTPFixture { request in
            guard request.url?.query == "w=\(ImageVariants.precacheWidth)" else { throw URLError(.notConnectedToInternet) }
            return (200, ["Content-Type": "image/webp"], Self.alphaWebP)
        }
        defer { fixture.close() }
        _ = try await fixture.client.imageData(for: ImageVariants.precacheURL(for: Self.canonical))
        let (data, _) = try await ReaderImageActions.loadImageData(client: fixture.client, source: Self.variant)
        #expect(data == Self.alphaWebP)
        #expect(fixture.requests.count == 3)
        #expect(fixture.requests.last?.url?.query == "w=480")
    }

    @Test(arguments: [false, true])
    @MainActor func webPConvertsForPhotosAndSharesNatively(alpha: Bool) throws {
        let webp = alpha ? Self.alphaWebP : Self.opaqueWebP
        let (converted, type) = try ReaderImageActions.photoLibraryPayload(data: webp, mime: "image/webp")
        let expected: UTType = alpha ? .png : .jpeg
        let source = try #require(CGImageSourceCreateWithData(converted as CFData, nil))
        #expect(CGImageSourceGetType(source) as String? == expected.identifier)
        #expect(CGImageSourceCreateImageAtIndex(source, 0, nil) != nil)
        #expect(type == nil)
        if case .file = try ReaderImageActions.shareItem(data: webp, mime: "image/webp", decode: Self.decodeNativeImage) {
            Issue.record("WebP should share as a native image")
        }
        let (passthrough, explicitType) = try ReaderImageActions.photoLibraryPayload(data: converted, mime: alpha ? "image/png" : "image/jpeg")
        #expect(passthrough == converted)
        #expect(explicitType == nil)
        if case .file = try ReaderImageActions.shareItem(data: converted, mime: alpha ? "image/png" : "image/jpeg", decode: Self.decodeNativeImage) {
            Issue.record("PNG and JPEG should share as native images")
        }
    }

    @Test @MainActor func photoChangeBlockAndStaticFallbackRunOnPhotosQueue() async throws {
        let queue = DispatchQueue(label: "com.apple.PHPhotoLibrary.transaction.high")
        let attempts = RequestCounter()
        let (resources, recorded) = AsyncStream.makeStream(of: (Data, String?).self)
        try await ImageAssetTransaction.saveAsset(data: Self.alphaWebP, mime: "image/png", performer: { block in
            // Run the exact transaction closure on Photos' queue without requiring a real asset transaction.
            await withCheckedContinuation { continuation in
                queue.async {
                    #expect(!Thread.isMainThread)
                    dispatchPrecondition(condition: .onQueue(queue))
                    block()
                    continuation.resume()
                }
            }
            if attempts.next() == 1 { throw ReaderImageActionError.invalidImageData }
        }, addResource: { bytes, identifier in
            dispatchPrecondition(condition: .onQueue(queue))
            recorded.yield((bytes, identifier))
        })
        recorded.finish()

        var results: [(Data, String?)] = []
        for await resource in resources { results.append(resource) }
        try #require(results.count == 2)
        #expect(results[0].0 == Self.alphaWebP)
        #expect(results.allSatisfy { $0.1 == nil })
        let reencoded = try #require(CGImageSourceCreateWithData(results[1].0 as CFData, nil))
        #expect(CGImageSourceGetType(reencoded) as String? == UTType.png.identifier)
        #expect(CGImageSourceCreateImageAtIndex(reencoded, 0, nil) != nil)
    }

    @Test @MainActor func animatedGIFBytesSurvivePhotosAndShare() throws {
        let gif = try #require(Data(base64Encoded: "R0lGODlhAQABAIAAAAAAAP///yH5BAAKAAAALAAAAAABAAEAAAICRAEAIfkEAAoAAAAsAAAAAAEAAQAAAgJMAQA7"))
        let (payload, type) = try ReaderImageActions.photoLibraryPayload(data: gif, mime: "image/gif")
        #expect(type == UTType.gif.identifier)
        #expect(payload == gif)
        guard case .file(let url) = try ReaderImageActions.shareItem(data: gif, mime: "image/gif", decode: Self.decodeNativeImage) else {
            Issue.record("Animated GIF must be shared as a file to keep animation")
            return
        }
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        #expect(url.isFileURL)
        #expect(url.pathExtension == "gif")
        #expect(url.deletingLastPathComponent().deletingLastPathComponent().lastPathComponent == "myrss-share")
        #expect(try Data(contentsOf: url) == gif)
        let animation = try #require(CGImageSourceCreateWithURL(url as CFURL, nil))
        #expect(CGImageSourceGetCount(animation) == 2)
    }
}
