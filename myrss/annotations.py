"""Annotations use the exact served Chinese HTML's textContent, without whitespace folding."""
from datetime import datetime
from typing import Annotated, Literal

from fastapi import APIRouter, Response
from lxml import html
from pydantic import Field, StrictInt, model_validator
from sqlalchemy import and_, or_, select

from myrss.articles import article_json, visible_article
from myrss.auth import DB, Owner
from myrss.errors import Problem
from myrss.models import Annotation, Article, now
from myrss.routes import Limit, Write
from myrss.schemas import Page
from myrss.service import cursor_decode, cursor_encode, owned

router = APIRouter(prefix="/api/v1")
Style = Literal["underline", "highlight"]
Note = Annotated[str, Field(max_length=2000)]


class Anchor(Write):
    quote: str = Field(min_length=1, max_length=1000)
    prefix: str = Field(max_length=32)
    suffix: str = Field(max_length=32)
    start: StrictInt = Field(ge=0)
    end: StrictInt = Field(ge=1)

    @model_validator(mode="after")
    def offsets(self):
        if self.end <= self.start:
            raise ValueError("invalid anchor offsets")
        return self


class AnnotationCreate(Write):
    style: Style
    note: Note | None = None
    anchor: Anchor


class AnnotationPatch(Write):
    style: Style | None = None
    note: Note | None = None

    @model_validator(mode="after")
    def fields(self):
        if not self.model_fields_set or ("style" in self.model_fields_set and self.style is None):
            raise ValueError("invalid annotation patch")
        return self


class AnnotationOut(AnnotationCreate):
    id: str
    article_id: str
    article_title: str
    orphaned: bool
    created_at: datetime
    updated_at: datetime


def text_content(content):
    root = html.fragment_fromstring(content or "", create_parent="div")
    return "".join(root.itertext())


def chinese_text(row):
    return text_content(article_json(row, detail=True).get("content_html_zh"))


def annotation_json(db, owner, annotation):
    row = visible_article(db, owner, annotation.article_id)
    article = row[0]
    return dict(id=annotation.id, article_id=article.id,
                article_title=article.title_zh or article.title,
                style=annotation.style, note=annotation.note, anchor=annotation.anchor,
                orphaned=annotation.anchor["quote"] not in chinese_text(row),
                created_at=annotation.created_at, updated_at=annotation.updated_at)


@router.get("/annotations", response_model=Page[AnnotationOut])
def annotations(db: DB, owner: Owner, article_id: str | None = None,
                limit: Limit = 100, cursor: str | None = None):
    binding = [owner, "annotations", article_id]
    stmt = select(Annotation).where(Annotation.owner_id == owner)
    # Retained notes are only disclosed while their article is visible to this owner.
    from myrss.articles import article_query
    from myrss.models import ArticleState, Subscription

    visible = article_query(owner).where(or_(Subscription.id.is_not(None),
                                             ArticleState.is_starred.is_(True)))
    stmt = stmt.where(Annotation.article_id.in_(visible.with_only_columns(Article.id)))
    if article_id:
        visible_article(db, owner, article_id)
        stmt = stmt.where(Annotation.article_id == article_id)
    last = cursor_decode(cursor, binding)
    if last:
        try:
            stamp = datetime.fromisoformat(last["time"])
            if not stamp.tzinfo or not isinstance(last["id"], str):
                raise ValueError()
        except (KeyError, ValueError, TypeError):
            raise Problem(400, "invalid_cursor", "分页游标无效") from None
        stmt = stmt.where(or_(Annotation.created_at < stamp,
                              and_(Annotation.created_at == stamp, Annotation.id < last["id"])))
    rows = list(db.scalars(stmt.order_by(Annotation.created_at.desc(), Annotation.id.desc()).limit(limit + 1)))
    next_cursor = None
    if len(rows) > limit:
        tail = rows[limit - 1]
        next_cursor = cursor_encode(binding, {"time": tail.created_at.isoformat(), "id": tail.id})
    return {"items": [annotation_json(db, owner, row) for row in rows[:limit]],
            "next_cursor": next_cursor}


@router.post("/articles/{article_id}/annotations", status_code=201, response_model=AnnotationOut)
def create_annotation(article_id: str, body: AnnotationCreate, db: DB, owner: Owner):
    row = visible_article(db, owner, article_id)
    if not article_json(row, detail=True).get("content_html_zh"):
        raise Problem(409, "translation_unavailable", "文章暂无中文译文")
    text = chinese_text(row)
    if text[body.anchor.start:body.anchor.end] != body.anchor.quote:
        raise Problem(422, "invalid_anchor", "选中文字与锚点不匹配")
    annotation = Annotation(owner_id=owner, article_id=article_id, **body.model_dump())
    db.add(annotation)
    db.commit()
    return annotation_json(db, owner, annotation)


@router.patch("/annotations/{annotation_id}", response_model=AnnotationOut)
def patch_annotation(annotation_id: str, body: AnnotationPatch, db: DB, owner: Owner):
    annotation = owned(db, Annotation, annotation_id, owner)
    visible_article(db, owner, annotation.article_id)
    for key, value in body.model_dump(exclude_unset=True).items():
        setattr(annotation, key, value)
    annotation.updated_at = now()
    db.commit()
    return annotation_json(db, owner, annotation)


@router.delete("/annotations/{annotation_id}", status_code=204)
def delete_annotation(annotation_id: str, db: DB, owner: Owner):
    annotation = owned(db, Annotation, annotation_id, owner)
    db.delete(annotation)
    db.commit()
    return Response(status_code=204)
