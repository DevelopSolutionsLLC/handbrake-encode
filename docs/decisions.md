# Decisions

## 001 — Replace the source after a verified encode

Decided 2026-11-20. On success the script deletes the source; the output must exist and its
duration must be within 5 % of the source's. Why: the script exists to shrink a library in
place, and keeping both copies doubles storage until someone cleans up. Forbids: deleting the
source on any path that has not checked HandBrake's exit status, the duration and the move.
Rejected: keeping sources by default, which leaves cleanup to a person. Reopen if a caller
needs the source kept; add a flag rather than change the default.

## 002 — A `mkdir` lock serialises encodes

Decided 2026-11-20. `$TMPDIR/encode.lock` is created with `mkdir`, holds the owner's PID, and is
reclaimed when that PID is dead. Why: `mkdir` is atomic on macOS, Linux and WSL, while `flock`
is absent on macOS; the earlier PID file let two waiters start together and made directory mode
wait on itself. Forbids: a check-then-write PID file. Rejected: `flock`, which macOS lacks.
Reopen if the script drops macOS.

Amended 2026-11-20. The directory is made privately with `mkdir` and renamed into place with a
`pid.<PID>` marker inside, and a dead holder's lock changes hands by renaming that marker. Why:
`mkdir` followed by a PID write left a lock without a PID that no waiter reclaimed when the
holder died in between, and reclaiming by `rm -rf` let a second waiter delete the lock the
first had just re-created, so both encoded (8 of 15 trials with eight waiters). Forbids:
removing a lock directory that holds a marker other than one's own, or a live run's private
directory inside it. A dead run's private directory stranded in a markerless lock is removed by
a waiter; left in place it blocked every waiter for good. Rejected: a PID file
claimed with `noclobber` and stolen by rename, which deadlocked 14 of 15 trials when a waiter
took a live claimant's file; an age limit for PID-less locks, which the marker makes
unnecessary.

## 003 — Encoder presets, tunes and rate control per tier

Decided 2026-11-25. x264 (below 2160p) stays two-pass ABR at the table bitrate, turbo first
pass, preset `veryslow` for film and `slower` for anime. x265 (2160p) is preset `slower`
with `psy-rdoq=2.0` under a 100 Mbit/s High-tier VBV cap, CRF 16 for film and CRF 19 for
anime; anime adds `psy-rd=1.5`. x265 adds `limit-refs=3` and x264 film adds
`deblock=-3,-3:fast-pskip=0:dct-decimate=0` to tune `film`. Anime uses explicit
`aq-mode`, `psy-rd` and deblock settings instead of the animation tune. Why: Streaming Learning
Center's x264 preset test put `placebo` at about 3 times `veryslow`'s time for a slight
quality drop (published, not measured here), and the animation tune is
built for flat cel animation, so it flattened CGI texture; `-a` must not be slower than film.
At 2160p `slower` matched `veryslow`'s VMAF at twice the speed, and the 40 Mbit/s Main-tier
cap starved action scenes (2026-11-29, #18). On eight 10 s 4K windows (six films, two
animated) `limit-refs=3` scored the same VMAF, XPSNR and fine texture as without it and
encoded 18–37% faster. The x264 film set kept 2.4–10.4% more fine texture and 0.08–0.31 dB more
XPSNR on six 10 s 1080p windows from two films at the same mean VMAF; its cost is a
1st-percentile VMAF 0.9 and 2.3 lower on two grain-heavy windows (2026-11-30, #20).
Forbids: `placebo`; the animation tune under `-a`; a bitrate in x265 `--encopts`, which `-q`
overrides; forcing `hdr10` or `hdr10-opt`; `high-tier=0` with a cap above 40 Mbit/s. Rejected: x265 two-pass at 2160p, too slow for a
fixed size the library does not need; x264 one-pass CRF, since x264 tiers keep fixed sizes;
QSV or NVENC first passes, since both passes share the encoder's stats file; x264 `keyint=24`,
a Blu-ray authoring rule these files do not follow; x265 `aq-mode=3` for anime, which doubled a
20 s 4K clip at CRF 18 (12.0 MB against 7.2 MB, 2026-11-26, #13); x265 `rd=4`, about
20% faster at equal film VMAF but 6% less anime texture; anime at CRF 18, which
spent 14% more bits than the old tune at CRF 16 for the same VMAF, where CRF 19 with
`psy-rdoq=2.0` came within 2% of the tune's size and kept 79% of the source's fine texture
against the tune's 72% (three 10 s 4K scenes, 2026-11-28, #16); x264 film deblock
`-2,-2`, which gained less texture and lost 6.5 points of 1st-percentile VMAF on the grainiest
window; x264 `mbtree=0:aq-mode=3`, which undershot the bitrate and dropped that window's
1st-percentile VMAF from 38.8 to 18.8 (2026-11-30, #20).

Amended 2026-12-18. The 2160p cap is 100 Mbit/s for film and anime instead of 60. Why: on the
two grain-heaviest 10 s 4K scenes an 80 Mbit/s cap at CRF 16 averaged 73–75 Mbit/s, so it held
grain back. Clean film grows only in scenes that reached the old cap: at CRF 16 an 80 Mbit/s
cap encoded the same stream as 60 on all four clean film cuts (#18), but Troy's heaviest scene
went from 62 to 68 Mbit/s (2026-12-14). 100 Mbit/s stays within Level 5.1 High tier (160
Mbit/s). Anime at 100 Mbit/s is untested. Assumes playback sustains 100 Mbit/s peaks. Forbids:
a per-film cap. Reopen if anime or clean film grows without a visible gain (#28).

Amended 2026-12-18. x265 encodes closed GOPs, and `-g` selects a grain recipe for 2160p film:
CRF 22 with `no-cutree:ipratio=1.1:pbratio=1.0:aq-mode=0`. Why: an open-GOP seek can decode
leading frames that reference the previous GOP, which shows blocks on decoders that keep them;
the cost of closing GOPs is estimated at 0.1–0.3% bits and was not measured. On grainy 10 s 4K
clips the grain recipe reached the same VMAF at 8% fewer bits and the same 1st-percentile VMAF
at 18% fewer than the same settings without cutree; CRF 24 lost 21–29% of the grain match on
the two grain-heaviest scenes against CRF 22. `-g` is chosen per film.
On a source below 2160p `-g` warns and the x264 tier is unchanged: resolution is known per
file, so refusing would fail every such file in a mixed `-d` directory, while `-a` with `-g`
conflicts before any file is read and exits. The test scripts and per-clip results (243 encodes
over 9 clips, 2026-12-17/18) stay on the encode host, outside the repository (#28). Forbids:
`-g` with `-a`; AQ off for clean film, where it was not tested and banding is the risk.
Rejected: `nr-inter`/`nr-intra`, worse on every metric; veryslow's search settings, 2.1 times
the encode time for under 1%; `ctu=32`, 1.5–2% more bits; `psy-rd=2.5:psy-rdoq=4.0`, worse at
equal bitrate; downscaling to 1080p and AV1, since the library stays 4K x265.

Amended 2026-12-19. `-G` scans each 2160p film and takes the grain recipe when the median
spatial noise floor is at least 1.0 (10-bit code values) and the temporal floor is at least
the spatial one; `-g` still forces the recipe, `-a` is never scanned, and without `-G`
nothing changes (#30). Why: a caller that encodes unattended never chose `-g`, so a grainy
film got the clean recipe. The spatial floor alone separated the films at hand; the temporal
condition rejects fine texture that does not change between frames, which a spatial measure
reads as noise. The 2026-12-14 ratio of spatial to temporal noise is not used: it flagged an
animated film whose noise was near zero, and in this measure it overlapped (0.13–0.42 on
grainy clips, 0.11–0.66 on clean ones). Bars and black are masked by luma because the
earlier scanner took letterbox bars for the flattest part of the picture.

Calibration, 2026-12-19, HDR10 or Dolby Vision 2160p remuxes; spatial and temporal floors:

| Source | Scanned | Spatial | Temporal | Scan | Expected |
|---|---|---|---|---|---|
| Gattaca (1997) | three 10 s clips | 1.31, 2.62, 2.91 | 4.78–9.88 | grain | grain |
| Death Becomes Her (1992) | three 10 s clips | 1.91, 2.69, 0.59 | 2.08–6.34 | grain | grain |
| Mission: Impossible II (2000) | three 10 s clips | 1.77, 2.16, 1.03 | 4.17–7.28 | grain | grain |
| Vicky Cristina Barcelona (2008) | whole film | 1.70 | 6.22 | grain | grain |
| A Beautiful Mind (2001) | three 10 s clips | 1.23, 1.70, 0.58 | 4.41–6.59 | grain | grain |
| American Psycho (2000) | three 10 s clips | 1.20, 1.17, 1.23 | 3.72–6.89 | grain | grain |
| Drive (2011) | two 10 s clips | 0.45, 1.11 | 3.98, 4.94 | undecided | clean |
| Men in Black: International (2019) | three 10 s clips | 0.67, 0.39, 0.42 | 1.02–2.48 | clean | clean |
| The Odyssey (2026) | whole film | 0.50 | 1.17 | clean | clean |
| Toy Story 5 (2026), animated | whole film | 0.50 | 1.45 | clean | clean |
| Arthur the King (2024) | three 10 s clips | 0.38, 0.41, 0.23 | 0.41–2.94 | clean | clean |

A film scanned as clips takes its middle clip. Grainy films scored 1.20 and up and clean ones
0.50 and down, so 1.0 sits in the gap and was not fitted to one film. Limits: eleven films,
three of them scanned whole. The five grainy films other than Vicky Cristina Barcelona were
picked on 2026-12-17 by the earlier scanner, not by eye. The clean labels of Drive, Men in
Black: International and Arthur the King rest on digital capture alone, and one Drive scene
scored 1.11, so a noisy digital film can cross the floor. A Vicky Cristina Barcelona encode
made with the clean recipe still scored 1.20, so the scan reads a source's own grain and
says little about an earlier encode. SDR, 8-bit and Dolby Vision profile 5 sources were not
measured, and the floor is in code values, which SDR and PQ scale differently. The other
films of the 2026-12-14 and 2026-12-17 tests (Point Break, Den of Thieves 2, Snowpiercer,
Troy, the animated film the earlier scanner flagged) were not on local disk and are
unmeasured. Whether the grain recipe bands on clean film is still untested, which is why
`-G` is opt-in. Forbids: scanning by default; a recipe for a film the scan could not
measure. Rejected: `cropdetect`, which finds one rectangle and misses fades, credits and
changing aspect ratios that the luma mask covers; a Python scanner, since `encode.sh`
depends on no interpreter; defaulting an unmeasured film to the clean recipe, since the
source is deleted after the encode. Reopen when a scanned film gets the wrong recipe: its
`Grain scan:` log line is the evidence to add here.
