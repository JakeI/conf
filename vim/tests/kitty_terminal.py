#!/usr/bin/env python3
"""kitty_terminal.py — independent semantic fake terminal for mathpreview tests.

This is a *terminating terminal emulator* (stdlib only, no pynvim): it parses
the byte stream nvim produces on a pty and answers terminal queries, exactly
like a real terminal would.  It is deliberately an *independent* re-derivation
of the kitty graphics protocol semantics (APC ``ESC _ ... ESC \\`` frames):

* ``a=t`` — transmit: ``f=100`` payload chunks (``m=1`` / ``m=0``) are joined
  per image id, base64-decoded strictly and validated as PNG (signature,
  chunk walk with CRC check, IHDR dimensions, IDAT presence *and* a full
  zlib decompression of the IDAT stream incl. the Adler-32 check).
  Direct pixel transmissions are also accepted: ``f=24``/``f=32`` with
  ``t=d`` (optionally ``o=z`` zlib) are materialised as an equivalent
  RGBA PNG — this is what zellij's graphics passthrough re-emits.
* ``a=p`` — placement: puts the stored image at the *current cursor cell*
  (tracked in the byte stream, incl. the CUP the module emits right before the
  placement), plus X/Y pixel offsets, optional c/r cell scaling and z-index.
  - a missing placement id ``p`` creates an *additional* placement
    (next id = max + 1); an explicit ``p`` replaces that placement.
  - a ``d`` selector on ``a=p`` is INVALID per the kitty spec (``d`` is a
    delete selector, valid only with ``a=d``); such frames are rejected and
    change nothing.
* ``a=d`` — delete, exactly per
  https://sw.kovidgoyal.net/kitty/graphics-protocol/#deleting-images:
  - ``a=d`` with no ``d`` key is VALID and deletes all visible placements
    (default ``d=a`` semantics: data kept).
  - lowercase variants remove placements/images but keep image data cached
    (re-display without resend); uppercase variants additionally free the
    data of every image left without a placement.
  - ``d=a/A`` all visible placements; ``d=i/I`` all placements of the image
    given by ``i=``, or exactly one placement when ``p=`` is given too
    (production's ``a=d,d=i,i=ID,p=PID`` form); ``d=n/N`` the newest image
    with the number given by ``I=``; ``d=p/P`` all placements intersecting
    the cell given by ``x=``/``y=``; ``d=c/C`` the current cursor cell;
    ``d=q/Q`` cell + z-index; ``d=x/X`` column; ``d=y/Y`` row; ``d=z/Z``
    z-index; ``d=r/R`` image-id range ``x <= id <= y``.
  - ``d=f/F`` (animation frames) is a valid selector this fake terminal does
    not emulate: it is recorded in ``unsupported`` (NOT an error) and changes
    no state.
  - any delete aborts an in-progress chunked upload (spec requirement).
* ``a=q`` — query: answers ``ESC _ G i=<id>;OK|ENOENT ESC \\`` (honouring q=).

Plain OSC/DCS/other traffic (including zellij's ``ESC P 26661n`` session
metadata DCS) is parsed and *not* counted as graphics: only actually decoded
APC graphics frames create images/placements.

The parser is a full state machine fed arbitrary stream fragments — callers may
write partial sequences at any byte boundary.

Also provides a stdlib-only PNG fixture builder (zlib) and a strict PNG
validator used both by the fake terminal and the unit tests.
"""

from __future__ import annotations

import base64
import binascii
import struct
import zlib

# Fake "physical" terminal geometry answered to CSI 16t / 14t.
CELL_W, CELL_H = 12, 23
COLS, ROWS = 140, 40
PIX_W, PIX_H = COLS * CELL_W, ROWS * CELL_H  # 1680 x 920

ST = b"\x1b\\"


class PngError(ValueError):
    """Raised for structurally invalid PNG payloads."""


# ---------------------------------------------------------------------------
# PNG validation / fixture generation (stdlib only)
# ---------------------------------------------------------------------------

PNG_SIGNATURE = b"\x89PNG\r\n\x1a\n"


def parse_png(data: bytes) -> dict:
    """Strictly validate a PNG byte string and return its properties.

    Checks: signature, chunk framing, CRC32 of every chunk, IHDR first +
    sane dimensions, at least one IDAT, IEND last, and the IDAT payload as
    a complete zlib stream (full decompression including the Adler-32
    check — not just CRCs).  Raises PngError.
    """
    if not isinstance(data, (bytes, bytearray)) or len(data) < 8:
        raise PngError("too short for a PNG signature")
    if bytes(data[:8]) != PNG_SIGNATURE:
        raise PngError("bad PNG signature")
    pos = 8
    chunks = []
    ihdr = None
    idat = bytearray()
    while pos < len(data):
        if pos + 8 > len(data):
            raise PngError("truncated chunk header")
        (length,) = struct.unpack(">I", data[pos:pos + 4])
        tag = bytes(data[pos + 4:pos + 8])
        body_start = pos + 8
        body_end = body_start + length
        if body_end + 4 > len(data):
            raise PngError("truncated chunk body")
        body = data[body_start:body_end]
        (crc,) = struct.unpack(">I", data[body_end:body_end + 4])
        if crc != zlib.crc32(tag + body) & 0xFFFFFFFF:
            raise PngError("bad CRC in chunk %r" % tag)
        chunks.append((tag.decode("latin1"), length))
        if tag == b"IHDR":
            if ihdr is not None:
                raise PngError("duplicate IHDR")
            if length != 13:
                raise PngError("IHDR length != 13")
            w, h = struct.unpack(">II", body[:8])
            if w == 0 or h == 0:
                raise PngError("zero image dimension")
            ihdr = {"width": w, "height": h,
                    "bit_depth": body[8], "color_type": body[9]}
        elif tag == b"IDAT":
            idat += body
        elif tag == b"IEND":
            if body_end + 4 != len(data):
                raise PngError("data after IEND")
            break
        pos = body_end + 4
    else:
        raise PngError("no IEND chunk")
    if ihdr is None:
        raise PngError("missing IHDR")
    if not idat:
        raise PngError("missing IDAT")
    if chunks[0][0] != "IHDR" or chunks[-1][0] != "IEND":
        raise PngError("IHDR must be first and IEND last")
    # the IDAT payloads must form one complete zlib stream (full
    # decompression verifies both the deflate data and the Adler-32
    # trailer — corrupting any payload byte is caught here, not just by
    # the chunk CRCs)
    z = zlib.decompressobj()
    try:
        raw = z.decompress(bytes(idat)) + z.flush()
    except zlib.error as exc:
        raise PngError("corrupt IDAT zlib stream: %s" % exc)
    if not z.eof:
        raise PngError("truncated IDAT zlib stream")
    if z.unused_data:
        raise PngError("trailing garbage inside IDAT zlib stream")
    return dict(ihdr, has_idat=True, chunks=chunks, size=len(data),
                raw_bytes=len(raw))


def png_dims(data: bytes):
    """(w, h) if data is a structurally valid PNG, else None."""
    try:
        info = parse_png(data)
    except PngError:
        return None
    return info["width"], info["height"]


def png_chunk(tag: bytes, payload: bytes) -> bytes:
    return (struct.pack(">I", len(payload)) + tag + payload
            + struct.pack(">I", zlib.crc32(tag + payload) & 0xFFFFFFFF))


def png_from_raw_pixels(w: int, h: int, px: bytes, bpp: int) -> bytes:
    """Encode uncompressed raw pixel rows (f=24 RGB or f=32 RGBA, top row
    first) as a minimal 8-bit RGBA PNG (filter type 0).  This is the
    receipt side of the direct transmission path (``t=d``): what zellij's
    graphics passthrough re-emits for an application PNG is ``f=32,o=z``
    — zlib-compressed raw pixels — so the decoder materialises an
    equivalent PNG and every downstream check keeps working."""
    stride = w * bpp
    rows = []
    for y in range(h):
        row = bytes(px[y * stride:(y + 1) * stride])
        if bpp == 3:
            opaque = bytearray()
            for i in range(0, len(row), 3):
                opaque += row[i:i + 3] + b"\xff"
            row = bytes(opaque)
        rows.append(b"\x00" + row)  # filter type 0 per scanline
    ihdr = struct.pack(">IIBBBBB", w, h, 8, 6, 0, 0, 0)
    return (PNG_SIGNATURE
            + png_chunk(b"IHDR", ihdr)
            + png_chunk(b"IDAT", zlib.compress(b"".join(rows)))
            + png_chunk(b"IEND", b""))


def make_png(width: int, height: int, fill=(180, 120, 40), alt=(40, 90, 180),
             bit_depth: int = 8) -> bytes:
    """Build a real, valid RGB PNG (stdlib zlib) for test fixtures."""
    raw = bytearray()
    for y in range(height):
        raw.append(0)  # filter: none
        for x in range(width):
            c = fill if (x + y) % 2 == 0 else alt
            raw += bytes(c)
    ihdr = struct.pack(">IIBBBBB", width, height, bit_depth, 2, 0, 0, 0)
    return (PNG_SIGNATURE
            + png_chunk(b"IHDR", ihdr)
            + png_chunk(b"IDAT", zlib.compress(bytes(raw), 6))
            + png_chunk(b"IEND", b""))


def make_png_noidat(width: int, height: int) -> bytes:
    """Valid-looking PNG without any IDAT chunk (must be rejected)."""
    ihdr = struct.pack(">IIBBBBB", width, height, 8, 2, 0, 0, 0)
    return PNG_SIGNATURE + png_chunk(b"IHDR", ihdr) + png_chunk(b"IEND", b"")


def make_corrupt_png(png: bytes, kind: str = "crc") -> bytes:
    """Return a PNG that fails strict validation (for negative tests)."""
    data = bytearray(png)
    if kind == "crc":          # corrupt the IHDR CRC
        data[29] ^= 0xFF
    elif kind == "sig":        # corrupt the signature
        data[1] ^= 0x01
    elif kind == "zlib":       # corrupt IDAT payload, CRC kept valid
        # flipping a payload byte and RECOMPUTING the chunk CRC makes the
        # chunk framing/CRC checks pass while the zlib stream inside is
        # broken (deflate data / Adler-32) — the validator must catch this
        # via full decompression, not via CRC.  The IDAT chunk is located
        # by walking the chunk list (robust to any header layout).
        pos = 8
        idat_pos = None
        while pos < len(data):
            (length,) = struct.unpack(">I", data[pos:pos + 4])
            if bytes(data[pos + 4:pos + 8]) == b"IDAT":
                idat_pos = pos
                break
            pos += 12 + length
        assert idat_pos is not None, "no IDAT chunk in fixture"
        (length,) = struct.unpack(">I", data[idat_pos:idat_pos + 4])
        body_start = idat_pos + 8
        data[body_start + 2] ^= 0xFF
        body = bytes(data[body_start:body_start + length])
        data[body_start + length:body_start + length + 4] = struct.pack(
            ">I", zlib.crc32(b"IDAT" + body) & 0xFFFFFFFF)
    elif kind == "trunc":      # cut off the IEND chunk
        return bytes(data[:-12])
    else:
        raise ValueError("unknown corruption kind %r" % kind)
    return bytes(data)


# ---------------------------------------------------------------------------
# fake terminal
# ---------------------------------------------------------------------------

class Placement:
    """A live kitty placement, decoded semantically from the byte stream."""

    __slots__ = ("image_id", "placement_id", "row", "col", "x_off", "y_off",
                 "c", "r", "z", "px_x", "px_y", "seq")

    def __init__(self, image_id, placement_id, row, col, x_off, y_off,
                 c, r, cell_w, cell_h, seq, z=0):
        self.image_id = image_id
        self.placement_id = placement_id
        self.row = row                  # 1-based screen row of the cursor cell
        self.col = col                  # 1-based screen col of the cursor cell
        self.x_off = x_off              # X param (px offset within the cell)
        self.y_off = y_off
        self.c = c                      # c= cells (or None)
        self.r = r                      # r= cells (or None)
        self.z = z                      # z= stack position (default 0)
        self.px_x = (col - 1) * cell_w + x_off   # decoded top-left pixel x
        self.px_y = (row - 1) * cell_h + y_off   # decoded top-left pixel y
        self.seq = seq                  # stream order index

    def as_dict(self):
        return {k: getattr(self, k) for k in self.__slots__}

    def __repr__(self):
        return ("Placement(img=%s p=%s row=%d col=%d px=(%d,%d) c=%r r=%r)"
                % (self.image_id, self.placement_id, self.row, self.col,
                   self.px_x, self.px_y, self.c, self.r))


class KittyTerminal:
    """Terminating fake terminal with independent kitty-graphics semantics."""

    def __init__(self, cell_w=CELL_W, cell_h=CELL_H, cols=COLS, rows=ROWS,
                 mute_cell_query=False):
        self.cell_w = cell_w
        self.cell_h = cell_h
        self.cols = cols
        self.rows = rows
        # when True the terminal deliberately withholds the CSI 16t cell
        # size answer (for testing the module's documented fallback); all
        # other queries keep being answered so nvim itself still starts
        self.mute_cell_query = mute_cell_query

        # terminal emulation state
        self.row = 1
        self.col = 1
        self._saved_cursor = None

        # kitty graphics state (independently maintained)
        self.images = {}            # image id -> validated PNG bytes
        self.image_numbers = {}     # image number (I=) -> newest image id
        self.placements = {}        # (image_id, placement_id) -> Placement
        self.max_visible = 0        # peak number of simultaneously live placements
        self.graphics_events = []   # ordered decoded APC graphics events
        self.errors = []            # protocol errors / rejections
        self.unsupported = []       # valid-but-not-emulated frames (NOT errors)
        self.other_output = []      # decoded OSC/DCS/etc. (NOT graphics)
        self.cell_queries = 0       # CSI 16t cell-size queries received
        self._pending_tx = None     # (image_id, bytes, meta) chunked transmit
        self._event_seq = 0

        # escape-sequence parser state
        self._buf = b""
        self._responses = []
        self.raw_tail = bytearray()         # recent raw bytes, for diagnostics

    # -- public helpers ----------------------------------------------------

    def error_msgs(self, prefix=""):
        return [e for e in self.errors if e.startswith(prefix)]

    def has_error(self, substr):
        return any(substr in e for e in self.errors)

    def placements_list(self):
        return sorted(self.placements.values(), key=lambda p: p.seq)

    def count_visible(self):
        return len(self.placements)

    def image(self, image_id):
        return self.images.get(image_id)

    def image_dims(self, image_id):
        d = self.image(image_id)
        if d is None:
            return None
        return png_dims(d)

    def graphics_count(self):
        """Number of *decoded graphics APC frames* (never OSC/DCS)."""
        return len(self.graphics_events)

    def dump(self, limit=25):
        lines = ["  placements:"]
        for p in self.placements_list():
            lines.append("    %r" % (p,))
        lines.append("  images: %s"
                     % {i: png_dims(d) for i, d in self.images.items()})
        lines.append("  max_visible: %d" % self.max_visible)
        lines.append("  errors: %s" % self.errors[-10:])
        if self.unsupported:
            lines.append("  unsupported: %s" % self.unsupported[-5:])
        lines.append("  events (last %d):" % limit)
        for ev in self.graphics_events[-limit:]:
            lines.append("    %s" % ev)
        lines.append("  other_output (last 5): %s" % self.other_output[-5:])
        return "\n".join(lines)

    # -- byte stream input ---------------------------------------------------

    def feed(self, data: bytes) -> bytes:
        """Feed an arbitrary fragment of terminal output.

        Returns the query responses the terminal would emit on its *input*
        side, in byte-stream order (the caller writes them back to the pty).
        """
        self.raw_tail.extend(data)
        if len(self.raw_tail) > 8192:
            del self.raw_tail[:-8192]
        self._buf += data
        self._responses = []
        self._drain()
        return b"".join(self._responses)

    # -- parser ---------------------------------------------------------------

    def _respond(self, seq: bytes):
        self._responses.append(seq)

    def _drain(self):
        buf = self._buf
        i = 0
        n = len(buf)
        while i < n:
            b = buf[i]
            if b != 0x1B:
                if b == 0x0D:
                    self.col = 1
                elif b == 0x0A:
                    self.row = min(self.row + 1, self.rows)
                elif b == 0x08:
                    self.col = max(1, self.col - 1)
                elif b == 0x09:
                    self.col = min(self.cols, (self.col - 1) // 8 * 8 + 9)
                i += 1
                continue
            # ESC
            if i + 1 >= n:
                break  # incomplete escape at buffer end
            c = buf[i + 1]
            if c == 0x5B:  # [  CSI
                scanned = self._scan_csi(buf, i + 2)
                if scanned is None:
                    break
                params, inter, final, next_i = scanned
                if final is not None:
                    self._on_csi(params, inter, final)
                i = next_i
            elif c in (0x5D, 0x5F, 0x50):  # ] OSC, _ APC, P DCS
                scanned = self._scan_string(buf, i + 2)
                if scanned is None:
                    break
                payload, next_i = scanned
                if c == 0x5D:
                    self._on_osc(payload)
                elif c == 0x5F:
                    self._on_apc(payload)
                else:
                    self._on_dcs(payload)
                i = next_i
            elif c in (0x28, 0x29, 0x23, 0x25, 0x20):  # ( ) # % SP + 1 byte
                i = min(n, i + 3)
            elif c == 0x37:  # ESC 7 save cursor
                self._saved_cursor = (self.row, self.col)
                i += 2
            elif c == 0x38:  # ESC 8 restore
                if self._saved_cursor:
                    self.row, self.col = self._saved_cursor
                i += 2
            elif c == 0x4D:  # ESC M reverse index
                self.row = max(1, self.row - 1)
                i += 2
            elif c == 0x44:  # ESC D index
                self.row = min(self.row + 1, self.rows)
                i += 2
            elif c == 0x45:  # ESC E next line
                self.col = 1
                self.row = min(self.row + 1, self.rows)
                i += 2
            else:
                i += 2
        self._buf = buf[i:]

    @staticmethod
    def _scan_string(buf, start):
        """Scan OSC/APC/DCS payload until BEL or ST.

        Returns (payload, next_index) or None when the terminator is
        incomplete (more bytes needed).
        """
        n = len(buf)
        i = start
        while i < n:
            b = buf[i]
            if b == 0x07:  # BEL terminator
                return buf[start:i], i + 1
            if b == 0x1B:
                if i + 1 >= n:
                    return None  # maybe a partial ST
                if buf[i + 1] == 0x5C:  # ESC \ (ST)
                    return buf[start:i], i + 2
                # Defensive: an ESC that is not ST ends the string; the ESC
                # itself is re-parsed as a new escape sequence.
                return buf[start:i], i
            i += 1
        return None

    @staticmethod
    def _scan_csi(buf, start):
        """Scan CSI; returns (params, intermediates, final, next_index) or None."""
        n = len(buf)
        i = start
        while i < n:
            b = buf[i]
            if 0x30 <= b <= 0x3F:      # parameter bytes
                i += 1
            elif 0x20 <= b <= 0x2F:    # intermediate bytes
                i += 1
            elif 0x40 <= b <= 0x7E:    # final byte
                raw = buf[start:i]
                p_end = 0
                while p_end < len(raw) and 0x30 <= raw[p_end] <= 0x3F:
                    p_end += 1
                params = raw[:p_end].decode("latin1")
                inter = raw[p_end:].decode("latin1")
                return (params, inter, chr(b), i + 1)
            else:
                # malformed CSI: swallow the single offending byte
                return (None, None, None, i + 1)
        return None

    # -- CSI handling ----------------------------------------------------------

    def _on_csi(self, params, inter, final):
        p = params

        def plain():
            """True when params are plain numeric (not private/DA markers)."""
            return not p.startswith(("?", ">", "="))

        def ints(default=1, count=2):
            out = []
            for part in (p.split(";") if p else []):
                digits = "".join(ch for ch in part if ch.isdigit())
                out.append(int(digits) if digits else default)
            while len(out) < count:
                out.append(default)
            return out

        if final in ("H", "f") and plain():
            r, c = ints(1, 2)
            self.row = min(max(r, 1), self.rows)
            self.col = min(max(c, 1), self.cols)
        elif final == "A" and plain():
            self.row = max(1, self.row - ints(1, 1)[0])
        elif final == "B" and plain():
            self.row = min(self.rows, self.row + ints(1, 1)[0])
        elif final == "C" and plain():
            self.col = min(self.cols, self.col + ints(1, 1)[0])
        elif final == "D" and plain():
            self.col = max(1, self.col - ints(1, 1)[0])
        elif final == "G" and plain():
            self.col = min(max(ints(1, 1)[0], 1), self.cols)
        elif final == "d" and plain():
            self.row = min(max(ints(1, 1)[0], 1), self.rows)
        elif final == "c":
            if p.startswith(">"):
                self._respond(b"\x1b[>0;95;0c")           # DA2
            elif p.startswith("="):
                self._respond(b"\x1bP!|00000000\x1b\\")   # DA3
            else:                                          # DA1
                self._respond(b"\x1b[?62;22c")
        elif final == "n":
            if p == "6":
                self._respond(b"\x1b[%d;%dR" % (self.row, self.col))
            elif p == "5":
                self._respond(b"\x1b[0n")
        elif final == "t":
            if p == "16":
                # count every cell-size query, answered or muted (muted-mode
                # tests use this to prove the module DID ask)
                self.cell_queries += 1
                if not self.mute_cell_query:
                    self._respond(b"\x1b[6;%d;%dt" % (self.cell_h, self.cell_w))
            elif p == "14":
                self._respond(b"\x1b[4;%d;%dt"
                              % (self.rows * self.cell_h,
                                 self.cols * self.cell_w))
            elif p == "18":
                self._respond(b"\x1b[8;%d;%dt" % (self.rows, self.cols))
            # other t ops (22/23 title stack, ...) need no answer
        elif final == "q" and inter == "" and p.startswith(">"):
            # XTVERSION
            self._respond(b"\x1bP>|mathpreview-pty-fake(1.0)\x1b\\")
        elif final == "u":
            if p.startswith("?"):
                self._respond(b"\x1b[?0u")                # kitty keyboard query
            elif p == "":
                if self._saved_cursor:
                    self.row, self.col = self._saved_cursor
        elif final == "p" and inter == "$":
            # DECRQM -> DECRPM "not recognised"
            mode = "".join(ch for ch in p.lstrip("?") if ch.isdigit())
            if mode:
                prefix = "\x1b[?" if p.startswith("?") else "\x1b["
                self._respond(((prefix + "%s;0$y\x1b\\") % mode)
                              .encode("latin1"))
        elif final == "s" and p == "":
            self._saved_cursor = (self.row, self.col)
        # everything else (SGR, ED, EL, DECSET/RESET, mouse modes, ...) is
        # parsed but needs no emulation or answer

    def _on_osc(self, payload: bytes):
        self.other_output.append(b"OSC:" + payload[:40])
        s = payload.decode("latin1", "replace")
        if s.startswith("10;") and "?" in s:
            self._respond(b"\x1b]10;rgb:c8c8/c8c8/c8c8\x1b\\")
        elif s.startswith("11;") and "?" in s:
            self._respond(b"\x1b]11;rgb:1c1c/1c1c/1c1c\x1b\\")
        # everything else (titles, hyperlinks, clipboard, ...) ignored

    def _on_dcs(self, payload: bytes):
        self.other_output.append(b"DCS:" + payload[:40])
        s = payload.decode("latin1", "replace")
        if s.startswith("+q"):
            # XTGETTCAP: no capabilities supported
            self._respond(b"\x1bP+r\x1b\\")
        # NOTE: zellij session metadata arrives as "ESC P 26661n ..." DCS —
        # parsed and logged here, never treated as graphics.

    # -- kitty graphics (APC) ---------------------------------------------------

    def _on_apc(self, payload: bytes):
        # kitty frames are "ESC _ G <key=val,...> [;<payload>] ESC \":
        # the leading 'G' is part of the APC payload.
        if payload[:1] == b"G":
            payload = payload[1:]
        params_str, semi, data = payload.partition(b";")
        p = {}
        for kv in params_str.decode("latin1", "replace").split(","):
            if "=" in kv:
                k, v = kv.split("=", 1)
                p[k.strip()] = v.strip()
        action = p.get("a")
        q = p.get("q", "0")
        if action == "t":
            self._apc_transmit(p, data)
        elif action == "p":
            self._apc_put(p)
        elif action == "d":
            self._apc_delete(p)
        elif action == "q":
            self._apc_query(p, q)
        elif action is None and "m" in p:
            self._apc_transmit(p, data)  # continuation chunk (m=0 or m=1)
        elif action is None:
            # q-only / no-op frames are legal per spec (e.g. response frames
            # from the other side); ignore everything without an action.
            pass
        else:
            self._error("unknown graphics action %r (params %r)"
                        % (action, params_str.decode("latin1", "replace")[:60]))

    def _error(self, msg):
        self.errors.append(msg)
        self._event(ev={"ev": "error", "msg": msg})

    def _unsupported(self, msg):
        """A valid protocol frame this fake terminal does not emulate.

        Recorded separately from errors: it is NOT a spec violation, so
        clean-decoder assertions must not trip over it.
        """
        self.unsupported.append(msg)
        self._event(ev={"ev": "unsupported", "msg": msg})

    def _event(self, ev):
        self._event_seq += 1
        ev["n"] = self._event_seq
        self.graphics_events.append(ev)

    def _bump_visible(self):
        self.max_visible = max(self.max_visible, len(self.placements))

    @staticmethod
    def _int_param(p, key, default=None):
        if key not in p:
            return default
        try:
            return int(p[key])
        except ValueError:
            raise PngError("non-integer %s=%r" % (key, p[key]))

    @staticmethod
    def _pixels_to_png(img_id, raw, meta):
        """f=24/f=32 t=d payload -> equivalent PNG bytes (kitty spec)."""
        fmt, o, w, h = meta["fmt"], meta["o"], meta["s"], meta["v"]
        if not w or not h:
            raise PngError("direct transmission requires s= and v=")
        if o not in (None, "z"):
            raise PngError("unsupported compression o=%r" % o)
        if o == "z":
            try:
                raw = zlib.decompress(raw)
            except zlib.error as exc:
                raise PngError("corrupt zlib stream: %s" % exc)
        bpp = 4 if fmt == "32" else 3
        if len(raw) != w * h * bpp:
            raise PngError("pixel payload size mismatch: got %d bytes, "
                           "want %d (%dx%dx%d)"
                           % (len(raw), w * h * bpp, w, h, bpp))
        return png_from_raw_pixels(w, h, raw, bpp)

    def _apc_transmit(self, p, data):
        has_action = "a" in p
        more = p.get("m") == "1"
        if has_action:
            if self._pending_tx is not None:
                # a new transmission interrupts an unfinished chunked one:
                # the partial payload is malformed and must not materialise
                self._pending_tx = None
                self._error("interrupted chunked transmission "
                            "(new a=t while m=1 pending)")
            fmt = p.get("f")
            raw_px = fmt in ("24", "32")   # direct pixel transmission (t=d)
            if fmt not in (None, "100") and not raw_px:
                self._error("unsupported transmit format f=%r" % fmt)
                return
            if raw_px and p.get("t") not in (None, "d"):
                self._error("unsupported transmission type t=%r for f=%s"
                            % (p.get("t"), fmt))
                return
            try:
                s_px = self._int_param(p, "s", None)
                v_px = self._int_param(p, "v", None)
            except PngError as exc:
                self._error("invalid pixel dimensions: %s" % exc)
                return
            img_id = self._int_param(p, "i", 1)
            # optional image NUMBER (capital I=) for d=n/N deletes: the
            # newest transmission wins
            try:
                num = self._int_param(p, "I", None)
            except PngError as exc:
                self._error("invalid image number: %s" % exc)
                return
            if num is not None:
                self.image_numbers[num] = img_id
            acc = data
            meta = None
            if raw_px:
                # f=24/f=32 chunked transmissions need s=/v=/o= from the
                # OPENER chunk; continuations carry none of them
                meta = {"fmt": fmt, "o": p.get("o"), "s": s_px, "v": v_px}
        else:
            if self._pending_tx is None:
                self._error("continuation chunk without an open transmission")
                return
            img_id, acc, meta = self._pending_tx
            if "i" in p:
                alt = self._int_param(p, "i", None)
                if alt != img_id:
                    self._pending_tx = None
                    self._error("continuation chunk with mismatched image id")
                    return
            acc = acc + data
        if more:
            self._pending_tx = (img_id, acc, meta)
            self._event(ev={"ev": "chunk", "id": img_id, "bytes": len(data)})
            return
        self._pending_tx = None
        if len(acc) == 0:
            self._error("empty transmit payload")
            return
        try:
            raw = base64.b64decode(acc, validate=True)
        except (binascii.Error, ValueError) as exc:
            self._error("corrupt base64 payload for image %r: %s"
                        % (img_id, exc))
            return
        if meta is not None:
            try:
                raw = self._pixels_to_png(img_id, raw, meta)
            except PngError as exc:
                self._error("invalid raw pixel transmission for image %r: %s"
                            % (img_id, exc))
                return
        try:
            info = parse_png(raw)
        except PngError as exc:
            self._error("invalid PNG for image %r: %s" % (img_id, exc))
            return
        self.images[img_id] = raw
        self._event(ev={"ev": "transmit", "id": img_id,
                        "w": info["width"], "h": info["height"],
                        "bytes": len(raw)})

    def _apc_put(self, p):
        if "d" in p:
            # INVALID per the kitty spec: 'd' is a delete selector, valid only
            # with a=d.  A real terminal rejects such a frame; it must NOT
            # delete anything.  (Modelled: reject + record, state untouched.)
            self._error("invalid placement: a=p must not carry a d selector "
                        "(got d=%s)" % p["d"])
            return
        if self._pending_tx is not None:
            self._error("placement during unfinished chunked transmission")
            return
        try:
            img_id = self._int_param(p, "i", 1)
        except PngError as exc:
            self._error("invalid placement params: %s" % exc)
            return
        if img_id not in self.images:
            self._error("placement of unknown image id %r" % img_id)
            return
        try:
            x_off = self._int_param(p, "X", 0) or 0
            y_off = self._int_param(p, "Y", 0) or 0
            c = self._int_param(p, "c", None)
            r = self._int_param(p, "r", None)
            z = self._int_param(p, "z", 0)
        except PngError as exc:
            self._error("invalid placement params: %s" % exc)
            return
        if x_off < 0 or y_off < 0:
            self._error("negative X/Y pixel offset")
            return
        if (c is not None and c < 0) or (r is not None and r < 0):
            self._error("negative c/r cell count")
            return
        if "p" in p:
            try:
                plid = self._int_param(p, "p", None)
            except PngError as exc:
                self._error("invalid placement params: %s" % exc)
                return
            if plid is None:
                self._error("non-integer placement id p=%r" % p["p"])
                return
        else:
            # absent p: an ADDITIONAL placement with the next free id
            plid = max([pid for (_, pid) in self.placements] or [0]) + 1
        place = Placement(img_id, plid, self.row, self.col, x_off, y_off,
                          c, r, self.cell_w, self.cell_h,
                          self._event_seq + 1, z=z)
        self.placements[(img_id, plid)] = place
        self._bump_visible()
        self._event(ev={"ev": "place", "id": img_id, "p": plid,
                        "row": self.row, "col": self.col,
                        "X": x_off, "Y": y_off, "c": c, "r": r, "z": z,
                        "px_x": place.px_x, "px_y": place.px_y})

    def _apc_delete(self, p):
        """Delete action, per the kitty graphics spec (Deleting images).

        ``a=d`` with no ``d`` key is valid and deletes all visible
        placements (data kept).  Lowercase selectors keep image data,
        uppercase variants free the data of every image left without a
        placement.  Any delete aborts an in-flight chunked upload.
        """
        if self._pending_tx is not None:
            self._pending_tx = None
            self._event(ev={"ev": "tx_abort",
                            "reason": "delete during chunked upload"})
        d = p.get("d", "a")     # spec default: all visible placements
        before_imgs = len(self.images)
        before_pl = len(self.placements)

        def intp(key):
            return self._int_param(p, key, None)

        def intp_list(keys):
            out = {}
            for key in keys:
                out[key] = intp(key)
            return out

        def remove(keys, free, selected=None):
            """Remove placements; uppercase additionally frees the data of
            every *selected* image left without a placement ("the image is
            also deleted if the capital letter form is specified").  For
            id-based selectors the selection is the named image(s) — so
            d=I frees stored data even when the image already had no
            placements; for location-based selectors only images that had
            a removed placement are candidates."""
            touched = set(k[0] for k in keys)
            for k in keys:
                self.placements.pop(k, None)
            if free:
                for iid in (selected if selected is not None else touched):
                    if not any(k[0] == iid for k in self.placements):
                        self.images.pop(iid, None)
            return touched

        def cell_span(place):
            """1-based cell rectangle occupied by a placement: c/r cells
            when given, else the image's natural footprint in cells."""
            if place.c and place.r:
                rows, cols = place.r, place.c
            else:
                dims = self.image_dims(place.image_id)
                if dims is None:
                    rows = cols = 1
                else:
                    cols = -(-dims[0] // self.cell_w)
                    rows = -(-dims[1] // self.cell_h)
            return (place.row, place.row + rows - 1,
                    place.col, place.col + cols - 1)

        def intersects(place, r0, r1, c0, c1):
            pr0, pr1, pc0, pc1 = cell_span(place)
            return pr0 <= r1 and pr1 >= r0 and pc0 <= c1 and pc1 >= c0

        try:
            if d == "f" or d == "F":
                # valid selector, but animation frame state is not emulated
                self._unsupported("d=%s: animation frames not emulated; "
                                  "state unchanged" % d)
                return
            if d == "a":                       # all placements, data kept
                remove(list(self.placements), free=False)
            elif d == "A":                     # all placements AND data
                remove(list(self.placements), free=True)
            elif d == "i" or d == "I":
                # all placements of the image given by i=, or exactly the
                # placement (i=, p=) when p= is present too
                img_id = intp("i")
                if img_id is None:
                    self._error("a=d,d=%s requires i=" % d)
                    return
                plid = intp("p")
                if plid is not None:
                    keys = [k for k in self.placements
                            if k == (img_id, plid)]
                else:
                    keys = [k for k in self.placements if k[0] == img_id]
                remove(keys, free=(d == "I"), selected={img_id})
            elif d == "n" or d == "N":
                # newest image with the number given by the I= key
                num = intp("I")
                if num is None:
                    self._error("a=d,d=%s requires I= (image number)" % d)
                    return
                img_id = self.image_numbers.get(num)
                plid = intp("p")
                if img_id is None:
                    keys = []           # unknown number: silent no-op
                elif plid is not None:
                    keys = [k for k in self.placements
                            if k == (img_id, plid)]
                else:
                    keys = [k for k in self.placements if k[0] == img_id]
                remove(keys, free=(d == "N"),
                       selected=set() if img_id is None else {img_id})
            elif d == "p" or d == "P":
                # all placements intersecting the cell given by x=/y=
                pos = intp_list(("x", "y"))
                if pos["x"] is None or pos["y"] is None:
                    self._error("a=d,d=%s requires x= and y= (cell)" % d)
                    return
                keys = [k for k, pl in self.placements.items()
                        if intersects(pl, pos["y"], pos["y"],
                                      pos["x"], pos["x"])]
                remove(keys, free=(d == "P"))
            elif d == "c" or d == "C":
                # all placements intersecting the current cursor cell
                keys = [k for k, pl in self.placements.items()
                        if intersects(pl, self.row, self.row,
                                      self.col, self.col)]
                remove(keys, free=(d == "C"))
            elif d == "q" or d == "Q":
                # cell x=/y= restricted to the z= stack position
                pos = intp_list(("x", "y", "z"))
                if pos["x"] is None or pos["y"] is None or pos["z"] is None:
                    self._error("a=d,d=%s requires x=, y= and z=" % d)
                    return
                keys = [k for k, pl in self.placements.items()
                        if intersects(pl, pos["y"], pos["y"],
                                      pos["x"], pos["x"])
                        and pl.z == pos["z"]]
                remove(keys, free=(d == "Q"))
            elif d == "x" or d == "X":
                x = intp("x")
                if x is None:
                    self._error("a=d,d=%s requires x= (column)" % d)
                    return
                keys = [k for k, pl in self.placements.items()
                        if intersects(pl, 1, self.rows, x, x)]
                remove(keys, free=(d == "X"))
            elif d == "y" or d == "Y":
                y = intp("y")
                if y is None:
                    self._error("a=d,d=%s requires y= (row)" % d)
                    return
                keys = [k for k, pl in self.placements.items()
                        if intersects(pl, y, y, 1, self.cols)]
                remove(keys, free=(d == "Y"))
            elif d == "z" or d == "Z":
                z = intp("z")
                if z is None:
                    self._error("a=d,d=%s requires z= (z-index)" % d)
                    return
                keys = [k for k, pl in self.placements.items()
                        if pl.z == z]
                remove(keys, free=(d == "Z"))
            elif d == "r" or d == "R":
                # delete all images with x <= id <= y
                rng = intp_list(("x", "y"))
                if rng["x"] is None or rng["y"] is None:
                    self._error("a=d,d=%s requires x= and y= (id range)" % d)
                    return
                keys = [k for k in self.placements
                        if rng["x"] <= k[0] <= rng["y"]]
                selected = set(k[0] for k in keys) | set(
                    iid for iid in self.images
                    if rng["x"] <= iid <= rng["y"])
                remove(keys, free=(d == "R"), selected=selected)
            else:
                self._error("unknown delete selector d=%r" % d)
                return
        except PngError as exc:
            self._error("invalid delete params: %s" % exc)
            return
        self._bump_visible()
        ev = {"ev": "delete", "d": d,
              "removed_images": before_imgs - len(self.images),
              "removed_placements": before_pl - len(self.placements)}
        for key in ("i", "p", "I", "x", "y", "z"):
            try:
                val = self._int_param(p, key, None)
            except PngError:
                val = None
            ev[key] = val
        self._event(ev=ev)

    def _apc_query(self, p, q):
        try:
            img_id = self._int_param(p, "i", 1)
        except PngError as exc:
            self._error("invalid query params: %s" % exc)
            return
        # kitty spec: a=q is a TRANSMISSION/capability query — the response
        # is OK when the transmission itself is acceptable.  Image existence
        # is irrelevant: the canonical probe uses a nonexistent id (i=31)
        # and a real kitty still answers OK (zellij's graphics-support
        # detection depends on exactly this probe).
        ok = True
        if q == "1":
            pass                          # response suppressed
        elif q == "2":
            pass                          # "answer only on error": never errors
        else:
            self._respond(b"\x1b_Gi=%d;OK\x1b\\" % img_id)
        self._event(ev={"ev": "query", "id": img_id, "ok": ok})


# convenience: decode a whole stream (for unit tests)
def decode_stream(data: bytes, **kw) -> KittyTerminal:
    t = KittyTerminal(**kw)
    t.feed(data)
    return t
