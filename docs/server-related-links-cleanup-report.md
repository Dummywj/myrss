# Related-link cleaning and targeted repair

Branch: `fix/server-strip-related-links`, from `origin/main` `37db15493bf8ec93934fbe08478d67f2d8814dd6`, independent of the digest and translation-prompt branches.

`sanitize_html` now removes conservative standalone publisher cross-promotion blocks before RSS-provided and fetched full-text HTML is stored or translated. A leaf paragraph, div, h2–h6, list item or blockquote must contain a single hyperlink with at least 80% of the non-whitespace inner text covered by that link, wrapped in matching `[...]` or `【...】`. Standalone `Read:`, `Read more:`, `Related:`, `Related reading:`, `See also:`, `More:`, `Listen:` and `Watch:` labels immediately followed by a single link are also removed. Promo-only list items are removed without deleting surrounding list content; resulting empty lists are pruned.

The filter keeps ordinary prose containing links, inline bracketed insertions, numeric citations such as `[1]` (linked or plain), multi-link bracketed paragraphs, paragraphs that are just an unbracketed link, figure captions, media and code. It does not remove a containing article div or blockquote that has nested blocks; it examines their leaf blocks instead. Text outside a removed block, including its tail, remains intact. There is no new model prompt or model request.

## Maintenance contract

`myrss related-links-cleanup` requires one or more explicit `--article-id` arguments. It has **no all-article mode**, and defaults to a preview; `--dry-run` makes that explicit. The preview uses `SET TRANSACTION READ ONLY`, performs no row locks or updates, and lists article ID, title, removed text and original translation block indices.

`--apply` requires `--backup-path` pointing to a new file. Before updating any row, the command locks the selected rows and saves every changed Article row, including its four original body/cache fields and metadata, in a private `0600` JSON backup; an existing path is never overwritten. A backup write failure prevents DB changes. The backup is flushed and fsynced before updates, and all requested repairs commit together.

The repair drops matching source blocks and structurally corresponding Chinese blocks, recomputes `content_text`, renumbers retained `data-block-index` annotations and translation `index` fields, retargets retained slot marker IDs, and updates the translation fingerprint. Existing translated wording and all unrelated Article fields remain unchanged. It does not call translation, change publication status, or retranslate stored articles. A second run is a no-op and creates no new backup. Stale caches, mismatched source/Chinese trees or ambiguous block mappings stop the repair for manual review before any write.

The user's existing-article test is limited to **029764c45fb64fef9390313d65069e47**. No other stored article is authorized for repair.

## Read-only production preview

A temporary copy of the two branch maintenance modules and a one-off script was run inside the existing worker container. It called exactly `backfill(["029764c45fb64fef9390313d65069e47"], dry_run=True)` through the app's DB Session. The installed application, containers and configuration were not modified, and the temporary host/container module/script copies were removed afterward.

```json
{
  "dry_run": true,
  "scanned": 1,
  "changed": 1,
  "updated": 0,
  "matches": [
    {
      "article_id": "029764c45fb64fef9390313d65069e47",
      "title": "Zelda ’s Midlife Crisis",
      "removed": [
        {
          "text": "[Peter Sagal: The Last of Us and the power of video games]",
          "block_indices": [
            3
          ]
        },
        {
          "text": "[Read: Literature is becoming more like a video game]",
          "block_indices": [
            11
          ]
        }
      ]
    }
  ]
}
```

The production source/cache fingerprint was valid and source, Chinese HTML and cached translation each contained 21 blocks before this preview. The plan removes only blocks 3 and 11 and retains 19 blocks. No production row was updated.

## Coordinator commands after deploying the reviewed commit

Preview the one authorized article:

```sh
cd /home/yuweijie/projects/myrss-deploy
docker compose -p myrss exec -T worker myrss related-links-cleanup --article-id 029764c45fb64fef9390313d65069e47 --dry-run
```

Apply to that same article only, saving the original row first (this backup path must be unused):

```sh
cd /home/yuweijie/projects/myrss-deploy
docker compose -p myrss exec -T worker myrss related-links-cleanup --article-id 029764c45fb64fef9390313d65069e47 --apply --backup-path /data/related-links-029764c45fb64fef9390313d65069e47-20261116.json
```

Run the preview again to verify `changed: 0`. Keep the JSON backup outside Git and agent logs; it contains the original article row for recovery. The worker has not executed the production apply command or deployed this branch.

## Verification

The 47 focused tests cover the two Atlantic examples in RSS and full-text extraction, matching block types and brackets, promo labels, the required negative cases, list/tail preservation, preview with zero updates, explicit IDs, a private backup before mutation, refusal to overwrite backups, index/marker/fingerprint consistency, retained translation rendering, idempotence, unrelated-row preservation and refusal of stale/ambiguous caches. Full `.venv/bin/pytest -q --tb=short` passed **683 tests** in **120.61s**, using `myrss_related_links_test`; `.venv/bin/alembic check` against that explicitly asserted `_test` database reported **No new upgrade operations detected**. Ruff and diff whitespace checks pass. The only warning in the successful focused suite is the existing Starlette/httpx deprecation.
