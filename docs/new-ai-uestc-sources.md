# AI official news and 清水河畔 sources (2026-11-04 UTC)

The production RSS worker was stopped throughout this task. No scheduled collection, deployment, container rebuild, or production Compose modification was performed. The existing local API port override and untracked Compose backup were preserved. Production data writes were explicitly authorized one-off initial imports, with `pg_dump -Fc` backups before writes.

## Subscriptions

| Group | Name | Mode | URL / administrator browser target | Initial articles |
|---|---|---|---|---:|
| AI 官方 | Anthropic | RSS | `https://rsshub.app/anthropic/news` (private RSSHub route `/anthropic/news`) | 5 |
| AI 官方 | OpenAI | RSS | `https://openai.com/news/rss.xml` | 5 |
| 清水河畔 | 寻欢作乐 | browser | `https://bbs.uestc.edu.cn/home.php?mod=space&uid=299150&do=thread&view=me&order=dateline&from=space` | 5 |
| 清水河畔 | 道路自信 | browser | `https://bbs.uestc.edu.cn/home.php?mod=space&uid=297328&do=thread&view=me&order=dateline&from=space` | 2 |

道路自信 has only two original threads on its complete thread list, without a next page. Those two were imported; replies to other authors' threads were not substituted for original articles. Thread links use `forum.php?mod=viewthread&tid=ID`; the new identity policy preserves `tid` and unifies the site's static thread aliases, preventing every PHP thread URL from collapsing into one article.

Anthropic advertises no RSS/Atom alternate on its news page; `/rss.xml` and `/news/rss.xml` both returned 404 through the production collector. RSSHub `/anthropic/news` returned HTTP 200 through the existing private stack, with full article descriptions. OpenAI official RSS returned 200 through the production collector. AI lists were sorted by publication timestamp before selecting five; only those five per source were saved. Anthropic full article extraction succeeded over the bounded HTTP collector. OpenAI article HTTP requests returned 403, so the existing logged-in Chrome was used to read each full semantic `article`; `/en-US/index/...` avoids automatic Chinese locale redirects. Those browser reads used only this task's owned tab in the orange OpenCLI group, with no cookies or storage read.

The forum required login initially; the coordinator arranged the user's login in the existing Chrome profile. Profile names and UIDs were observed directly, and each original post's author was checked against its source before storing title, original post body, publication time (Asia/Shanghai), and available inline images. One of 寻欢作乐's five posts has a body image; 道路自信's two originals have no body images. Media URLs are preserved; attachments are not copied or downloaded.

## Code and validation

`myrss/uestc.py` supplies fixed DOM observations for the first original post, profile thread titles, author nodes, exact publication labels, lazy image URLs, and paginated text chunks. `browser_gateway.py` selects that adapter only for the forum hostname; browser host and content-link policies explicitly allow this site. Initial forum imports used a deterministic operator one-off against the observed DOM, rather than queueing the paused collection worker. The generic browser adapter's production queue execution remains a post-deployment check for the coordinator; this task did not deploy it.

`scripts/admin-initial-fetch.py` is an explicit single-source administrator command, capped at five articles and using the existing full-text extraction, dedupe, and daily translation budget. It does not start workers or create scheduled jobs. Its `--feed-file` option supports a feed fetched inside the private RSSHub network. Example (after backup, with the application environment configured):

```sh
python scripts/admin-initial-fetch.py --url https://openai.com/news/rss.xml --title OpenAI --group 'AI 官方' --limit 5 --translate
```

The combined deployment must preserve/add `/anthropic` in `MYRSS_TRUSTED_RSSHUB_ROUTE_PREFIXES`; the development Compose default now includes `/anthropic` and `/openai`. The forum hostname must remain in `MYRSS_BROWSER_TARGET_HOSTS` if the host service explicitly overrides defaults. Keep the user's collection pause in effect.

Dedicated database: `myrss_news_uestc_test`. Focused browser provenance/runtime plus new identity tests: 131 passed; additional document/collection plus new identity tests: 22 passed. Both runs emitted only the existing Starlette/httpx deprecation warning. Ruff, diff whitespace checks, and Node parsing of the combined gateway JavaScript passed.

Backups created under production `data/backups/`: `myrss-20261104T071123Z.dump` (before AI imports), `myrss-20261104T071904Z.dump` (before first forum source), `myrss-20261104T072027Z.dump` (second forum source), `myrss-20261104T072203Z.dump` and `myrss-20261104T072332Z.dump` before OpenAI full-text recovery. `myrss-20261104T072929Z.dump` precedes the cached-block translation retry. No dump or private browser/body capture is committed.

The compiled gateway expression was also executed against the real logged-in forum: the source listed 20 distinct thread identities, its source-author node matched 寻欢作乐, and its first detail exposed the correct author, exact original publication timestamp, and 582 Unicode body characters. The site rejects cross-site referrers with an `XSS is not allowed` page; entering the forum root before the source page resolved that manual cross-site transition. The standard runner opens its assigned source from its fresh blank owned tab.

The existing strict translation validator rejected model punctuation changes in numeric and brand-only blocks, and the carousel label `1 of 3`. The operator retry preserved exact source placeholders for numeric/explicit brand labels and supplied the Chinese carousel count label, while retaining ordinary Chinese/placeholder validation for all blocks and the durable daily budget. No general translation policy was weakened or deployed.

## Final production result

All 17 available original articles are saved with full bodies. Both AI sources have 5/5 complete Chinese document translations, with nonempty Chinese HTML and matching source fingerprints. The durable UTC daily reservation total is USD 0.7366524 against the unchanged USD 1.00 ceiling; this includes conservative reservations for interrupted attempts. The complete per-article title, URL, author, time, body/image counts, and translation status are in [the sanitized JSON report](new-ai-uestc-sources.json).

Additional pre-retry backups are `myrss-20261104T073217Z.dump`, `myrss-20261104T073705Z.dump`, and `myrss-20261104T073834Z.dump`. The owned OpenCLI tab was closed after extraction. The production worker remains exited; no scheduled collection or deployment was performed.
