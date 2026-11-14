#!/usr/bin/env python3
"""kitty_parser_unit.py — unit tests for the independent kitty decoder.

These are pure, fast, offline tests (no nvim, no pty): the decoder in
kitty_terminal.KittyTerminal is fed synthetic byte streams — including the
exact frame shapes mathpreview.lua emits — and its *semantics* are asserted:

* chunked f=100 payload joining + real PNG validation (signature/IHDR/CRC/IDAT
  plus full zlib decompression of the IDAT stream incl. Adler-32)
* a=p without p= creates an ADDITIONAL placement; explicit p= replaces
* a=p,d=A (an invalid frame shape; nothing emits it today) is rejected and
  must not delete anything
* delete semantics exactly per the kitty spec (deleting-images):
  - a=d with NO d key is valid: deletes all visible placements, data kept
  - d=i,i=ID deletes all placements of the image; d=i,i=ID,p=PID exactly one
    placement (the production form); lowercase keeps data, uppercase frees it
  - d=p/P targets CELL x/y coordinates (NOT a placement id)
  - d=c/q/x/y/z/r/n selectors; d=f/F is valid-but-not-emulated (recorded in
    `unsupported`, never an error)
  - any delete aborts an in-flight chunked upload
* plain OSC/DCS (incl. zellij session metadata) is never counted as graphics
* the parser is robust to arbitrary stream fragment boundaries
* query responses are produced in byte-stream order

Run:  python3 vim/tests/kitty_parser_unit.py [-v]
"""

from __future__ import annotations

import base64
import os
import sys
import unittest
import zlib

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))

import kitty_terminal as kt
from kitty_terminal import (  # noqa: E402
    KittyTerminal,
    PngError,
    decode_stream,
    make_png,
    make_corrupt_png,
    make_png_noidat,
    parse_png,
    png_dims,
)

ESC = b"\x1b"
ST = b"\x1b\\"
CELL_W, CELL_H = kt.CELL_W, kt.CELL_H


def gcmd(params: str, payload: str = "") -> bytes:
    """The exact frame shape mathpreview emits: ESC _ G<params>;<payload> ST."""
    return ESC + b"_G" + params.encode() + b";" + payload.encode() + ST


def chunked_transmit(image_id: int, png: bytes, chunk=4096) -> bytes:
    """Mimic M.transmit(): base64 payload split into m=1/m=0 chunks."""
    enc = base64.b64encode(png).decode()
    n = max(1, (len(enc) + chunk - 1) // chunk)
    out = b""
    for i in range(1, n + 1):
        piece = enc[(i - 1) * chunk:i * chunk]
        more = 1 if i < n else 0
        if i == 1:
            out += gcmd("a=t,f=100,i=%d,q=1,m=%d" % (image_id, more), piece)
        else:
            out += gcmd("q=1,m=%d" % more, piece)
    return out


def place(image_id: int, row: int, col: int, extra="") -> bytes:
    """Mimic M._place_seq(): CUP to (row,col), place, CUP back."""
    return (b"\x1b[%d;%dH" % (row, col)
            + gcmd("a=p,i=%d,q=1,C=1,X=0,Y=0%s" % (image_id, extra))
            + b"\x1b[2;1H")


class Base(unittest.TestCase):
    def term(self, data: bytes) -> KittyTerminal:
        return decode_stream(data)

    def expect_no_errors(self, t):
        self.assertEqual(t.errors, [], "unexpected decoder errors")


class TestPngValidation(Base):
    def test_fixture_png_is_valid(self):
        info = parse_png(make_png(30, 30))
        self.assertEqual((info["width"], info["height"]), (30, 30))
        self.assertTrue(info["has_idat"])
        self.assertGreater(info["raw_bytes"], 0)   # fully decompressed

    def test_rejects_bad_signature(self):
        with self.assertRaises(PngError):
            parse_png(make_corrupt_png(make_png(8, 8), "sig"))

    def test_rejects_bad_crc(self):
        with self.assertRaises(PngError):
            parse_png(make_corrupt_png(make_png(8, 8), "crc"))

    def test_rejects_corrupt_idat_zlib_stream(self):
        """CRC kept valid, zlib stream broken -> only full decompression
        (Adler-32 / deflate) can catch this; CRC checks alone would pass."""
        with self.assertRaises(PngError):
            parse_png(make_corrupt_png(make_png(8, 8), "zlib"))

    def test_rejects_truncated(self):
        with self.assertRaises(PngError):
            parse_png(make_corrupt_png(make_png(8, 8), "trunc"))

    def test_rejects_missing_idat(self):
        with self.assertRaises(PngError):
            parse_png(make_png_noidat(8, 8))

    def test_png_dims_helper(self):
        self.assertEqual(png_dims(make_png(12, 5)), (12, 5))
        self.assertIsNone(png_dims(b"not a png"))


class TestTransmit(Base):
    def test_chunked_f100_joins_and_validates(self):
        png = make_png(64, 9)
        t = self.term(chunked_transmit(101, png) + place(101, 3, 4))
        self.assertEqual(list(t.images), [101])
        self.assertEqual(t.image_dims(101), (64, 9))
        self.expect_no_errors(t)

    def test_single_chunk_transmit(self):
        png = make_png(10, 10)
        enc = base64.b64encode(png).decode()
        t = self.term(gcmd("a=t,f=100,i=5,q=1", enc))
        self.assertEqual(t.image_dims(5), (10, 10))
        self.expect_no_errors(t)

    def test_corrupt_base64_rejected(self):
        png = make_png(8, 8)
        enc = base64.b64encode(png).decode()
        bad = enc[:6] + "!" + enc[7:]          # '!' is not base64 alphabet
        t = self.term(gcmd("a=t,f=100,i=9,q=1", bad))
        self.assertEqual(t.images, {})
        self.assertTrue(t.has_error("corrupt base64"))

    def test_corrupt_png_rejected(self):
        enc = base64.b64encode(make_corrupt_png(make_png(8, 8), "crc")).decode()
        t = self.term(gcmd("a=t,f=100,i=9,q=1", enc))
        self.assertEqual(t.images, {})
        self.assertTrue(t.has_error("invalid PNG"))

    def test_png_without_idat_rejected(self):
        enc = base64.b64encode(make_png_noidat(8, 8)).decode()
        t = self.term(gcmd("a=t,f=100,i=9,q=1", enc))
        self.assertEqual(t.images, {})
        self.assertTrue(t.has_error("invalid PNG"))

    def test_interrupted_chunked_transmit_fails(self):
        png = make_png(40, 40)
        enc = base64.b64encode(png).decode()
        half = len(enc) // 2
        stream = (gcmd("a=t,f=100,i=11,q=1,m=1", enc[:half])
                  # a new transmit interrupts the pending one
                  + chunked_transmit(12, make_png(5, 5)))
        t = self.term(stream)
        self.assertNotIn(11, t.images)          # partial data never materialises
        self.assertEqual(t.image_dims(12), (5, 5))
        self.assertTrue(t.has_error("interrupted chunked transmission"))

    def test_continuation_without_open_transmission_fails(self):
        t = self.term(gcmd("q=1,m=1", "AAAA"))
        self.assertEqual(t.images, {})
        self.assertTrue(t.has_error("continuation chunk"))

    def test_placement_of_unknown_image_rejected(self):
        t = self.term(place(4242, 3, 3))
        self.assertEqual(t.placements, {})
        self.assertTrue(t.has_error("unknown image id"))
        self.assertEqual(t.max_visible, 0)


class TestPlacement(Base):
    def test_place_at_cursor_cell_with_offsets(self):
        png = make_png(10, 10)
        stream = chunked_transmit(1, png)
        stream += b"\x1b[9;33H" + gcmd("a=p,i=1,q=1,C=1,X=5,Y=11")
        t = self.term(stream)
        p = t.placements_list()[0]
        self.assertEqual((p.row, p.col), (9, 33))
        self.assertEqual((p.x_off, p.y_off), (5, 11))
        self.assertEqual((p.px_x, p.px_y),
                         ((33 - 1) * CELL_W + 5, (9 - 1) * CELL_H + 11))

    def test_missing_p_creates_additional_placements(self):
        png = make_png(10, 10)
        stream = chunked_transmit(1, png)
        stream += place(1, 2, 2) + place(1, 5, 5) + place(1, 8, 8)
        t = self.term(stream)
        pls = t.placements_list()
        self.assertEqual(len(pls), 3)
        self.assertEqual([p.placement_id for p in pls], [1, 2, 3])
        self.assertEqual([(p.row, p.col) for p in pls], [(2, 2), (5, 5), (8, 8)])
        self.assertEqual(t.max_visible, 3)

    def test_stable_p_replaces(self):
        png = make_png(10, 10)
        stream = chunked_transmit(1, png)
        # p absent -> additional placement (p=1); explicit p=7 twice -> one
        stream += place(1, 2, 2) + b"\x1b[5;5H" + gcmd("a=p,i=1,p=7,q=1")
        stream += b"\x1b[9;9H" + gcmd("a=p,i=1,p=7,q=1")   # same p again
        t = self.term(stream)
        pls = t.placements_list()
        self.assertEqual([p.placement_id for p in pls], [1, 7])
        self.assertEqual(pls[1].placement_id, 7)
        self.assertEqual((pls[1].row, pls[1].col), (9, 9))
        self.assertEqual(t.max_visible, 2)

    def test_invalid_placement_with_d_selector_rejected(self):
        """a=p,d=A is invalid per spec (d is a delete selector, valid only
        with a=d); the frame must be rejected and must NOT delete existing
        placements."""
        png = make_png(10, 10)
        stream = (chunked_transmit(1, png) + place(1, 2, 2)
                  + gcmd("a=p,d=A,q=1"))
        t = self.term(stream)
        self.assertEqual(len(t.placements), 1)       # untouched
        self.assertTrue(t.has_error("a=p must not carry a d selector"))
        self.assertEqual(t.max_visible, 1)

    def test_c_r_cell_scaling_recorded(self):
        png = make_png(10, 10)
        stream = chunked_transmit(1, png) + place(1, 2, 2, ",c=25,r=13")
        t = self.term(stream)
        p = t.placements_list()[0]
        self.assertEqual((p.c, p.r), (25, 13))

    def test_negative_offsets_rejected(self):
        png = make_png(10, 10)
        stream = chunked_transmit(1, png) + b"\x1b[2;2H" + gcmd("a=p,i=1,X=-3")
        t = self.term(stream)
        self.assertEqual(t.placements, {})
        self.assertTrue(t.has_error("negative"))


class TestDeleteSemantics(Base):
    """Delete semantics exactly per the kitty spec (deleting-images)."""

    def setup_two_images(self):
        # image 1 (10x10 px -> 1x1 cell) placed at (2,2);
        # image 2 (20x20 px -> 2x1 cells at 12x23) placed at (3,3)
        png1, png2 = make_png(10, 10), make_png(20, 20)
        return (chunked_transmit(1, png1) + place(1, 2, 2)
                + chunked_transmit(2, png2) + place(2, 3, 3))

    def test_delete_all(self):
        t = self.term(self.setup_two_images() + gcmd("a=d,d=A,q=1"))
        self.assertEqual(t.images, {})
        self.assertEqual(t.placements, {})
        self.expect_no_errors(t)

    def test_delete_without_d_key_is_valid_default(self):
        """a=d with NO d key deletes all visible placements (data kept) —
        valid per spec, NOT an error."""
        t = self.term(self.setup_two_images() + gcmd("a=d,q=1"))
        self.assertEqual(t.placements, {})
        self.assertEqual(set(t.images), {1, 2})      # data kept
        self.expect_no_errors(t)

    def test_lowercase_d_i_keeps_data(self):
        t = self.term(self.setup_two_images() + gcmd("a=d,d=i,i=1,q=1"))
        self.assertNotIn(1, [k[0] for k in t.placements])
        self.assertIn(1, t.images)               # lowercase keeps image data
        self.assertIn(2, [k[0] for k in t.placements])
        self.assertIn(2, t.images)
        self.expect_no_errors(t)

    def test_uppercase_d_I_frees_data(self):
        t = self.term(self.setup_two_images() + gcmd("a=d,d=I,i=1,q=1"))
        self.assertNotIn(1, [k[0] for k in t.placements])
        self.assertNotIn(1, t.images)            # uppercase frees data
        self.assertIn(2, t.images)
        self.assertIn(2, [k[0] for k in t.placements])

    def test_uppercase_d_I_frees_data_without_placements(self):
        """d=I names the IMAGE: uppercase frees its stored data even when
        the image already has no placements (data was kept by a prior
        lowercase delete)."""
        t = self.term(self.setup_two_images() + gcmd("a=d,d=i,i=1,q=1")
                      + gcmd("a=d,d=I,i=1,q=1"))
        self.assertNotIn(1, t.images)            # data freed this time
        self.assertIn(2, t.images)
        self.expect_no_errors(t)

    def test_production_form_d_i_with_placement_id(self):
        """a=d,d=i,i=ID,p=PID deletes exactly one placement (the shape the
        production module emits)."""
        png = make_png(10, 10)
        stream = chunked_transmit(1, png) + place(1, 2, 2) + place(1, 4, 4)
        t = self.term(stream + gcmd("a=d,d=i,i=1,p=1,q=1"))
        self.assertEqual([p.placement_id for p in t.placements_list()], [2])
        self.assertIn(1, t.images)               # lowercase keeps data
        self.expect_no_errors(t)

    def test_per_id_delete_preserves_unrelated_image(self):
        t = self.term(self.setup_two_images() + gcmd("a=d,d=I,i=2,q=1"))
        self.assertIn(1, t.images)
        self.assertIn((1, 1), t.placements)
        self.assertNotIn(2, t.images)
        self.assertEqual(t.placements_list()[0].image_id, 1)
        self.expect_no_errors(t)

    def test_d_p_targets_cell_not_placement_id(self):
        """d=p/P is a CELL selector (x=/y= cursor position), not a
        placement-id selector."""
        png = make_png(10, 10)
        stream = chunked_transmit(1, png) + place(1, 2, 2) + place(1, 5, 5)
        t = self.term(stream + gcmd("a=d,d=p,x=5,y=5,q=1"))
        self.assertEqual([p.placement_id for p in t.placements_list()], [1])
        self.assertEqual(t.placements_list()[0].placement_id, 1)  # id 1 kept
        self.assertIn(1, t.images)               # lowercase keeps data
        self.expect_no_errors(t)

    def test_d_p_covers_full_cell_span(self):
        """A placement spanning multiple cells is deleted when any of its
        cells intersects the selector cell (image 2 spans cols 3-4)."""
        t = self.term(self.setup_two_images()
                      + gcmd("a=d,d=p,x=4,y=3,q=1"))   # col 4, row 3
        self.assertNotIn(2, [k[0] for k in t.placements])   # span hit
        self.assertIn((1, 1), t.placements)                 # untouched
        self.expect_no_errors(t)

    def test_d_P_frees_data_of_orphaned_images(self):
        """Uppercase cell-delete additionally frees the data of every image
        left without a placement."""
        t = self.term(self.setup_two_images()
                      + gcmd("a=d,d=P,x=2,y=2,q=1"))   # cell of image 1
        self.assertNotIn((1, 1), t.placements)
        self.assertNotIn(1, t.images)            # orphaned -> data freed
        self.assertIn((2, 2), t.placements)
        self.assertIn(2, t.images)               # still placed -> kept
        self.expect_no_errors(t)

    def test_d_p_requires_cell(self):
        t = self.term(self.setup_two_images() + gcmd("a=d,d=p,q=1"))
        self.assertEqual(len(t.placements), 2)   # untouched
        self.assertTrue(t.has_error("requires x= and y="))

    def test_d_c_current_cursor_cell(self):
        stream = self.setup_two_images() + b"\x1b[3;3H" + gcmd("a=d,d=c,q=1")
        t = self.term(stream)
        self.assertNotIn((2, 2), t.placements)   # image 2 was at (3,3)
        self.assertIn((1, 1), t.placements)
        self.expect_no_errors(t)

    def test_d_x_column(self):
        t = self.term(self.setup_two_images() + gcmd("a=d,d=x,x=2,q=1"))
        self.assertNotIn((1, 1), t.placements)   # image 1 at col 2
        self.assertIn((2, 2), t.placements)      # image 2 at col 3
        self.assertIn(1, t.images)               # lowercase keeps data
        self.expect_no_errors(t)

    def test_d_y_row(self):
        t = self.term(self.setup_two_images() + gcmd("a=d,d=y,y=3,q=1"))
        self.assertIn((1, 1), t.placements)
        self.assertNotIn((2, 1), t.placements)   # image 2 at row 3
        self.expect_no_errors(t)

    def test_d_z_z_index(self):
        png = make_png(10, 10)
        stream = (chunked_transmit(1, png) + place(1, 2, 2, ",z=5")
                  + place(1, 3, 3))
        t = self.term(stream + gcmd("a=d,d=z,z=5,q=1"))
        self.assertEqual(len(t.placements), 1)
        self.assertEqual(t.placements_list()[0].z, 0)
        self.assertEqual(t.placements_list()[0].row, 3)
        self.expect_no_errors(t)

    def test_d_q_cell_restricted_to_z(self):
        png = make_png(10, 10)
        stream = (chunked_transmit(1, png) + place(1, 2, 2, ",z=5")
                  + place(1, 2, 2, ",z=1"))
        t = self.term(stream + gcmd("a=d,d=q,x=2,y=2,z=5,q=1"))
        self.assertEqual(len(t.placements), 1)
        self.assertEqual(t.placements_list()[0].z, 1)
        self.expect_no_errors(t)

    def test_d_r_id_range(self):
        t = self.term(self.setup_two_images() + gcmd("a=d,d=r,x=1,y=1,q=1"))
        self.assertEqual(t.placements_list()[0].image_id, 2)
        self.assertIn(2, t.images)
        self.assertIn(1, t.images)               # lowercase keeps data
        self.expect_no_errors(t)

    def test_d_R_range_frees_orphaned_data(self):
        t = self.term(self.setup_two_images() + gcmd("a=d,d=R,x=1,y=1,q=1"))
        self.assertEqual(t.placements_list()[0].image_id, 2)
        self.assertNotIn(1, t.images)            # orphaned -> freed
        self.assertIn(2, t.images)

    def test_d_n_newest_image_with_number(self):
        png = make_png(10, 10)
        # transmit id=9 carrying image NUMBER 7, then a newer id=12 for the
        # same number: d=n,I=7 must target the NEWEST (12)
        stream = (gcmd("a=t,f=100,i=9,I=7,q=1",
                       base64.b64encode(png).decode())
                  + place(9, 2, 2)
                  + gcmd("a=t,f=100,i=12,I=7,q=1",
                         base64.b64encode(png).decode())
                  + place(12, 3, 3)
                  + gcmd("a=d,d=n,I=7,q=1"))
        t = self.term(stream)
        self.assertNotIn(12, [k[0] for k in t.placements])
        self.assertIn((9, 1), t.placements)      # older transmission stays
        self.assertIn(12, t.images)              # lowercase keeps data
        self.expect_no_errors(t)

    def test_d_n_unknown_number_is_silent_noop(self):
        t = self.term(self.setup_two_images() + gcmd("a=d,d=n,I=99,q=1"))
        self.assertEqual(len(t.placements), 2)
        self.expect_no_errors(t)

    def test_d_f_animation_is_unsupported_not_error(self):
        """d=f/F is a valid selector (animation frames); this fake terminal
        does not emulate it, so it is recorded in `unsupported` and must NOT
        appear in errors."""
        t = self.term(self.setup_two_images() + gcmd("a=d,d=f,q=1"))
        self.assertEqual(len(t.images), 2)       # state unchanged
        self.assertEqual(len(t.placements), 2)
        self.assertEqual(t.errors, [])
        self.assertTrue(any("d=f" in m for m in t.unsupported))

    def test_unknown_selector_rejected_without_state_change(self):
        t = self.term(self.setup_two_images() + gcmd("a=d,d=w,q=1"))
        self.assertEqual(len(t.images), 2)
        self.assertEqual(len(t.placements), 2)
        self.assertTrue(t.has_error("unknown delete selector"))

    def test_delete_aborts_chunked_upload(self):
        """Spec: any delete command aborts an in-progress chunked upload."""
        png = make_png(40, 40)
        enc = base64.b64encode(png).decode()
        stream = (gcmd("a=t,f=100,i=11,q=1,m=1", enc[:len(enc) // 2])
                  + gcmd("a=d,q=1")                       # delete mid-upload
                  + gcmd("q=1,m=0", enc[len(enc) // 2:]))  # orphan tail
        t = self.term(stream)
        self.assertNotIn(11, t.images)           # partial data never lands
        self.assertTrue(any(e["ev"] == "tx_abort"
                            for e in t.graphics_events))
        # the orphan tail chunk after the abort is a protocol error
        self.assertTrue(t.has_error("continuation chunk"))


class TestNotGraphics(Base):
    def test_osc_dcs_and_zellij_metadata_are_not_graphics(self):
        png = make_png(10, 10)
        noise = (b"\x1b]0;nvim title\x1b\\"
                 b"\x1bP26661n"                       # zellij session metadata
                 b"$session-guid-abc\x1b\\"
                 b"\x1b]11;rgb:0000/0000/0000\x1b\\"
                 b"\x1bP1$tx\x1b\\"                   # random DCS
                 )
        stream = noise + chunked_transmit(7, png) + place(7, 2, 2)
        t = self.term(stream)
        # graphics counted ONLY from actual decoded APC frames:
        self.assertEqual([e["ev"] for e in t.graphics_events
                          if e["ev"] == "transmit"], ["transmit"])
        self.assertEqual(t.image_dims(7), (10, 10))
        self.assertEqual(len(t.placements), 1)
        self.assertGreaterEqual(len(t.other_output), 4)   # OSC/DCS logged, ignored
        self.expect_no_errors(t)

    def test_max_visible_tracking(self):
        png = make_png(10, 10)
        stream = (chunked_transmit(1, png) + place(1, 2, 2) + place(1, 3, 3)
                  + gcmd("a=d,d=a,q=1") + place(1, 4, 4))
        t = self.term(stream)
        self.assertEqual(t.max_visible, 2)
        self.assertEqual(t.count_visible(), 1)


class TestFragmentRobustness(Base):
    def test_byte_by_byte_feed(self):
        png = make_png(48, 12)
        stream = (b"\x1b[?1049h\x1b[2J" + chunked_transmit(3, png)
                  + place(3, 4, 5) + b"\x1b]11;rgb:0000/0000/0000\x1b\\"
                  + gcmd("a=d,d=A,q=1"))
        whole = decode_stream(stream)
        self.assertEqual(whole.images, {})
        self.assertEqual(whole.placements, {})
        for chunksize in (1, 2, 3, 7, 13):
            t = KittyTerminal()
            for i in range(0, len(stream), chunksize):
                t.feed(stream[i:i + chunksize])
            self.assertEqual(t.images, {}, "chunk=%d" % chunksize)
            self.assertEqual(t.placements, {}, "chunk=%d" % chunksize)
            self.assertEqual(t.errors, whole.errors, "chunk=%d" % chunksize)

    def test_split_transmit_mid_b64(self):
        png = make_png(33, 17)
        enc = base64.b64encode(png).decode()
        mid = len(enc) // 2
        stream = (gcmd("a=t,f=100,i=9,q=1,m=1", enc[:mid])
                  + gcmd("q=1,m=0", enc[mid:]) + place(9, 1, 1))
        t = self.term(stream)
        self.assertEqual(t.image_dims(9), (33, 17))
        self.expect_no_errors(t)


class TestQueryResponses(Base):
    def test_query_response_order(self):
        png = make_png(10, 10)
        stream = (b"\x1b[16t" + chunked_transmit(1, png)
                  + gcmd("a=q,i=1") + gcmd("a=q,i=2") + b"\x1b[14t")
        t = KittyTerminal()
        responses = t.feed(stream)
        # responses appear in the order the queries appeared in the stream
        self.assertEqual(
            responses,
            b"\x1b[6;23;12t"          # CSI 16t -> cell size 12x23
            + b"\x1b_Gi=1;OK\x1b\\"   # a=q i=1 (image exists)
            + b"\x1b_Gi=2;OK\x1b\\"   # a=q i=2 (spec: transmission OK even
                                      #        though no such image exists)
            + b"\x1b[4;920;1680t")    # CSI 14t -> 920x1680 px screen

    def test_capability_probe_nonexistent_id_is_OK(self):
        # zellij's graphics-support probe: a=q with a nonexistent id must
        # answer OK, otherwise zellij disables APC passthrough entirely
        t = KittyTerminal()
        responses = t.feed(gcmd("a=q,i=31,s=1,v=1,t=d,f=24", "AAAA"))
        self.assertEqual(responses, b"\x1b_Gi=31;OK\x1b\\")


class TestDirectPixelTransmission(Base):
    def test_f32_zlib_pixels_materialise_as_png(self):
        # what zellij's graphics passthrough re-emits: zlib-compressed raw
        # RGBA pixels, chunked like any other transmission
        w, h = 4, 3
        px = bytes(range(w * h * 4))          # deterministic RGBA rows
        enc = base64.b64encode(zlib.compress(px)).decode()
        mid = len(enc) // 2
        t = self.term(gcmd("a=t,q=2,f=32,o=z,t=d,i=7,s=%d,v=%d,m=1" % (w, h),
                           enc[:mid])
                      + gcmd("q=2,m=0", enc[mid:])
                      + place(7, 1, 1))
        self.assertEqual(t.image_dims(7), (w, h))
        self.assertEqual(len(t.placements), 1)
        self.expect_no_errors(t)

    def test_f32_size_mismatch_rejected(self):
        t = self.term(gcmd("a=t,f=32,o=z,t=d,i=8,s=4,v=4",
                           base64.b64encode(zlib.compress(b"\0" * 60)).decode()))
        self.assertFalse(t.images)
        self.assertTrue(any("size mismatch" in e for e in t.errors))

    def test_f32_wrong_compression_rejected(self):
        t = self.term(gcmd("a=t,f=32,o=q,t=d,i=9,s=1,v=1",
                           base64.b64encode(b"\0" * 4).decode()))
        self.assertFalse(t.images)
        self.assertTrue(any("compression" in e for e in t.errors))

    def test_q1_suppresses_response(self):
        png = make_png(10, 10)
        t = KittyTerminal()
        responses = t.feed(chunked_transmit(1, png) + gcmd("a=q,i=1,q=1"))
        self.assertEqual(responses, b"")

    def test_terminal_queries_answered(self):
        t = KittyTerminal()
        responses = t.feed(b"\x1b[c\x1b[>c\x1b[=c\x1b[>q\x1b[?u\x1b[6n"
                           b"\x1b[?2026$p\x1bP+qfoo\x1b\\\x1b]10;?\x1b\\"
                           b"\x1b]11;?\x1b\\")
        self.assertEqual(
            responses,
            b"\x1b[?62;22c"
            b"\x1b[>0;95;0c"
            b"\x1bP!|00000000\x1b\\"
            b"\x1bP>|mathpreview-pty-fake(1.0)\x1b\\"
            b"\x1b[?0u"
            b"\x1b[1;1R"
            b"\x1b[?2026;0$y\x1b\\"
            b"\x1bP+r\x1b\\"
            b"\x1b]10;rgb:c8c8/c8c8/c8c8\x1b\\"
            b"\x1b]11;rgb:1c1c/1c1c/1c1c\x1b\\")


if __name__ == "__main__":
    unittest.main(verbosity=2)
