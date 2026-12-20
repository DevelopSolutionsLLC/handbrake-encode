# Architecture

`encode.sh` is one Bash script. `main` parses options, checks dependencies, and relaunches
itself inside `screen -S encoding` with the hidden `--_internal` flag, so an encode survives an
SSH disconnect. `ENCODE_WRAPPER`, when set, is shell words that run before the internal run,
so a caller's job lease covers the whole worker. The internal run takes the queue lock and
encodes one file or a directory. `ENCODE_CLEAN_COMMAND`, when set, is shell words run with the
verified output's path, in the scratch directory or beside the source when there is none, after
the subtitle flags are copied and before the move; its output goes to the encode log. A failure,
or an output that afterwards is missing, differs from the source's duration by more than 5 %,
lacks one of its HDR formats or has no audio track when the source has one, deletes the output
and keeps the source.

## Codec and bitrate

`mediainfo` reads the first video stream's height; Dolby Vision dual-layer sources carry a
second stream, which is ignored.

| Tier | Height | Codec | Film rate | Anime rate | VBV cap and buffer, kbit/s |
|---|---|---|---|---|---|
| SD/720p | < 1080 | x264 | 7010 kbit/s | 2460 kbit/s | 20000 |
| 1080p | 1080–2159 | x264 | 14020 kbit/s | 4920 kbit/s | 30000 |
| 2160p | ≥ 2160 | x265 10-bit | CRF 16 | CRF 19 | 100000 |

- x264: two-pass ABR at the table bitrate with a turbo first pass, High 4.1, HandBrake's
  GOP (keyint 10 × fps). Film: preset `veryslow`, tune `film`,
  `deblock=-3,-3:fast-pskip=0:dct-decimate=0`. Anime: preset `slower`, no
  tune, `bframes=8:aq-mode=3:aq-strength=0.8:psy-rd=0.8,0:deblock=-1,-1`.
- x265: Main10 5.1, preset `slower`, CRF from the table with VBV capped at the buffer, no
  SAO, deblock `-1,-1`, `psy-rdoq=2.0`, `limit-refs=3`, closed GOPs (`no-open-gop`), no
  tune. A cap above Main tier's 40000 makes x265 signal High tier. Anime adds
  `psy-rd=1.5:no-strong-intra-smoothing`. Grain mode (`-g`, 2160p only, not with `-a`)
  encodes at CRF 22 and adds `no-cutree:ipratio=1.1:pbratio=1.0:aq-mode=0`; on a source
  below 2160p `-g` warns on stderr and the x264 tier is unchanged. `-G` chooses grain mode
  per film from a [grain scan](#grain-scan).
- HDR: HandBrake sets `hdr10-opt`, the mastering display and content light level from an
  HDR10 source (PQ, BT.2020, 10-bit) and leaves an SDR source unflagged; the script only
  checks that the output kept the source's HDR formats.
- Threads: `nproc − 2` (`hw.ncpu − 2` on macOS), passed to x265 only as `pools=`;
  `ENCODE_POOLS` overrides it. x264 uses HandBrake's default threading.
- Frames are never cropped or scaled: `--crop 0:0:0:0`, no `-X`/`-Y`.

## Grain scan

`-G` measures each 2160p source before it is copied or encoded and takes grain mode when the
film is grainy. `-g` forces grain mode and `-a` the anime recipe without a scan, and a source
below 2160p is not scanned and gets no warning. `-G` needs `ffmpeg` on the PATH; the other
modes do not.

`measure_grain` reads 20 windows spread evenly through the film (the middle of each
twentieth of `mediainfo`'s duration), three consecutive luma frames each, seeking to the
keyframe before the window. One `ffmpeg` filter graph per window reduces every 16×16 block
of each of the two frame pairs to three means: luma, the absolute difference from a 3×3 mean
(spatial noise) and the absolute difference from the previous frame (temporal noise). `awk`
reads the block values through `od` and keeps, per pair, the 10th percentile over blocks of
each difference: its value in the flattest and the most static tenth of the picture, where
no detail or motion adds to the noise. Blocks whose mean luma is under 80 or over 800 (10-bit
code values) are left out, which removes letterbox and pillarbox bars, fades and credits; a
pair with under a tenth of its blocks left is not measured. 8-bit sources scale to the same
units.

Noise is measured in PQ code values whatever the source's transfer, because gamma and PQ put
the same noise on different numbers of code values: one BT.709 code value is 1.2 PQ code
values near black, 0.4 at mid-grey and 0.3 in highlights. `detect_grain` reads the transfer
characteristics from `mediainfo` and picks a curve:

| Transfer | Curve | Luma before measuring | Floor |
|---|---|---|---|
| PQ (SMPTE ST 2084) | `pq` | unchanged | 1.0 |
| HLG | `hlg` | mapped to PQ through the BT.2100 HLG curve on a 1000 cd/m² display | 1.0 |
| anything else, or none | `gamma` | mapped to PQ through BT.1886 gamma 2.4 on a 100 cd/m² display | 0.8 |

`pq_luma_filter` builds the mapping as an `ffmpeg` `lut` on 16-bit luma, ahead of the
differences, so the luma mask applies to the converted values too: BT.709 white becomes PQ
509 and is measured. The `gamma` floor is lower because an SDR grade compresses highlights
and the grain in them. HLG follows from the standard's constants and has not been measured
on a source.

The film's score is the median of each floor over the measured pairs. It is grainy when the
spatial floor is at least the curve's floor and the temporal floor is at least the spatial
one: texture that does not change between frames is detail, not grain. The line `Grain scan:
spatial=… temporal=… floor=… transfer=… curve=… pairs=… grainy_pairs=… grain_mode=…` goes to
stderr and is the first line of the encode log; `transfer` is `mediainfo`'s value with
spaces as underscores, or `unknown`, and `grainy_pairs` counts the pairs at or above the
floor. Fewer than 10 measured pairs fail the file and keep the source, since a film that was
not measured has no safe recipe. Decision 003 holds the calibration and its limits. Measured
2026-12-19 on 2160p HEVC remuxes: 20 s on an 18-core Mac, 29–33 s with two decoder threads
at nice 19 beside a running encode.

## Audio and subtitles

English always comes first; `-O` names the film's original languages. A track's position is its
line in `mediainfo`'s list, the order HandBrake numbers tracks in.

Audio: a track whose title names a commentary or a description never stays; a "Director's Cut"
title does. The English pick is the first DTS track, else the first TrueHD/Atmos track, each
followed by the first AC-3 track (else E-AC-3), each the first English-tagged (`en*`) track of
its codec, else the first untagged one, because most Plex
clients play neither DTS nor TrueHD; a TrueHD track with neither gets an AC-3 encoded from it at
640 kbit/s 5.1. With no DTS or TrueHD the first English track stays alone. The original-language
track follows the English pick. `-O` names the film's original languages (ISO 639 codes, such as
those Wikidata gives): a non-English one keeps the first track in that language, and a list that
includes English keeps no other language, so the Hindi dub that "Dual Audio [Hindi + English]"
remuxes list first goes. Without `-O`, or when no track carries a non-English original's code
(Wikidata's `yue` against a disc's `zh`), a first track not in English (primary subtag) is taken
for the original; without `-O` that keeps such a dub. With no English the original stays alone, and with nothing
else track 1 does. HandBrake makes the
first output track the default, so English plays first whenever it exists. After the encode,
`mkvpropedit` sets the original flag on that kept non-English track, so a later cleaner that
finds English first can still tell the original from a dub. `--audio-copy-mask` names every codec
HandBrake 1.11.2 can copy, LPCM included, which its default mask leaves out; a track it still
cannot copy is encoded to 24-bit FLAC (`--audio-fallback flac24`) instead of AAC.
`validate_output` fails an output whose audio languages (primary subtag, in order) differ from
the kept tracks', so a dropped or renumbered track keeps the source.

Subtitles: every English or untagged track whose title does not name a commentary. HandBrake runs its foreign audio search only when the first audio track is English
(`libhb/preset.c`); under other audio, `--native-language` instead adds the first English
subtitle as default. So the script passes `--native-language eng --subtitle scan,<list>
--subtitle-default scan --subtitle-forced scan` only when the first kept audio track is
English, and `--subtitle <list>` otherwise.

Both flag options take an optional value written with `=` (`test/test.c:2317,2319`), so the
separate word `scan` is not their value. Without a value, `--subtitle-default` sets track 1
default and `--subtitle-forced` an empty list that `test_sub_list` reads as track 1
(`test/test.c:2698-2714,787-795`); track 1 is the scan, which HandBrake 1.11.2 otherwise skips
when a single candidate is found (measured 2026-11-25). This holds only while `scan` leads the
`--subtitle` list.

HandBrake drops the Matroska default and forced flags and offers no option to keep them.
After validation, `copy_subtitle_flags` reads each kept source track's flags with `mediainfo`
and sets them on the output with `mkvpropedit`, matching tracks in order. A scan hit is logged
as `Found a subtitle candidate with id 0x…`, the track's Matroska StreamOrder. When the hit
shows only some events as forced, it is an extra first track, set default and forced, and the
kept tracks follow. When HandBrake removed its listed copy instead, the track count is
unchanged and the hit leads the output, so its own flags move to track 1 and the rest follow
in order. Any other difference in track count, or an extra track without a scan, fails the
encode.

## Replacing the source

The source is copied to the scratch directory (`-e`, default `/mnt/SSD`), encoded there, and
the output moved back. When the scratch directory is the source directory, HandBrake writes
beside the source; the two are compared with `-ef`, so a symlink or a second mount path to the
source directory counts as the same. A scratch directory missing at runtime falls back to the
source directory with a warning.

The source is deleted only after HandBrake exits 0, the output exists, both durations parse,
they differ by ≤ 5 %, every HDR format of the source's first video stream (Dolby Vision,
SMPTE ST 2086, SMPTE ST 2094) is in the output's, the output's audio languages match the kept
tracks', the subtitle flags were copied, the original-language track was flagged,
`ENCODE_CLEAN_COMMAND` (when set) succeeded and the output still passed the file, duration, HDR
and audio-track checks after it, and the move back succeeded. A HandBrakeCLI built without libdovi drops Dolby Vision and exits 0, so the HDR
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
