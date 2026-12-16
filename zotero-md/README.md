# zotero-md

Local differential converter from the Zotero library at
`/mnt/d/val/note/zotero` to a high-quality Markdown mirror at
`/mnt/d/val/note/zotero-md`.

## What it produces

All searchable outputs live under `/mnt/d/val/note/zotero-md/data/`:

- `papers/<citekey>.md` — one Docling Markdown file per Zotero PDF
  attachment (YAML metadata frontmatter + layout-aware Markdown, LaTeX
  equations and Markdown tables). Extra PDFs for the same Zotero item get a
  `-<attachmentkey>` filename suffix.
- `library.bib` — BibTeX metadata for all bibliographic items.
- `index.tsv` — searchable TSV index of PDF Markdown files and metadata.
- `README.md` — short usage note in the generated mirror.

Updater state lives inside the mirror under `/mnt/d/val/note/zotero-md/state/`:
a small SQLite metadata database (`state.sqlite`), temporary per-document
chunk caches (`chunks/`, deleted after assembly), the update lock, and worker
logs. Full document bodies are not duplicated in state.

The mirror is refreshed by the `zotero-md` updater (installed at
`/home/dm5635/.local/bin/zotero-md`). OpenCode agents are allowed to search
and read the mirror, but the mirror is configured read-only for agents.

## Extraction pipeline

PDF conversion is entirely local and uses the Docling standard pipeline:

- layout detection and reading order;
- accurate TableFormer table structure reconstruction;
- Tesseract CLI OCR (`eng+deu` by default) with broken/rasterized text-layer
  replacement;
- CodeFormulaV2 local formula enrichment to LaTeX (`$$...$$`);
- heading hierarchy inference;
- image placeholders instead of embedded image blobs;
- Hugging Face offline environment variables so no network is used.

Persistent worker subprocesses load the models once and convert page-range
chunks in parallel. Each document is chunked (20 pages by default) into
`state/chunks/<attachmentkey>/`; completed chunks are kept across crashes, so
a large initial run can be resumed without repeating finished chunks. The
cache is removed after the final Markdown document is written and committed.

The Docling environment is `/home/dm5635/.local/share/uv/tools/docling/bin/python`;
the `zotero-md` wrapper runs this environment. Docling runs on CPU and formula
enrichment is slow: a full initial indexing run of the ~150k-page library can
take days. Differential later runs only process changed PDFs.

## Differential updates

State is stored in `/mnt/d/val/note/zotero-md/state` (override with
`--state-dir` or `ZOTERO_MD_STATE_DIR`). For every PDF attachment, the updater
records source size/mtime, pipeline/options fingerprint, metadata hash, page
count and per-document chunk progress. On `update`:

- unchanged PDFs with matching source fingerprint and pipeline/options
  fingerprint are skipped;
- changed/new PDFs are converted and atomically written;
- interrupted conversions resume from existing chunk files;
- metadata-only changes are re-composed from the existing generated Markdown
  body without rerunning Docling;
- removed Zotero attachments/output files/chunk caches are cleaned up;
- `library.bib`, `index.tsv`, and `README.md` are regenerated if changed.

A lock prevents concurrent updates (exit code 3 if busy). Every completed
document is committed immediately, so a long initial run is resumable and can
be monitored with `zotero-md status`.

## Commands

```sh
zotero-md update --quiet          # differential refresh
zotero-md update --only KEY       # refresh matching attachment/parent/citekey/file
zotero-md update --limit 5        # limit new/changed PDFs (testing)
zotero-md update --verbose        # per-document/chunk progress
zotero-md update --jobs 2 --threads 4       # Docling workers / threads
zotero-md update --chunk-pages 20           # resumable chunk size
zotero-md status                  # counts, pages, errors, chunk progress
zotero-md doctor                  # check paths and local tools/models
```

Other environment overrides: `ZOTERO_MD_ROOT`, `ZOTERO_MD_ZOTERO_DIR`,
`ZOTERO_MD_OUTPUT_DIR`/`ZOTERO_MD_DATA_DIR`, `ZOTERO_MD_STATE_DIR`,
`ZOTERO_MD_JOBS`, `ZOTERO_MD_THREADS`, `ZOTERO_MD_CHUNK_PAGES`,
`ZOTERO_MD_FORMULA_MAX_TOKENS`, `ZOTERO_MD_OCR_LANG`.

## Tests

```sh
cd /home/dm5635/conf/zotero-md
/home/dm5635/.local/share/uv/tools/docling/bin/python -m unittest discover -s tests -v
```

The tests use synthetic fixtures and local helper tests; they never modify the
real Zotero mirror or contact external servers.
