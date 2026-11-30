# Architecture

`encode.sh` is one Bash script. `main` parses options, checks dependencies, and relaunches
itself inside `screen -S encoding` with the hidden `--_internal` flag, so an encode survives an
SSH disconnect. `ENCODE_WRAPPER`, when set, is shell words that run before the internal run,
so a caller's job lease covers the whole worker. The internal run takes the queue lock and
encodes one file or a directory.

## Codec and bitrate

`mediainfo` reads the first video stream's height; Dolby Vision dual-layer sources carry a
second stream, which is ignored.

| Tier | Height | Codec | Film rate | Anime rate | VBV cap and buffer, kbit/s |
|---|---|---|---|---|---|
| SD/720p | < 1080 | x264 | 7010 kbit/s | 2460 kbit/s | 20000 |
| 1080p | 1080–2159 | x264 | 14020 kbit/s | 4920 kbit/s | 30000 |
| 2160p | ≥ 2160 | x265 10-bit | CRF 16 | CRF 19 | 60000 |

- x264: two-pass ABR at the table bitrate with a turbo first pass, High 4.1, HandBrake's
  GOP (keyint 10 × fps). Film: preset `veryslow`, tune `film`,
  `deblock=-3,-3:fast-pskip=0:dct-decimate=0`. Anime: preset `slower`, no
  tune, `bframes=8:aq-mode=3:aq-strength=0.8:psy-rd=0.8,0:deblock=-1,-1`.
- x265: Main10 5.1, preset `slower`, CRF from the table with VBV capped at the buffer, no
  SAO, deblock `-1,-1`, `psy-rdoq=2.0`, `limit-refs=3`, no tune. A cap above Main tier's
  40000 makes x265 signal High tier. Anime adds `psy-rd=1.5:no-strong-intra-smoothing`.
- HDR: HandBrake sets `hdr10-opt`, the mastering display and content light level from an
  HDR10 source (PQ, BT.2020, 10-bit) and leaves an SDR source unflagged; the script only
  checks that the output kept the source's HDR formats.
- Threads: `nproc − 2` (`hw.ncpu − 2` on macOS), passed to x265 only as `pools=`;
  `ENCODE_POOLS` overrides it. x264 uses HandBrake's default threading.
- Frames are never cropped or scaled: `--crop 0:0:0:0`, no `-X`/`-Y`.

## Audio and subtitles

Tracks are read as `position:format:language`.

1. The main track is the first DTS track, else the first TrueHD/MLP track. Within each format
   English (`en*`) comes first, then any language; format outranks language, so a non-English
   DTS track wins over English TrueHD.
2. The compatibility track is the first AC-3 or E-AC-3 track **in the main track's language**,
   so a dual-audio source never gains a second language. The match is on the exact language
   tag. A main track with an empty tag names no language to match: the compatibility track is
   then the first English AC-3/E-AC-3 track, else the first in any language, tagged or not.
3. Both pass through (`-E copy`). With neither, the first AC-3/E-AC-3 track, else track 1.

Subtitles: a foreign audio `scan` plus tracks 1–10, native language English. `--subtitle-default
scan --subtitle-forced scan` keep the scan pass: without them HandBrake 1.11.2 sets the search's
Default and Forced false and skips the pass (measured 2026-11-25), although `test/test.c` parses
both values as track 0. HandBrake drops
the Matroska default and forced flags and offers no option to keep them: `--subtitle-default=N`
also sets forced in 1.11.2 and stops doing so after upstream fa492f94354a. After validation,
`copy_subtitle_flags` reads each of the first ten source tracks' flags with `mediainfo` and sets
them on the output with `mkvpropedit`, matching tracks in order. A scan hit is the output's
first track and shows only forced events, so it is set default and forced and the rest shift by
one. Any other difference in track count fails the encode.

## Replacing the source

The source is copied to the scratch directory (`-e`, default `/mnt/SSD`), encoded there, and
the output moved back. When the scratch directory is the source directory, HandBrake writes
beside the source; the two are compared with `-ef`, so a symlink or a second mount path to the
source directory counts as the same. A scratch directory missing at runtime falls back to the
source directory with a warning.

The source is deleted only after HandBrake exits 0, the output exists, both durations parse,
they differ by ≤ 5 %, every HDR format of the source's first video stream (Dolby Vision,
SMPTE ST 2086, SMPTE ST 2094) is in the output's, the subtitle flags were copied, and the move
back succeeded. A HandBrakeCLI built without libdovi drops Dolby Vision and exits 0, so the HDR
check is what keeps such a source.

No HandBrakeCLI version or option reports libdovi: Homebrew's 1.11.2 lacks it, and every build
lists `--hdr-dynamic-metadata dolbyvision`. Before a Dolby Vision source is copied or encoded,
`check_dv_support` encodes its first 2 s with x265 `ultrafast` and no audio or subtitles, then
reads the result's HDR format; the log is `$TMPDIR/encode-dvprobe.log`. A success is remembered
for the rest of the run. A failure stops that source and keeps it; with `-f` the launcher runs
the probe too, so the error reaches the terminal instead of the detached session. With
`ENCODE_ALLOW_DV_LOSS=1` the probe warns and the output check stops requiring Dolby Vision.
Measured 2026-11-25: 4 s against a 48 GB 4K remux with the official macOS build. Any failure deletes the scratch copy and the
partial output and keeps the source; a failed move leaves the output in the scratch directory
and says so. One statement removes the scratch copy, and it skips a file that is the source
itself. Every step checks its status explicitly because directory mode runs `encode_file`
under `||`, where `set -e` does not apply.

## Directory mode and the queue

`-d` lists `*.mkv` under the directory recursively, excluding `*-x264.mkv` and `*-x265.mkv`, and
reads the list on file descriptor 3: HandBrakeCLI reads stdin for key commands and would consume
a list fed there. A failed file is reported and skipped; the run exits 1 if any failed.

One encode runs per `$TMPDIR`. The internal run makes a private directory with `mkdir`, puts
an empty `pid.<PID>` marker in it and renames it to `$TMPDIR/encode.lock`, so the lock never
exists without its holder's marker; it removes the lock on exit. A second run polls every 30 s.
It takes over a lock whose PID is dead by renaming the marker to its own: the rename succeeds
for one waiter only, and the lock directory stays in place throughout. A marker naming the
waiter's own PID belonged to a dead predecessor and is taken over too. A lock directory with no
marker has no holder; `rmdir` removes it only while it is empty. A run whose rename lands
inside a lock that appeared meanwhile removes its own private directory; if it was killed first,
a waiter removes that directory once its PID is dead, never a live run's. A `pid` file holding the PID,
which copies before this scheme wrote, is read as a marker. Not handled: a PID reused by an
unrelated live process keeps the lock until that process exits. Logs go to
`$TMPDIR/encode-<name>.log`.

## WSL

WSL is detected from `$WSL_DISTRO_NAME` or `/proc/version`. The script then runs
`HandBrakeCLI.exe` and converts only its `--input` and `--output` with `wslpath -w`; every
shell-side operation uses WSL paths.
