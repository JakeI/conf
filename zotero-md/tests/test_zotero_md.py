import argparse
import sqlite3
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT))

import zmd_docling_worker  # noqa: E402
import zotero_md  # noqa: E402


class MetadataTests(unittest.TestCase):
    def _record(self, item_id=1, key="ABCD1234", ckey="", title="A Title"):
        return {
            "item_id": item_id,
            "key": key,
            "citekey": "zotero-abcd1234",
            "type": "journalArticle",
            "item_type_id": 1,
            "fields": {
                "title": title,
                "date": "2020-05-01",
                "publicationTitle": "Journal of Tests",
                "DOI": "10.1000/test",
                "citationKey": ckey,
            },
            "creators": [
                {"type": "author", "first": "Ada", "last": "Lovelace"},
                {"type": "author", "first": "", "last": "Example Organization"},
            ],
            "tags": ["tag-b", "tag-a"],
            "collections": [],
        }

    def test_citekeys_fallback_and_case_insensitive_dedupe(self):
        records = {
            1: {"item_id": 1, "key": "AAAA1111", "fields": {"citationKey": "Smith20"}},
            2: {"item_id": 2, "key": "BBBB2222", "fields": {"citationKey": "smith20"}},
            3: {"item_id": 3, "key": "CCCC3333", "fields": {}},
        }
        zotero_md._assign_citekeys(records)
        self.assertEqual(records[1]["citekey"], "Smith20")
        self.assertEqual(records[2]["citekey"], "smith20-bbbb2222")
        self.assertEqual(records[3]["citekey"], "zotero-cccc3333")

    def test_output_paths_suffix_extra_pdfs(self):
        rec = self._record()
        attachments = [
            {
                "item_id": 10,
                "attachment_key": "ATTACH01",
                "record_item_id": 1,
                "record": rec,
            },
            {
                "item_id": 11,
                "attachment_key": "ATTACH02",
                "record_item_id": 1,
                "record": rec,
            },
        ]
        zotero_md._assign_output_paths(attachments)
        self.assertEqual(attachments[0]["output_rel"], "papers/zotero-abcd1234.md")
        self.assertEqual(
            attachments[1]["output_rel"], "papers/zotero-abcd1234-ATTACH02.md"
        )

    def test_compose_markdown_frontmatter_and_strip_body(self):
        meta = {
            "title": "A Title",
            "citekey": "lovelace20",
            "authors": ["Lovelace, Ada"],
            "year": "2020",
        }
        out = zotero_md._compose_markdown(meta, "Body text\n", "engine-1")
        self.assertTrue(out.startswith("---\n"))
        self.assertIn('title: "A Title"\n', out)
        self.assertIn('  - "Lovelace, Ada"\n', out)
        self.assertIn('md_engine: "docling-standard"\n', out)
        self.assertIn('md_engine_version: "engine-1"\n', out)
        self.assertIn('generator: "zotero-md"\n', out)
        self.assertTrue(out.endswith("---\n\nBody text\n"))
        self.assertEqual(zotero_md._markdown_body(out), "Body text\n")

    def test_bibtex_entry(self):
        rec = self._record()
        rec["citekey"] = "lovelace20"
        entry = zotero_md._bib_entry_for_record(rec, "papers/lovelace20.md")
        self.assertTrue(entry.startswith("@article{lovelace20,\n"))
        self.assertIn("title = {A Title}", entry)
        self.assertIn("author = {Lovelace, Ada and Example Organization}", entry)
        self.assertIn("journal = {Journal of Tests}", entry)
        self.assertIn("year = {2020}", entry)
        self.assertIn("keywords = {tag-a, tag-b}", entry)
        self.assertIn("file = {papers/lovelace20.md}", entry)

    def test_atomic_write_and_write_if_changed(self):
        with tempfile.TemporaryDirectory() as tmp:
            p = Path(tmp) / "sub" / "file.txt"
            zotero_md._atomic_write_text(p, "hello\n")
            self.assertEqual(p.read_text(), "hello\n")
            self.assertFalse(zotero_md._write_if_changed(p, "hello\n"))
            self.assertTrue(zotero_md._write_if_changed(p, "changed\n"))
            self.assertFalse(zotero_md._write_if_changed(p, "changed\n"))
            self.assertEqual(p.read_text(), "changed\n")


class StateAndChunkTests(unittest.TestCase):
    def _args(self):
        return argparse.Namespace(
            no_ocr=False,
            ocr_lang="eng+deu",
            no_formula=False,
            formula_max_tokens=512,
            chunk_pages=20,
        )

    def test_engine_fingerprint_changes_with_options(self):
        a = self._args()
        base = zotero_md._engine_fingerprint(a)
        self.assertIn(zotero_md.PIPELINE_VERSION, base)
        self.assertIn("formula_max_tokens=512", base)
        a.formula_max_tokens = 256
        self.assertNotEqual(base, zotero_md._engine_fingerprint(a))
        b = self._args()
        b.no_ocr = True
        self.assertNotEqual(base, zotero_md._engine_fingerprint(b))
        c = self._args()
        c.chunk_pages = 10
        self.assertNotEqual(base, zotero_md._engine_fingerprint(c))

    def test_chunk_ranges(self):
        self.assertEqual(zotero_md._chunk_ranges(0, 20), [(1, 0)])
        self.assertEqual(
            zotero_md._chunk_ranges(45, 20), [(1, 20), (21, 40), (41, 45)]
        )
        self.assertEqual(zotero_md._chunk_ranges(20, 20), [(1, 20)])
        self.assertEqual(zotero_md._chunk_ranges(1, 20), [(1, 1)])

    def test_state_schema_and_upsert(self):
        with tempfile.TemporaryDirectory() as tmp:
            state_dir = Path(tmp) / "state"
            con = zotero_md._state_connect(state_dir)
            row = {
                "attachment_key": "ATTACH01",
                "parent_key": "PARENT",
                "item_key": "PARENT",
                "source_path": "/tmp/x.pdf",
                "source_size": 10,
                "source_mtime_ns": 20,
                "engine_version": "eng",
                "status": "in_progress",
                "error": None,
                "output_rel": "papers/x.md",
                "metadata_hash": "hash",
                "page_count": 5,
                "ocr": "docling-standard+tesseract",
                "duration": 1.5,
                "chunks_done": 1,
                "chunks_total": 3,
                "updated_at": "now",
            }
            zotero_md._state_upsert(con, row)
            con.commit()
            got = zotero_md._state_docs(con)["ATTACH01"]
            self.assertEqual(got["chunks_done"], 1)
            self.assertEqual(got["chunks_total"], 3)
            self.assertEqual(got["status"], "in_progress")
            schema = con.execute(
                "SELECT value FROM meta WHERE key='schema_version'"
            ).fetchone()[0]
            self.assertEqual(schema, "2")
            con.close()

    def test_prepare_chunks_resume_and_invalidate(self):
        with tempfile.TemporaryDirectory() as tmp:
            state_dir = Path(tmp) / "state"
            kwargs = dict(
                source_path="/tmp/doc.pdf",
                source_size=123,
                source_mtime_ns=456,
                engine_version="e1",
                page_count=45,
                chunk_pages=20,
                force=False,
            )
            chunk_dir, paths, missing = zotero_md._prepare_chunks(
                state_dir, "KEY", **kwargs
            )
            self.assertEqual(len(paths), 3)
            self.assertEqual(len(missing), 3)
            self.assertTrue((chunk_dir / "chunk-meta.json").exists())
            # Simulate two finished chunks (including an atomic partial write).
            paths[0].write_text("chunk zero\n")
            paths[1].write_text("chunk one\n")
            _, paths2, missing2 = zotero_md._prepare_chunks(
                state_dir, "KEY", **kwargs
            )
            self.assertEqual(len(missing2), 1)
            self.assertEqual(missing2[0][0], 2)
            self.assertEqual(missing2[0][1], 41)
            # Source change resets the cache.
            changed = dict(kwargs, source_size=999)
            _, paths3, missing3 = zotero_md._prepare_chunks(
                state_dir, "KEY", **changed
            )
            self.assertEqual(len(missing3), 3)
            self.assertFalse(paths3[0].exists())
            # Force resets even if metadata matches.
            paths3[0].write_text("x\n")
            _, _, missing4 = zotero_md._prepare_chunks(
                state_dir, "KEY", **dict(changed, force=True)
            )
            self.assertEqual(len(missing4), 3)


class DoclingWorkerOptionsTests(unittest.TestCase):
    def test_pipeline_options_are_local_high_quality(self):
        opts = zmd_docling_worker.build_pipeline_options(
            threads=2, formula_max_tokens=256
        )
        self.assertTrue(opts.do_ocr)
        self.assertEqual(opts.ocr_options.lang, ["eng", "deu"])
        self.assertTrue(opts.ocr_options.replace_broken_text_layer)
        self.assertTrue(opts.do_table_structure)
        self.assertEqual(str(opts.table_structure_options.mode), "TableFormerMode.ACCURATE")
        self.assertTrue(opts.do_formula_enrichment)
        self.assertEqual(opts.code_formula_options.model_spec.max_new_tokens, 256)
        self.assertFalse(opts.generate_page_images)
        self.assertFalse(opts.generate_picture_images)
        self.assertTrue(opts.heading_hierarchy_options.enabled)


if __name__ == "__main__":
    unittest.main()
