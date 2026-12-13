# Full Chinese article bodies

`GET /api/v1/articles/{id}` now adds nullable `content_html_zh` and `title_zh`.
The existing `title` remains English. The client should render `content_html_zh`
when `translation.status == "done"`; an incomplete or stale translation always
returns a null Chinese body. `title_zh` is reserved for optional title translation
and currently remains null. List responses do not include these detail fields.

`translation` retains `{lang: "zh-CN", status, blocks}`; status is `pending`,
`partial`, `failed`, or `done`. Compatibility blocks retain their original
`index`, `source_text`, and nullable `translated_text`, and `content_html` retains
its original block annotations. Completed translations populate the compatibility
blocks from the translated DOM. The client can use the Chinese body directly
without interleaving source paragraphs and translations.

Chinese bodies retain the original parsed DOM's elements, attributes, images,
pictures, figures, tables, lists and links. Only prose text slots change; code,
preformatted text, scripts, styles, SVG and math remain untouched. Sections carry
the English title, preceding source context and preceding Chinese context.
Marker pairs identify individual text slots within inline links/emphasis; strict
JSON, index coverage, slot coverage/order, Chinese output and leftover English
prose are validated before a section is accepted. Invalid sections retry three
times and remain incomplete if validation still fails. No article/block/character
truncation is applied by this pipeline. Full HTML fingerprints invalidate caches
when images, attributes or prose change. Preexisting block-only caches are
regenerated as complete DOM translations.

Migration `f826a15c903d` adds two nullable text columns and a UTC daily translation
budget ledger. Apply migrations before running the updated API or worker. No
provider request is triggered by article reads or manual refresh; existing
scheduled-slot triggers remain in use.

After deployment, run the admin command in the deployed environment:

```sh
myrss translation-backfill
# Optional scope / article count; zero (the default) means all English articles:
myrss translation-backfill --feed-id FEED_ID --limit 100
```

Rerun after a new UTC day to continue if the budget was exhausted. Completed
articles are skipped and partial articles resume their missing sections. The
command reports done/partial/failed/pending counts and never bypasses the daily
ceiling. The global provider advisory lock prevents duplicate concurrent work.

Configuration (environment variables use the `MYRSS_` prefix):

| Setting | Default | Meaning |
| --- | --- | --- |
| `TRANSLATION_MAX_ARTICLES` | `0` | Scheduled-slot cap; zero means unlimited |
| `TRANSLATION_DAILY_USD` | `20.0` | Shared scheduled/backfill UTC daily ceiling |
| `TRANSLATION_INPUT_USD_PER_MILLION` | `0.30` | Flash conservative uncached peak input rate |
| `TRANSLATION_CACHE_HIT_USD_PER_MILLION` | `0.006` | Flash conservative cached peak input rate |
| `TRANSLATION_OUTPUT_USD_PER_MILLION` | `1.20` | Flash conservative peak output rate |

Anthropic (Haiku 5.5) ledger rates, per million tokens:

| Setting | Default | Meaning |
| --- | --- | --- |
| `ANTHROPIC_INPUT_USD_PER_MILLION` | `0.10` | Uncached input |
| `ANTHROPIC_CACHE_WRITE_USD_PER_MILLION` | `0.125` | 5-minute cache write |
| `ANTHROPIC_CACHE_READ_USD_PER_MILLION` | `0.01` | Cache read |
| `ANTHROPIC_OUTPUT_USD_PER_MILLION` | `0.50` | Output |
| `ANTHROPIC_LONG_CONTEXT_THRESHOLD_TOKENS` | `100000` | Prompt length (input + cache write + cache read) above which the multiplier applies |
| `ANTHROPIC_LONG_CONTEXT_MULTIPLIER` | `5.0` | Applied to all four categories of a request over the threshold |

These rates follow official Haiku 5.5 prices as of 2026-12-13. The API goes
through a relay, but the ledger deliberately uses the official prices. Each
request is priced on its own; reservations apply the same multiplier when the
UTF-8 byte estimate exceeds the threshold.

Remove any old `MYRSS_TRANSLATION_MAX_ARTICLES=20` override to use the new default.
`TRANSLATION_MAX_CHARS` belongs to the legacy block translator and does not limit
the full-body pipeline. Match the configured rates to the selected provider/model.

Before each network attempt, reserve an upper bound using UTF-8 input bytes,
prompt overhead and the 8,192 output-token limit. Settle known usage at the
configured rates; keep the full reservation when usage is unknown or the network
fails. Failed attempts and retries therefore cannot evade the ceiling. Budget
exhaustion leaves the Chinese body null until the entire article is translated.

A read-only inventory on 2026-11-04 found 207 articles, including 141 English
articles with 847,392 prose characters, requiring approximately 191 initial
section requests. At the then-selected [DeepSeek V4 Pro rates](https://api-docs.deepseek.com/quick_start/pricing/)
($1.32/$3.96 per million uncached input/output tokens at peak, half off-peak),
allow approximately **$2–5 at peak, $1–2.50 off-peak**, before retries. This is a
character-based estimate, not a provider tokenization or billing quote. The
conservative initial-request reservation bound is approximately **$9.41** (all
requests reaching their output limit); three full attempts per section would
reserve up to approximately $28.23. Reported token usage releases unused
reservations, so normal backfill throughput should be substantially higher than
the worst-case bound suggests. The daily ceiling can spread backfill across days;
production deployment and the actual backfill are separate operations.

## Flash accounting, verified 2026-11-06

The default model is now `deepseek-flash`. Official [pricing](https://api-docs.deepseek.com/quick_start/pricing/) lists USD per million tokens: peak hit/miss/output 0.006/0.30/1.20, off-peak 0.003/0.15/0.60. Peak hours are weekdays 01–04 and 06–10 UTC excluding Chinese public holidays. We deliberately keep peak rates for reservations and settlement at all times: the ledger is a conservative budget estimate, not an exact invoice (off-peak usage is overestimated). Existing historical ledger amounts are preserved.

[Cache usage](https://api-docs.deepseek.com/guides/kv_cache/) supplies `prompt_cache_hit_tokens` and `prompt_cache_miss_tokens`. Valid counters split input cost; missing counters charge uncached input, and inconsistent counters fall back to uncached input. Unknown total usage keeps the reservation. Compose now forwards all three rate overrides; deployments selecting another model must also set its three rates. The daily ceiling remains USD 20.

## Checks, plain-text mode and quality report (harness v2, P1)

Per-block checks live in `myrss/translation_checks.py` and are shared by the harness,
the CLI and tests. Each check has a name and a level.

| Check | Level | Rule |
| --- | --- | --- |
| `structure` | blocking | non-empty string under the length cap, placeholders intact |
| `no_invented_html` | blocking | no tag the source does not contain |
| `chinese_present` | blocking | contains Chinese (unchanged labels and name lists exempt) |
| `untranslated_prose` | blocking (also in plain mode) | long English run outside quoted literals and slash commands |
| `numbers_changed` | warning | source digit groups missing from the translation; extra digits (date conversions) are ignored |
| `length_ratio` | warning | Chinese chars per source char outside 0.08-0.6 (calibrated 2026-12-13 on 397 published articles: median 0.26, p1 0.118, p99 0.36) |

Only blocking issues reject a translation; warnings are recorded and never block
publication.

Failure ladder: three slot-mode attempts per batch, then bisection, then, for a
single block whose answers kept failing validation, up to two **plain-text** attempts.
Plain mode asks for the block as bare Chinese text (task `_plain_block`), validated
with `structure`, `no_invented_html`, `chinese_present` and `untranslated_prose`; the rest only warn. The text is stored
in one slot (the first slot owned directly by the block element, else the first
slot); the block's other slots are empty and the row is flagged `plain_text`, which
`render()` accepts. Inline formatting of that block is lost; block structure and
`data-block-index` are unchanged. If plain mode also fails the block stays
untranslated and the article stays unpublished; the English source is never used as
the translation. Provider errors do not enter plain mode, and budget exhaustion
still stops the article. Reflection skips plain-text rows.

`article.translation` also holds (not exposed by the API):

- `quality`: `warnings` (capped at 50), `warning_count`, `plain_text_blocks`,
  `untranslated_blocks`, and cumulative `requests`, `input_tokens`, `output_tokens`,
  `cost_usd` across resumed runs (settled spend only).
- `brief`: `{fingerprint, text}`, the rendered article brief. A resumed run reuses it
  when the fingerprint of title, feed name and prepass excerpt still matches, so the
  prepass request is skipped.

Admin commands (read-only):

```sh
myrss translation-check --article ARTICLE_ID [--json]   # per-block issues for a stored translation
myrss translation-review [--limit 50] [--warn-threshold 10] [--json]
```

`translation-review` lists partial or failed articles, articles with plain-text
blocks, and articles whose warning count exceeds the threshold.
