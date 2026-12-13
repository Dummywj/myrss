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

## Route implementation and read-only rehearsal

The production Compose project was not changed. A GET against its running RSSHub container showed that `/anthropic/engineering?limit=100`, `/anthropic/research?limit=100`, and `/anthropic/news?limit=100` each return 24 items due to the configured route cap. `/claude/blog?limit=100` returned 11 items. `https://claude.dev/rss.xml` returned 23 entries, and `https://transformer-circuits.pub/feed.xml` returned HTTP 200 with Atom content. The ordinary alignment feed guesses (`/feed/`, `/feed.xml`, `/rss.xml`, `/atom.xml`, and `/index.xml`) returned 404.

`compose.yaml` mounts `rsshub/routes-user` read-only into the existing pinned RSSHub image. The private `anthropic-sources` namespace provides research with Engineering and Institute entries excluded, merged Features and Institute listings, and Alignment Science Blog. The built-in routes remain in use for Engineering and News. Claude articles use `https://claude.com/resources/articles/rss.xml`, while Claude.dev and Transformer Circuits use their native RSS/Atom feeds. The new route prefix is allowed only by the existing internal RSSHub URL and alias checks in the worker.

`scripts/anthropic-sources.json` is the exact initial target manifest. `myrss anthropic-initial-import --owner-id <id>` fetches each RSS source, checks every expected canonical URL and date, and previews the import. Add `--apply` to store only those manifest URLs through the normal article storage function. Engineering and Claude.dev use the inclusive one-year start cutoff. New latest-only feeds store their selected target first, then set the refresh cutoff one microsecond after its publication time so a different article at the same time is excluded. Migration `cb6e28a47d51` applies that boundary to historical latest-only feeds only when their exact source URL, selected article association, and old cutoff all match. It preserves an already-adjusted Alignment cutoff and cutoffs that differ from the selected target date. It does not adjust the one-year feeds. Selected manifest URLs can be stored during reruns without changing the feed cutoff, even when a later stored article would otherwise block their insertion.

The migration rekeys a legacy Claude RSSHub feed to the official URL when no official feed row exists and clears validators tied to the previous URL. When both rows exist, it keeps both feeds and subscriptions, clears legacy validators, and leaves URL-level article deduplication to the normal collector. Refreshes of the legacy row request the official URL and attach matching article links to both feeds. The migration adds or changes no columns. Its downgrade leaves the one-microsecond cutoff in place because the value may have been set by an operator before upgrade. The News subscription and its existing visible article are validated and reused without changing their subscription or reading state. Stored articles continue through the existing full-text, image, Haiku translation, and publication pipeline.

## Release conditions

- Preserve the existing News subscription and article state. Reuse its visible newest target by canonical URL.
- Use `feeds.collect_since` at 2025-12-13 00:00:00 Asia/Singapore for the first-year sources. Keep exact target URL checks alongside the inclusive cutoff so same-day entries and unrelated history cannot leak into the first import. Latest-only source cutoffs advance one microsecond after the selected newest article to exclude unselected entries with the same publication time during later refreshes.
- Run normal RSS collection and full-text, translation, and publication stages. Do not call the one-off script's synchronous extraction path for this source set.
- Exercise route requests, exact URL selection, import, and repeated collection only against an isolated RSSHub container and a dedicated database whose name ends in `_test`. Check canonical URL deduplication, ArticleFeed attachment, retained ArticleState, full body and image preservation, and navigation removal before preparing the release.
- Before any production import, take the normal project backup in `/home/yuweijie/projects/myrss-deploy`, record the reviewed `main` SHA and rollback SHA, then use only the existing `myrss` Compose project. Production collection and translation remain pending the user's deployment instruction and completion of translation task A.

## Deployment handoff

Migration `cb6e28a47d51` updates matching feed rows without changing the schema. After review and the user's deployment instruction, deploy the reviewed `main` SHA from `/home/yuweijie/projects/myrss-deploy`:

```sh
cd /home/yuweijie/projects/myrss-deploy
git rev-parse HEAD
./scripts/backup.sh
git checkout --detach <reviewed-main-sha>
docker compose -p myrss up -d --build api worker rsshub
docker compose -p myrss ps
```

The first command records the rollback SHA. Keep the printed backup path from `backup.sh`. The feature route is mounted read-only and RSSHub stays on its existing private network. Check `/anthropic-sources/research`, `/anthropic-sources/features-institute`, and `/anthropic-sources/alignment` with GET requests before collection.

After task A is live and the user authorizes collection, preview the import from the existing worker container:

```sh
docker compose -p myrss exec -T worker myrss anthropic-initial-import --owner-id <owner-id>
```

Apply only when its seven source counts and the existing News visibility match the manifest:

```sh
docker compose -p myrss exec -T worker myrss anthropic-initial-import --owner-id <owner-id> --apply
```

To roll code back before import, check out the recorded rollback SHA and run the same Compose command. After import, code rollback does not delete collected articles, translations, reading states, or images. The import is idempotent and limited to the manifest URLs. It can be rerun after restoring a reviewed code SHA if needed.
