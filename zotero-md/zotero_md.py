#!/usr/bin/env python3
"""zotero-md: differential Markdown mirror of a local Zotero library.

The Zotero data directory is only read (via a temporary SQLite snapshot).
Generated searchable files live in <root>/data; small state metadata and
transient per-document chunk caches live in <root>/state.
All PDF conversion is local: Docling standard pipeline with Tesseract CLI OCR,
accurate TableFormer tables, CodeFormulaV2 formula enrichment and heading
hierarchy inference.
"""

from __future__ import annotations

import argparse
import collections
import datetime as _dt
import fcntl
import hashlib
import json
import os
import queue
import re
import shutil
import sqlite3
import subprocess
import sys
import tempfile
import threading
import time
import traceback
import unicodedata
from pathlib import Path

from zmd_docling_worker import PIPELINE_VERSION

DEFAULT_ROOT_DIR = Path(
    os.environ.get("ZOTERO_MD_ROOT", "/mnt/d/val/note/zotero-md")
)
DEFAULT_ZOTERO_DIR = Path(
    os.environ.get("ZOTERO_MD_ZOTERO_DIR", "/mnt/d/val/note/zotero")
)
DEFAULT_OUTPUT_DIR = Path(
    os.environ.get(
        "ZOTERO_MD_OUTPUT_DIR",
        os.environ.get("ZOTERO_MD_DATA_DIR", str(DEFAULT_ROOT_DIR / "data")),
    )
)
DEFAULT_STATE_DIR = Path(
    os.environ.get("ZOTERO_MD_STATE_DIR", str(DEFAULT_ROOT_DIR / "state"))
).expanduser()

STATE_SCHEMA_VERSION = "2"
GENERATOR = "zotero-md"
ENGINE_NAME = "docling-standard"


def _now_iso() -> str:
    return _dt.datetime.now(_dt.timezone.utc).replace(microsecond=0).isoformat()


def _log(msg: str, *, quiet: bool = False) -> None:
    if quiet:
        return
    ts = _dt.datetime.now().strftime("%H:%M:%S")
    print(f"[{ts}] {msg}", flush=True)


# ---------------------------------------------------------------------------
# State database


def _state_connect(state_dir: Path) -> sqlite3.Connection:
    state_dir.mkdir(parents=True, exist_ok=True)
    con = sqlite3.connect(str(state_dir / "state.sqlite"), timeout=30)
    con.row_factory = sqlite3.Row
    # DELETE journal mode is friendlier to Windows-backed drvfs mounts than WAL.
    try:
        con.execute("PRAGMA journal_mode=DELETE")
        con.execute("PRAGMA synchronous=NORMAL")
    except sqlite3.DatabaseError:
        pass
    con.execute(
        """
        CREATE TABLE IF NOT EXISTS docs (
            attachment_key TEXT PRIMARY KEY,
            parent_key TEXT,
            item_key TEXT,
            source_path TEXT,
            source_size INTEGER,
            source_mtime_ns INTEGER,
            engine_version TEXT,
            status TEXT,
            error TEXT,
            output_rel TEXT,
            metadata_hash TEXT,
            page_count INTEGER,
            ocr TEXT,
            duration REAL,
            chunks_done INTEGER DEFAULT 0,
            chunks_total INTEGER DEFAULT 0,
            updated_at TEXT
        )
        """
    )
    con.execute(
        """
        CREATE TABLE IF NOT EXISTS meta (
            key TEXT PRIMARY KEY,
            value TEXT
        )
        """
    )
    con.execute(
        "INSERT OR IGNORE INTO meta(key,value) VALUES('schema_version',?)",
        (STATE_SCHEMA_VERSION,),
    )
    con.execute(
        "INSERT OR REPLACE INTO meta(key,value) VALUES('schema_version',?)",
        (STATE_SCHEMA_VERSION,),
    )
    con.commit()
    return con


def _state_docs(con: sqlite3.Connection) -> dict[str, dict]:
    rows = con.execute("SELECT * FROM docs").fetchall()
    return {row["attachment_key"]: dict(row) for row in rows}


def _state_upsert(con: sqlite3.Connection, row: dict) -> None:
    con.execute(
        """
        INSERT INTO docs (
            attachment_key, parent_key, item_key, source_path, source_size,
            source_mtime_ns, engine_version, status, error, output_rel,
            metadata_hash, page_count, ocr, duration, chunks_done, chunks_total,
            updated_at
        ) VALUES (
            :attachment_key, :parent_key, :item_key, :source_path, :source_size,
            :source_mtime_ns, :engine_version, :status, :error, :output_rel,
            :metadata_hash, :page_count, :ocr, :duration, :chunks_done,
            :chunks_total, :updated_at
        )
        ON CONFLICT(attachment_key) DO UPDATE SET
            parent_key=excluded.parent_key,
            item_key=excluded.item_key,
            source_path=excluded.source_path,
            source_size=excluded.source_size,
            source_mtime_ns=excluded.source_mtime_ns,
            engine_version=excluded.engine_version,
            status=excluded.status,
            error=excluded.error,
            output_rel=excluded.output_rel,
            metadata_hash=excluded.metadata_hash,
            page_count=excluded.page_count,
            ocr=excluded.ocr,
            duration=excluded.duration,
            chunks_done=excluded.chunks_done,
            chunks_total=excluded.chunks_total,
            updated_at=excluded.updated_at
        """,
        row,
    )


# ---------------------------------------------------------------------------
# Zotero snapshot and metadata loading


def _snapshot_zotero_db(zotero_dir: Path) -> tuple[Path, sqlite3.Connection]:
    src = zotero_dir / "zotero.sqlite"
    if not src.exists():
        raise FileNotFoundError(f"Zotero database not found: {src}")
    last_error: Exception | None = None
    for attempt in range(3):
        tmpdir = Path(tempfile.mkdtemp(prefix="zmd-db-"))
        try:
            shutil.copy2(src, tmpdir / "zotero.sqlite")
            for suffix in ("-wal", "-shm"):
                extra = zotero_dir / f"zotero.sqlite{suffix}"
                if extra.exists():
                    shutil.copy2(extra, tmpdir / f"zotero.sqlite{suffix}")
            con = sqlite3.connect(str(tmpdir / "zotero.sqlite"), timeout=30)
            check = con.execute("PRAGMA quick_check").fetchone()
            if not check or str(check[0]).lower() != "ok":
                con.close()
                raise RuntimeError(f"database snapshot quick_check failed: {check}")
            return tmpdir, con
        except Exception as exc:  # retry on a torn copy while Zotero is writing
            last_error = exc
            shutil.rmtree(tmpdir, ignore_errors=True)
            time.sleep(0.5 * (attempt + 1))
    raise RuntimeError(f"could not snapshot Zotero database: {last_error}")


def _table_has_column(con: sqlite3.Connection, table: str, column: str) -> bool:
    return any(r[1] == column for r in con.execute(f"PRAGMA table_info({table})"))


def _normalize_creator_name(c: dict) -> str:
    first = (c.get("first") or "").strip()
    last = (c.get("last") or "").strip()
    if first and last:
        return f"{last}, {first}"
    return last or first


def _load_library(con: sqlite3.Connection, zotero_dir: Path) -> tuple[dict[int, dict], list[dict], list[str]]:
    deleted_sql = "SELECT itemID FROM deletedItems"
    warnings: list[str] = []
    records: dict[int, dict] = {}

    item_rows = con.execute(
        f"""
        SELECT i.itemID, i.key, t.typeName
        FROM items i
        JOIN itemTypesCombined t ON t.itemTypeID = i.itemTypeID
        WHERE i.itemID NOT IN ({deleted_sql})
          AND t.typeName NOT IN ('attachment', 'note', 'annotation')
        """
    ).fetchall()
    for item_id, key, type_name in item_rows:
        records[int(item_id)] = {
            "item_id": int(item_id),
            "key": key,
            "type": type_name,
            "fields": {},
            "creators": [],
            "tags": [],
            "collections": [],
            "is_pseudo": False,
        }

    fields_by_item: dict[int, dict[str, str]] = {}
    for item_id, field_name, value in con.execute(
        f"""
        SELECT d.itemID, f.fieldName, v.value
        FROM itemData d
        JOIN fieldsCombined f ON f.fieldID = d.fieldID
        JOIN itemDataValues v ON v.valueID = d.valueID
        WHERE d.itemID NOT IN ({deleted_sql})
        """
    ):
        fields_by_item.setdefault(int(item_id), {})[field_name] = value

    creators_by_item: dict[int, list[dict]] = {}
    for item_id, first, last, field_mode, creator_type in con.execute(
        f"""
        SELECT ic.itemID, c.firstName, c.lastName, c.fieldMode,
               COALESCE(ct.creatorType, '')
        FROM itemCreators ic
        JOIN creators c ON c.creatorID = ic.creatorID
        LEFT JOIN creatorTypes ct ON ct.creatorTypeID = ic.creatorTypeID
        WHERE ic.itemID NOT IN ({deleted_sql})
        ORDER BY ic.itemID, ic.orderIndex
        """
    ):
        creators_by_item.setdefault(int(item_id), []).append(
            {
                "first": first or "",
                "last": last or "",
                "mode": int(field_mode or 0),
                "type": (creator_type or "").lower(),
            }
        )

    tags_by_item: dict[int, list[str]] = {}
    for item_id, name in con.execute(
        f"""
        SELECT it.itemID, t.name
        FROM itemTags it
        JOIN tags t ON t.tagID = it.tagID
        WHERE it.itemID NOT IN ({deleted_sql})
        """
    ):
        value = (name or "").strip()
        if value:
            tags_by_item.setdefault(int(item_id), []).append(value)

    collections_by_item: dict[int, list[str]] = {}
    try:
        for item_id, name in con.execute(
            f"""
            SELECT ci.itemID, c.collectionName
            FROM collectionItems ci
            JOIN collections c ON c.collectionID = ci.collectionID
            WHERE ci.itemID NOT IN ({deleted_sql})
            """
        ):
            value = (name or "").strip()
            if value:
                collections_by_item.setdefault(int(item_id), []).append(value)
    except sqlite3.Error:
        # Older/newer schema variants: collections are optional metadata.
        pass

    for item_id, rec in records.items():
        rec["fields"] = fields_by_item.get(item_id, {})
        rec["creators"] = creators_by_item.get(item_id, [])
        rec["tags"] = sorted(set(tags_by_item.get(item_id, [])))
        rec["collections"] = sorted(set(collections_by_item.get(item_id, [])))

    att_rows = con.execute(
        f"""
        SELECT i.itemID, i.key, a.parentItemID, a.contentType, a.path, a.linkMode
        FROM itemAttachments a
        JOIN items i ON i.itemID = a.itemID
        WHERE i.itemID NOT IN ({deleted_sql})
          AND (
              a.contentType = 'application/pdf'
              OR lower(COALESCE(a.path, '')) LIKE '%.pdf'
          )
        ORDER BY i.itemID
        """
    ).fetchall()

    attachments: list[dict] = []
    for att_item_id, att_key, parent_id, content_type, path, link_mode in att_rows:
        if path and not str(path).lower().startswith("storage:"):
            raw = Path(str(path))
            src = raw if raw.is_absolute() else zotero_dir / raw
        elif path:
            src = zotero_dir / "storage" / att_key / str(path)[len("storage:") :]
        else:
            src = None
        parent_id = int(parent_id) if parent_id is not None else None
        if parent_id is not None and parent_id in records:
            rec = records[parent_id]
            rec_id = parent_id
        else:
            # Standalone PDF attachments (or orphaned attachments) become
            # pseudo records so they still get metadata and a BibTeX entry.
            rec_id = int(att_item_id)
            if rec_id not in records:
                rec = {
                    "item_id": rec_id,
                    "key": att_key,
                    "type": "document",
                    "fields": fields_by_item.get(rec_id, {}),
                    "creators": creators_by_item.get(rec_id, []),
                    "tags": sorted(set(tags_by_item.get(rec_id, []))),
                    "collections": sorted(set(collections_by_item.get(rec_id, []))),
                    "is_pseudo": True,
                }
                records[rec_id] = rec
            else:
                rec = records[rec_id]
        if src is None:
            warnings.append(f"PDF attachment has no path: {att_key}")
        elif not src.exists():
            warnings.append(f"PDF file missing: {att_key} -> {src}")
        try:
            source_rel = src.relative_to(zotero_dir).as_posix() if src else ""
        except ValueError:
            source_rel = str(src) if src else ""
        attachments.append(
            {
                "attachment_key": att_key,
                "item_id": int(att_item_id),
                "parent_item_id": parent_id,
                "record_item_id": rec_id,
                "record": rec,
                "content_type": content_type,
                "path": path,
                "link_mode": link_mode,
                "source_path": str(src) if src else None,
                "source_rel": source_rel,
            }
        )

    _assign_citekeys(records)
    _assign_output_paths(attachments)
    return records, attachments, warnings


def _assign_citekeys(records: dict[int, dict]) -> None:
    used: set[str] = set()
    for rec in sorted(records.values(), key=lambda r: (r["item_id"], r["key"])):
        raw = str(rec["fields"].get("citationKey") or "").strip()
        if not raw:
            raw = f"zotero-{rec['key'].lower()}"
        raw = re.sub(r"[\s,{}()=]+", "_", raw).strip("._") or f"zotero-{rec['key'].lower()}"
        candidate = raw
        suffix = 2
        while candidate.casefold() in used:
            alt = f"{raw}-{rec['key'].lower()}"
            if alt.casefold() not in used:
                candidate = alt
            else:
                candidate = f"{raw}-{suffix}"
                suffix += 1
        used.add(candidate.casefold())
        rec["citekey"] = candidate


_INVALID_FS_RE = re.compile(r'[<>:"/\\|?*\x00-\x1f]')


def _sanitize_filename(name: str, fallback: str = "document") -> str:
    text = unicodedata.normalize("NFKC", str(name)).strip()
    text = _INVALID_FS_RE.sub("_", text)
    text = re.sub(r"\s+", "_", text)
    text = text.strip(" .")
    if len(text) > 180:
        text = text[:180].rstrip(" .")
    return text or fallback


def _assign_output_paths(attachments: list[dict]) -> None:
    used: set[str] = set()
    for att in sorted(
        attachments, key=lambda a: (a["record_item_id"], a["item_id"], a["attachment_key"])
    ):
        base = _sanitize_filename(att["record"]["citekey"], fallback=att["attachment_key"])
        candidate = base
        if candidate.casefold() in used:
            candidate = _sanitize_filename(
                f"{base}-{att['attachment_key']}", fallback=att["attachment_key"]
            )
        suffix = 2
        while candidate.casefold() in used:
            candidate = _sanitize_filename(
                f"{base}-{att['attachment_key']}-{suffix}",
                fallback=att["attachment_key"],
            )
            suffix += 1
        used.add(candidate.casefold())
        att["file_key"] = candidate
        att["output_rel"] = f"papers/{candidate}.md"


# ---------------------------------------------------------------------------
# Metadata, frontmatter, BibTeX


def _extract_year(fields: dict[str, str]) -> str:
    date = str(fields.get("date") or fields.get("year") or "")
    m = re.search(r"\b(1[5-9]\d{2}|20\d{2})\b", date)
    return m.group(1) if m else ""


def _first_field(fields: dict[str, str], *names: str) -> str:
    for name in names:
        value = fields.get(name)
        if value is not None and str(value).strip():
            return str(value).strip()
    return ""


def _metadata_for_attachment(att: dict, zotero_dir: Path) -> dict:
    rec = att["record"]
    fields = rec["fields"]
    creators = rec["creators"]
    authors = [
        _normalize_creator_name(c)
        for c in creators
        if c.get("type") in ("", "author")
    ]
    if not authors and creators:
        authors = [_normalize_creator_name(c) for c in creators]
    editors = [
        _normalize_creator_name(c) for c in creators if c.get("type") == "editor"
    ]
    contributors = [
        _normalize_creator_name(c)
        for c in creators
        if c.get("type") not in ("", "author", "editor")
    ]
    title = _first_field(fields, "title")
    if not title:
        if att.get("source_path"):
            title = Path(att["source_path"]).stem
        else:
            title = rec["key"]
    publication = _first_field(
        fields,
        "publicationTitle",
        "proceedingsTitle",
        "bookTitle",
        "publisher",
        "university",
        "institution",
        "websiteTitle",
        "blogTitle",
        "newspaperTitle",
        "magazineTitle",
    )
    meta: dict = {
        "citekey": rec["citekey"],
        "zotero_key": rec["key"],
        "attachment_key": att["attachment_key"],
        "title": title,
        "authors": [a for a in authors if a],
        "editors": [e for e in editors if e],
        "year": _extract_year(fields),
        "date": _first_field(fields, "date"),
        "item_type": rec["type"],
        "publication": publication,
        "volume": _first_field(fields, "volume"),
        "issue": _first_field(fields, "issue", "number"),
        "pages": _first_field(fields, "pages"),
        "publisher": _first_field(fields, "publisher"),
        "place": _first_field(fields, "place"),
        "edition": _first_field(fields, "edition"),
        "series": _first_field(fields, "series"),
        "doi": _first_field(fields, "DOI"),
        "url": _first_field(fields, "url"),
        "isbn": _first_field(fields, "ISBN"),
        "issn": _first_field(fields, "ISSN"),
        "language": _first_field(fields, "language"),
        "abstract": _first_field(fields, "abstractNote"),
        "tags": list(rec["tags"]),
        "collections": list(rec["collections"]),
        "source_pdf": att.get("source_rel") or "",
    }
    if contributors:
        meta["contributors"] = [c for c in contributors if c]
    return meta


def _metadata_hash(meta: dict) -> str:
    payload = json.dumps(meta, ensure_ascii=False, sort_keys=True, separators=(",", ":"))
    return hashlib.sha256(payload.encode("utf-8")).hexdigest()


_FRONTMATTER_ORDER = [
    "title",
    "citekey",
    "zotero_key",
    "attachment_key",
    "item_type",
    "authors",
    "editors",
    "contributors",
    "year",
    "date",
    "publication",
    "volume",
    "issue",
    "pages",
    "publisher",
    "place",
    "edition",
    "series",
    "doi",
    "url",
    "isbn",
    "issn",
    "language",
    "abstract",
    "tags",
    "collections",
    "source_pdf",
    "md_engine",
    "md_engine_version",
    "generator",
]


def _yaml_value(value: object) -> list[str]:
    if isinstance(value, list):
        if not value:
            return ["[]"]
        lines = [""]
        for item in value:
            lines.append(f"  - {json.dumps(str(item), ensure_ascii=False)}")
        return lines
    if value is None:
        return ['""']
    return [json.dumps(str(value), ensure_ascii=False)]


def _compose_markdown(meta: dict, body: str, engine_version: str) -> str:
    fm = dict(meta)
    fm["md_engine"] = ENGINE_NAME
    fm["md_engine_version"] = engine_version
    fm["generator"] = GENERATOR
    keys = [k for k in _FRONTMATTER_ORDER if k in fm]
    keys.extend(sorted(k for k in fm if k not in keys))
    lines = ["---"]
    for key in keys:
        val = fm[key]
        rendered = _yaml_value(val)
        if len(rendered) == 1:
            lines.append(f"{key}: {rendered[0]}")
        else:
            lines.append(f"{key}:")
            lines.extend(rendered[1:])
    lines.append("---")
    body = body.strip()
    return "\n".join(lines) + "\n\n" + body + "\n"


def _markdown_body(text: str) -> str:
    """Strip the YAML frontmatter from a generated Markdown document."""
    if text.startswith("---\n"):
        end = text.find("\n---\n", 4)
        if end != -1:
            body = text[end + len("\n---\n") :]
            return body.lstrip("\n")
    return text


def _engine_fingerprint(args: argparse.Namespace) -> str:
    return (
        f"{PIPELINE_VERSION}"
        f"|ocr={'0' if args.no_ocr else '1'}"
        f"|ocr_lang={args.ocr_lang}"
        f"|formula={'0' if args.no_formula else '1'}"
        f"|formula_max_tokens={args.formula_max_tokens}"
        f"|chunk_pages={args.chunk_pages}"
        f"|table=accurate|headings=1|images=placeholder"
    )


_BIB_TYPES = {
    "journalArticle": "article",
    "magazineArticle": "article",
    "newspaperArticle": "article",
    "article": "article",
    "book": "book",
    "bookSection": "incollection",
    "incollection": "incollection",
    "conferencePaper": "inproceedings",
    "thesis": "phdthesis",
    "report": "techreport",
    "manuscript": "unpublished",
    "preprint": "misc",
    "document": "misc",
    "presentation": "misc",
    "dataset": "misc",
    "attachment": "misc",
}


def _bib_entry_type(rec: dict) -> str:
    type_name = rec["type"]
    if type_name == "thesis":
        thesis_type = str(rec["fields"].get("thesisType") or "").lower()
        if "master" in thesis_type or "bachelor" in thesis_type:
            return "mastersthesis"
        return "phdthesis"
    return _BIB_TYPES.get(type_name, "misc")


def _bib_escape(value: object, *, url: bool = False) -> str:
    text = re.sub(r"\s+", " ", str(value)).strip()
    if not text:
        return ""
    if url:
        return text
    text = text.replace("{", r"\{").replace("}", r"\}")
    text = text.replace("&", r"\&").replace("%", r"\%").replace("#", r"\#")
    return text


def _bib_creators(creators: list[dict], role: str) -> str:
    names: list[str] = []
    for c in creators:
        if (c.get("type") or "") != role:
            continue
        first = (c.get("first") or "").strip()
        last = (c.get("last") or "").strip()
        if first and last:
            names.append(f"{last}, {first}")
        elif last or first:
            name = last or first
            if " and " in name.lower() or "{" in name:
                name = "{" + name + "}"
            names.append(name)
    return " and ".join(names)


def _bib_entry_for_record(rec: dict, markdown_rel: str | None) -> str:
    f = rec["fields"]
    entry_type = _bib_entry_type(rec)
    fields: list[tuple[str, str, bool]] = []

    def add(name: str, value: object, *, url: bool = False) -> None:
        s = _bib_escape(value, url=url)
        if s:
            fields.append((name, s, url))

    title = _first_field(f, "title") or rec["key"]
    add("title", title)
    authors = _bib_creators(rec["creators"], "author")
    if authors:
        add("author", authors)
    editors = _bib_creators(rec["creators"], "editor")
    if editors:
        add("editor", editors)

    type_name = rec["type"]
    if type_name in ("journalArticle", "magazineArticle", "newspaperArticle", "article"):
        add("journal", _first_field(f, "publicationTitle", "journalAbbreviation"))
    elif type_name == "bookSection":
        add("booktitle", _first_field(f, "bookTitle", "publicationTitle"))
    elif type_name == "conferencePaper":
        add(
            "booktitle",
            _first_field(f, "proceedingsTitle", "bookTitle", "conferenceName"),
        )
    elif type_name == "thesis":
        add("school", _first_field(f, "university", "publisher", "institution"))
        add("type", _first_field(f, "thesisType"))

    year = _extract_year(f)
    if year:
        add("year", year)
    add("volume", _first_field(f, "volume"))
    add("number", _first_field(f, "issue", "number", "reportNumber"))
    add("pages", _first_field(f, "pages"))
    add("publisher", _first_field(f, "publisher"))
    add("address", _first_field(f, "place"))
    add("edition", _first_field(f, "edition"))
    add("series", _first_field(f, "series"))
    if type_name == "report":
        add("institution", _first_field(f, "institution", "publisher"))
    add("doi", _first_field(f, "DOI"), url=True)
    add("isbn", _first_field(f, "ISBN"))
    add("issn", _first_field(f, "ISSN"))
    add("url", _first_field(f, "url"), url=True)
    add("abstract", _first_field(f, "abstractNote"))
    tags = sorted(set(rec.get("tags") or []))
    if tags:
        add("keywords", ", ".join(tags))
    add("language", _first_field(f, "language"))
    extra = _first_field(f, "extra")
    if extra and len(extra) <= 600:
        add("note", extra)
    if markdown_rel:
        add("file", markdown_rel, url=True)

    body = []
    for name, value, _is_url in fields:
        body.append(f"  {name} = {{{value}}}")
    return f"@{entry_type}{{{rec['citekey']},\n" + ",\n".join(body) + "\n}"


def _build_library_bib(
    records: dict[int, dict],
    attachments: list[dict],
    output_dir: Path,
) -> str:
    primary_md: dict[int, str] = {}
    for att in sorted(
        attachments, key=lambda a: (a["record_item_id"], a["file_key"].casefold())
    ):
        rid = att["record_item_id"]
        rel = att["output_rel"]
        if rid not in primary_md:
            primary_md[rid] = rel
    entries = []
    for rec in sorted(records.values(), key=lambda r: r["citekey"].casefold()):
        rel = primary_md.get(rec["item_id"])
        if rel and not (output_dir / rel).exists():
            rel = None
        entries.append(_bib_entry_for_record(rec, rel))
    return "\n\n".join(entries) + "\n"


def _build_index_tsv(
    attachments: list[dict],
    state_docs: dict[str, dict],
    output_dir: Path,
) -> str:
    header = [
        "citekey",
        "markdown",
        "title",
        "authors",
        "year",
        "item_type",
        "doi",
        "attachment_key",
        "pages",
        "ocr",
        "status",
    ]
    lines = ["\t".join(header)]
    for att in sorted(
        attachments,
        key=lambda a: (a["record"]["citekey"].casefold(), a["output_rel"]),
    ):
        rec = att["record"]
        f = rec["fields"]
        authors = [
            _normalize_creator_name(c)
            for c in rec["creators"]
            if c.get("type") in ("", "author")
        ]
        if not authors and rec["creators"]:
            authors = [_normalize_creator_name(c) for c in rec["creators"]]
        st = state_docs.get(att["attachment_key"], {})
        output_path = output_dir / att["output_rel"]
        markdown = att["output_rel"] if output_path.exists() else ""
        status = st.get("status") or ("pending" if not output_path.exists() else "ok")
        row = [
            rec["citekey"],
            markdown,
            _first_field(f, "title") or (Path(att["source_path"]).stem if att.get("source_path") else att["attachment_key"]),
            "; ".join(authors),
            _extract_year(f),
            rec["type"],
            _first_field(f, "DOI"),
            att["attachment_key"],
            str(st.get("page_count") or ""),
            str(st.get("ocr") or ""),
            str(status),
        ]
        row = [re.sub(r"[\t\r\n]+", " ", str(x)) for x in row]
        lines.append("\t".join(row))
    return "\n".join(lines) + "\n"


def _output_readme() -> str:
    return (
        "# Zotero Markdown mirror\n\n"
        "This directory is generated by `zotero-md` from the local Zotero library.\n"
        "It is intended to be read-only for OpenCode agents. Refresh it after\n"
        "Zotero changes with:\n\n"
        "```sh\nzotero-md update\n```\n\n"
        "Layout:\n\n"
        "- `papers/<citekey>.md` — one Docling Markdown file per Zotero PDF\n"
        "  attachment (YAML frontmatter + structured text, LaTeX equations and\n"
        "  tables).\n"
        "- `library.bib` — BibTeX metadata for all bibliographic Zotero items.\n"
        "- `index.tsv` — tab-separated index of PDF Markdown files and metadata.\n"
        "- `../state/` — small updater state and transient chunk cache (not\n"
        "  intended for searching).\n\n"
        "Search tips:\n\n"
        "```sh\n"
        "rg -n 'signal phrase' /mnt/d/val/note/zotero-md/data/papers\n"
        "rg -l 'concept A .* concept B' /mnt/d/val/note/zotero-md/data/papers\n"
        "fd -e md . /mnt/d/val/note/zotero-md/data/papers\n"
        "rg -n 'keyword' /mnt/d/val/note/zotero-md/data/index.tsv /mnt/d/val/note/zotero-md/data/library.bib\n"
        "```\n"
    )


# ---------------------------------------------------------------------------
# File helpers and worker


def _atomic_write_text(path: Path, text: str) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    fd, tmp = tempfile.mkstemp(prefix=f".{path.name}.tmp-", dir=str(path.parent))
    try:
        with os.fdopen(fd, "w", encoding="utf-8", newline="\n") as fh:
            fh.write(text)
        try:
            os.replace(tmp, path)
        except OSError:
            # Some Windows-backed filesystems dislike replace over an open file.
            try:
                if path.exists():
                    path.unlink()
            except OSError:
                pass
            os.rename(tmp, path)
    finally:
        if os.path.exists(tmp):
            try:
                os.unlink(tmp)
            except OSError:
                pass


def _write_if_changed(path: Path, text: str) -> bool:
    try:
        if path.exists() and path.read_text(encoding="utf-8") == text:
            return False
    except OSError:
        pass
    _atomic_write_text(path, text)
    return True


def _safe_unlink(path: Path) -> None:
    try:
        if path.exists():
            path.unlink()
    except OSError:
        pass


def _pdf_page_count(path: Path) -> int:
    try:
        import pypdfium2 as pdfium

        doc = pdfium.PdfDocument(str(path))
        try:
            return int(len(doc))
        finally:
            doc.close()
    except Exception:
        pass
    try:
        proc = subprocess.run(
            ["pdfinfo", str(path)],
            stdout=subprocess.PIPE,
            stderr=subprocess.DEVNULL,
            text=True,
            timeout=30,
            check=False,
        )
        m = re.search(r"^Pages:\s*(\d+)", proc.stdout, re.MULTILINE)
        if m:
            return int(m.group(1))
    except Exception:
        pass
    return 0


def _chunk_ranges(page_count: int, chunk_pages: int) -> list[tuple[int, int]]:
    if page_count <= 0:
        return [(1, 0)]
    step = max(1, int(chunk_pages))
    return [
        (first, min(page_count, first + step - 1))
        for first in range(1, page_count + 1, step)
    ]


def _chunk_filename(index: int, first: int, last: int) -> str:
    return f"chunk-{index:05d}-{first:06d}-{last:06d}.md"


def _prepare_chunks(
    state_dir: Path,
    attachment_key: str,
    *,
    source_path: str,
    source_size: int,
    source_mtime_ns: int,
    engine_version: str,
    page_count: int,
    chunk_pages: int,
    force: bool,
) -> tuple[Path, list[Path], list[tuple[int, int, int, Path]]]:
    """Prepare/resume transient chunk cache for one document.

    Returns (chunk_dir, ordered_paths, missing_tasks) where each missing task is
    (chunk_index, first_page, last_page, path).
    """
    ranges = _chunk_ranges(page_count, chunk_pages)
    chunk_dir = state_dir / "chunks" / attachment_key
    meta_path = chunk_dir / "chunk-meta.json"
    wanted = {
        "format": 1,
        "source_path": source_path,
        "source_size": int(source_size),
        "source_mtime_ns": int(source_mtime_ns),
        "engine_version": engine_version,
        "page_count": int(page_count),
        "chunk_pages": int(chunk_pages),
        "ranges": [list(r) for r in ranges],
    }
    reset = bool(force)
    if not reset:
        try:
            existing = json.loads(meta_path.read_text(encoding="utf-8"))
            if existing != wanted:
                reset = True
        except Exception:
            reset = True
    if reset:
        shutil.rmtree(chunk_dir, ignore_errors=True)
        chunk_dir.mkdir(parents=True, exist_ok=True)
        _write_if_changed(meta_path, json.dumps(wanted, sort_keys=True, indent=2) + "\n")
    else:
        chunk_dir.mkdir(parents=True, exist_ok=True)
    paths: list[Path] = []
    missing: list[tuple[int, int, int, Path]] = []
    expected_names = set()
    for idx, (first, last) in enumerate(ranges):
        name = _chunk_filename(idx, first, last)
        expected_names.add(name)
        path = chunk_dir / name
        paths.append(path)
        try:
            ok = path.exists() and path.stat().st_size > 0
        except OSError:
            ok = False
        if not ok:
            missing.append((idx, first, last, path))
    if not reset:
        # Drop stray chunk files from an older interrupted layout.
        for p in chunk_dir.iterdir():
            if p.name == meta_path.name or p.name in expected_names:
                continue
            if p.name.startswith("chunk-") and p.name.endswith(".md"):
                _safe_unlink(p)
    return chunk_dir, paths, missing


class _WorkerProcess:
    _counter = 0
    _lock = threading.Lock()

    def __init__(self, state_dir: Path, args: argparse.Namespace, events: queue.Queue):
        with _WorkerProcess._lock:
            _WorkerProcess._counter += 1
            self.id = _WorkerProcess._counter
        self.events = events
        self.ready = threading.Event()
        self.fatal: str | None = None
        self.busy: dict | None = None
        log_dir = state_dir / "worker-logs"
        log_dir.mkdir(parents=True, exist_ok=True)
        self.log_path = log_dir / f"worker-{self.id}.log"
        self.log_fh = open(self.log_path, "a", encoding="utf-8", buffering=1)
        cmd = [
            sys.executable,
            str(Path(__file__).resolve().with_name("zmd_docling_worker.py")),
            "--threads",
            str(max(1, int(args.threads))),
            "--ocr-lang",
            str(args.ocr_lang),
            "--formula-max-tokens",
            str(max(32, int(args.formula_max_tokens))),
        ]
        if args.no_ocr:
            cmd.append("--no-ocr")
        if args.no_formula:
            cmd.append("--no-formula")
        env = dict(os.environ)
        env["HF_HUB_OFFLINE"] = "1"
        env["TRANSFORMERS_OFFLINE"] = "1"
        env["HF_DATASETS_OFFLINE"] = "1"
        env.setdefault("PYTHONUNBUFFERED", "1")
        self.proc = subprocess.Popen(
            cmd,
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=self.log_fh,
            text=True,
            encoding="utf-8",
            bufsize=1,
            env=env,
            close_fds=True,
        )
        self.thread = threading.Thread(
            target=self._reader, args=(events,), daemon=True
        )
        self.thread.start()

    def _reader(self, events: queue.Queue) -> None:
        try:
            assert self.proc.stdout is not None
            for line in self.proc.stdout:
                line = line.strip()
                if not line:
                    continue
                try:
                    obj = json.loads(line)
                except Exception:
                    continue
                typ = obj.get("type")
                if typ == "ready":
                    self.ready.set()
                elif typ == "fatal":
                    self.fatal = obj.get("error") or "worker fatal error"
                    self.ready.set()
                else:
                    events.put(("msg", self.id, obj))
        except Exception as exc:
            self.fatal = self.fatal or f"worker reader error: {exc}"
            self.ready.set()
        finally:
            events.put(("eof", self.id, None))

    def wait_ready(self, timeout: float = 600.0) -> None:
        if not self.ready.wait(timeout):
            raise TimeoutError(f"docling worker {self.id} did not become ready")
        if self.fatal:
            raise RuntimeError(self.fatal)

    def send(self, obj: dict) -> None:
        if self.proc.stdin is None:
            raise RuntimeError("worker stdin is closed")
        self.proc.stdin.write(json.dumps(obj, ensure_ascii=False) + "\n")
        self.proc.stdin.flush()

    def stop(self) -> None:
        try:
            if self.proc.poll() is None and self.proc.stdin is not None:
                self.proc.stdin.write('{"cmd":"quit"}\n')
                self.proc.stdin.flush()
                self.proc.stdin.close()
        except Exception:
            pass
        try:
            self.proc.wait(timeout=8)
        except Exception:
            try:
                self.proc.kill()
            except Exception:
                pass
            try:
                self.proc.wait(timeout=3)
            except Exception:
                pass
        try:
            self.log_fh.close()
        except Exception:
            pass


class _DoclingPool:
    def __init__(
        self,
        args: argparse.Namespace,
        state_dir: Path,
        log_fn,
    ):
        self.args = args
        self.state_dir = state_dir
        self.log_fn = log_fn
        self.events: queue.Queue = queue.Queue()
        self.workers: dict[int, _WorkerProcess] = {}
        self.next_task_id = 0
        self.respawns = 0
        self.respawn_limit = 8

    def start(self, count: int) -> None:
        objs = []
        try:
            for _ in range(max(1, count)):
                objs.append(_WorkerProcess(self.state_dir, self.args, self.events))
            for w in objs:
                w.wait_ready(600.0)
                self.workers[w.id] = w
        except Exception:
            for w in objs:
                w.stop()
            raise

    def _respawn(self) -> _WorkerProcess | None:
        if self.respawns >= self.respawn_limit:
            return None
        self.respawns += 1
        try:
            w = _WorkerProcess(self.state_dir, self.args, self.events)
            w.wait_ready(600.0)
            self.workers[w.id] = w
            return w
        except Exception as exc:
            self.log_fn(f"WARN could not respawn docling worker: {exc}")
            return None

    def run(self, tasks: list[dict], on_result) -> None:
        pending = collections.deque(tasks)
        idle = collections.deque(self.workers.keys())
        busy: dict[int, dict] = {}

        def retire(wid: int) -> None:
            w = self.workers.pop(wid, None)
            if w is not None:
                try:
                    w.stop()
                except Exception:
                    pass
            try:
                idle.remove(wid)
            except ValueError:
                pass

        def dispatch() -> None:
            while pending and idle:
                wid = idle.popleft()
                w = self.workers.get(wid)
                if w is None or w.proc.poll() is not None:
                    continue
                task = dict(pending.popleft())
                task_id = self.next_task_id
                self.next_task_id += 1
                task["task_id"] = task_id
                req = {
                    "id": task_id,
                    "pdf": task["pdf"],
                    "first": int(task["first"]),
                    "last": int(task["last"]),
                    "out": str(task["out_path"]),
                }
                try:
                    w.busy = task
                    busy[wid] = task
                    w.send(req)
                except Exception as exc:
                    busy.pop(wid, None)
                    w.busy = None
                    retire(wid)
                    on_result(task, {"ok": False, "error": f"failed to send chunk: {exc}"})

        dispatch()
        while busy or pending:
            if pending and idle:
                dispatch()
            if not busy and pending:
                w = self._respawn()
                if w is None:
                    while pending:
                        on_result(
                            pending.popleft(),
                            {"ok": False, "error": "no docling worker available"},
                        )
                    break
                idle.append(w.id)
                dispatch()
                continue
            if not busy and not pending:
                break
            try:
                kind, wid, obj = self.events.get(timeout=30.0)
            except queue.Empty:
                continue
            if kind == "msg":
                w = self.workers.get(wid)
                if w is None:
                    continue
                if not isinstance(obj, dict) or obj.get("type") != "result":
                    continue
                task = busy.pop(wid, None)
                w.busy = None
                if task is None:
                    continue
                if w.proc.poll() is None:
                    idle.append(wid)
                on_result(task, obj)
            elif kind == "eof":
                w = self.workers.pop(wid, None)
                if w is None:
                    continue
                task = busy.pop(wid, None)
                if task is not None:
                    w.busy = None
                    on_result(
                        task,
                        {
                            "ok": False,
                            "error": (
                                f"docling worker {wid} exited unexpectedly "
                                f"(code {w.proc.poll()})"
                            ),
                        },
                    )
                try:
                    idle.remove(wid)
                except ValueError:
                    pass
                try:
                    w.stop()
                except Exception:
                    pass
                if pending:
                    new_w = self._respawn()
                    if new_w is not None:
                        idle.append(new_w.id)
            dispatch()

    def shutdown(self) -> None:
        for w in list(self.workers.values()):
            try:
                w.stop()
            except Exception:
                pass
        self.workers.clear()


def _source_fingerprint(path: Path) -> tuple[int, int]:
    st = path.stat()
    return int(st.st_size), int(st.st_mtime_ns)


# ---------------------------------------------------------------------------
# Commands


def cmd_update(args: argparse.Namespace) -> int:
    zotero_dir = Path(args.zotero_dir).expanduser()
    output_dir = Path(args.output_dir).expanduser()
    state_dir = Path(args.state_dir).expanduser()
    state_dir.mkdir(parents=True, exist_ok=True)
    (state_dir / "chunks").mkdir(parents=True, exist_ok=True)
    output_dir.mkdir(parents=True, exist_ok=True)
    (output_dir / "papers").mkdir(parents=True, exist_ok=True)

    lock_path = state_dir / "update.lock"
    lock_fh = open(lock_path, "w")
    try:
        fcntl.flock(lock_fh.fileno(), fcntl.LOCK_EX | fcntl.LOCK_NB)
    except BlockingIOError:
        _log("another zotero-md update is already running", quiet=args.quiet)
        lock_fh.close()
        return 3

    run_start = time.monotonic()
    started_at = _now_iso()
    engine_version = _engine_fingerprint(args)
    ocr_label = "docling-standard" if args.no_ocr else "docling-standard+tesseract"
    tmp_db_dir: Path | None = None
    snapshot_con: sqlite3.Connection | None = None
    state_con: sqlite3.Connection | None = None
    summary = {
        "extracted": 0,
        "metadata_updated": 0,
        "skipped": 0,
        "errors": 0,
        "missing": 0,
        "removed": 0,
        "jobs": 0,
        "chunks_converted": 0,
        "chunks_cached": 0,
    }
    try:
        if not args.quiet:
            _log(f"snapshot Zotero DB from {zotero_dir}")
        tmp_db_dir, snapshot_con = _snapshot_zotero_db(zotero_dir)
        records, attachments, load_warnings = _load_library(snapshot_con, zotero_dir)
        snapshot_con.close()
        snapshot_con = None
        if tmp_db_dir:
            shutil.rmtree(tmp_db_dir, ignore_errors=True)
            tmp_db_dir = None
        state_con = _state_connect(state_dir)
        old_docs = _state_docs(state_con)
        old_output_rels = {k: v.get("output_rel") for k, v in old_docs.items()}
        for warning in load_warnings:
            if not args.quiet:
                _log(f"WARN {warning}")

        attachments_by_key = {a["attachment_key"]: a for a in attachments}
        desired_outputs = {a["output_rel"] for a in attachments}
        only_filter = {x.casefold() for x in (args.only or [])}

        def matches_only(att: dict) -> bool:
            if not only_filter:
                return True
            candidates = {
                att["attachment_key"].casefold(),
                att["record"]["key"].casefold(),
                att["record"]["citekey"].casefold(),
                att["file_key"].casefold(),
                Path(att["output_rel"]).name.casefold(),
            }
            return bool(candidates & only_filter)

        def make_row(
            att: dict,
            *,
            old: dict | None,
            status: str,
            error: str | None,
            source_path: str | None,
            source_size: int | None,
            source_mtime_ns: int | None,
            output_rel: str,
            metadata_hash: str,
            page_count: int | None,
            ocr: str | None,
            duration: float | None,
            chunks_done: int = 0,
            chunks_total: int = 0,
            engine: str | None = None,
        ) -> dict:
            return {
                "attachment_key": att["attachment_key"],
                "parent_key": att["record"]["key"],
                "item_key": att["record"]["key"],
                "source_path": source_path if source_path is not None else (old.get("source_path") if old else None),
                "source_size": source_size,
                "source_mtime_ns": source_mtime_ns,
                "engine_version": engine if engine is not None else (old.get("engine_version") if old else None),
                "status": status,
                "error": error,
                "output_rel": output_rel,
                "metadata_hash": metadata_hash,
                "page_count": page_count,
                "ocr": ocr,
                "duration": duration,
                "chunks_done": int(chunks_done or 0),
                "chunks_total": int(chunks_total or 0),
                "updated_at": _now_iso(),
            }

        extraction_plans: list[dict] = []
        compose_plan: list[dict] = []

        for att in attachments:
            att_key = att["attachment_key"]
            old = old_docs.get(att_key)
            meta = _metadata_for_attachment(att, zotero_dir)
            mhash = _metadata_hash(meta)
            output_path = output_dir / att["output_rel"]
            source_path = Path(att["source_path"]) if att.get("source_path") else None
            source_exists = bool(source_path and source_path.exists())
            if not source_exists:
                summary["missing"] += 1
                if matches_only(att):
                    row = make_row(
                        att,
                        old=old,
                        status="missing",
                        error="source PDF not found",
                        source_path=att.get("source_path"),
                        source_size=None,
                        source_mtime_ns=None,
                        output_rel=att["output_rel"],
                        metadata_hash=mhash,
                        page_count=old.get("page_count") if old else None,
                        ocr=old.get("ocr") if old else None,
                        duration=None,
                        engine=old.get("engine_version") if old else None,
                    )
                    _state_upsert(state_con, row)
                    state_con.commit()
                    old_docs[att_key] = row
                continue
            if not matches_only(att):
                continue
            assert source_path is not None
            size, mtime_ns = _source_fingerprint(source_path)
            need_extract = (
                args.force
                or old is None
                or old.get("status") != "ok"
                or old.get("engine_version") != engine_version
                or old.get("source_size") != size
                or old.get("source_mtime_ns") != mtime_ns
                or not output_path.exists()
            )
            if need_extract:
                extraction_plans.append(
                    {
                        "att": att,
                        "meta": meta,
                        "mhash": mhash,
                        "old": old,
                        "source_path": str(source_path),
                        "source_size": size,
                        "source_mtime_ns": mtime_ns,
                        "output_path": output_path,
                    }
                )
                continue

            need_compose = (
                old.get("metadata_hash") != mhash
                or old.get("output_rel") != att["output_rel"]
            )
            if need_compose:
                body: str | None = None
                candidates = []
                old_rel = old.get("output_rel")
                if old_rel:
                    candidates.append(output_dir / old_rel)
                candidates.append(output_path)
                for cand in candidates:
                    if cand.exists():
                        try:
                            body = _markdown_body(cand.read_text(encoding="utf-8"))
                            break
                        except OSError:
                            pass
                if body is None:
                    extraction_plans.append(
                        {
                            "att": att,
                            "meta": meta,
                            "mhash": mhash,
                            "old": old,
                            "source_path": str(source_path),
                            "source_size": size,
                            "source_mtime_ns": mtime_ns,
                            "output_path": output_path,
                        }
                    )
                else:
                    compose_plan.append(
                        {
                            "att": att,
                            "meta": meta,
                            "mhash": mhash,
                            "old": old,
                            "body": body,
                            "output_path": output_path,
                        }
                    )
            else:
                summary["skipped"] += 1

        if args.limit is not None:
            extraction_plans = extraction_plans[: max(0, int(args.limit))]

        # Metadata-only changes: recompose from existing generated Markdown body,
        # never rerunning Docling.
        for plan in compose_plan:
            att = plan["att"]
            att_key = att["attachment_key"]
            try:
                text = _compose_markdown(
                    plan["meta"],
                    plan["body"],
                    plan["old"].get("engine_version") or engine_version,
                )
                _atomic_write_text(plan["output_path"], text)
                row = dict(plan["old"])
                row.update(
                    {
                        "parent_key": att["record"]["key"],
                        "item_key": att["record"]["key"],
                        "output_rel": att["output_rel"],
                        "metadata_hash": plan["mhash"],
                        "status": "ok",
                        "error": None,
                        "updated_at": _now_iso(),
                    }
                )
                _state_upsert(state_con, row)
                state_con.commit()
                old_docs[att_key] = row
                summary["metadata_updated"] += 1
            except Exception as exc:
                summary["errors"] += 1
                _log(
                    f"ERROR composing {att_key}: {type(exc).__name__}: {exc}",
                    quiet=args.quiet,
                )

        # Plan chunks for documents that need Docling conversion.
        doc_runtime: dict[str, dict] = {}
        chunk_tasks: list[dict] = []
        ready_complete: list[str] = []
        for plan in extraction_plans:
            att = plan["att"]
            att_key = att["attachment_key"]
            source_path = Path(plan["source_path"])
            page_count = _pdf_page_count(source_path)
            old = plan["old"]
            chunk_dir, chunk_paths, missing = _prepare_chunks(
                state_dir,
                att_key,
                source_path=plan["source_path"],
                source_size=plan["source_size"],
                source_mtime_ns=plan["source_mtime_ns"],
                engine_version=engine_version,
                page_count=page_count,
                chunk_pages=args.chunk_pages,
                force=args.force,
            )
            rt = {
                "att": att,
                "meta": plan["meta"],
                "mhash": plan["mhash"],
                "source_path": plan["source_path"],
                "source_size": plan["source_size"],
                "source_mtime_ns": plan["source_mtime_ns"],
                "output_path": plan["output_path"],
                "page_count": page_count,
                "chunk_dir": chunk_dir,
                "chunk_paths": chunk_paths,
                "chunks_total": len(chunk_paths),
                "chunks_done": len(chunk_paths) - len(missing),
                "duration": 0.0,
                "finalized": False,
            }
            doc_runtime[att_key] = rt
            row = make_row(
                att,
                old=old,
                status="in_progress",
                error=None,
                source_path=plan["source_path"],
                source_size=plan["source_size"],
                source_mtime_ns=plan["source_mtime_ns"],
                output_rel=att["output_rel"],
                metadata_hash=plan["mhash"],
                page_count=page_count,
                ocr=ocr_label,
                duration=None,
                chunks_done=rt["chunks_done"],
                chunks_total=rt["chunks_total"],
                engine=engine_version,
            )
            _state_upsert(state_con, row)
            state_con.commit()
            old_docs[att_key] = row
            if missing:
                for idx, first, last, path in missing:
                    chunk_tasks.append(
                        {
                            "att_key": att_key,
                            "chunk_index": idx,
                            "first": first,
                            "last": last,
                            "out_path": path,
                            "pdf": plan["source_path"],
                        }
                    )
            else:
                summary["chunks_cached"] += len(chunk_paths)
                ready_complete.append(att_key)

        doc_errors: set[str] = set()

        def mark_doc_error(rt: dict, err: str) -> None:
            att = rt["att"]
            key = att["attachment_key"]
            if key in doc_errors:
                return
            doc_errors.add(key)
            summary["errors"] += 1
            old = old_docs.get(key)
            row = make_row(
                att,
                old=old,
                status="error",
                error=err,
                source_path=rt["source_path"],
                source_size=rt["source_size"],
                source_mtime_ns=rt["source_mtime_ns"],
                output_rel=att["output_rel"],
                metadata_hash=rt["mhash"],
                page_count=rt["page_count"],
                ocr=ocr_label,
                duration=rt["duration"],
                chunks_done=rt["chunks_done"],
                chunks_total=rt["chunks_total"],
                engine=engine_version,
            )
            try:
                _state_upsert(state_con, row)
                state_con.commit()
                old_docs[key] = row
            except Exception:
                pass
            first_line = err.splitlines()[0] if err else "unknown error"
            _log(f"ERROR {att['record']['citekey']} ({key}): {first_line}", quiet=args.quiet)

        def finalize_doc(rt: dict) -> None:
            if rt["finalized"]:
                return
            att = rt["att"]
            key = att["attachment_key"]
            parts: list[str] = []
            for p in rt["chunk_paths"]:
                if not p.exists() or p.stat().st_size <= 0:
                    raise RuntimeError(f"missing chunk file {p.name}")
                parts.append(p.read_text(encoding="utf-8").strip())
            body = "\n\n".join(x for x in parts if x) + "\n"
            text = _compose_markdown(rt["meta"], body, engine_version)
            _atomic_write_text(rt["output_path"], text)
            old = old_docs.get(key)
            row = make_row(
                att,
                old=old,
                status="ok",
                error=None,
                source_path=rt["source_path"],
                source_size=rt["source_size"],
                source_mtime_ns=rt["source_mtime_ns"],
                output_rel=att["output_rel"],
                metadata_hash=rt["mhash"],
                page_count=rt["page_count"],
                ocr=ocr_label,
                duration=rt["duration"],
                chunks_done=rt["chunks_total"],
                chunks_total=rt["chunks_total"],
                engine=engine_version,
            )
            _state_upsert(state_con, row)
            state_con.commit()
            old_docs[key] = row
            rt["finalized"] = True
            shutil.rmtree(rt["chunk_dir"], ignore_errors=True)
            summary["extracted"] += 1
            if args.verbose:
                _log(
                    f"[{summary['extracted']}/{len(extraction_plans)}] ok "
                    f"{att['record']['citekey']} {rt['page_count']}p {ocr_label} "
                    f"{rt['duration']:.1f}s",
                    quiet=args.quiet,
                )

        for key in ready_complete:
            rt = doc_runtime[key]
            try:
                finalize_doc(rt)
            except Exception as exc:
                mark_doc_error(rt, f"{type(exc).__name__}: {exc}")

        summary["jobs"] = len(extraction_plans)
        if chunk_tasks:
            if not args.quiet:
                _log(
                    f"converting {len(extraction_plans)} PDF(s), "
                    f"{len(chunk_tasks)} chunk(s) with {min(args.jobs, len(chunk_tasks))} "
                    "persistent Docling worker(s)"
                )
            tasks_done = 0
            total_tasks = len(chunk_tasks)
            last_progress = 0
            pool = _DoclingPool(
                args,
                state_dir,
                lambda m: _log(m, quiet=args.quiet),
            )
            try:
                pool.start(min(int(args.jobs), len(chunk_tasks)))

                def on_result(task: dict, result: dict) -> None:
                    nonlocal tasks_done, last_progress
                    tasks_done += 1
                    key = task["att_key"]
                    rt = doc_runtime[key]
                    if result.get("ok"):
                        out_path = Path(task["out_path"])
                        try:
                            ok_file = out_path.exists() and out_path.stat().st_size > 0
                        except OSError:
                            ok_file = False
                        if not ok_file:
                            result = {
                                "ok": False,
                                "error": f"docling produced no chunk output for {task.get('chunk_index')}",
                            }
                    if result.get("ok"):
                        summary["chunks_converted"] += 1
                        if key in doc_errors:
                            if not args.verbose and not args.quiet and (
                                tasks_done == total_tasks
                                or tasks_done - last_progress >= 25
                            ):
                                _log(
                                    f"chunks {tasks_done}/{total_tasks} "
                                    f"docs={summary['extracted']} errors={summary['errors']}"
                                )
                                last_progress = tasks_done
                            return
                        rt["duration"] += float(result.get("elapsed") or 0.0)
                        rt["chunks_done"] = min(
                            rt["chunks_total"], rt["chunks_done"] + 1
                        )
                        old = old_docs.get(key)
                        if old is not None:
                            row = dict(old)
                            row["chunks_done"] = rt["chunks_done"]
                            row["chunks_total"] = rt["chunks_total"]
                            row["duration"] = rt["duration"]
                            row["updated_at"] = _now_iso()
                            try:
                                _state_upsert(state_con, row)
                                state_con.commit()
                                old_docs[key] = row
                            except Exception:
                                pass
                        if rt["chunks_done"] >= rt["chunks_total"]:
                            try:
                                finalize_doc(rt)
                            except Exception as exc:
                                mark_doc_error(
                                    rt, f"{type(exc).__name__}: {exc}"
                                )
                    else:
                        err = result.get("error") or "unknown docling error"
                        mark_doc_error(rt, err)
                    if not args.verbose and not args.quiet and (
                        tasks_done == total_tasks
                        or tasks_done - last_progress >= 25
                    ):
                        _log(
                            f"chunks {tasks_done}/{total_tasks} "
                            f"docs={summary['extracted']} errors={summary['errors']}"
                        )
                        last_progress = tasks_done

                pool.run(chunk_tasks, on_result)
            finally:
                pool.shutdown()

        # Remove state rows, outputs, and chunk caches for attachments gone from Zotero.
        current_keys = set(attachments_by_key)
        for att_key, row in list(old_docs.items()):
            if att_key not in current_keys:
                rel = old_output_rels.get(att_key) or row.get("output_rel")
                if rel and rel not in desired_outputs:
                    _safe_unlink(output_dir / rel)
                shutil.rmtree(state_dir / "chunks" / att_key, ignore_errors=True)
                state_con.execute(
                    "DELETE FROM docs WHERE attachment_key=?", (att_key,)
                )
                state_con.commit()
                del old_docs[att_key]
                summary["removed"] += 1

        # Remove old outputs when an attachment moved to a new citekey/path.
        for att in attachments:
            att_key = att["attachment_key"]
            old_rel = old_output_rels.get(att_key)
            if not old_rel:
                continue
            new_rel = att["output_rel"]
            if old_rel != new_rel and old_rel not in desired_outputs:
                if (output_dir / new_rel).exists():
                    _safe_unlink(output_dir / old_rel)

        # Clean up stale chunk directories; keep error/in-progress caches for resume.
        chunks_root = state_dir / "chunks"
        if chunks_root.exists():
            for d in chunks_root.iterdir():
                if not d.is_dir():
                    continue
                key = d.name
                st = old_docs.get(key)
                if key not in current_keys:
                    shutil.rmtree(d, ignore_errors=True)
                elif st and st.get("status") == "ok":
                    shutil.rmtree(d, ignore_errors=True)

        # Remove orphan generated Markdown files from papers/ (only ours).
        papers_dir = output_dir / "papers"
        for p in papers_dir.glob("*.md"):
            rel = p.relative_to(output_dir).as_posix()
            if rel in desired_outputs:
                continue
            try:
                with p.open("r", encoding="utf-8", errors="replace") as fh:
                    head = fh.read(600)
            except OSError:
                continue
            if f"generator: {GENERATOR}" in head or "md_engine_version:" in head:
                _safe_unlink(p)

        # Refresh index / bibliography / README.
        state_con_updated = _state_docs(state_con)
        bib_text = _build_library_bib(records, attachments, output_dir)
        _write_if_changed(output_dir / "library.bib", bib_text)
        index_text = _build_index_tsv(attachments, state_con_updated, output_dir)
        _write_if_changed(output_dir / "index.tsv", index_text)
        _write_if_changed(output_dir / "README.md", _output_readme())

        elapsed = time.monotonic() - run_start
        summary["elapsed"] = round(elapsed, 1)
        summary["finished_at"] = _now_iso()
        for key, value in (
            ("last_started", started_at),
            ("last_finished", summary["finished_at"]),
            ("last_summary", json.dumps(summary, sort_keys=True)),
            ("zotero_dir", str(zotero_dir)),
            ("output_dir", str(output_dir)),
            ("state_dir", str(state_dir)),
            ("engine_version", engine_version),
        ):
            state_con.execute(
                "INSERT OR REPLACE INTO meta(key,value) VALUES(?,?)", (key, value)
            )
        state_con.commit()
        leftover_err = state_con.execute(
            "SELECT attachment_key, error FROM docs WHERE status='error' ORDER BY attachment_key"
        ).fetchall()
        _log(
            "update complete: "
            f"extracted={summary['extracted']} metadata_updated={summary['metadata_updated']} "
            f"skipped={summary['skipped']} missing={summary['missing']} "
            f"errors={summary['errors']} removed={summary['removed']} "
            f"chunks_converted={summary['chunks_converted']} "
            f"chunks_cached={summary['chunks_cached']} "
            f"elapsed={elapsed:.1f}s",
            quiet=args.quiet,
        )
        if leftover_err and not args.quiet:
            _log(
                f"{len(leftover_err)} document(s) still have errors; "
                "run `zotero-md status` or re-run `zotero-md update` to retry"
            )
        return 0
    except Exception as exc:
        _log(f"FATAL: {type(exc).__name__}: {exc}", quiet=args.quiet)
        return 1
    finally:
        try:
            if snapshot_con is not None:
                snapshot_con.close()
        except Exception:
            pass
        if tmp_db_dir:
            shutil.rmtree(tmp_db_dir, ignore_errors=True)
        try:
            if state_con is not None:
                state_con.close()
        except Exception:
            pass
        try:
            fcntl.flock(lock_fh.fileno(), fcntl.LOCK_UN)
        except Exception:
            pass
        lock_fh.close()


def cmd_status(args: argparse.Namespace) -> int:
    state_dir = Path(args.state_dir).expanduser()
    output_dir = Path(args.output_dir).expanduser()
    db_path = state_dir / "state.sqlite"
    print(f"state_dir:  {state_dir}")
    print(f"output_dir: {output_dir}")
    if not db_path.exists():
        print("state database: not initialized (run `zotero-md update`)")
        return 0
    con = sqlite3.connect(str(db_path))
    con.row_factory = sqlite3.Row
    meta = {r["key"]: r["value"] for r in con.execute("SELECT key,value FROM meta")}
    print(f"last_finished: {meta.get('last_finished', 'never')}")
    print(f"engine_version: {meta.get('engine_version', '?')}")
    if meta.get("last_summary"):
        print(f"last_summary: {meta['last_summary']}")
    counts = con.execute(
        "SELECT status, COUNT(*) AS n FROM docs GROUP BY status ORDER BY status"
    ).fetchall()
    print("documents:")
    for row in counts:
        print(f"  {row['status']}: {row['n']}")
    total_pages = con.execute(
        "SELECT COALESCE(SUM(page_count),0) FROM docs WHERE status='ok'"
    ).fetchone()[0]
    print(f"  indexed_pages: {total_pages}")
    active = con.execute(
        "SELECT attachment_key, output_rel, chunks_done, chunks_total "
        "FROM docs WHERE status='in_progress' ORDER BY updated_at DESC LIMIT 10"
    ).fetchall()
    if active:
        print("in progress:")
        for row in active:
            print(
                f"  {row['attachment_key']}: {row['chunks_done']}/{row['chunks_total']} "
                f"chunks ({row['output_rel']})"
            )
    chunk_dir = state_dir / "chunks"
    if chunk_dir.exists():
        chunk_dirs = [d for d in chunk_dir.iterdir() if d.is_dir()]
        if chunk_dirs:
            chunk_bytes = sum(
                p.stat().st_size for d in chunk_dirs for p in d.glob("*") if p.is_file()
            )
            print(
                f"chunk_cache: {len(chunk_dirs)} doc(s), {chunk_bytes / (1024*1024):.1f} MiB "
                "(transient; removed after assembly)"
            )
    errors = con.execute(
        "SELECT attachment_key, error FROM docs WHERE status='error' ORDER BY attachment_key"
    ).fetchall()
    if errors:
        print(f"errors ({len(errors)}):")
        for row in errors[:20]:
            err = (row["error"] or "").splitlines()[0]
            print(f"  {row['attachment_key']}: {err}")
        if len(errors) > 20:
            print(f"  ... {len(errors) - 20} more")
    papers = list((output_dir / "papers").glob("*.md")) if (output_dir / "papers").exists() else []
    print(f"markdown_files: {len(papers)}")
    bib = output_dir / "library.bib"
    if bib.exists():
        print(f"library.bib: {bib.stat().st_size} bytes")
    idx = output_dir / "index.tsv"
    if idx.exists():
        print(f"index.tsv: {idx.stat().st_size} bytes")
    con.close()
    return 0


def cmd_doctor(args: argparse.Namespace) -> int:
    zotero_dir = Path(args.zotero_dir).expanduser()
    output_dir = Path(args.output_dir).expanduser()
    state_dir = Path(args.state_dir).expanduser()
    ok = True
    print(f"zotero_dir:  {zotero_dir} ({'ok' if (zotero_dir / 'zotero.sqlite').exists() else 'MISSING zotero.sqlite'})")
    print(f"output_dir:  {output_dir} ({'ok' if output_dir.exists() else 'absent'})")
    print(f"state_dir:   {state_dir} ({'ok' if state_dir.exists() else 'absent'})")
    try:
        import docling

        try:
            from importlib.metadata import version as _pkg_version

            dver = _pkg_version("docling")
        except Exception:
            dver = getattr(docling, "__version__", "?")
        print(f"docling:     {dver}")
    except Exception as exc:
        ok = False
        print(f"docling:     MISSING ({exc})")
    try:
        import pypdfium2

        print(f"pypdfium2:   {getattr(pypdfium2, '__version__', '?')}")
    except Exception as exc:
        ok = False
        print(f"pypdfium2:   MISSING ({exc})")
    tpath = shutil.which("tesseract")
    print(f"tesseract:   {tpath or 'MISSING'}")
    if tpath:
        try:
            proc = subprocess.run(
                ["tesseract", "--list-langs"],
                stdout=subprocess.PIPE,
                stderr=subprocess.STDOUT,
                text=True,
                timeout=15,
                check=False,
            )
            langs = set(proc.stdout.split())
        except Exception:
            langs = set()
        missing_langs = {"eng", "deu"} - langs
        if missing_langs:
            print(f"tesseract langs: missing {', '.join(sorted(missing_langs))}")
        else:
            print("tesseract langs: eng, deu, osd")
    else:
        ok = False
    worker = Path(__file__).resolve().with_name("zmd_docling_worker.py")
    print(f"worker:      {worker} ({'ok' if worker.exists() else 'MISSING'})")
    if not worker.exists():
        ok = False
    print(f"pipeline:    {PIPELINE_VERSION} ({ENGINE_NAME})")
    return 0 if ok else 1


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(
        prog="zotero-md",
        description="Differential Markdown mirror of a local Zotero library.",
    )
    sub = parser.add_subparsers(dest="command", required=True)
    up = sub.add_parser("update", help="update the Markdown mirror (differential)")
    up.add_argument("--zotero-dir", default=str(DEFAULT_ZOTERO_DIR))
    up.add_argument("--output-dir", default=str(DEFAULT_OUTPUT_DIR))
    up.add_argument("--state-dir", default=str(DEFAULT_STATE_DIR))
    up.add_argument(
        "--jobs",
        type=int,
        default=int(os.environ.get("ZOTERO_MD_JOBS", "2")),
        help="parallel persistent Docling worker subprocesses (default: 2, ~3 GB RAM each)",
    )
    up.add_argument(
        "--threads",
        type=int,
        default=int(os.environ.get("ZOTERO_MD_THREADS", "4")),
        help="CPU threads per Docling worker (default: 4)",
    )
    up.add_argument(
        "--chunk-pages",
        type=int,
        default=int(os.environ.get("ZOTERO_MD_CHUNK_PAGES", "20")),
        help="pages per resumable conversion chunk (default: 20)",
    )
    up.add_argument(
        "--formula-max-tokens",
        type=int,
        default=int(os.environ.get("ZOTERO_MD_FORMULA_MAX_TOKENS", "512")),
        help="max CodeFormulaV2 tokens per formula (default: 512)",
    )
    up.add_argument(
        "--ocr-lang",
        default=os.environ.get("ZOTERO_MD_OCR_LANG", "eng+deu"),
        help="Tesseract OCR languages (default: eng+deu)",
    )
    up.add_argument("--force", action="store_true", help="re-extract everything")
    up.add_argument("--limit", type=int, default=None, help="limit extraction jobs (testing)")
    up.add_argument(
        "--only",
        action="append",
        default=[],
        help="only update matching citekey/attachment key/file (repeatable; testing)",
    )
    up.add_argument("--no-ocr", action="store_true", help="disable Tesseract OCR")
    up.add_argument(
        "--no-formula",
        action="store_true",
        help="disable CodeFormulaV2 formula enrichment (testing/debugging)",
    )
    up.add_argument("--verbose", action="store_true")
    up.add_argument("--quiet", action="store_true")
    up.set_defaults(func=cmd_update)

    st = sub.add_parser("status", help="show mirror/update status")
    st.add_argument("--output-dir", default=str(DEFAULT_OUTPUT_DIR))
    st.add_argument("--state-dir", default=str(DEFAULT_STATE_DIR))
    st.set_defaults(func=cmd_status)

    doc = sub.add_parser("doctor", help="check local dependencies and paths")
    doc.add_argument("--zotero-dir", default=str(DEFAULT_ZOTERO_DIR))
    doc.add_argument("--output-dir", default=str(DEFAULT_OUTPUT_DIR))
    doc.add_argument("--state-dir", default=str(DEFAULT_STATE_DIR))
    doc.set_defaults(func=cmd_doctor)
    return parser


def main(argv: list[str] | None = None) -> int:
    parser = build_parser()
    args = parser.parse_args(argv)
    return int(args.func(args))


if __name__ == "__main__":
    sys.exit(main())
