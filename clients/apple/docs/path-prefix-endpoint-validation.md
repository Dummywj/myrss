# Path-prefixed Apple endpoint validation

Endpoint: `https://120.26.210.200/myrss`. Baseline: `3fe20d52b4c7e2a30de1f061f195c8058ef17281`.

## URL audit

- `ServerEndpoint` already normalizes IPv4 literals, omitted schemes, trailing slashes and the optional `/api/v1` suffix; `url(path:query:)` appends API and health paths after the base path. Added regression coverage for each requested entry form.
- `APIRequest`, JSON requests and `urlRequest(for:)` use that builder. All five `Endpoints+*` files (Articles, Connection, Jobs, Settings, Subscriptions), connection testing, chat GET/POST/DELETE and multipart OPML import use APIRequest; none constructs an independent server origin.
- `serverImageURL` now maps both `/api/v1/images/...` and `/myrss/api/v1/images/...` to the configured endpoint exactly once. Absolute image URLs on the configured origin, with or without its base prefix, map to that same endpoint. Query items survive mapping. Other origins remain unauthenticated external sources, even when their paths resemble API paths; no legacy origin is automatically trusted.
- `ArticleHTML.isServerImagePath` now recognizes paths containing a base prefix before `/api/v1/images/`. This prevents the article's website from becoming the origin for server-local images. `firstImageURL` and `ImageVariants` share that recognition, including progressive widths and original-image fallback.
- CDN image proxy requests already use `/api/v1/images/proxy` through APIRequest; tests assert the prefix and unchanged query value.
- ReaderWebHost and ImageZoomView use `myrss-image://proxy` with native `APIClient.imageData`; neither scheme handler attaches credentials itself. The reader's article URL is used only to resolve external image references, and its HTML is loaded with `baseURL: nil`. Zoom also loads with `baseURL: nil`. A WebKit regression covers prefixed and unprefixed server image paths with an unrelated article origin.
- Returned article/feed links are external browser links and never carry Authorization; pagination is cursor based. There is no general authenticated fetch of arbitrary server-returned absolute URLs.

## Credential and transport boundary

Authenticated requests and redirects require the exact configured scheme, host, effective port and complete base-path segment. Dot segments, encoded separators and repeated percent decoding are rejected before attaching credentials. Redirects outside that boundary are refused, including same-origin redirects outside `/myrss`.

No Info.plist, entitlements, token store, credential file or installed app preferences changed. Both plists and entitlements were inspected: Debug retains only its existing `NSAllowsLocalNetworking`; Release has no ATS override. Source search found no custom trust evaluation, TLS bypass, arbitrary-load exception or plaintext fallback. ServerEndpoint continues to reject HTTP for non-loopback hosts.

## Read-only live evidence

`MYRSS_PREFIX_LIVE=1 swift test --package-path clients/apple --filter PathPrefixLiveTests` reads the existing Mac credential through FileTokenStore in process, without Keychain access or credential output. It prints only status codes and counts.

- Readiness, me, subscriptions, article lists, one detail, a server-stored image and one chat history GET all returned 200.
- 17 subscriptions and 120 articles inspected; 69 root-relative API references, zero prefixed relative references, zero absolute API references and zero links on the old API host. Other absolute links pointed to external content.
- Stored image: 52,392 bytes. Chat history: zero messages.
- No original CDN image URL was available in these responses, so the live proxied-image check was unavailable. The authenticated CDN proxy request is covered by the stubbed unit test.

## Verification

- Full `swift test --package-path clients/apple`: 246 tests in 49 suites passed; opt-in live/snapshot tests remain disabled by default. The read-only live test above passed separately. Logs: `/tmp/myrss-prefix-final-tests3.log`, `/tmp/myrss-prefix-live.log`.
- macOS Debug arm64 build with ad-hoc signing: BUILD SUCCEEDED (`/tmp/myrss-prefix-mac.log`).
- Generic iOS Simulator Debug build with signing disabled: BUILD SUCCEEDED (`/tmp/myrss-prefix-ios.log`).
- Headless iOS UI suite on a newly created isolated iPhone 18 Pro simulator: 5 tests, 3 passed, 2 credential-gated live tests skipped, zero failures. No Simulator application window was opened. Result bundle: `/tmp/myrss-prefix-ui.xcresult`; log: `/tmp/myrss-prefix-ui.log`. Live chat UI was not exercised; the existing opt-in chat test sends a question and clears history. Live read-only coverage is provided separately above.
- Live image and UI harness defaults now point at the new entry. Final UI test-target compilation passed incremental build-for-testing: TEST BUILD SUCCEEDED (`/tmp/myrss-prefix-ui-final-build.log`).
- An earlier concurrent build/test run hit existing Mac UI timing assertions; the repeated suite after builds completed passed. The new parameterized image test also needed distinct source URLs to avoid WebKit cache reuse between endpoint cases.
- `git diff --check` passed. The temporary isolated simulator is removed after verification. No physical-device installation, existing installed-app preference changes, server changes or production changes are part of this branch.
