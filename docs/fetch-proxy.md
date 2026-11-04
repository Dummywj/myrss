# Full-text extraction transport

`MYRSS_FETCH_PROXY` optionally selects an operator-controlled HTTP CONNECT proxy, e.g. `http://host.docker.internal:7890` in Compose or `http://127.0.0.1:7890` on the host. API and RSS worker containers map `host.docker.internal` to Docker's host gateway. The proxy must listen on that gateway interface; it must not be exposed to untrusted networks.

Public feed requests, article pages, and robots.txt use this proxy when configured. Internal trusted RSSHub requests and the image proxy retain their existing transport. Every destination and redirect still resolves and passes the public-address checks; CONNECT uses the validated IP and HTTPS retains the original hostname for TLS verification. Existing response size limits, deadlines, robots path rules and host pacing apply. An HTTP 4xx robots response permits retrieval; 5xx or transport failures defer extraction with `robots_unavailable` and a five-minute policy retry cache.

Extraction prefers a single semantic article containing substantial prose when it overlaps Readability's candidate and has low link density. This retains lists, headings, article asides, code and details that heuristic pruning can lose. Readability remains the fallback for ambiguous pages. Lazy image attributes and responsive srcsets become ordinary absolute image URLs; unsafe attributes are removed. A picture source can supply the URL when its img lacks one.

Backfills remain explicit administration commands; API reads never fetch or translate articles. Translation defaults to 24,000 source characters per article, so a longer article requires a deliberate larger `MYRSS_TRANSLATION_MAX_CHARS` for the administration process to finish all blocks. Article spend limits still apply.
