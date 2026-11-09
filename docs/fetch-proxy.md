# Full-text extraction transport

`MYRSS_FETCH_PROXY` optionally selects an operator-controlled HTTP CONNECT proxy, e.g. `http://host.docker.internal:7890` in Compose or `http://127.0.0.1:7890` on the host. API and RSS worker containers map `host.docker.internal` to Docker's host gateway. The proxy must listen on that gateway interface; it must not be exposed to untrusted networks.

Public feed requests, article pages, and robots.txt use this proxy when configured. Internal trusted RSSHub requests and the image proxy retain their existing transport. Every destination and redirect still resolves and passes the public-address checks; CONNECT uses the validated IP and HTTPS retains the original hostname for TLS verification. Existing response size limits, deadlines, robots path rules and host pacing apply. An HTTP 4xx robots response permits retrieval; 5xx or transport failures defer extraction with `robots_unavailable` and a five-minute policy retry cache.

Extraction prefers a single semantic article containing substantial prose when it overlaps Readability's candidate and has low link density. This retains lists, headings, article asides, code and details that heuristic pruning can lose. Readability remains the fallback for ambiguous pages. Lazy image attributes and responsive srcsets become ordinary absolute image URLs; unsafe attributes are removed. A picture source can supply the URL when its img lacks one.

Backfills remain explicit administration commands; API reads never fetch or translate articles. Translation defaults to 24,000 source characters per article, so a longer article requires a deliberate larger `MYRSS_TRANSLATION_MAX_CHARS` for the administration process to finish all blocks. Article spend limits still apply.

When a proxy is configured, public destination A records are obtained from Cloudflare's fixed HTTPS DNS JSON endpoint through that proxy. Local DNS poisoning therefore cannot redirect pinned article connections to unrelated public IPs. Each returned address (and every redirect target) still passes public-address validation before IP CONNECT; literal private addresses remain blocked. Resolver failures fail closed. Direct, trusted RSSHub and image transports retain local DNS behavior. This proxy resolution currently requires an IPv4 A record.

For sparse pages where Readability yields fewer than 80 text characters, Trafilatura recall is attempted, scoped to a single explicit `main` element when present to avoid navigation/footer contamination. The existing completeness thresholds still reject loading screens, empty applications and short career placeholders.

The HTTP Host header preserves the URL authority explicitly even when a TLS socket is attached to `HTTPConnection`. This avoids an invented `:443` suffix and canonical-URL self redirects on WordPress hosts.

Robots retrieval and bounded host pacing run outside the article's 30-second network budget. A permitted 30-second crawl delay must not exhaust the deadline before the article connection starts.
