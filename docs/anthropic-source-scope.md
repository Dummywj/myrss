# Anthropic source scope and release preflight

Scope checked against `/home/yuweijie/.local/state/Anthropic-20261212.md`. The requested first import window is inclusive from 2025-12-13 through 2026-12-13. The source checklist itself ends on 2026-12-12, so the extra day must be checked again immediately before the first import.

## Initial targets

Engineering has 14 targets. The source page is `https://www.anthropic.com/engineering`, including entries whose canonical article URLs are under `/research/`.

- https://www.anthropic.com/research/migrating-api-to-rust
- https://www.anthropic.com/research/building-strong-safety-evaluations
- https://www.anthropic.com/research/components-of-agent-memory
- https://www.anthropic.com/research/redesigning-source-control
- https://www.anthropic.com/research/how-we-contain-claude
- https://www.anthropic.com/research/april-23-postmortem
- https://www.anthropic.com/research/managed-agents
- https://www.anthropic.com/research/claude-code-auto-mode
- https://www.anthropic.com/research/harness-design-long-running-apps
- https://www.anthropic.com/research/eval-awareness-browsecomp
- https://www.anthropic.com/research/infrastructure-noise
- https://www.anthropic.com/research/building-c-compiler
- https://www.anthropic.com/research/AI-resistant-technical-evaluations
- https://www.anthropic.com/research/demystifying-evals-for-ai-agents

Claude.dev has 23 targets. Its current native feed endpoint is `https://claude.dev/rss.xml`.

- https://claude.dev/blog/unhobbling-agent-harnesses/
- https://claude.dev/blog/our-prs-doubled-every-45-days/
- https://claude.dev/blog/the-work-after-you-open-a-pr/
- https://claude.dev/blog/chaos-loop-claude-docs-launch/
- https://claude.dev/blog/how-the-claude-code-team-thinks-about-verification/
- https://claude.dev/blog/which-claude-model-should-you-build-with/
- https://claude.dev/blog/safely-scaling-multi-agent-teams-with-fable-5-2/
- https://claude.dev/blog/solving-code-review-at-anthropic/
- https://claude.dev/blog/building-effective-agent-automations/
- https://claude.dev/blog/claude-code-in-the-cloud/
- https://claude.dev/blog/getting-started-with-claude-code-mods/
- https://claude.dev/blog/building-with-claude-sonnet-5-5/
- https://claude.dev/blog/automating-eval-design-and-hillclimbing/
- https://claude.dev/blog/what-a-task-costs-on-opus-5-5/
- https://claude.dev/blog/spending-your-effort/
- https://claude.dev/blog/how-we-made-claude-ai-faster/
- https://claude.dev/blog/getting-the-most-out-of-opus-5-5/
- https://claude.dev/blog/the-new-rules-of-context-engineering-for-claude-5-generation-models/
- https://claude.dev/blog/lessons-from-building-claude-code-how-we-use-skills/
- https://claude.dev/blog/a-harness-for-every-task-dynamic-workflows-in-claude-code/
- https://claude.dev/blog/using-claude-code-the-unreasonable-effectiveness-of-html/
- https://claude.dev/blog/lessons-from-building-claude-code-prompt-caching-is-everything/
- https://claude.dev/blog/seeing-like-an-agent/

The newest distinct targets for the other six columns are:

- News, reuse the existing Anthropic News subscription and the already visible article `https://www.anthropic.com/news/risk-report-updates`.
- Research, excluding the Engineering URLs above: `https://www.anthropic.com/research/acceleration-in-ai-capabilities`.
- Features and Institute: `https://institute.anthropic.com/your-thoughts-on-ai/`.
- Alignment: `https://alignment.anthropic.com/2026/pretraining-misalignment/`.
- Transformer Circuits: `https://transformer-circuits.pub/2026/december-update/index.html`.
- Claude articles: `https://claude.com/resources/articles/giving-defenders-the-advantage-in-the-ai-transition`.

## Read-only route rehearsal

The production Compose project was not changed. A GET against its running RSSHub container showed that `/anthropic/engineering?limit=100`, `/anthropic/research?limit=100`, and `/anthropic/news?limit=100` each return 24 items due to the configured route cap. `/claude/blog?limit=100` returned 11 items. `https://claude.dev/rss.xml` returned 23 entries, and `https://transformer-circuits.pub/feed.xml` returned HTTP 200 with Atom content. The ordinary alignment feed guesses (`/feed/`, `/feed.xml`, `/rss.xml`, `/atom.xml`, and `/index.xml`) returned 404.

The existing RSSHub image has routes for Anthropic engineering, research, news, and Claude articles. It has no alignment route, no Claude.dev route, and no distinct Institute or Features route. The Anthropic research route mixes research and Institute entries. Consequently the present image cannot represent the eight requested columns as stable subscriptions or guarantee all initial targets from its bounded route responses. This needs RSSHub route coverage and an automated sandbox preflight that verifies exact target URLs before any subscription or import changes are made.

## Release conditions

- Preserve the existing News subscription and article state. Reuse its visible newest target by canonical URL.
- Use `feeds.collect_since` at 2025-12-13 00:00:00 Asia/Singapore for the first-year sources. Keep exact target URL checks alongside the inclusive cutoff so same-day entries and unrelated history cannot leak into the first import.
- Run normal RSS collection and full-text, translation, and publication stages. Do not call the one-off script's synchronous extraction path for this source set.
- Exercise import and repeated collection only against a dedicated database whose name ends in `_test`. Check canonical URL deduplication, ArticleFeed attachment, retained ArticleState, full body and image preservation, and navigation removal before preparing the release.
- Before any production import, take the normal project backup in `/home/yuweijie/projects/myrss-deploy`, record the reviewed `main` SHA and rollback SHA, then use only the existing `myrss` Compose project. Production collection and translation remain pending the user's deployment instruction and completion of translation task A.
