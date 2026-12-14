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

## OpenAI-compatible translation

Set `MYRSS_TRANSLATION_BACKEND=openai` and supply your Alibaba Cloud Bailian
(Model Studio) API key as `MYRSS_OPENAI_API_KEY`. The defaults use
`qwen3.8-flash` at `https://dashscope.aliyuncs.com/compatible-mode/v1` and send
`enable_thinking=false` for JSON mode. Outside Compose, credentials can also
come from `OPENAI_API_KEY` or `DASHSCOPE_API_KEY` in the process environment,
in that order. [Bailian Chat Completions API](https://www.alibabacloud.com/help/en/model-studio/qwen-api-via-openai-chat-completions)

For another provider with Chat Completions and JSON mode, set
`MYRSS_OPENAI_BASE_URL` to its API base URL and `MYRSS_OPENAI_MODEL` to its
model ID. Set `MYRSS_OPENAI_ENABLE_THINKING=null` to omit the provider-specific
field from requests. This value also works in the Compose environment file.
The budget uses the uncached input, cached input, and output rates in
`MYRSS_OPENAI_INPUT_USD_PER_MILLION`, `MYRSS_OPENAI_CACHE_HIT_USD_PER_MILLION`,
and `MYRSS_OPENAI_OUTPUT_USD_PER_MILLION` (defaults 0.15, 0.015, and 0.47 USD
per million tokens, respectively).

## Flash accounting, verified 2026-11-06

The default model is now `deepseek-flash`. Official [pricing](https://api-docs.deepseek.com/quick_start/pricing/) lists USD per million tokens: peak hit/miss/output 0.006/0.30/1.20, off-peak 0.003/0.15/0.60. Peak hours are weekdays 01–04 and 06–10 UTC excluding Chinese public holidays. We deliberately keep peak rates for reservations and settlement at all times: the ledger is a conservative budget estimate, not an exact invoice (off-peak usage is overestimated). Existing historical ledger amounts are preserved.

[Cache usage](https://api-docs.deepseek.com/guides/kv_cache/) supplies `prompt_cache_hit_tokens` and `prompt_cache_miss_tokens`. Valid counters split input cost; missing counters charge uncached input, and inconsistent counters fall back to uncached input. Unknown total usage keeps the reservation. Compose now forwards all three rate overrides; deployments selecting another model must also set its three rates. The daily ceiling remains USD 20.
