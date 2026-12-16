"""Fast, purely local PDF -> Markdown extraction for zotero-md.

The extractor uses PyMuPDF for text/position extraction and reconstructs
headings, paragraphs, lists and a sensible reading order (including simple
two-column layouts).  Image-only pages are OCRed locally with Tesseract, or
with OCRmyPDF in a first pass for mostly-scanned documents.
"""

from __future__ import annotations

import os
import re
import shutil
import subprocess
import tempfile
import time
import unicodedata
from collections import Counter

import pymupdf

EXTRACTOR_VERSION = "zmd-pymupdf-tesseract-2"
OCR_LANG = os.environ.get("ZOTERO_MD_OCR_LANG", "eng+deu")
OCR_DPI = int(os.environ.get("ZOTERO_MD_OCR_DPI", "200"))
PAGE_MARKER = "<!-- page {n} -->"

_BULLET_RE = re.compile(r"^\s*[\u2022\u2023\u25cf\u25aa\u25e6\u2043\u2219\u00b7\u25e0]\s*(.+)$")
_NUMBERED_RE = re.compile(r"^\s*(\d{1,2}[.)])\s+(.+)$")
_PAGE_NUM_RE = re.compile(r"^(?:page\s*)?(?:\d{1,5}|[ivxlcdm]{1,8})\.?$", re.IGNORECASE)
_DIGITS_RE = re.compile(r"\d+")
_SPACE_RE = re.compile(r"[ \t\u00a0]+")


def _clean_text(text: str) -> str:
    text = unicodedata.normalize("NFKC", text)
    text = text.replace("\u00ad", "").replace("\u200b", "").replace("\ufeff", "")
    text = text.replace("\n", " ").replace("\r", " ")
    # Some PDF producers emit a space before a combining accent (e.g.
    # "Universite \u0301"), or put an umlaut/diacritic between a consonant and
    # the vowel it belongs to (e.g. "S \u0308oren" for "S\u00f6ren").
    text = re.sub(r"(?<=\S)[ \t\u00a0]+(?=[\u0300-\u036f])", "", text)
    text = re.sub(
        r"([A-Za-z])([\u0300-\u036f]+)([aeiouyAEIOUY])",
        lambda m: m.group(1) + m.group(3) + m.group(2),
        text,
    )
    text = unicodedata.normalize("NFKC", text)
    text = _SPACE_RE.sub(" ", text)
    text = "".join(ch for ch in text if ch == "\t" or ord(ch) >= 32)
    return text.strip()


def _normalize_key(text: str) -> str:
    text = _clean_text(text).lower()
    return _DIGITS_RE.sub("#", text)


def _is_page_number(text: str) -> bool:
    return bool(_PAGE_NUM_RE.match(text.strip()))


def _alnum_count(text: str) -> int:
    return sum(ch.isalnum() for ch in text)


def _detect_body_size(doc: pymupdf.Document) -> float:
    counts: Counter[float] = Counter()
    if doc.page_count <= 0:
        return 10.0
    if doc.page_count <= 5:
        pages = list(range(doc.page_count))
    else:
        pages = sorted({round(i * (doc.page_count - 1) / 4) for i in range(5)})
    for pno in pages:
        try:
            data = doc[pno].get_text("dict")
        except Exception:
            continue
        for block in data.get("blocks", []):
            if block.get("type") != 0:
                continue
            for line in block.get("lines", []):
                for span in line.get("spans", []):
                    txt = span.get("text", "").strip()
                    if not txt:
                        continue
                    size = round(float(span.get("size", 10.0)) * 2) / 2
                    if 4.0 <= size <= 40.0:
                        counts[size] += len(txt)
    if not counts:
        return 10.0
    return float(counts.most_common(1)[0][0])


def _detect_running_lines(doc: pymupdf.Document) -> tuple[set[str], float]:
    """Find short lines repeated in the top/bottom margin across pages."""
    if doc.page_count < 3:
        return set(), 0.075
    n = doc.page_count
    if n <= 8:
        pages = list(range(n))
    else:
        pages = sorted({round(i * (n - 1) / 7) for i in range(8)})
    counts: Counter[str] = Counter()
    for pno in pages:
        page = doc[pno]
        try:
            w, h = page.rect.width, page.rect.height
            for clip in (
                pymupdf.Rect(0, 0, w, h * 0.075),
                pymupdf.Rect(0, h * 0.925, w, h),
            ):
                txt = page.get_text("text", clip=clip)
                for line in txt.splitlines():
                    key = _normalize_key(line)
                    if 3 <= len(key) <= 100:
                        counts[key] += 1
        except Exception:
            continue
    threshold = max(2, int(len(pages) * 0.2))
    return {k for k, c in counts.items() if c >= threshold}, 0.075


def _span_line_text(line: dict) -> tuple[str, float, float, bool, pymupdf.Rect]:
    spans = line.get("spans", [])
    pieces: list[str] = []
    size_chars: Counter[float] = Counter()
    bold_chars = 0
    total_chars = 0
    prev_x1: float | None = None
    prev_size = 10.0
    for span in spans:
        txt = span.get("text", "")
        if not txt:
            continue
        # Invisible (alpha 0) text layers are common in OCRed PDFs (e.g.
        # Acrobat Capture) and are still valid searchable text.
        size = float(span.get("size", 10.0) or 10.0)
        bbox = span.get("bbox", [0, 0, 0, 0])
        x0 = float(bbox[0])
        if (
            prev_x1 is not None
            and pieces
            and not pieces[-1].endswith((" ", "\t", "\u00a0"))
            and txt
            and not txt.startswith((" ", "\t", "\u00a0"))
            and not unicodedata.combining(txt[0])
            and x0 - prev_x1 > max(0.35 * min(size, prev_size), 1.0)
            and (pieces[-1][-1:].isalnum() or txt[:1].isalnum())
        ):
            pieces.append(" ")
        pieces.append(txt)
        non_space = len(txt.strip())
        if non_space:
            size_chars[round(size * 2) / 2] += non_space
            total_chars += non_space
            if int(span.get("flags", 0)) & 16:
                bold_chars += non_space
        prev_x1 = float(bbox[2])
        prev_size = size
    text = _clean_text("".join(pieces))
    if not text or not total_chars:
        return "", 0.0, 0.0, False, pymupdf.Rect(line.get("bbox", (0, 0, 0, 0)))
    # Character-weighted median font size (more robust against super/subscripts).
    pairs = sorted(size_chars.items())
    half = total_chars / 2.0
    running = 0.0
    dom_size = pairs[-1][0]
    for size, count in pairs:
        running += count
        if running >= half:
            dom_size = size
            break
    max_size = max(size_chars.keys())
    bold = bold_chars / max(1, total_chars) >= 0.7
    bbox = pymupdf.Rect(line.get("bbox", (0, 0, 0, 0)))
    return text, dom_size, max_size, bold, bbox


def _extract_page_blocks(
    page: pymupdf.Page,
    body_size: float,
    running: set[str],
    margin: float,
) -> list[dict]:
    try:
        data = page.get_text("dict")
    except Exception:
        return []
    page_h = float(page.rect.height)
    top_zone = page_h * margin
    bottom_zone = page_h * (1.0 - margin)
    blocks: list[dict] = []
    for block in data.get("blocks", []):
        if block.get("type") != 0:
            continue
        lines: list[dict] = []
        for line in block.get("lines", []):
            text, size, max_size, bold, bbox = _span_line_text(line)
            if not text:
                continue
            if bbox.y1 <= top_zone or bbox.y0 >= bottom_zone:
                key = _normalize_key(text)
                if _is_page_number(text) or key in running:
                    continue
            lines.append(
                {
                    "text": text,
                    "size": size,
                    "max_size": max_size,
                    "bold": bold,
                    "bbox": bbox,
                }
            )
        if not lines:
            continue
        bbox = pymupdf.Rect(lines[0]["bbox"])
        for line in lines[1:]:
            bbox |= line["bbox"]
        all_text = " ".join(line["text"] for line in lines)
        char_count = max(1, len(all_text))
        dom_size = sum(l["size"] * len(l["text"]) for l in lines) / char_count
        max_size = max(l["max_size"] for l in lines)
        bold = sum(len(l["text"]) for l in lines if l["bold"]) / char_count >= 0.8
        heading = False
        level = 0
        looks_like_sentence = all_text.endswith((".", ";", ",", ":")) and len(all_text) > 120
        if len(all_text) <= 300 and len(lines) <= 4 and not looks_like_sentence:
            ratio = dom_size / max(body_size, 1.0)
            alpha = [ch for ch in all_text if ch.isalpha()]
            mostly_upper = bool(alpha) and sum(ch.isupper() for ch in alpha) / len(alpha) >= 0.75
            if ratio >= 1.45:
                heading, level = True, 1
            elif ratio >= 1.2:
                heading, level = True, 2
            elif ratio >= 1.15:
                heading, level = True, 3
            elif (
                bold
                and len(all_text) <= 140
                and len(lines) <= 3
                and alpha
                and sum(ch.isdigit() for ch in all_text) < len(all_text) * 0.3
            ):
                heading, level = True, 3
            elif (
                mostly_upper
                and len(all_text) <= 100
                and len(lines) <= 2
                and len(alpha) >= 4
            ):
                heading, level = True, 3
        blocks.append(
            {
                "lines": lines,
                "bbox": bbox,
                "text": all_text,
                "size": dom_size,
                "max_size": max_size,
                "bold": bold,
                "heading": heading,
                "level": level,
            }
        )
    return blocks


def _order_blocks(blocks: list[dict], page_width: float) -> list[dict]:
    if len(blocks) <= 1:
        return blocks
    width = max(page_width, 1.0)

    def is_full(b: dict) -> bool:
        bb = b["bbox"]
        return (bb.x1 - bb.x0) > width * 0.55 and bb.x0 < width * 0.25 and bb.x1 > width * 0.75

    full = [b for b in blocks if is_full(b)]
    narrow = [b for b in blocks if not is_full(b)]
    mid = width * 0.5
    left = [b for b in narrow if (b["bbox"].x0 + b["bbox"].x1) / 2 < mid]
    right = [b for b in narrow if (b["bbox"].x0 + b["bbox"].x1) / 2 >= mid]
    two_col = len(left) >= 2 and len(right) >= 2 and len(full) <= max(2, len(blocks) * 0.35)

    def ykey(b: dict) -> tuple[float, float]:
        bb = b["bbox"]
        return (round(bb.y0, 1), bb.x0)

    if not two_col:
        return sorted(blocks, key=ykey)

    full_sorted = sorted(full, key=ykey)
    narrow_sorted = sorted(narrow, key=ykey)
    ordered: list[dict] = []
    remaining = list(narrow_sorted)
    for f in full_sorted:
        f_mid = (f["bbox"].y0 + f["bbox"].y1) / 2
        before = [b for b in remaining if (b["bbox"].y0 + b["bbox"].y1) / 2 < f_mid - 1]
        remaining = [b for b in remaining if b not in before]
        lb = sorted([b for b in before if (b["bbox"].x0 + b["bbox"].x1) / 2 < mid], key=ykey)
        rb = sorted([b for b in before if (b["bbox"].x0 + b["bbox"].x1) / 2 >= mid], key=ykey)
        ordered.extend(lb)
        ordered.extend(rb)
        ordered.append(f)
    lb = sorted([b for b in remaining if (b["bbox"].x0 + b["bbox"].x1) / 2 < mid], key=ykey)
    rb = sorted([b for b in remaining if (b["bbox"].x0 + b["bbox"].x1) / 2 >= mid], key=ykey)
    ordered.extend(lb)
    ordered.extend(rb)
    return ordered


def _join_wrapped(parts: list[str]) -> str:
    if not parts:
        return ""
    out = parts[0]
    for nxt in parts[1:]:
        nxt = nxt.strip()
        if not nxt:
            continue
        if out.endswith(("-", "\u2010", "\u2011")):
            # Remove line-end hyphenation when it splits a word.
            if nxt[:1].islower() or nxt[:1].isdigit():
                out = out[:-1] + nxt
            else:
                out = out + nxt
        else:
            out = out + " " + nxt
    return _SPACE_RE.sub(" ", out).strip()


def _render_body_lines(lines: list[dict]) -> list[str]:
    paragraphs: list[str] = []
    current: list[str] = []
    current_kind = "para"
    prev_bbox: pymupdf.Rect | None = None
    prev_height = 0.0

    def flush() -> None:
        nonlocal current, current_kind
        if not current:
            return
        txt = _join_wrapped(current)
        if txt:
            if current_kind == "bullet":
                txt = "- " + txt
            paragraphs.append(txt)
        current = []
        current_kind = "para"

    for line in lines:
        txt = line["text"]
        bbox = line["bbox"]
        if prev_bbox is not None and current:
            gap = bbox.y0 - prev_bbox.y1
            if gap > max(6.0, prev_height * 0.9):
                flush()
        bullet = _BULLET_RE.match(txt)
        numbered = _NUMBERED_RE.match(txt)
        if bullet:
            flush()
            current_kind = "bullet"
            current.append(bullet.group(1).strip())
        elif numbered:
            # Keep genuine numbered list items distinct; formulas that happen
            # to start with a number are rare and still readable this way.
            flush()
            current_kind = "numbered"
            rest = numbered.group(2).strip()
            current.append(f"{numbered.group(1)} {rest}")
        else:
            if current_kind == "bullet":
                # Continuation of a bullet item.
                current.append(txt)
            elif current_kind == "numbered":
                current.append(txt)
            else:
                current.append(txt)
        prev_bbox = bbox
        prev_height = max(1.0, float(bbox.height))
    flush()
    return paragraphs


def _render_blocks(blocks: list[dict]) -> list[str]:
    chunks: list[str] = []
    for block in blocks:
        if block["heading"]:
            text = _SPACE_RE.sub(" ", " ".join(l["text"] for l in block["lines"])).strip()
            if not text:
                continue
            level = max(1, min(6, int(block["level"])))
            # Merge consecutive heading blocks (e.g. a title split over lines).
            if chunks and chunks[-1].startswith("#"):
                prev = chunks[-1]
                prev_level = len(prev) - len(prev.lstrip("#"))
                prev_text = prev.lstrip("#").strip()
                # Only merge if the previous chunk was the immediately preceding heading.
                if (
                    prev_level == level
                    and len(prev_text) + len(text) <= 240
                    and not prev_text.endswith((".", "!", "?", ";"))
                ):
                    chunks[-1] = "#" * level + " " + prev_text + " " + text
                    continue
            chunks.append("#" * level + " " + text)
        else:
            chunks.extend(_render_body_lines(block["lines"]))
    return chunks


def _ocr_text_to_markdown(raw: str) -> str:
    raw = raw.replace("\f", "\n").replace("\r", "\n")
    lines = [line.rstrip() for line in raw.split("\n")]
    # Strip obvious page numbers.
    while lines and not lines[0].strip():
        lines.pop(0)
    while lines and not lines[-1].strip():
        lines.pop()
    if not lines:
        return ""
    lines = [line for line in lines if not _is_page_number(line.strip())]
    # Tesseract normally separates paragraphs with blank lines. If it doesn't,
    # use short lines ending in punctuation as paragraph boundaries.
    has_blank = any(not line.strip() for line in lines)
    paragraphs: list[str] = []
    if has_blank:
        cur: list[str] = []
        for line in lines:
            s = _clean_text(line)
            if not s:
                if cur:
                    paragraphs.append(_join_wrapped(cur))
                    cur = []
            else:
                cur.append(s)
        if cur:
            paragraphs.append(_join_wrapped(cur))
    else:
        cur = []
        nonempty = [line.strip() for line in lines if line.strip()]
        max_len = max((len(l) for l in nonempty), default=0)
        for i, s in enumerate(nonempty):
            cur.append(_clean_text(s))
            nxt = nonempty[i + 1] if i + 1 < len(nonempty) else ""
            if (
                cur
                and s.endswith((".", "!", "?", ":", ";"))
                and len(s) < max_len * 0.75
                and nxt
                and (nxt[:1].isupper() or _BULLET_RE.match(nxt))
            ):
                paragraphs.append(_join_wrapped(cur))
                cur = []
        if cur:
            paragraphs.append(_join_wrapped(cur))
    out: list[str] = []
    for p in paragraphs:
        p = _SPACE_RE.sub(" ", p).strip()
        if not p:
            continue
        bullet = _BULLET_RE.match(p)
        if bullet:
            p = "- " + bullet.group(1).strip()
        out.append(p)
    return "\n\n".join(out)


def _ocr_page_tesseract(page: pymupdf.Page, timeout: int = 45) -> str:
    pix = page.get_pixmap(dpi=OCR_DPI, colorspace=pymupdf.csGRAY)
    png = pix.tobytes("png")
    cmd = ["tesseract", "stdin", "stdout", "-l", OCR_LANG, "--psm", "3"]
    # Avoid OpenMP oversubscription when many document workers OCR in parallel.
    env = dict(os.environ, OMP_THREAD_LIMIT="1", OMP_NUM_THREADS="1")
    try:
        proc = subprocess.run(
            cmd,
            input=png,
            stdout=subprocess.PIPE,
            stderr=subprocess.DEVNULL,
            timeout=timeout,
            check=False,
            env=env,
        )
    except (OSError, subprocess.TimeoutExpired):
        return ""
    if proc.returncode != 0:
        return ""
    return _ocr_text_to_markdown(proc.stdout.decode("utf-8", "replace"))


def _sample_looks_scanned(doc: pymupdf.Document) -> bool:
    if doc.page_count <= 0:
        return False
    n = doc.page_count
    if n <= 8:
        pages = list(range(n))
    else:
        pages = sorted({round(i * (n - 1) / 7) for i in range(8)})
    low = 0
    for pno in pages:
        try:
            txt = doc[pno].get_text("text")
        except Exception:
            txt = ""
        if _alnum_count(txt) < 20:
            low += 1
    return low >= max(1, int(len(pages) * 0.7))


def _batch_ocr_with_ocrmypdf(pdf_path: str) -> tuple[str | None, str | None]:
    if not shutil.which("ocrmypdf"):
        return None, None
    tmpdir = tempfile.mkdtemp(prefix="zmd-ocr-")
    out_pdf = os.path.join(tmpdir, "ocr.pdf")
    jobs = "2"
    cmd = [
        "ocrmypdf",
        "--skip-text",
        "--output-type",
        "pdf",
        "--optimize",
        "0",
        "--jobs",
        jobs,
        "-l",
        OCR_LANG,
        "--tesseract-timeout",
        "120",
        "--quiet",
        pdf_path,
        out_pdf,
    ]
    env = dict(os.environ, OMP_THREAD_LIMIT="1", OMP_NUM_THREADS="1")
    try:
        proc = subprocess.run(
            cmd,
            stdout=subprocess.DEVNULL,
            stderr=subprocess.PIPE,
            timeout=7200,
            check=False,
            env=env,
        )
    except (OSError, subprocess.TimeoutExpired):
        shutil.rmtree(tmpdir, ignore_errors=True)
        return None, None
    if proc.returncode != 0 or not os.path.exists(out_pdf) or os.path.getsize(out_pdf) == 0:
        shutil.rmtree(tmpdir, ignore_errors=True)
        return None, None
    return out_pdf, tmpdir


def _extract_document_markdown(
    doc: pymupdf.Document,
    *,
    ocr_enabled: bool,
    allow_page_ocr: bool,
) -> tuple[str, bool]:
    body_size = _detect_body_size(doc)
    running, margin = _detect_running_lines(doc)
    page_parts: list[str] = []
    ocr_used = False
    page_count = doc.page_count
    for pno in range(page_count):
        try:
            page = doc[pno]
        except Exception as exc:
            page_parts.append(f"{PAGE_MARKER.format(n=pno + 1)}\n\n[unreadable page: {exc}]")
            continue
        blocks = _extract_page_blocks(page, body_size, running, margin)
        blocks = _order_blocks(blocks, float(page.rect.width))
        chunks = _render_blocks(blocks)
        page_md = "\n\n".join(c for c in chunks if c).strip()
        if (
            ocr_enabled
            and allow_page_ocr
            and _alnum_count(page_md) < 5
        ):
            # OCR only pages that actually contain a large image (typically
            # scanned pages or figures); skip blank pages and tiny logos.
            try:
                page_area = max(1.0, float(page.rect.width * page.rect.height))
                image_area = 0.0
                for info in page.get_image_info():
                    rb = pymupdf.Rect(info.get("bbox", (0, 0, 0, 0)))
                    image_area += max(0.0, rb.get_area())
                large_image = image_area >= page_area * 0.2
            except Exception:
                try:
                    large_image = bool(page.get_images(full=True))
                except Exception:
                    large_image = False
            if large_image:
                ocr_md = _ocr_page_tesseract(page)
                if _alnum_count(ocr_md) > _alnum_count(page_md):
                    page_md = ocr_md
                    ocr_used = True
        if page_md:
            page_parts.append(f"{PAGE_MARKER.format(n=pno + 1)}\n\n{page_md}")
        else:
            page_parts.append(PAGE_MARKER.format(n=pno + 1))
    return "\n\n".join(page_parts).strip() + "\n", ocr_used


def extract_pdf_markdown(
    pdf_path: str,
    *,
    ocr: bool = True,
    use_ocrmypdf_batch: bool = True,
) -> dict:
    """Extract a PDF to Markdown.

    Returns a dict with keys: body, page_count, ocr, engine, elapsed.
    Raises on unreadable/corrupt/encrypted PDFs.
    """
    start = time.monotonic()
    doc = pymupdf.open(pdf_path)
    if doc.needs_pass:
        doc.close()
        raise RuntimeError("PDF is encrypted/password protected")
    page_count = doc.page_count
    ocr_label = "none"
    tempdir: str | None = None
    work_doc = doc
    try:
        if ocr and use_ocrmypdf_batch and _sample_looks_scanned(doc):
            out_pdf, tempdir = _batch_ocr_with_ocrmypdf(pdf_path)
            if out_pdf:
                try:
                    work_doc = pymupdf.open(out_pdf)
                    ocr_label = "ocrmypdf+tesseract"
                except Exception:
                    work_doc = doc
        body, page_ocr = _extract_document_markdown(
            work_doc,
            ocr_enabled=ocr,
            allow_page_ocr=ocr,
        )
        if page_ocr:
            ocr_label = "tesseract" if ocr_label == "none" else ocr_label + "+page-tesseract"
        return {
            "body": body,
            "page_count": page_count,
            "ocr": ocr_label,
            "engine": EXTRACTOR_VERSION,
            "elapsed": time.monotonic() - start,
        }
    finally:
        try:
            if work_doc is not doc:
                work_doc.close()
        except Exception:
            pass
        try:
            doc.close()
        except Exception:
            pass
        if tempdir:
            shutil.rmtree(tempdir, ignore_errors=True)
