# mathpreview serial comparison

* generated: 2026-11-14 01:42:03
* **final-baseline**: `/tmp/opencode/nvim-revision-baseline/mathpreview.lua` (sha256 `15825df9010a3790...`, source: explicit --module, gvars: (none))
* **final-full**: `/home/dm5635/conf/vim/lua/mathpreview.lua` (sha256 `ba8d4c3711938866...`, source: explicit --module, gvars: {"mathpreview_preamble_mode": "full"})
* **final-auto**: `/home/dm5635/conf/vim/lua/mathpreview.lua` (sha256 `ba8d4c3711938866...`, source: explicit --module, gvars: {"mathpreview_preamble_mode": "auto"})

* e2e_forced = median forced first-render wall (real compile every run); rerender_cached = median zoom rerender on the cached PDF - compare like with like, never across the two.

| fixture | stage | final-baseline | final-full | final-auto |
|---|---|---|---|---|
| aligned | compile | 2765 | 2347 | 891 |
| aligned | gs_bbox | 0 | 0 | 0 |
| aligned | gs_png | 106 | 95 | 93 |
| aligned | convert_bg | 57 | 85 | 87 |
| aligned | e2e_forced | 2931 | 2535 | 1081 |
| aligned | rerender_cached | 172 | 203 | 200 |
| greek-unicode | compile | 2562 | 2363 | 2409 |
| greek-unicode | gs_bbox | 0 | 0 | 0 |
| greek-unicode | gs_png | 88 | 82 | 82 |
| greek-unicode | convert_bg | 26 | 61 | 58 |
| greek-unicode | e2e_forced | 2675 | 2517 | 2557 |
| greek-unicode | rerender_cached | 111 | 160 | 162 |
| simple | compile | 2535 | 2397 | 955 |
| simple | gs_bbox | 0 | 0 | 0 |
| simple | gs_png | 86 | 78 | 89 |
| simple | convert_bg | 22 | 49 | 52 |
| simple | e2e_forced | 2646 | 2539 | 1097 |
| simple | rerender_cached | 103 | 139 | 146 |
| table-safe | compile | 1654 | 1355 | 830 |
| table-safe | gs_bbox | 0 | 0 | 0 |
| table-safe | gs_png | 102 | 88 | 93 |
| table-safe | convert_bg | 46 | 88 | 91 |
| table-safe | e2e_forced | 1809 | 1546 | 1022 |
| table-safe | rerender_cached | 162 | 177 | 200 |
| tikz | compile | 3677 | 2939 | 3245 |
| tikz | gs_bbox | 0 | 0 | 0 |
| tikz | gs_png | 88 | 75 | 80 |
| tikz | convert_bg | 34 | 66 | 71 |
| tikz | e2e_forced | 3806 | 3096 | 3413 |
| tikz | rerender_cached | 132 | 156 | 173 |
| typst | compile | 335 | 268 | 293 |
| typst | gs_bbox | 0 | 0 | 0 |
| typst | gs_png | 93 | 69 | 85 |
| typst | convert_bg | 29 | 58 | 64 |
| typst | e2e_forced | 458 | 395 | 449 |
| typst | rerender_cached | 130 | 167 | 159 |

Delta (final-full - final-baseline):

| fixture | compile | e2e_forced | rerender_cached |
|---|---|---|---|
| aligned | -418 | -396 | +31 |
| greek-unicode | -199 | -157 | +49 |
| simple | -138 | -107 | +36 |
| table-safe | -300 | -264 | +15 |
| tikz | -738 | -710 | +23 |
| typst | -67 | -63 | +37 |

*Serial measured pairs; the exploratory baseline report carries the noise caveat.*
