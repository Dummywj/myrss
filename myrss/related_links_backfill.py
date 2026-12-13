"""Explicit article-only repair of related-link blocks, without model calls."""

import copy
import json
import os
import re
from datetime import UTC, datetime
from pathlib import Path

from lxml import html
from sqlalchemy import select, text
from sqlalchemy.orm import Session

from myrss.collector import plain
from myrss.db import engine
from myrss.models import Article
from myrss.related_links import drop_blocks, related_link_blocks
from myrss.translation_dom import MARKER, fingerprint, prepare, serialize, validate_markers


def _path(node):
    return node.getroottree().getpath(node)


def _signature(root):
    return [(_path(node), node.tag) for node in root.iter()]


def _remap_annotations(root, index_map):
    for node in root.xpath('.//*[@data-block-index]'):
        old = node.get("data-block-index")
        if old.isdecimal() and int(old) in index_map:
            node.set("data-block-index", str(index_map[int(old)]))
        else:
            node.attrib.pop("data-block-index")


def plan_article(article):
    """Return only replacement fields and a removal report; leave the ORM row untouched."""
    original = article.content_html
    root = html.fragment_fromstring(original or "", create_parent="div")
    nodes = related_link_blocks(root)
    if not nodes:
        return {}, []
    paths = {_path(node) for node in nodes}
    _, old_rows, slots = prepare(original)
    removed_slots = set()
    slots_by_path = {path: set() for path in paths}
    for ident, (node, attribute, _) in enumerate(slots):
        owner = node.getparent() if attribute == "tail" else node
        for ancestor in (owner, *owner.iterancestors()):
            path = _path(ancestor)
            if path in paths:
                removed_slots.add(ident)
                slots_by_path[path].add(ident)
                break
    kept = []
    report = []
    for row in old_rows:
        ids = {int(ident) for _, ident in MARKER.findall(row["marked_source"])}
        if ids & removed_slots:
            if not ids <= removed_slots:
                raise ValueError("related link overlaps a retained translation block")
        else:
            kept.append(row)
    for node in nodes:
        ids = slots_by_path[_path(node)]
        indices = [row["index"] for row in old_rows if ids & {
            int(ident) for _, ident in MARKER.findall(row["marked_source"])
        }]
        report.append({"text": " ".join(node.text_content().split()), "block_indices": indices})

    zh_root = None
    if article.content_html_zh is not None:
        zh_root = html.fragment_fromstring(article.content_html_zh, create_parent="div")
        if _signature(root) != _signature(zh_root):
            raise ValueError("source and translated HTML structures differ; manual review required")
        zh_nodes = [node for node in zh_root.iterdescendants() if _path(node) in paths]
        if len(zh_nodes) != len(nodes):
            raise ValueError("missing corresponding translated related-link block")
        drop_blocks(zh_nodes)

    drop_blocks(nodes)
    index_map = {row["index"]: index for index, row in enumerate(kept)}
    _remap_annotations(root, index_map)
    cleaned = serialize(root)
    _, new_rows, _ = prepare(cleaned)
    if len(kept) != len(new_rows) or any(
        old["source_text"] != new["source_text"] for old, new in zip(kept, new_rows, strict=True)
    ):
        raise ValueError("retained translation blocks changed shape; manual review required")
    changes = {"content_html": cleaned, "content_text": plain(cleaned)}
    if zh_root is not None:
        _remap_annotations(zh_root, index_map)
        changes["content_html_zh"] = serialize(zh_root)

    cached = article.translation
    if cached is not None:
        if cached.get("fingerprint") != fingerprint(original):
            raise ValueError("translation cache is stale; manual review required")
        blocks = cached.get("blocks", [])
        if len(blocks) != len(old_rows) or any(
            block.get("index") != row["index"]
            or block.get("marked_source") != row["marked_source"]
            or block.get("source_text") != row["source_text"]
            for block, row in zip(blocks, old_rows, strict=True)
        ):
            raise ValueError("translation cache does not match source blocks; manual review required")
        marker_map = {}
        for old, new in zip(kept, new_rows, strict=True):
            before = [ident for closing, ident in MARKER.findall(old["marked_source"]) if not closing]
            after = [ident for closing, ident in MARKER.findall(new["marked_source"]) if not closing]
            if len(before) != len(after):
                raise ValueError("retained translation markers changed shape")
            marker_map.update(zip(before, after, strict=True))

        def remap_markers(value):
            return MARKER.sub(lambda match: f"[[{match[1]}N{marker_map[match[2]]}]]", value)

        updated = []
        for old, new in zip(kept, new_rows, strict=True):
            block = copy.deepcopy(blocks[old["index"]])
            if remap_markers(old["marked_source"]) != new["marked_source"]:
                raise ValueError("retained translation marker text changed")
            if block.get("translated_marked"):
                empty_ok = bool(block.get("plain_text"))
                validate_markers(old["marked_source"], block["translated_marked"], allow_empty=empty_ok)
                block["translated_marked"] = remap_markers(block["translated_marked"])
                validate_markers(new["marked_source"], block["translated_marked"], allow_empty=empty_ok)
            block.update(index=new["index"], marked_source=new["marked_source"])
            if "plain_slot" in new:
                block["plain_slot"] = new["plain_slot"]
            updated.append(block)
        changes["translation"] = {**copy.deepcopy(cached), "fingerprint": fingerprint(cleaned), "blocks": updated}
        if cached.get("status") in {"done", "partial", "failed"} and updated:
            done = sum(block.get("translated_text") is not None for block in updated)
            changes["translation"]["status"] = "done" if done == len(updated) else "partial" if done else "failed"
    return changes, report


def _write_backup(path, articles):
    payload = json.dumps({
        "version": 1,
        "created_at": datetime.now(UTC).isoformat(),
        "articles": [{column.name: getattr(article, column.name) for column in Article.__table__.columns}
                     for article in articles],
    }, ensure_ascii=False, indent=2, default=lambda value: value.isoformat()).encode()
    # An explicit fresh file is required; never overwrite a previous recovery snapshot.
    descriptor = os.open(Path(path), os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
    with os.fdopen(descriptor, "wb") as backup:
        backup.write(payload)
        backup.flush()
        os.fsync(backup.fileno())


def backfill(article_ids, *, dry_run=True, backup_path=None):
    identifiers = sorted(set(article_ids))
    if not identifiers or any(not re.fullmatch(r"[0-9a-f]{32}", ident) for ident in identifiers):
        raise ValueError("explicit 32-character article IDs are required; there is no all mode")
    if not dry_run and not backup_path:
        raise ValueError("--backup-path is required when applying changes")
    result = {"dry_run": dry_run, "scanned": 0, "changed": 0, "updated": 0, "matches": []}
    with Session(engine()) as db:
        if dry_run:
            db.execute(text("SET TRANSACTION READ ONLY"))
        query = select(Article).where(Article.id.in_(identifiers)).order_by(Article.id)
        if not dry_run:
            query = query.with_for_update()
        articles = list(db.scalars(query))
        if len(articles) != len(identifiers):
            raise ValueError("one or more requested article IDs were not found")
        plans = []
        for article in articles:
            result["scanned"] += 1
            try:
                changes, removed = plan_article(article)
            except ValueError as exc:
                raise ValueError(f"{article.id}: {exc}") from exc
            if changes:
                plans.append((article, changes))
                result["matches"].append({"article_id": article.id, "title": article.title, "removed": removed})
        result["changed"] = len(plans)
        if plans and not dry_run:
            _write_backup(backup_path, [article for article, _ in plans])
            for article, changes in plans:
                for field, value in changes.items():
                    setattr(article, field, value)
            db.commit()
            result["updated"] = len(plans)
        else:
            db.rollback()
    return result
