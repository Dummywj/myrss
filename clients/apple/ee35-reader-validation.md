# ee35 reader regression (2026-11-04)

Article: `ee351749cd1c4fd6a24ee04f0930d26d`, “How I use AI (Oct 2026)”.

## Findings and fix

Fetched the live detail using the installed app's private credential file programmatically, without Keychain access or printing the token. `/tmp/ee35-detail.json` and the committed test fixture contain the response body only, with any occurrence of the credential replaced by `[REDACTED]`. The response has 18 absolute image URLs, 129 indexed blocks and 129 completed Chinese translations. There is no `updated_at` or equivalent content revision in this response.

The decoder and indexed interleaver work with this response. The reader's detail LRU had no expiration/invalidation on list reload: ⌘R only fetched the list, and `ArticleDetailModel.load()` returned immediately for any cached detail. SwiftUI also loaded detail only when the view appeared. This allows an older text-only detail to survive full-text extraction and translation completion; the text fallback cannot render images or interleave HTML blocks and shows raw metadata as ordinary text. No persistent detail cache was found. The stale cache path was reproduced with regression tests; the exact earlier installed response was not captured.

List reload now invalidates detail entries and advances an observable detail revision, which restarts the visible reader request. Late detail responses cannot refill the cache after refresh. The detail revision is separate from connection-cache identity so pending read/star writes still complete across refresh. Because the API lacks a content revision, this deliberately invalidates all details on list refresh, including normal foreground refresh once the list cache expires.

The client recognizes the trailing server HN metadata paragraph and the older four-paragraph RSS footer, rendering small muted linked `HN · 5 points · 2 comments`. Footer metadata does not receive a redundant translation. The server can optionally expose structured HN metadata instead of prose; this fix needs no server change. Unexpected footer shapes remain untouched to avoid deleting article prose.

## Verification

- Full `swift test --package-path clients/apple`: passed, 151 tests reported; opt-in network snapshot test skipped in this invocation.
- Offscreen WebKit snapshot test: passed separately, all 18 images had nonzero natural dimensions, 128 Chinese blocks were rendered (the metadata block was omitted), paragraph bottom margins exceeded 15px and footer text was below 14px.
- Screenshots inspected: `screenshots/ee35-light.png`, `ee35-dark.png`, `ee35-light-footer.png`, `ee35-dark-footer.png`.
- macOS Release build: passed, output `/tmp/myrss-ee35-release/Build/Products/Release/MyRSS.app`.
- iOS Simulator Debug build: passed.

Reproduce the snapshots without credentials or desktop capture:

```sh
MYRSS_READER_SNAPSHOTS="$PWD/clients/apple/screenshots" \
  swift test --package-path clients/apple --filter ReaderSnapshotTests
```

Snapshots use the actual reader HTML generator and native image loader in an offscreen WKWebView, with public image hosts. Lazy images are made eager only in the snapshot harness so all 18 can be verified. This is renderer evidence, not an installed-app acceptance run. The server currently emits both light and dark cover variants as ordinary images; both remain visible. `/Applications` and production were not modified.
