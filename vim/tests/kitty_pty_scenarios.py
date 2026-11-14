#!/usr/bin/env python3
"""Persistent real-pty scenario suite for the mathpreview kitty backend.

Each scenario drives a private pty running the real nvim with the real
mathpreview module (worker via tests/pty_mathpreview.py), and validates
what the TERMINAL would actually receive, using the independent semantic
kitty decoder in kitty_terminal.py — not the module's own bookkeeping.

Suites:
  sim    no LaTeX: synthetic frames through the module's real emit path,
         raster png scenarios (upscale / convert-downscale), failure and
         clear-while-pending paths.  External commands: convert only.
  real   real xelatex/gs compile scenarios (slower, needs TeX).  Off by
         default — the coordinator gates when these may run.

Usage:
  python3 kitty_pty_scenarios.py                    # sim suite
  python3 kitty_pty_scenarios.py --suite real       # real compiles
  python3 kitty_pty_scenarios.py --baseline         # sim vs baseline rev
  python3 kitty_pty_scenarios.py -k resurrection --keep
"""
import argparse
import os
import re
import sys
import time
import unittest

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)

from pty_mathpreview import (BASELINE_MODULE, DEFAULT_MODULE, CELL_W,
                             CELL_H, COLS, ROWS, Harness)

# the module's current layout constants, re-derived here independently
MARGIN_CELLS = 1          # 1-cell margin between image and window edge
WIN_PX = [0, 0, COLS * CELL_W, 38 * CELL_H]   # 140x38 cells = 1680x874 px

CFG = {"module": DEFAULT_MODULE, "keep": False}


# ---------------------------------------------------------------------------
# independent recomputation of the module's documented placement formulas
# ---------------------------------------------------------------------------

def corner_pos(idx, w, h, win, cw=CELL_W, ch=CELL_H):
    """corner idx 0..3 = UR, LR, LL, UL (module: _corner_pos)."""
    m, mv = cw * MARGIN_CELLS, ch * MARGIN_CELLS
    left, right = win[0] + m, win[0] + win[2] - w - m
    top, bottom = win[1] + mv, win[1] + win[3] - h - mv
    i = idx % 4
    x = right if i <= 1 else left
    y = top if i in (0, 3) else bottom
    # keep the start cell inside the window even for oversized images
    x = min(max(x, win[0] + m), win[0] + win[2] - cw)
    y = min(max(y, win[1] + mv), win[1] + win[3] - ch)
    return x, y


def full_pos(center, w, h, win, cw=CELL_W, ch=CELL_H):
    """module: placement_pos for mode == 'full'."""
    if center:
        return (win[0] + max(0, (win[2] - w) // 2),
                win[1] + max(0, (win[3] - h) // 2))
    return win[0] + cw * MARGIN_CELLS, win[1] + ch * MARGIN_CELLS


def in_window(px, dw, dh, win, cw=CELL_W, ch=CELL_H, margin=MARGIN_CELLS):
    """Strict bounds: image fully inside the window with 1-cell margins."""
    m, mv = cw * margin, ch * margin
    return (px[0] >= win[0] + m and px[1] >= win[1] + mv
            and px[0] + dw <= win[0] + win[2] - m
            and px[1] + dh <= win[1] + win[3] - mv)


# ---------------------------------------------------------------------------
# scenario base
# ---------------------------------------------------------------------------

class PtyScenario(unittest.TestCase):
    """One fresh pty/nvim/worker per test; the decoder is the oracle."""

    def harness(self, **kw):
        kw.setdefault("module", CFG["module"])
        kw.setdefault("keep", CFG["keep"])
        h = Harness(**kw)
        self.addCleanup(h.stop)
        h.start()
        return h

    def init(self, h, line=5, **kw):
        kw.setdefault("line", line)
        # 100 s updatetime keeps the CursorHold AUTO-PREVIEW out of hermetic
        # tests (it fires ~100 ms after init with the default 100 and would
        # compile the line under the cursor mid-test); pass a small value
        # explicitly in tests that exercise the auto preview itself
        kw.setdefault("updatetime", 100000)
        kw.setdefault("cell_override", h.cell_override)
        res = h.step("init", kw)
        self.assertTrue(res["setup_ok"], "module setup failed: %r"
                        % res.get("setup_err"))
        return res

    # -- snapshot / milestone helpers ----------------------------------------

    def snap(self, h):
        s = h.step("checkpoint")
        # vim.json drops nil fields: normalize the nullable ones
        for k in ("state", "pending", "placed", "tmpdir"):
            s.setdefault(k, None)
        return s

    def wait_snap(self, h, timeout, desc, cond):
        """Poll the worker's checkpoint until cond(snapshot) holds."""
        h.wait_for(lambda: cond(self.snap(h)), timeout, desc)

    def wait_visible(self, h, timeout, desc, cond):
        """Poll the continuously drained decoder's live placements."""
        h.wait_for(lambda: cond(h.term.placements_list()), timeout, desc)

    def wait_quiet(self, h, quiet_s=0.4, max_s=15.0):
        """Drain milestone: no new decoded graphics events for quiet_s."""
        deadline = time.monotonic() + max_s
        last = h.term.graphics_count()
        last_change = time.monotonic()
        while time.monotonic() < deadline:
            time.sleep(0.05)
            n = h.term.graphics_count()
            if n != last:
                last, last_change = n, time.monotonic()
            elif time.monotonic() - last_change >= quiet_s:
                return last
        self.fail("decoder never went quiet (events still arriving "
                  "after %.1fs)" % max_s)

    # -- assertion helpers -----------------------------------------------------

    def single_placement(self, h, image_id=None):
        pls = h.term.placements_list()
        self.assertEqual(len(pls), 1,
                         "expected exactly ONE live placement, got %r"
                         % [p.as_dict() for p in pls])
        p = pls[0]
        if image_id is not None:
            self.assertEqual(p.image_id, image_id)
        return p

    def assert_clean_decoder(self, h):
        self.assertEqual(h.term.errors, [],
                         "decoder rejected module frames: %r" % h.term.errors)


# ---------------------------------------------------------------------------
# sim suite — no LaTeX
# ---------------------------------------------------------------------------

class SimHandshake(PtyScenario):
    """Real native pixel metadata, public override and deliberate fallback."""

    def test_init_geometry_module_unmodified(self):
        h = self.harness()
        res = self.init(h, line=5)
        # fd evidence: the Lua core sees the pty on fd 0/2 — the module's
        # output path works WITHOUT any worker-side stdio mutation
        fds = res["fds"]
        self.assertTrue(fds["fd0"].startswith("/dev/pts/"),
                        "core stdin must be the pty: %r" % fds)
        self.assertTrue(fds["fd2"].startswith("/dev/pts/"),
                        "core stderr must be the pty: %r" % fds)
        # cell size comes from the override (deterministic sanctioned hook;
        # with an override set the module never sends the real query — the
        # two cell-query tests below cover the real path).  Geometry
        # assertions are independent of the query outcome
        self.assertEqual(res["cell_size"], [CELL_W, CELL_H])
        self.assertEqual(res["ui_count"], 1)
        g = res["geometry"]
        self.assertEqual(g["win_pos"], [0, 0])
        self.assertEqual(g["win_wh"], [COLS, 38])
        self.assertEqual(g["win_px"], WIN_PX)
        # cursor on buffer line 5 -> screen row 5 (no tabline)
        self.assertEqual(g["screenpos"], [5, 1])
        self.assertEqual(g["cursor"], [5, 1])

    def test_native_pixels_avoid_query(self):
        h = self.harness(answer_cell_query=False)
        res = self.init(h, cell_override=False)
        self.assertEqual(res["cell_size"], [CELL_W, CELL_H])
        self.assertEqual(res["cell_source"], "ioctl")
        self.assertEqual(h.term.cell_queries, 0)
        self.assertEqual(res["geometry"]["win_px"], WIN_PX)

    def test_public_cell_override_precedes_native(self):
        h = self.harness()
        h.step("gvar", {"name": "cell", "value": [14, 28]})
        res = self.init(h, cell_override=False)
        self.assertEqual(res["cell_size"], [14, 28])
        self.assertEqual(res["cell_source"], "override")
        self.assertEqual(h.term.cell_queries, 0)

    def test_cell_query_muted_falls_back(self):
        """Muted mode: the fake terminal deliberately WITHHOLDS the CSI 16t
        answer (all other queries still answered so nvim boots).  The module
        must take the documented 10x20 fallback — this isolates the fallback
        from the TUI race above."""
        h = self.harness(answer_cell_query=False, pixel_size=False)
        res = self.init(h, cell_override=False)
        # the module asked, the terminal (by design) kept silent
        self.assertGreaterEqual(h.term.cell_queries, 1)
        self.assertTrue(h.term.mute_cell_query)
        self.assertEqual(res["cell_size"], [10, 20])
        self.assertEqual(res["geometry"]["win_px"],
                         [0, 0, COLS * 10, 38 * 20])


class SimEmitLifecycle(PtyScenario):
    """Module primitives (M.transmit/_place_seq/_emit) + decoder semantics."""

    def test_transmit_place_replace_delete(self):
        h = self.harness()
        self.init(h)
        h.step("transmit", {"id": 501, "png": h.fixtures["small"]})
        h.step("place_seq", {"id": 501, "x": 240, "y": 115})
        self.wait_visible(h, 10, "placement at (240,115)",
                          lambda pls: len(pls) == 1
                          and pls[0].px_x == 240 and pls[0].px_y == 115)
        p = self.single_placement(h, 501)
        self.assertEqual((p.placement_id, p.row, p.col, p.x_off, p.y_off),
                         (1, 6, 21, 0, 0))
        self.assertIsNone(p.c)      # pixel-sized place, no scaling
        self.assertEqual(h.term.image_dims(501), (30, 30))
        self.assertEqual(h.term.max_visible, 1)
        self.assert_clean_decoder(h)

        # stable replace: same explicit placement id, new position
        h.step("place_seq", {"id": 501, "x": 60, "y": 46})
        self.wait_visible(h, 10, "placement moved to (60,46)",
                          lambda pls: len(pls) == 1
                          and pls[0].px_x == 60 and pls[0].px_y == 46)
        self.single_placement(h, 501)
        self.assertEqual(h.term.max_visible, 1)

        # a placement WITHOUT p= creates an ADDITIONAL placement (spec) —
        # placed at the tracked cursor cell (5,1) plus its X/Y offsets
        h.step("emit_raw", {"params": "a=p,i=501,X=8,Y=11,C=1"})
        self.wait_visible(h, 10, "second placement from absent p=",
                          lambda pls: len(pls) == 2)
        self.assertEqual(h.term.max_visible, 2)
        cursor_pl = [p for p in h.term.placements_list()
                     if (p.px_x, p.px_y) != (60, 46)][0]
        self.assertEqual((cursor_pl.px_x, cursor_pl.px_y), (8, 103))
        self.assertNotEqual(cursor_pl.placement_id, 1)

        # SYNTHETIC invalid frame: a=p must not carry d=A — the decoder
        # rejects it and NOTHING changes (placements stay intact)
        h.step("emit_raw", {"params": "a=p,d=A,q=1"})
        self.wait_quiet(h, 0.3)
        self.assertTrue(h.term.has_error("d selector"),
                        "decoder must reject a=p,d=A")
        self.assertEqual(len(h.term.placements), 2)
        self.assertEqual(list(h.term.images), [501])

        # lowercase d=i: removes the image's placements, RETAINS the data
        h.step("delete_image", {"id": 501})
        self.wait_visible(h, 10, "placements gone after d=i",
                          lambda pls: len(pls) == 0)
        self.assertIn(501, h.term.images, "d=i must retain image data")

        # uppercase d=I: frees placements AND data
        h.step("delete_image", {"id": 501, "upper": True})
        self.wait_quiet(h, 0.3)
        self.assertNotIn(501, h.term.images, "d=I must free image data")

    def test_unrelated_image_survives_per_id_deletes(self):
        h = self.harness()
        self.init(h)
        h.step("transmit", {"id": 700, "png": h.fixtures["tiny"]})
        h.step("place_seq", {"id": 700, "x": 120, "y": 46})
        h.step("transmit", {"id": 701, "png": h.fixtures["small"]})
        h.step("place_seq", {"id": 701, "x": 240, "y": 115})
        self.wait_visible(h, 10, "both placements live",
                          lambda pls: len(pls) == 2)
        # deleting an id that was never transmitted: silent no-op, no error
        h.step("delete_image", {"id": 999})
        self.wait_quiet(h, 0.3)
        self.assert_clean_decoder(h)
        self.assertEqual(len(h.term.placements), 2)
        # deleting 701 (freeing data) leaves 700 untouched
        h.step("delete_image", {"id": 701, "upper": True})
        self.wait_visible(h, 10, "only 700 remains",
                          lambda pls: len(pls) == 1
                          and pls[0].image_id == 700)
        self.assertIn(700, h.term.images)
        self.assertNotIn(701, h.term.images)
        # delete-all clears the rest
        h.step("delete_all")
        self.wait_visible(h, 10, "delete-all clears everything",
                          lambda pls: len(pls) == 0)
        self.wait_quiet(h, 0.3)
        self.assertEqual(len(h.term.images), 0)


class SimPreviewCorner(PtyScenario):

    def test_small_png_upscale_in_upper_right(self):
        h = self.harness()
        self.init(h, line=2)
        h.step("preview", {"line": 2, "mode": "corner"})
        # content image placed (pending drained, state exists)
        self.wait_snap(h, 20, "raster preview state exists",
                       lambda s: s["pending"] is None and s["state"])
        st = self.snap(h)["state"]
        self.assertEqual(st["kind"], "raster")
        self.assertEqual(st["nw"], 30)     # natural size recorded unchanged
        self.assertEqual(st["nh"], 30)
        self.wait_visible(h, 10, "content placement live",
                          lambda pls: len(pls) == 1
                          and pls[0].image_id == st["id"])
        p = self.single_placement(h, st["id"])
        # the new pipeline transmits a DECORATED image at display size and
        # places it pixel-sized (no c/r cell scaling) — geometry is asserted
        # against the actually-transmitted dims via the corner formula
        self.assertIsNone(p.c)
        tw, th = h.term.image_dims(st["id"])
        self.assertGreaterEqual(tw, st["dw"])   # decorated card >= display grid
        x, y = corner_pos(0, tw, th, WIN_PX)
        self.assertEqual((p.px_x, p.px_y), (x, y))
        self.assertTrue(in_window((p.px_x, p.px_y), tw, th, WIN_PX))
        self.assertEqual(h.term.max_visible, 1)
        self.assert_clean_decoder(h)
        # the content image superseded the hourglass: hour data is still
        # cached (icon kind) but NOT placed
        s = self.snap(h)
        self.assertEqual(s["placed"], st["id"])
        self.assertEqual(s["owned"][str(st["id"])], "real")
        self.assertEqual(s["owned"].get(str(s["icons"]["hour"]["id"])), "icon")


class SimPreviewFullCenter(PtyScenario):

    def test_big_png_downscale_centered(self):
        h = self.harness()
        self.init(h, line=3)
        h.step("preview", {"line": 3, "mode": "full"})
        # convert downscale is asynchronous: wait for the finished state
        self.wait_snap(h, 30, "full-mode raster state exists",
                       lambda s: s["pending"] is None and s["state"])
        s = self.snap(h)
        st = s["state"]
        self.assertEqual(st["kind"], "raster")
        self.assertEqual(st["nw"], 900)
        self.assertEqual(st["nh"], 900)
        # (full-mode centering is asserted below independently via
        # full_pos() — no dependency on the module's state bookkeeping)
        self.wait_visible(h, 10, "content placement live",
                          lambda pls: len(pls) == 1
                          and pls[0].image_id == st["id"])
        p = self.single_placement(h, st["id"])
        # framed pipeline: transmitted image is the DECORATED card (content
        # + frame margin >= the dw x dh display grid), placed pixel-sized
        self.assertIsNone(p.c)
        tw, th = h.term.image_dims(st["id"])
        self.assertGreaterEqual(tw, st["dw"])
        self.assertGreaterEqual(th, st["dh"])
        # independent recomputation: centered in the window
        x, y = full_pos(True, tw, th, WIN_PX)
        self.assertEqual((p.px_x, p.px_y), (x, y))
        cx, cy = p.px_x + tw / 2, p.px_y + th / 2
        self.assertAlmostEqual(cx, WIN_PX[2] / 2, delta=2)
        self.assertAlmostEqual(cy, WIN_PX[3] / 2, delta=2)
        self.assertTrue(in_window((p.px_x, p.px_y), tw, th, WIN_PX))
        self.assertEqual(h.term.max_visible, 1)
        self.assert_clean_decoder(h)


class SimFailPath(PtyScenario):

    def test_unreadable_png_shows_bug_icon_and_no_state(self):
        h = self.harness()
        self.init(h, line=4)
        h.step("preview", {"line": 4, "mode": "corner"})
        self.wait_snap(h, 20, "failure handled: pending drained, no state",
                       lambda s: s["pending"] is None and s["state"] is None)
        s = self.snap(h)
        bug = s["icons"]["bug"]
        self.assertTrue(bug["shown"], "bug icon must have been shown")
        self.wait_visible(h, 10, "bug icon placement live",
                          lambda pls: len(pls) == 1
                          and pls[0].image_id == bug["id"])
        p = self.single_placement(h, bug["id"])
        # icons are 44x44, placed at the UR corner with their own dims
        x, y = corner_pos(0, bug["w"], bug["h"], WIN_PX)
        self.assertEqual((p.px_x, p.px_y), (x, y))
        self.assertIsNone(p.c)     # icons are placed pixel-sized
        self.assertEqual(h.term.max_visible, 1)
        self.assert_clean_decoder(h)
        # the bug icon data is cached as an owned icon, no real content
        s = self.snap(h)
        self.assertEqual(s["owned"].get(str(bug["id"])), "icon")
        self.assertEqual(s["placed"], bug["id"])


class SimClearNoResurrection(PtyScenario):
    """preview + immediate clear while the render is still pending.

    The render callback must be invalidated (seq guard) so a finishing
    convert can NEVER resurrect the cleared image.  This is THE scenario
    that historically failed; against the baseline revision it is the
    expected baseline failure."""

    def test_clear_while_pending_never_resurrects(self):
        h = self.harness()
        self.init(h, line=3)
        res = h.step("preview_and_clear", {"line": 3, "mode": "corner"})
        self.assertTrue(res["had_state"],
                        "preview must have started a render or state")
        # milestone: the superseded convert DID finish (some png produced
        # into a per-render workdir r<seq>/ — name may vary with the
        # module's pipeline); yet nothing may come back
        self.wait_snap(h, 10, "cancelled convert callback retired",
                       lambda s: s.get("active_jobs") == 0)
        # drain: give the (superseded) callback a chance to misbehave
        self.wait_quiet(h, 0.6)
        s = self.snap(h)
        self.assertIsNone(s["state"], "state must stay nil after clear")
        self.assertIsNone(s["pending"])
        self.assertFalse(s["owned"], "no owned image data may remain")
        self.assertEqual(h.term.placements_list(), [],
                         "nothing may be resurrected on the terminal")
        self.assertEqual(len(h.term.images), 0,
                         "icon/content data must have been freed by teardown")
        self.assert_clean_decoder(h)


# ---------------------------------------------------------------------------
# real suite — real xelatex/gs compiles (coordinator-gated)
# ---------------------------------------------------------------------------

class RealLatex(PtyScenario):
    """Real LaTeX compile scenarios.  Slower (xelatex + gs per scenario).

    Buffer ABI: line 5 `$$ E = mc^2 $$`, line 6 inline greek, lines 7-9
    equation env, line 10 invalid LaTeX ($ \thiscommanddoesnotexist $).
    """

    REAL_TIMEOUT = 120   # compile milestones need headroom

    def init(self, h, line=5, **kw):
        res = super().init(h, line=line, **kw)
        # these scenarios own the REAL tex pipeline; the web renderer
        # (g:mathpreview_engine, default auto) has its own scenario below
        h.step("gvar", {"name": "engine", "value": "tex"})
        return res

    def _wait_content(self, h, timeout, desc):
        self.wait_snap(h, timeout, desc + " (state)",
                       lambda s: s["pending"] is None and s["state"])
        st = self.snap(h)["state"]
        self.wait_visible(h, 10, desc + " (placement)",
                          lambda pls: len(pls) == 1
                          and pls[0].image_id == st["id"])
        return self.single_placement(h, st["id"]), st

    def test_latex_corner_success(self):
        h = self.harness()
        self.init(h, line=5)
        h.step("preview", {"line": 5, "mode": "corner"})
        p, st = self._wait_content(h, self.REAL_TIMEOUT, "latex corner")
        self.assertEqual(st["kind"], "latex")
        self.assertTrue(st.get("pdf"), "state must record the cached pdf")
        self.assertTrue(st["pdf_exists"])
        x, y = corner_pos(0, st["dw"], st["dh"], WIN_PX)
        self.assertEqual((p.px_x, p.px_y), (x, y))
        self.assertTrue(in_window((p.px_x, p.px_y), st["dw"], st["dh"], WIN_PX))
        self.assertEqual(h.term.max_visible, 1)
        self.assert_clean_decoder(h)

    def test_latex_invalid_shows_single_failure_image(self):
        h = self.harness()
        self.init(h, line=10)
        h.step("preview", {"line": 10, "mode": "corner"})
        self.wait_snap(h, self.REAL_TIMEOUT,
                       "failure handled: pending drained, no state",
                       lambda s: s["pending"] is None and s["state"] is None)
        # the failure path may swap the bug icon for a rendered error hint
        # (fresh id): either way exactly ONE preview-owned image is live
        self.wait_quiet(h, 0.6)
        pls = h.term.placements_list()
        self.assertEqual(len(pls), 1, "exactly one failure image, got %r"
                         % [p.as_dict() for p in pls])
        s = self.snap(h)
        self.assertIn(str(pls[0].image_id), s["owned"])
        # transient failure hints are module-owned data; since the lifecycle
        # stage they are sweepable "real" entries, only the core bug/sigma/
        # hourglass icons are owned as "icon"
        self.assertIn(s["owned"][str(pls[0].image_id)], ("icon", "real"),
                      "failure image must be module-owned data")
        self.assertEqual(h.term.max_visible, 1)
        self.assert_clean_decoder(h)

    def test_idle_sigma_on_leaving_subject(self):
        h = self.harness()
        self.init(h, line=5)
        h.step("gvar", {"name": "idle_timeout", "value": 1})
        h.step("preview", {"line": 5, "mode": "corner"})
        self._wait_content(h, self.REAL_TIMEOUT, "latex corner")
        sigma_id = self.snap(h)["icons"]["sigma"]["id"]
        # REAL user key: move off the subject -> instant Sigma swap
        h.send_keys("gg")
        self.wait_snap(h, 10, "idle state armed", lambda s: s["idle"] is True)
        self.wait_visible(h, 10, "sigma placement live",
                          lambda pls: len(pls) == 1
                          and pls[0].image_id == sigma_id)
        # after the idle timeout the sigma is torn down entirely
        self.wait_snap(h, 10, "idle teardown freed everything",
                       lambda s: s["state"] is None and not s["owned"])
        self.wait_visible(h, 10, "sigma removed after timeout",
                          lambda pls: len(pls) == 0)
        self.assertEqual(h.term.max_visible, 1)
        self.assert_clean_decoder(h)

    def test_cached_reentry_replaces_without_retransmit(self):
        h = self.harness()
        self.init(h, line=5)
        h.step("preview", {"line": 5, "mode": "corner"})
        p, st = self._wait_content(h, self.REAL_TIMEOUT, "latex corner")
        content_id = st["id"]
        # leave the subject (real key) -> sigma swaps in
        h.send_keys("gg")
        sigma_id = self.snap(h)["icons"]["sigma"]["id"]
        self.wait_visible(h, 10, "sigma swapped in",
                          lambda pls: len(pls) == 1
                          and pls[0].image_id == sigma_id)
        # come back to the same subject (line 1 + 4j = line 5): cached
        # re-entry must re-place the SAME image id WITHOUT retransmitting
        h.send_keys("4j")
        self.wait_visible(h, 15, "content re-placed from cache",
                          lambda pls: len(pls) == 1
                          and pls[0].image_id == content_id)
        tx = [e for e in h.term.graphics_events if e.get("ev") == "transmit"
              and e.get("id") == content_id]
        self.assertEqual(len(tx), 1,
                         "cached re-entry retransmitted content data: %r" % tx)
        self.assertEqual(h.term.max_visible, 1)
        self.assert_clean_decoder(h)

    def test_cycle_four_corners_single_placement(self):
        h = self.harness()
        self.init(h, line=5)
        h.step("preview", {"line": 5, "mode": "corner"})
        p, st = self._wait_content(h, self.REAL_TIMEOUT, "latex corner")
        for idx in range(4):
            h.step("cycle")
            s = self.snap(h)
            self.assertEqual(s["corner"], (idx + 1) % 4)
            self.wait_visible(h, 10, "corner %d placement" % ((idx + 1) % 4),
                              lambda pls: len(pls) == 1
                              and pls[0].image_id == st["id"])
            p = self.single_placement(h, st["id"])
            x, y = corner_pos((idx + 1) % 4, st["dw"], st["dh"], WIN_PX)
            self.assertEqual((p.px_x, p.px_y), (x, y),
                             "corner %d position" % ((idx + 1) % 4))
            self.assertTrue(in_window((p.px_x, p.px_y),
                                      st["dw"], st["dh"], WIN_PX))
        self.assertEqual(h.term.max_visible, 1)
        self.assert_clean_decoder(h)

    def test_full_vector_centered(self):
        h = self.harness()
        self.init(h, line=7)      # \begin{equation} block
        h.step("preview", {"line": 7, "mode": "full"})
        p, st = self._wait_content(h, self.REAL_TIMEOUT, "full latex")
        self.assertEqual(st["kind"], "latex")
        # centering itself is asserted independently below via full_pos()
        x, y = full_pos(True, st["dw"], st["dh"], WIN_PX)
        self.assertEqual((p.px_x, p.px_y), (x, y))
        cx, cy = p.px_x + st["dw"] / 2, p.px_y + st["dh"] / 2
        self.assertAlmostEqual(cx, WIN_PX[2] / 2, delta=2)
        self.assertAlmostEqual(cy, WIN_PX[3] / 2, delta=2)
        self.assertTrue(in_window((p.px_x, p.px_y), st["dw"], st["dh"], WIN_PX))
        self.assertEqual(h.term.max_visible, 1)
        self.assert_clean_decoder(h)

    def test_tiny_window_still_fits(self):
        h = self.harness()
        self.init(h, line=5)
        # resize the fake terminal -> nvim gets SIGWINCH -> VimResized
        h.set_size(rows=24, cols=80)
        h.step("autocmd", {"name": "VimResized"})
        h.step("preview", {"line": 5, "mode": "corner"})
        p, st = self._wait_content(h, self.REAL_TIMEOUT, "tiny window")
        # the actual window rect after the resize, straight from the worker
        tiny_win = self.snap(h)["geometry"]["win_px"]
        self.assertEqual(tiny_win, [0, 0, 80 * CELL_W, (24 - 2) * CELL_H])
        x, y = corner_pos(0, st["dw"], st["dh"], tiny_win)
        self.assertEqual((p.px_x, p.px_y), (x, y))
        self.assertTrue(in_window((p.px_x, p.px_y), st["dw"], st["dh"],
                                  tiny_win))
        self.assertEqual(h.term.max_visible, 1)
        self.assert_clean_decoder(h)

    def test_clear_while_compiling_never_resurrects(self):
        h = self.harness()
        self.init(h, line=5)
        res = h.step("preview_and_clear", {"line": 5, "mode": "corner"})
        self.assertTrue(res["had_state"],
                        "preview must have started a render or state")
        # Cancellation need not produce a PDF/PNG. Require the actual process
        # callback to retire, then independently check the terminal stays empty.
        self.wait_snap(h, self.REAL_TIMEOUT, "cancelled compiler callback retired",
                       lambda s: s.get("active_jobs") == 0)
        self.wait_quiet(h, 0.6)
        s = self.snap(h)
        self.assertIsNone(s["state"])
        self.assertIsNone(s["pending"])
        self.assertFalse(s["owned"], {})
        self.assertEqual(h.term.placements_list(), [])
        self.assert_clean_decoder(h)

    def test_web_engine_renders_mathjax_svg(self):
        """g:mathpreview_engine = 'web': real node+MathJax → svg → rsvg-convert.

        The full real web pipeline: a plain $ math subject must render through
        node (MathJax with physics), be rasterized by rsvg-convert, get the
        card composite, and land at the correct corner — with NO tex compile
        anywhere (no pdflatex/xelatex spawn, no out.pdf in the state).
        """
        h = self.harness()
        self.init(h, line=5)
        h.step("gvar", {"name": "engine", "value": "web"})
        h.step("preview", {"line": 5, "mode": "corner"})
        p, st = self._wait_content(h, self.REAL_TIMEOUT, "web render")
        self.assertEqual(st["kind"], "latex")
        self.assertTrue(st.get("web"), "state marks the web pipeline")
        self.assertTrue(st.get("svg"), "state records the rendered svg")
        self.assertIsNone(st.get("pdf"), "web path never compiles a pdf")
        x, y = corner_pos(0, st["dw"], st["dh"], WIN_PX)
        self.assertEqual((p.px_x, p.px_y), (x, y))
        self.assertTrue(in_window((p.px_x, p.px_y), st["dw"], st["dh"], WIN_PX))
        self.assertEqual(h.term.max_visible, 1)
        self.assert_clean_decoder(h)
        # zoom re-render: only rsvg + composite on the cached svg
        h.step("zoom", {"z": 3})
        h.step("zoomrerender")
        self.wait_snap(h, 20, "zoom re-render replaced the placement",
                       lambda s: s["pending"] is None and s["state"]
                       and s["state"]["id"] != st["id"])
        self.wait_quiet(h, 0.4)
        self.assertEqual(h.term.max_visible, 1)
        self.assert_clean_decoder(h)


# ---------------------------------------------------------------------------
# zellij (optional, --zellij): the SAME png frame check through a real
# zellij session wrapper
# ---------------------------------------------------------------------------

class ZellijFrame(PtyScenario):

    def test_png_frame_reaches_terminal_through_zellij(self):
        h = self.harness(zellij=True)
        self.init(h, line=2)
        h.step("preview", {"line": 2, "mode": "corner"})
        self.wait_snap(h, 30, "raster preview state exists",
                       lambda s: s["pending"] is None and s["state"])
        snap = self.snap(h)
        st = snap["state"]
        # zellij RE-NUMBERS image ids upstream (it re-emits the transmission
        # as its own f=32,o=z raw-pixel stream with ids from its internal
        # 2000000000 range and translates deletes back), so the content is
        # identified by its decoded dims, never by the module's id
        icon_dims = (snap["icons"]["hour"]["w"], snap["icons"]["hour"]["h"])

        def content_live(pls):
            return (len(pls) == 1
                    and h.term.image_dims(pls[0].image_id) not in (None, icon_dims))
        self.wait_visible(h, 20, "placement decoded through zellij", content_live)
        p = self.single_placement(h)  # id is zellij's, never the module's
        x, y = corner_pos(0, st["dw"], st["dh"], WIN_PX)
        # zellij re-bases the placement onto ITS OWN tracked pane cursor;
        # with zellij 0.46 that cursor is one cell off diagonally from the
        # real terminal cursor at the moment the module emits (measured with
        # a plain-shell CUP probe that zellij answered ENOTSUPPORTED, so the
        # quirk cannot be compensated for by the module).  The plain real
        # suite pins the EXACT corner position; through zellij we require
        # delivery within one cell and print the measured offset.
        dx, dy = p.px_x - x, p.px_y - y
        print("zellij placement offset vs corner: dx=%d dy=%d px" % (dx, dy))
        self.assertLessEqual(abs(dx), CELL_W,
                             "zellij placement x more than one cell off")
        self.assertLessEqual(abs(dy), CELL_H,
                             "zellij placement y more than one cell off")
        self.assertEqual(h.term.max_visible, 1)
        self.assert_clean_decoder(h)
        # diagnose the zellij handshake, never weaken the frame check
        s = self.snap(h)
        print("zellij q_raw: %r" % (s.get("q_raw"),))
        print("zellij content dims: %r" % (h.term.image_dims(p.image_id),))


# ---------------------------------------------------------------------------
# CLI
# ---------------------------------------------------------------------------

def main():
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("--suite", choices=("sim", "real"), default="sim")
    ap.add_argument("--module", default=DEFAULT_MODULE)
    ap.add_argument("--baseline", action="store_true",
                    help="run against /tmp/opencode/nvim-revision-baseline/"
                         "mathpreview.lua")
    ap.add_argument("--zellij", action="store_true",
                    help="also run the zellij-wrapped frame check")
    ap.add_argument("--keep", action="store_true", help="keep scratch dirs")
    ap.add_argument("-k", dest="pattern", default=None,
                    help="unittest -k pattern")
    ap.add_argument("-v", "--verbose", action="store_true")
    args = ap.parse_args()

    CFG["module"] = BASELINE_MODULE if args.baseline else args.module
    CFG["keep"] = args.keep

    sim = [SimHandshake, SimEmitLifecycle, SimPreviewCorner,
           SimPreviewFullCenter, SimFailPath, SimClearNoResurrection]
    suites = sim if args.suite == "sim" else [RealLatex]
    if args.zellij:
        suites = list(suites) + [ZellijFrame]

    loader = unittest.defaultTestLoader
    suite = unittest.TestSuite()
    for cls in suites:
        suite.addTests(loader.loadTestsFromTestCase(cls))
    if args.pattern:
        # simple unittest-style -k filter (substring on test id)
        suite = unittest.TestSuite(
            t for t in suite if args.pattern.lower() in str(t).lower())
    runner = unittest.TextTestRunner(verbosity=2 if args.verbose else 1)
    result = runner.run(suite)
    sys.exit(0 if result.wasSuccessful() else 1)


if __name__ == "__main__":
    main()
