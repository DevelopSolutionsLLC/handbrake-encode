# Changelog

All notable changes to this project are documented here. The format follows [Keep a Changelog](https://keepachangelog.com/en/1.1.0/) and versions follow [SemVer](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

### Added

- `-G` scans each 2160p film for grain before encoding and takes grain mode when it is grainy; it needs `ffmpeg`. The scan reads two frame pairs in each of 20 windows through the film and measures the noise left in the flattest and the most static tenth of the picture, outside letterbox bars, black and white: grain mode needs a spatial floor of at least 1.0 (10-bit PQ code values) and a temporal floor no lower. On eleven 2160p films the six grainy ones scored 1.20–2.62 and the clean and animated ones 0.38–0.50, except Drive, whose two clips scored 0.45 and 1.11. A source that is not PQ is measured on the same scale: its luma is first mapped to the PQ code value of the same luminance, as BT.1886 gamma for BT.709 and untagged sources, whose floor is 0.8, and by the BT.2100 curve for HLG, which is unmeasured. Tone-mapped to BT.709, the calibration's clean films scored 0.24–0.64 on that scale and its grainy ones 0.98–2.61; unconverted they came within 0.89 and 1.12 of the floor (#33). A scan takes 20–33 s per film. `Grain scan: … floor=… transfer=… curve=… grain_mode=…` goes to stderr and leads the encode log. `-g` forces grain mode, `-a` films and sources below 2160p are not scanned, and a film the scan cannot measure is not encoded and keeps its source (#30).
- `-g` grain mode for heavy-grain 2160p film: CRF 22 with `no-cutree:ipratio=1.1:pbratio=1.0:aq-mode=0` under the 100 Mbit/s cap. On grainy 10 s 4K clips (median BD-rate against the same settings without cutree) it reached the same VMAF at 8% fewer bits, the same 1st-percentile VMAF at 18% fewer and the same grain match at 3% fewer; cutree alone saved under 1% VMAF and cost 7% on the 1st percentile. `-a` and `-g` cannot be combined; `-g` on a source below 2160p warns and encodes the x264 tier unchanged (#28).
- `-O LANG` names the film's original languages. With English among them no other language's audio stays, so the Hindi dub that "Dual Audio [Hindi + English]" remuxes list first no longer passes as the original and gets the original flag; a non-English one keeps the first track in that language, wherever it sits. Codes may be ISO 639-1 or 639-2 (`ko` or `kor`). Without `-O`, or when no track carries that code, a non-English first track is still taken for the original.
- The kept original-language audio track gets Matroska's original flag, so a cleaner run after the encode, which sees English first, keeps it.
- `ENCODE_CLEAN_COMMAND` runs a command on each verified output, in the scratch directory or beside the source when there is none, before it replaces the source, such as a cleaner that converts PGS subtitles to SRT; a failure deletes the output and keeps the source.

### Changed

- x265 encodes closed GOPs (`no-open-gop`), so a seek never decodes leading frames that reference the previous GOP; players that kept them showed blocks after a seek. The size cost is estimated at 0.1–0.3% and was not measured (#28).
- 2160p caps VBV at 100 Mbit/s instead of 60, for film and anime. On the two grain-heaviest 10 s 4K scenes an 80 Mbit/s cap at CRF 16 averaged 73–75 Mbit/s, holding grain back. Clean film grows only in scenes that reached the old cap: at CRF 16 an 80 Mbit/s cap encoded the same stream as 60 on four clean film cuts (#18), but Troy's heaviest scene went from 62 to 68 Mbit/s. Anime at 100 Mbit/s is untested. The stream stays Level 5.1 High tier (#28).
- Every English or untagged audio track passes through, in source order, instead of at most one DTS or TrueHD track and one AC-3/E-AC-3 track; a second English track such as TrueHD Atmos beside DTS-HD MA, or a commentary, was dropped. A source with no English or untagged audio keeps every track in its first track's language (#22).
- Subtitles keep every English or untagged track and every default or forced track in any language, instead of tracks 1–10 in every language; an English, default or forced track after track 10 was dropped (#22).
- x264 runs preset `veryslow` instead of `placebo`, with a turbo first pass and HandBrake's GOP instead of the Blu-ray 1-second GOP, `me=tesa` and settings the presets already set. Streaming Learning Center's x264 preset test put `placebo` at about 3 times `veryslow`'s encode time for a slight quality drop; at 1080p Level 4.1 both presets are held to 4 reference frames.
- `-a` uses preset `slower` on both encoders, so anime encodes faster than film, and replaces the animation tune with explicit settings that keep CGI texture: x264 `bframes=8:aq-mode=3:aq-strength=0.8:psy-rd=0.8,0:deblock=-1,-1`, x265 `psy-rd=1.5:psy-rdoq=2.0:no-strong-intra-smoothing`. The tune's `psy-rd` 0.4 and weak AQ flattened texture, and on x264 its deblock 1:1 smoothed it further.
- 2160p `-a` keeps x265's default `aq-mode` 2. On a 20 s 4K Dolby Vision clip at CRF 18, `aq-mode=3` produced 12.0 MB against 7.2 MB without it; the chosen settings encoded in 349 s, against 353 s for the old `-a` and 703 s for film (#13).
- 2160p `-a` encodes at CRF 19 with `psy-rdoq=2.0` instead of CRF 16 with the animation tune. On three 10 s 4K scenes it came within 2% of the tune's bitrate (2.67 against 2.62 Mbit/s), kept 79% of the source's fine texture against 72%, scored the same VMAF (98.30 against 98.34) and encoded 1% slower; CRF 18 without `psy-rdoq=2.0` kept 80% at 14% more bits (#16). The 2160p table bitrates are gone: `-q` overrode them, so they never applied.
- 2160p caps VBV at 60 Mbit/s instead of 40, so x265 signals High tier at Level 5.1, and film encodes at preset `slower` with `psy-rdoq=2.0` instead of `veryslow`. On the highest-bitrate 10 s window of a 4K Dolby Vision film (source 75.1 Mbit/s) the cap raised VMAF from 96.30 to 96.85, the 1st-percentile frame from 91.24 to 92.27 and fine texture 4.9%, at 45.2 against 38.6 Mbit/s; an 80 Mbit/s cap encoded the same stream. `slower` scored within 0.03 VMAF of `veryslow` at 0.79–0.92 against 0.42–0.49 fps, and `psy-rdoq=2.0` added 1–3% fine texture at the same size (#18).
- x265 adds `limit-refs=3`. On eight 10 s 4K windows (six films, two animated) it scored the same VMAF, XPSNR and fine texture as without it and encoded 18–37% faster; on a grain-heavy film window 0.72 against 0.58 fps (#20).
- x264 film adds `deblock=-3,-3:fast-pskip=0:dct-decimate=0` to tune `film`. On six 10 s 1080p windows from two films it kept 2.4–10.4% more fine texture and 0.08–0.31 dB more XPSNR at the same mean VMAF and encode time; the 1st-percentile VMAF fell 0.9 and 2.3 on the two grainiest windows (#20).
- x265 no longer forces `hdr10:hdr10-opt`. HandBrake sets `hdr10-opt` and passes the mastering display and content light level for an HDR10 source, and x265 then emits the HDR10 SEI; forced on an SDR 2160p source, `hdr10-opt` only logged an x265 error.

### Fixed

- A source is kept when `ENCODE_CLEAN_COMMAND` exits 0 but leaves a missing, empty, short or audio-less output: the output is checked again after the hook. Without a scratch directory a hook that removed the output had left neither file, and one that emptied it had replaced the source with a 0-byte file (#36).
- `-O kor` matches a track tagged `ko`: codes compare in ISO 639-1, which mediainfo prints. Three-letter codes had matched nothing, so the original-language track was dropped and the source deleted (#36).
- A track titled "Director's Cut DTS-HD MA 7.1" stays: only commentary and description titles drop a track. Any title containing "director" had been dropped (#36).
- An English-tagged track beats an untagged one of the same codec; an untagged first track had displaced it (#36).
- `-G` keeps an 8-bit source and Dolby Vision profile 5 (no PQ or HLG transfer tag) unscanned with "Encode it with -g or without -G", instead of measuring them on an uncalibrated scale (#35, #36).
- Audio follows one rule instead of keeping every English track: English DTS, else English TrueHD/Atmos, each with an English AC-3 (else E-AC-3), comes first and is the default; TrueHD without one gets a 640 kbit/s 5.1 AC-3 encoded from it, since most Plex clients play neither DTS nor TrueHD. A first track not in English (a foreign film's original) follows, and stays alone when there is no English. Commentary and description tracks are dropped. Subtitles keep English and untagged tracks except commentary; flagged tracks in other languages are dropped. A foreign film with an English dub had lost its original audio (#26).
- LPCM audio passes through instead of being re-encoded to AAC: `--audio-copy-mask` names every codec HandBrake can copy, and a track it cannot copy becomes 24-bit FLAC. An output whose audio languages differ from the kept tracks keeps the source (#24).
- Subtitle flags land on the right tracks after a foreign audio scan hit that replaced its listed copy: the hit, read from the encode log, takes its own flags to track 1. Before, flags were copied in source order onto reordered tracks (#24).
- A source whose first kept audio track is not English runs no foreign audio scan: there `--native-language` added the first English subtitle as default, and the script then marked it forced (#24).
- Subtitle default and forced flags survive the encode: HandBrake dropped them, so a source's forced track no longer showed on its own in Plex. The flags are copied from the source with `mkvpropedit`; a subtitle track-count mismatch keeps the source.
- An output that lost the source's Dolby Vision or HDR10 metadata keeps the source. A HandBrakeCLI built without libdovi, such as Homebrew's or Debian's, dropped Dolby Vision and exited 0, and the source was deleted.
- Directory mode no longer stops after the first file: it waited on its own PID, and HandBrakeCLI could consume the file list from stdin.
- Directory mode skips earlier outputs (`*-x264.mkv`, `*-x265.mkv`) instead of re-encoding them.
- A failed copy, encode or move keeps the source in directory mode too; previously a failed move from the scratch directory still deleted it.
- Audio takes the first DTS track, else the first TrueHD/MLP track, preferring English within each format, so DTS in any language still wins over English TrueHD. The compatibility track is kept only in the main track's language; a Hindi E-AC-3 track no longer rides along with English TrueHD. When the main track has no language tag, the compatibility track is the first English AC-3/E-AC-3 track, else the first in any language.
- Two queued runs no longer start together when the running encode finishes.
- Sources with two video streams report the first stream's resolution.
- A scratch directory (`-e`) that is the source directory under another path, such as a symlink, encodes in place; previously the copy onto itself failed and the cleanup deleted the source.
- Two waiters that saw the same dead lock holder no longer both start: the second deleted the lock the first had just re-created.
- A lock whose holder died before recording its PID, that names the waiting run's own reused PID, or that holds only a dead run's leftover directory is reclaimed instead of blocking the queue forever.

### Changed

- `mkvpropedit` (MKVToolNix) is a required dependency.
- The queue lock is `$TMPDIR/encode.lock` (a directory) holding a `pid.<PID>` marker; logs go to `$TMPDIR`.
- `ENCODE_POOLS` overrides the x265 pool count.
- A bare `encode.sh` prints usage and exits 0; dependencies are checked after options parse.
- `AGENTS.md` replaces `CLAUDE.md`; documentation follows the Cadence repository standard.

### Added

- A Dolby Vision source is tested with a 2 s encode before the full one: a HandBrakeCLI without libdovi stops it and keeps the source. `ENCODE_ALLOW_DV_LOSS=1` turns that into a warning and accepts HDR10-only output.
- `ENCODE_WRAPPER` runs the detached worker under a caller's command, such as a job lease.
- `tests/run.sh`, the gate: `bash -n`, `shellcheck` and behaviour checks against stubbed tools.
