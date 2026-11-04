# Chinese reader snapshots

`zh-light.png` and `zh-dark.png` are offscreen WKWebView snapshots of the self-contained `zh-detail.json` fixture, using the production reader document and body selection. The English title is included for context; these capture the HTML surface, not the native header controls. No desktop capture, server access, or credentials are involved.

Regenerate from the repository root:

```sh
MYRSS_READER_SNAPSHOTS="$PWD/clients/apple/screenshots" swift test --package-path clients/apple --filter ReaderSnapshotTests
```

The snapshot test checks that only Chinese body prose appears, the fixture image loads, its rendered width is 75% of the reader column, and its caption has the same width. Unit tests also cover selection of the original, all existing translation statuses, and missing/null/empty Chinese HTML falling back to the original without interleaving.
