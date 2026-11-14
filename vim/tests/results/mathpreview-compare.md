# mathpreview serial comparison

* generated: 2026-11-13 21:09:06
* **mathpreview-baseline**: `/tmp/opencode/nvim-revision-baseline/mathpreview.lua` (sha256 `15825df9010a3790...`, source: None, gvars: null)

* e2e_forced = median forced first-render wall (real compile every run); rerender_cached = median zoom rerender on the cached PDF - compare like with like, never across the two.

| fixture | stage | mathpreview-baseline |
|---|---|---|
| aligned | compile | 2609 |
| aligned | gs_bbox | 73 |
| aligned | gs_png | 85 |
| aligned | convert_bg | 47 |
| aligned | e2e_forced | 2401 |
| aligned | rerender_cached | 164 |
| greek-unicode | compile | 2582 |
| greek-unicode | gs_bbox | 72 |
| greek-unicode | gs_png | 77 |
| greek-unicode | convert_bg | 24 |
| greek-unicode | e2e_forced | 2338 |
| greek-unicode | rerender_cached | 109 |
| pyexpr | compile | 2418 |
| pyexpr | gs_bbox | 82 |
| pyexpr | gs_png | 80 |
| pyexpr | convert_bg | 21 |
| pyexpr | e2e_forced | - |
| pyexpr | rerender_cached | - |
| simple | compile | 2629 |
| simple | gs_bbox | 67 |
| simple | gs_png | 71 |
| simple | convert_bg | 20 |
| simple | e2e_forced | 2265 |
| simple | rerender_cached | 90 |
| table-safe | compile | 1607 |
| table-safe | gs_bbox | 76 |
| table-safe | gs_png | 87 |
| table-safe | convert_bg | 37 |
| table-safe | e2e_forced | 1656 |
| table-safe | rerender_cached | 159 |
| tikz | compile | 3286 |
| tikz | gs_bbox | 71 |
| tikz | gs_png | 74 |
| tikz | convert_bg | 26 |
| tikz | e2e_forced | 3073 |
| tikz | rerender_cached | 127 |
| typst | compile | 300 |
| typst | gs_bbox | 74 |
| typst | gs_png | 81 |
| typst | convert_bg | 23 |
| typst | e2e_forced | 473 |
| typst | rerender_cached | 124 |

*Serial measured pairs; the exploratory baseline report carries the noise caveat.*
