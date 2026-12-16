#!/usr/bin/env python3
"""Persistent local Docling worker for zotero-md.

The worker is started as a subprocess by zotero_md.py.  It loads the Docling
standard pipeline (layout, accurate TableFormer tables, Tesseract CLI OCR with
broken-text-layer replacement, CodeFormulaV2 formula enrichment and heading
hierarchy) once, then converts page-range chunks sent as JSON lines on stdin.

Protocol (one JSON object per line):
  worker -> main: {"type": "ready", "pid": ...}
  main -> worker: {"id": 1, "pdf": "...", "first": 1, "last": 20, "out": "..."}
  worker -> main: {"type": "result", "id": 1, "ok": true, "chars": ...,
                   "pages": ..., "elapsed": ...}
                 or {"type": "result", "id": 1, "ok": false, "error": "..."}
  main -> worker: {"cmd": "quit"}

All Docling/tqdm/logging output is redirected to stderr so stdout carries only
protocol messages.  The worker never accesses the network: HF offline env vars
are set here as well as by the parent.
"""

from __future__ import annotations

import argparse
import json
import os
import sys
import time
import traceback
from pathlib import Path

PIPELINE_VERSION = "docling-standard-v1"


def build_pipeline_options(
    *,
    threads: int = 4,
    do_ocr: bool = True,
    ocr_lang: str = "eng+deu",
    do_formula: bool = True,
    formula_max_tokens: int = 512,
):
    """Build Docling PdfPipelineOptions for the local high-quality pipeline."""
    from docling.datamodel.accelerator_options import AcceleratorOptions
    from docling.datamodel.pipeline_options import (
        PdfPipelineOptions,
        TableFormerMode,
        TableStructureOptions,
        TesseractCliOcrOptions,
    )

    opts = PdfPipelineOptions()
    opts.accelerator_options = AcceleratorOptions(
        num_threads=max(1, int(threads)), device="cpu"
    )
    opts.do_ocr = bool(do_ocr)
    if do_ocr:
        langs = [x.strip() for x in (ocr_lang or "eng+deu").replace("+", ",").split(",") if x.strip()]
        opts.ocr_options = TesseractCliOcrOptions(
            lang=langs or ["eng", "deu"],
            replace_broken_text_layer=True,
            # Force full page OCR is not needed: Docling runs OCR on rasterized
            # pages and replaces broken text layers; normal digital pages stay
            # with their original text layer.
            force_full_page_ocr=False,
        )
    opts.do_table_structure = True
    opts.table_structure_options = TableStructureOptions(
        do_cell_matching=True,
        mode=TableFormerMode.ACCURATE,
    )
    opts.do_formula_enrichment = bool(do_formula)
    if do_formula:
        opts.code_formula_options = opts.code_formula_options.model_copy(
            update={
                "model_spec": opts.code_formula_options.model_spec.model_copy(
                    update={"max_new_tokens": max(32, int(formula_max_tokens))}
                )
            }
        )
    # Keep Markdown searchable and compact: images become placeholders rather
    # than large base64 blobs.
    opts.generate_page_images = False
    opts.generate_picture_images = False
    opts.use_reading_order_separators = True
    opts.heading_hierarchy_options.enabled = True
    return opts


def load_converter(
    *,
    threads: int = 4,
    do_ocr: bool = True,
    ocr_lang: str = "eng+deu",
    do_formula: bool = True,
    formula_max_tokens: int = 512,
):
    from docling.document_converter import DocumentConverter, PdfFormatOption
    from docling.datamodel.base_models import InputFormat

    opts = build_pipeline_options(
        threads=threads,
        do_ocr=do_ocr,
        ocr_lang=ocr_lang,
        do_formula=do_formula,
        formula_max_tokens=formula_max_tokens,
    )
    return DocumentConverter(
        format_options={InputFormat.PDF: PdfFormatOption(pipeline_options=opts)}
    )


def _write_atomic(path: Path, text: str) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    tmp = path.with_name(f".{path.name}.tmp-{os.getpid()}")
    try:
        with open(tmp, "w", encoding="utf-8", newline="\n") as fh:
            fh.write(text)
            fh.flush()
            os.fsync(fh.fileno())
        try:
            os.replace(tmp, path)
        except OSError:
            try:
                if path.exists():
                    path.unlink()
            except OSError:
                pass
            os.rename(tmp, path)
    finally:
        try:
            if tmp.exists():
                tmp.unlink()
        except OSError:
            pass


def _convert_chunk(converter, req: dict) -> dict:
    from docling.datamodel.base_models import ConversionStatus

    first = int(req.get("first") or 1)
    last = int(req.get("last") or 0)
    pdf = str(req["pdf"])
    out = Path(req["out"])
    t0 = time.monotonic()
    kwargs = {}
    if first > 1 or last >= first:
        kwargs["page_range"] = (first, last if last >= first else first)
    res = converter.convert(pdf, raises_on_error=False, **kwargs)
    status = getattr(res, "status", None)
    if status is not None:
        try:
            if status == ConversionStatus.FAILURE or status == ConversionStatus.SKIPPED:
                raise RuntimeError(f"docling conversion status {status}")
        except AttributeError:
            pass
        if "FAIL" in str(status).upper():
            raise RuntimeError(f"docling conversion status {status}")
    doc = res.document
    md = doc.export_to_markdown(image_mode="placeholder")
    if not isinstance(md, str):
        md = str(md or "")
    md = md.strip() + "\n"
    _write_atomic(out, md)
    return {
        "ok": True,
        "chars": len(md),
        "pages": len(getattr(doc, "pages", []) or []),
        "status": str(status) if status is not None else None,
        "elapsed": time.monotonic() - t0,
    }


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="zotero-md Docling worker")
    parser.add_argument("--threads", type=int, default=4)
    parser.add_argument("--ocr-lang", default="eng+deu")
    parser.add_argument("--formula-max-tokens", type=int, default=512)
    parser.add_argument("--no-ocr", action="store_true")
    parser.add_argument("--no-formula", action="store_true")
    args = parser.parse_args(argv)

    # Enforce local-only model loading.
    os.environ.setdefault("HF_HUB_OFFLINE", "1")
    os.environ.setdefault("TRANSFORMERS_OFFLINE", "1")
    os.environ.setdefault("HF_DATASETS_OFFLINE", "1")

    # Reserve original stdout for the protocol and send everything else to stderr.
    protocol_fd = os.dup(1)
    protocol = os.fdopen(protocol_fd, "w", encoding="utf-8", buffering=1)
    os.dup2(2, 1)
    sys.stdout = sys.stderr

    def send(obj: dict) -> None:
        protocol.write(json.dumps(obj, ensure_ascii=False) + "\n")
        protocol.flush()

    try:
        converter = load_converter(
            threads=args.threads,
            do_ocr=not args.no_ocr,
            ocr_lang=args.ocr_lang,
            do_formula=not args.no_formula,
            formula_max_tokens=args.formula_max_tokens,
        )
        send({"type": "ready", "pid": os.getpid(), "pipeline": PIPELINE_VERSION})
    except Exception as exc:
        send(
            {
                "type": "fatal",
                "error": f"{type(exc).__name__}: {exc}\n{traceback.format_exc(limit=8)}",
            }
        )
        return 1

    for line in sys.stdin:
        line = line.strip()
        if not line:
            continue
        try:
            req = json.loads(line)
        except Exception as exc:
            send({"type": "result", "id": None, "ok": False, "error": f"bad request: {exc}"})
            continue
        if req.get("cmd") == "quit":
            break
        req_id = req.get("id")
        try:
            result = _convert_chunk(converter, req)
            result.update({"type": "result", "id": req_id})
            send(result)
        except Exception as exc:
            send(
                {
                    "type": "result",
                    "id": req_id,
                    "ok": False,
                    "error": f"{type(exc).__name__}: {exc}\n{traceback.format_exc(limit=10)}",
                }
            )
    try:
        protocol.close()
    except Exception:
        pass
    return 0


if __name__ == "__main__":
    sys.exit(main())
