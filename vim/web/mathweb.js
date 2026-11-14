// mathweb.js – fast web-based rendering path for mathpreview.
//
// Reads one JSON object from stdin:
//   { "tex": "<latex>", "display": true|false, "em": <px per em>, "out": "<path>" }
// and renders `tex` to a STANDALONE SVG (all glyph defs embedded, no external
// font cache) written to `out`.  Prints exactly one JSON line on stdout:
//   { "ok": true, "w": <px>, "h": <px> }        on success
//   { "ok": false, "error": "<message>" }       on any failure (exit code 0;
//                                               the caller classifies the JSON)
//
// Sizing: the MathJax SVG viewBox is in thousandths of em (1 em = 1000 units),
// so the pixel size of the content at `em` px per em is exactly
// w = round(vbw / 1000 * em), h = round(vbh / 1000 * em).  The script rewrites
// the svg width/height attributes to those px values so rsvg-convert (or any
// consumer) sees intrinsic px dimensions; being vector, the SVG still scales
// losslessly to any other size.
//
// Packages: AllPackages (physics included, so macros like \qty work).  The
// LaTeX preamble settings of the module intentionally do NOT apply here — the
// web path is a fast approximation, not a replacement for a real TeX compile.
"use strict";

const fs = require("fs");

let input = "";
process.stdin.setEncoding("utf8");
process.stdin.on("data", (chunk) => (input += chunk));
process.stdin.on("end", () => {
  let req;
  try {
    req = JSON.parse(input);
  } catch (e) {
    fail("bad request JSON: " + e.message);
    return;
  }
  try {
    render(req);
  } catch (e) {
    fail(e && e.message ? e.message : String(e));
  }
});

function fail(error) {
  process.stdout.write(JSON.stringify({ ok: false, error }) + "\n");
}

function render(req) {
  if (typeof req.tex !== "string" || !req.tex.trim()) {
    fail("empty tex input");
    return;
  }
  const em = Number(req.em) > 0 ? Number(req.em) : 20;
  const out = typeof req.out === "string" && req.out ? req.out : null;

  const { mathjax } = require("mathjax-full/js/mathjax.js");
  const { TeX } = require("mathjax-full/js/input/tex.js");
  const { SVG } = require("mathjax-full/js/output/svg.js");
  const { LiteAdaptor } = require("mathjax-full/js/adaptors/liteAdaptor.js");
  const { RegisterHTMLHandler } = require("mathjax-full/js/handlers/html.js");
  const { AllPackages } = require("mathjax-full/js/input/tex/AllPackages.js");

  const adaptor = new LiteAdaptor({ fontSize: em });
  RegisterHTMLHandler(adaptor);
  // AllPackages ships 'noerrors'/'noundefined', which silently render unknown
  // macros and syntax errors as literal text.  The module needs parse errors
  // to be LOUD (auto mode falls back to the real TeX pipeline on them), so
  // both packages are removed and merror markers are checked explicitly.
  // physics is NOT part of AllPackages and must be imported + listed
  // explicitly (it provides \qty, \grad, \dv, vector macros, ...).
  require("mathjax-full/js/input/tex/physics/PhysicsConfiguration.js");
  const packages = AllPackages.filter((p) => p !== "noerrors" && p !== "noundefined");
  packages.push("physics");
  const tex = new TeX({ packages });
  const svg = new SVG({ fontCache: "local" });
  const doc = mathjax.document("", { InputJax: tex, OutputJax: svg });

  let node;
  try {
    node = doc.convert(req.tex, {
      display: req.display !== false,
      em: em,
      ex: em * 0.45, // svg-ex metric only; sizes come from the viewBox
      containerWidth: 80 * em, // never trigger automatic linebreaking
    });
  } catch (e) {
    fail("MathJax conversion failed: " + (e && e.message ? e.message : String(e)));
    return;
  }
  const markup = adaptor.innerHTML(node);
  const err = markup.match(/data-mjx-error="([^"]*)"/);
  if (err) {
    fail("MathJax parse error: " + err[1]);
    return;
  }
  const m = markup.match(/viewBox="(-?[\d.]+)\s+(-?[\d.]+)\s+(-?[\d.]+)\s+(-?[\d.]+)"/);
  if (!m) {
    fail("MathJax produced no viewBox");
    return;
  }
  const w = Math.round(parseFloat(m[3]) / 1000 * em);
  const h = Math.round(parseFloat(m[4]) / 1000 * em);
  if (!(w > 0 && h > 0) || w > 16384 || h > 16384) {
    fail("implausible svg dimensions " + w + "x" + h);
    return;
  }
  // replace the ex-based width/height (and the vertical-align style) with the
  // exact px size derived from the viewBox
  const sized = markup.replace(
    /<svg\b[^>]*>/,
    (tag) =>
      tag
        .replace(/(width|height)="[^"]*"/g, "")
        .replace(/style="[^"]*"/, "")
        .replace("<svg", `<svg width="${w}" height="${h}"`)
  );
  if (out) {
    fs.writeFileSync(out, sized);
  }
  process.stdout.write(JSON.stringify({ ok: true, w, h, bytes: sized.length }) + "\n");
}
