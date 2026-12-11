# sst — speech-to-text for agents

`sst` transcribes audio files through the KIT KI-Toolbox whisper endpoint and,
optionally, adds speaker diarization locally (NVIDIA Nemotron-3). It is built
to be called by agents and humans alike: one command in, transcript out on
stdout (or a file), everything noisy goes to stderr.

Part of this design is borrowed from `/mnt/d/val/note/transcriber/`.

## Install

```sh
ln -sf /home/dm5635/conf/sst/sst ~/.local/bin/sst
```

The main CLI is stdlib-only Python 3 and needs `ffmpeg`/`ffprobe` on PATH.
The API key is resolved from `$KIT_VOICE_API_KEY`, then `$KIT_VOICE_API_KEY_FILE`,
then `~/.config/transcriber/kit-api-key` (same file the transcriber project
uses). As an OpenCode skill it is installed at
`~/.config/opencode/skills/sst/` — agents pick it up automatically.

## Usage

```sh
sst recording.mp3                          # plain text transcript → stdout
sst meeting.wav --diarize -f srt -o out.srt  # speakers + subtitles
sst talk.ogg --start 1:30 --end 45:00      # only a region of the recording
sst lecture.m4a -f json --timestamps       # machine-readable output
```

### Options that matter

| Option | Meaning |
| --- | --- |
| `--start` / `--end` | region to transcribe; seconds (`90.5`) or `H:MM:SS`. Audio is trimmed locally with ffmpeg before upload, so large files stay small. |
| `--diarize` | attribute speech to speakers. Runs NVIDIA Nemotron-3 locally in a lazy uv-managed environment — the first run downloads ~2 GB (torch + model), later runs reuse the cache. |
| `--speakers N` | max speakers for `--diarize`, 1–8 (default 8). Helps when you know the number of voices. |
| `-f txt\|json\|srt\|vtt` | output format. `json` includes segments with `start`/`end`/`text`/`speaker` and metadata. |
| `-o FILE` | write output to a file instead of stdout. |
| `--timestamps` | prefix txt lines with `[H:MM:SS]`. |
| `--window SECONDS` | transcribe in windows to get timestamps without diarization (used automatically for `srt`/`vtt`). |
| `--language CODE` | language hint, e.g. `de` or `en` (default: auto-detect). |
| `-v` | chunk-by-chunk progress on stderr. |

### Timestamps

The KI-Toolbox whisper endpoint returns plain text without timestamps. `sst`
recovers real timestamps by splitting the audio locally:

- `--diarize`: speech turns from diarization define the chunks; each chunk is
  transcribed separately and gets its speaker label and true times.
- `--window` (or any `srt`/`vtt` request without `--diarize`): fixed-size
  windows (default 300 s) each become a timed segment.

Without either, the transcript is one untimed blob (fine for `txt`/`json`).

### Diarization environment

`--diarize` re-executes `sst_diarize.py` via
`uv run --no-project --python 3.12 --with torch --with transformers==5.23.0 --with scipy sst_diarize.py …`
(all stdlib in the main process; heavy imports only in the worker). The uv
cache makes this lazy and cheap after the first run. Override the extra specs
with `SST_DIARIZE_WITH` if needed.

## Development

```sh
python3 -m unittest discover -s tests   # 33 unit tests, no network
```

Layout: `sst` (main CLI), `sst_diarize.py` (diarization worker),
`tests/` (unit tests), `README.md`.
