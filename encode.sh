#!/bin/bash
# Encode video with HandBrakeCLI, verify the output, then replace the source.
# Copyright (c) 2019 Victor T. Chevalier. GNU GPL; no warranty.
set -euo pipefail

TMP_ROOT="${TMPDIR:-/tmp}"
TMP_ROOT="${TMP_ROOT%/}"
LOGDIR="$TMP_ROOT"
LOCK_DIR="$TMP_ROOT/encode.lock"
LOCK_HOLDER=""
HANDBRAKE=""
MEDIAINFO=""
MKVPROPEDIT=""
FFMPEG=""
IS_WSL=0
DV_SUPPORTED=0

ANIME=0
GRAIN=0
GRAIN_AUTO=0
ORIGINAL_LANG=""
ENCODE_DIR="/mnt/SSD"
INFILE=""
DIR=""
INTERNAL=0

SRC_WIDTH=0
SRC_HEIGHT=0
BITRATE=0
QUALITY=0
BUFFER=0
THREADS=1
OPTIONS=""
CODEC_TAG=""
AUDIO_OPTS=""
ORIGINAL_AUDIO=0
# Per file: 1 when the 2160p grain recipe applies; the scan result for the log.
FILE_GRAIN=0
GRAIN_NOTE=""

is_wsl() {
    [[ -n "${WSL_DISTRO_NAME:-}" ]] || grep -qi microsoft /proc/version 2>/dev/null
}
is_wsl && IS_WSL=1

to_win_path() {
    if [[ $IS_WSL -eq 1 ]]; then
        wslpath -w "$1"
    else
        echo "$1"
    fi
}

usage() {
    echo "Usage: $0 [-a | -g] [-G] [-O lang] [-e encode_dir] {-f media.mkv | -d dir}"
    echo "  -f FILE   Single file to encode"
    echo "  -d DIR    Encode every .mkv under DIR, one at a time"
    echo "  -a        Anime mode (faster preset, tweaks, rate)"
    echo "  -g        Grain mode for heavy-grain 2160p film (CRF 22, no cutree or AQ)"
    echo "  -G        Scan each 2160p film for grain and use grain mode when it is grainy;"
    echo "            needs ffmpeg. -g forces grain mode; under -a nothing is scanned."
    echo "  -O LANG   The film's original language(s), ISO 639 codes such as ko, kor or en,fr:"
    echo "            a non-English one keeps its audio after English; with English,"
    echo "            no other language stays (a dub). Unknown keeps a non-English first track."
    echo "  -e DIR    Scratch directory for encoding (SSD/tmpfs)"
    exit "${1:-0}"
}

check_deps() {
    if [[ $IS_WSL -eq 1 ]]; then
        HANDBRAKE=$(command -v HandBrakeCLI.exe) || true
    else
        HANDBRAKE=$(command -v HandBrakeCLI) || true
    fi
    MEDIAINFO=$(command -v mediainfo) || true
    MKVPROPEDIT=$(command -v mkvpropedit) || true
    local screen_bin
    screen_bin=$(command -v screen) || true

    if [[ -z "$HANDBRAKE" ]]; then
        echo "Please install HandBrakeCLI" >&2
        exit 1
    fi
    if [[ -z "$MEDIAINFO" ]]; then
        echo "Please install mediainfo" >&2
        exit 1
    fi
    if [[ -z "$MKVPROPEDIT" ]]; then
        echo "Please install mkvtoolnix (mkvpropedit)" >&2
        exit 1
    fi
    if [[ -z "$screen_bin" ]]; then
        echo "Please install screen" >&2
        exit 1
    fi
    if [[ $GRAIN_AUTO -eq 1 && $GRAIN -eq 0 && $ANIME -eq 0 ]]; then
        FFMPEG=$(command -v ffmpeg) || true
        if [[ -z "$FFMPEG" ]]; then
            echo "Please install ffmpeg: -G scans the source with it" >&2
            exit 1
        fi
    fi
}

detect_threads() {
    if [[ "$(uname)" == "Darwin" ]]; then
        THREADS=$(sysctl -n hw.ncpu)
    else
        THREADS=$(nproc 2>/dev/null || lscpu | grep -E '^CPU\(s\):' | awk '{print $2}')
    fi
    if [[ $THREADS -gt 2 ]]; then
        THREADS=$((THREADS - 2))
    fi
    # A pinned cpuset can measure faster with a set count than nproc - 2.
    if [[ ${ENCODE_POOLS:-} =~ ^[1-9][0-9]*$ ]]; then
        THREADS=$ENCODE_POOLS
    fi
}

detect_resolution() {
    local file="$1"
    SRC_WIDTH=$("$MEDIAINFO" --Inform="Video;%Width%\n" "$file")
    SRC_HEIGHT=$("$MEDIAINFO" --Inform="Video;%Height%\n" "$file")
    # Dolby Vision dual-layer sources carry a second video stream.
    SRC_WIDTH=${SRC_WIDTH%%$'\n'*}
    SRC_HEIGHT=${SRC_HEIGHT%%$'\n'*}

    if [[ ! $SRC_WIDTH =~ ^[1-9][0-9]*$ || ! $SRC_HEIGHT =~ ^[1-9][0-9]*$ ]]; then
        echo "ERROR: Cannot detect resolution for: $file" >&2
        return 1
    fi
}

validate_input_file() {
    local file="$1"

    if [[ ! -f "$file" ]]; then
        echo "ERROR: File not found: $file" >&2
        return 1
    fi
    if [[ ! -r "$file" ]]; then
        echo "ERROR: File is not readable: $file" >&2
        echo "Fix permissions, for example: chmod u+r -- \"$file\"" >&2
        return 1
    fi
}

# x264 tiers set BITRATE (two-pass); the x265 tier sets QUALITY (CRF), and
# BUFFER caps both.
lookup_bitrate() {
    local height="$1"
    local anime="$2"
    local grain="$3"

    if [[ $height -ge 2160 ]]; then
        if [[ "$anime" == "1" ]]; then
            QUALITY=19
        elif [[ "$grain" == "1" ]]; then
            QUALITY=22
        else
            QUALITY=16
        fi
        # Above Main tier's 40000 x265 signals High tier; 40000 starved
        # action scenes, and heavy grain filled an 80000 cap (#18, #28).
        BUFFER=100000
    elif [[ $height -ge 1080 ]]; then
        if [[ "$anime" == "1" ]]; then
            BITRATE=4920
        else
            BITRATE=14020
        fi
        BUFFER=30000
    else
        if [[ "$anime" == "1" ]]; then
            BITRATE=2460
        else
            BITRATE=7010
        fi
        BUFFER=20000
    fi
}

# Print "positions encoders" for the audio to keep: the English pick first, so
# English is the default, then the original-language track. $2 lists the
# film's original languages (-O): a non-English one keeps its first track; one
# that includes English keeps no other language, so a dub listed first, as in
# "Dual Audio [Hindi + English]" remuxes, goes. Without $2, or when no track
# carries a non-English original's code (Cantonese yue against a zh track), a
# first track not in English is taken for the original.
# The English pick is DTS, else TrueHD/Atmos, each with an AC-3 (else E-AC-3)
# because most Plex clients cannot play either; TrueHD without one gets an
# AC-3 encoded from it. Each is the first English-tagged track of its codec,
# else the first untagged one. Commentary and description tracks never stay;
# a "Director's Cut" title does. Codes compare in ISO 639-1, which mediainfo
# prints, so -O kor matches a track tagged ko.
# Lines are "pos:format:lang:title"; a track's position is its line number.
# Prints "positions encoders original", original being the output number of
# the non-English track kept as the original, or 0.
pick_audio_tracks() {
    awk -F: -v orig="${2:-}" '
        function iso1(c) { return (c in m) ? m[c] : c }
        function take(k) { if (!(k c in at)) at[k c] = n }
        function pick(k) { return (k "t" in at) ? at[k "t"] : ((k "u" in at) ? at[k "u"] : 0) }
        BEGIN {
            np = split("eng en fre fr fra fr ger de deu de spa es ita it por pt jpn ja " \
                "kor ko chi zh zho zh rus ru hin hi ara ar dut nl nld nl swe sv " \
                "nor no nob nb dan da fin fi pol pl tur tr gre el ell el heb he " \
                "tha th vie vi ind id may ms msa ms cze cs ces cs hun hu rum ro " \
                "ron ro ukr uk per fa fas fa tam ta tel te ice is isl is", p, " ")
            for (i = 1; i < np; i += 2) m[p[i]] = p[i + 1]
            norig = split(tolower(orig), o, ",")
            for (i = 1; i <= norig; i++) {
                o[i] = iso1(o[i]); want[o[i]] = 1; if (o[i] == "en") enorig = 1
            }
        }
        NF == 0 { next }
        {
            n++; f = tolower($2); l = tolower($3); sub(/-.*/, "", l); l = iso1(l)
            t = $0; sub(/^[^:]*:[^:]*:[^:]*:?/, "", t)
            if (tolower(t) ~ /comment|descri/) next
            if (!first) { first = n; flang = l }
            if (l != "" && l != "en") { if (!opos && (l in want)) opos = n; next }
            c = (l == "en") ? "t" : "u"
            if (f ~ /^dts/) take("dts")
            if (f ~ /^(truehd|mlp)/) take("thd")
            if (f == "ac-3") take("ac3")
            if (f ~ /^e-ac-3/) take("eac3")
            take("eng")
        }
        function add(p, e) { pos = pos sep p; enc = enc sep e; sep = ","; kept++ }
        END {
            if (!first) { print "1 copy 0"; exit }
            dts = pick("dts"); thd = pick("thd"); eng = pick("eng")
            ac3 = pick("ac3"); eac3 = pick("eac3")
            comp = ac3 ? ac3 : eac3
            if (dts) { add(dts, "copy"); if (comp) add(comp, "copy") }
            else if (thd) { add(thd, "copy"); if (comp) add(comp, "copy"); else add(thd, "ac3") }
            else if (eng) add(eng, "copy")
            if (!norig) { if (flang != "" && flang != "en") { add(first, "copy"); orig = kept } }
            else if (!enorig && opos) { add(opos, "copy"); orig = kept }
            else if (!enorig && flang != "" && flang != "en") { add(first, "copy"); orig = kept }
            if (pos == "") add(first, "copy")
            print pos " " enc " " orig + 0
        }' <<< "$1"
}

audio_info() {
    "$MEDIAINFO" --Inform="Audio;%StreamKindPos%:%Format%:%Language%:%Title%\n" "$1"
}

# Print the audio track positions encode.sh keeps, comma-separated, in output
# order; a position repeats for an AC-3 encoded from it.
kept_audio_tracks() {
    local pick
    pick=$(pick_audio_tracks "$(audio_info "$1")" "$ORIGINAL_LANG")
    echo "${pick%% *}"
}

# Print the primary language subtags of a file's audio tracks, comma-separated;
# with a position list, of those tracks in the list's order.
audio_languages() {
    audio_info "$1" | awk -F: -v keep="${2:-}" 'NF == 0 { next }
        { n++; l = $3; sub(/-.*/, "", l); lang[n] = l }
        END {
            if (keep == "") for (i = 1; i <= n; i++) out = out (i > 1 ? "," : "") lang[i]
            else { k = split(keep, p, ","); for (i = 1; i <= k; i++) out = out (i > 1 ? "," : "") lang[p[i]] }
            print out
        }'
}

# Succeed when the first kept audio track is English: HandBrake runs the
# foreign audio scan only then (libhb/preset.c).
first_audio_english() {
    local first
    first=$(kept_audio_tracks "$1")
    [[ $(audio_languages "$1" "${first%%,*}") == en ]]
}

detect_audio_tracks() {
    local pick tracks encoders
    pick=$(pick_audio_tracks "$(audio_info "$1")" "$ORIGINAL_LANG")
    read -r tracks encoders ORIGINAL_AUDIO <<< "$pick"
    # Every codec HandBrake can copy is allowed, so LPCM is not re-encoded;
    # a track it cannot copy becomes lossless FLAC instead of AAC.
    AUDIO_OPTS="-a $tracks -E $encoders --audio-copy-mask"
    AUDIO_OPTS="$AUDIO_OPTS aac,ac3,eac3,truehd,dts,dtshd,mp2,mp3,opus,vorbis,flac,alac,pcm"
    AUDIO_OPTS="$AUDIO_OPTS --audio-fallback flac24"
    if [[ $encoders == *ac3* ]]; then
        # HandBrake ignores bitrate and mixdown on a copied track.
        local rates=${encoders//copy/640} mixes=${encoders//copy/5point1}
        AUDIO_OPTS="$AUDIO_OPTS -B ${rates//ac3/640} -6 ${mixes//ac3/5point1}"
    fi
}

# Print the ffmpeg filter that maps luma of transfer class $1 (gamma or hlg) to
# the PQ code value of the same luminance, so that every transfer is measured
# on one scale; print nothing for pq. Gamma is BT.1886 on a 100 cd/m2 display,
# HLG the BT.2100 curve on a 1000 cd/m2 one. 4096 and 56064 are 10-bit black
# (64) and the black-to-white span (876) in 16-bit.
pq_luma_filter() {
    local signal="clip((val-4096)/56064,0,1)" light
    case $1 in
        gamma) light="0.01*pow($signal,2.4)" ;;
        hlg) light="st(1,$signal);0.1*pow(if(lte(ld(1),0.5),ld(1)*ld(1)/3,"
            light+="(exp((ld(1)-0.55991073)/0.17883277)+0.28466892)/12),1.2)" ;;
        *) return 0 ;;
    esac
    printf "format=gray16le,lut=y='st(0,pow(%s,0.1593017578125));" "$light"
    printf "4096+56064*pow((0.8359375+18.8515625*ld(0))/(1+18.6875*ld(0)),78.84375)',"
}

# Print "spatial temporal pairs grainy" for a film: medians, over frame pairs
# from 20 windows spread through it, of two noise floors in 10-bit PQ code
# values, then the pairs measured and those whose spatial floor reaches $5.
# Per pair and 16x16 block, spatial is the mean |luma - 3x3 mean| and temporal
# the mean |luma - previous frame|; each floor is the 10th percentile over
# blocks, so it reads flat and static areas, where only noise is left.
# Blocks near black or white (letterbox bars, fades, credits) are left out,
# and a pair with under a tenth of its blocks left is not measured.
# $2 is the duration in ms, $3 and $4 the frame size, $6 the transfer class.
measure_grain() {
    local file="$1" duration="$2" bw=$(( $3 / 16 )) bh=$(( $4 / 16 )) floor="$5"
    local windows=20 i=0 at graph
    # extractplanes keeps the code values; a format conversion could rescale.
    graph="[0:v:0]extractplanes=y,$(pq_luma_filter "$6")split=3[a][b][c];"
    graph+="[a]trim=start_frame=1,format=gray16le,scale=$bw:$bh:flags=area[m];"
    graph+="[b]trim=start_frame=1,split[b1][b2];[b2]avgblur=1[bl];"
    graph+="[b1][bl]blend=all_mode=difference,format=gray16le,scale=$bw:$bh:flags=area[s];"
    graph+="[c]tblend=all_mode=difference,format=gray16le,scale=$bw:$bh:flags=area[t];"
    graph+="[m][s][t]hstack=inputs=3[o]"
    while [[ $i -lt $windows ]]; do
        at=$(awk -v d="$duration" -v i="$i" -v n="$windows" 'BEGIN { printf "%.3f", d * (i + 0.5) / n / 1000 }')
        # A window that cannot be read adds no pairs; the caller counts them.
        "$FFMPEG" -nostdin -v error -noaccurate_seek -ss "$at" -i "$file" \
            -filter_complex "$graph" -map '[o]' -frames:v 2 -an -sn -dn \
            -f rawvideo -pix_fmt gray16le - < /dev/null || true
        i=$(( i + 1 ))
    done | od -An -v -tu2 | awk -v bw="$bw" -v bh="$bh" -v floor="$floor" '
        function low(hist, n,    v, c) {
            for (v = 0; v < 65536; v++) if (v in hist) { c += hist[v]; if (c >= n / 10) return v / 64 }
            return 0
        }
        function median(a, n,    i, j, t) {
            for (i = 1; i <= n; i++) for (j = i + 1; j <= n; j++) if (a[j] < a[i]) { t = a[i]; a[i] = a[j]; a[j] = t }
            return n ? a[int((n + 1) / 2)] : 0
        }
        function pair(    k, live, hs, ht) {
            split("", hs); split("", ht)
            for (k = 0; k < bw * bh; k++) {
                # 16-bit: 5120 and 51200 are 10-bit luma 80 and 800.
                if (M[k] < 5120 || M[k] > 51200) continue
                live++; hs[S[k]]++; ht[T[k]]++
            }
            if (live < bw * bh / 10) return
            pairs++; s[pairs] = low(hs, live); t[pairs] = low(ht, live)
            if (s[pairs] >= floor) grainy++
        }
        {
            for (f = 1; f <= NF; f++) {
                col = pos % (3 * bw); k = int(pos / (3 * bw)) * bw + col % bw
                if (col < bw) M[k] = $f; else if (col < 2 * bw) S[k] = $f; else T[k] = $f
                if (++pos == 3 * bw * bh) { pair(); pos = 0 }
            }
        }
        END { printf "%.2f %.2f %d %d\n", median(s, pairs), median(t, pairs), pairs, grainy }'
}

# Set FILE_GRAIN for a 2160p film from its measured grain: 1 when the spatial
# floor is at least 1.0 and the temporal floor at least the spatial one, since
# texture that stays put between frames is detail, not grain. The floor is in
# PQ code values. A source that is neither PQ nor HLG is read as gamma, and
# its floor is 0.8: an SDR grade compresses highlights and their grain.
# Fewer than 10 measured pairs is a failure: the source is deleted after the
# encode, so an unmeasured film must not get a recipe by default. 8-bit and
# Dolby Vision without a PQ or HLG tag (profile 5) are unmeasured, too (#35).
detect_grain() {
    local file="$1" floor=1.0 duration transfer curve depth spatial temporal pairs grainy
    duration=$("$MEDIAINFO" --Inform="General;%Duration%" "$file")
    duration=${duration%%.*}
    if [[ ! $duration =~ ^[1-9][0-9]*$ ]]; then
        echo "ERROR: Grain scan: no duration for $file" >&2
        return 1
    fi
    transfer=$("$MEDIAINFO" --Inform="Video;%transfer_characteristics%\n" "$file" | head -n 1)
    case $transfer in
        PQ*|*2084*) curve=pq ;;
        HLG*) curve=hlg ;;
        *) curve=gamma floor=0.8 ;;
    esac
    transfer=${transfer:-unknown}
    depth=$("$MEDIAINFO" --Inform="Video;%BitDepth%\n" "$file" | head -n 1)
    if [[ $depth == 8 ]]; then
        echo "ERROR: Grain scan: 8-bit $file is not calibrated; keeping it." \
            "Encode it with -g or without -G" >&2
        return 1
    fi
    if [[ $curve == gamma && $(hdr_format "$file") == *"Dolby Vision"* ]]; then
        echo "ERROR: Grain scan: Dolby Vision without a PQ or HLG transfer in $file" \
            "is not calibrated; keeping it. Encode it with -g or without -G" >&2
        return 1
    fi
    read -r spatial temporal pairs grainy \
        <<< "$(measure_grain "$file" "$duration" "$SRC_WIDTH" "$SRC_HEIGHT" "$floor" "$curve")"
    if [[ ! ${pairs:-} =~ ^[0-9]+$ || $pairs -lt 10 ]]; then
        echo "ERROR: Grain scan measured ${pairs:-0} of 40 frame pairs in $file; keeping it." \
            "Encode it with -g or without -G" >&2
        return 1
    fi
    FILE_GRAIN=$(awk -v s="$spatial" -v t="$temporal" -v f="$floor" 'BEGIN { print (s >= f && t >= s) ? 1 : 0 }')
    GRAIN_NOTE="Grain scan: spatial=$spatial temporal=$temporal floor=$floor transfer=${transfer// /_}"
    GRAIN_NOTE+=" curve=$curve pairs=$pairs grainy_pairs=$grainy grain_mode=$FILE_GRAIN"
    echo "$GRAIN_NOTE" >&2
}

build_encoder_options() {
    local infile="$1"

    detect_resolution "$infile" || return 1
    FILE_GRAIN=$GRAIN
    GRAIN_NOTE=""
    # -g and -a each settle the recipe, and grain mode exists at 2160p only.
    if [[ $GRAIN_AUTO -eq 1 && $GRAIN -eq 0 && $ANIME -eq 0 && $SRC_HEIGHT -ge 2160 ]]; then
        detect_grain "$infile" || return 1
    fi
    lookup_bitrate "$SRC_HEIGHT" "$ANIME" "$FILE_GRAIN"
    detect_audio_tracks "$infile"
    detect_threads

    OPTIONS="--crop 0:0:0:0 --auto-anamorphic --markers"
    OPTIONS="$OPTIONS $AUDIO_OPTS"
    local subs
    subs=$(pick_subtitle_tracks "$(subtitle_info "$infile")")
    if first_audio_english "$infile"; then
        # Without both scan options HandBrake 1.11.2 skips the foreign audio pass.
        OPTIONS="$OPTIONS --native-language eng --subtitle scan${subs:+,$subs} --subtitle-default scan --subtitle-forced scan"
    elif [[ -n "$subs" ]]; then
        # Under other audio --native-language adds a default English subtitle.
        OPTIONS="$OPTIONS --subtitle $subs"
    fi

    if [[ $SRC_HEIGHT -ge 2160 ]]; then
        CODEC_TAG="x265"
        local anime_opts=""
        # The animation tune's psy-rd 0.4 and aq-strength 0.4 flatten texture;
        # aq-mode 3 doubled anime's size at CRF 18 (#13 clip run).
        if [[ "$ANIME" == "1" ]]; then
            anime_opts=":psy-rd=1.5:no-strong-intra-smoothing"
        fi
        # cutree and AQ starve grain: this recipe held VMAF at 8% and
        # 1st-percentile VMAF at 18% fewer bits than no-cutree alone (#28).
        local grain_opts=""
        if [[ "$FILE_GRAIN" == "1" ]]; then
            grain_opts=":no-cutree:ipratio=1.1:pbratio=1.0:aq-mode=0"
        fi

        OPTIONS="$OPTIONS --encoder x265_10bit --encoder-profile main10 --encoder-level 5.1"
        # slower matched veryslow's VMAF at twice the speed, psy-rdoq 2 keeps
        # texture at the same size, limit-refs 3 is 18-37% faster (#18, #20).
        OPTIONS="$OPTIONS -q $QUALITY --encoder-preset slower"
        # HandBrake sets hdr10-opt and the HDR10 SEI only for an HDR source.
        # Closed GOPs: a decoder that keeps open-GOP leading frames shows
        # blocks after a seek.
        OPTIONS="$OPTIONS --encopts pools=${THREADS}:no-sao:deblock=-1,-1:vbv-maxrate=${BUFFER}:vbv-bufsize=${BUFFER}:psy-rdoq=2.0:limit-refs=3:no-open-gop${anime_opts}${grain_opts}"
        OPTIONS="$OPTIONS --no-decomb --no-deinterlace"
    else
        CODEC_TAG="x264"
        # A file, not the run, is below 2160p: refusing would fail every such
        # file in a mixed directory, so -g warns and the x264 tier is unchanged.
        if [[ "$GRAIN" == "1" ]]; then
            echo "WARNING: -g applies to 2160p only; $(basename "$infile") is ${SRC_HEIGHT}p, encoding without grain mode" >&2
        fi
        local preset="veryslow"
        local tune_opt="--encoder-tune film"
        # Tune film's deblock, P-skip and decimation drop grain (#20).
        local tier_opts=":deblock=-3,-3:fast-pskip=0:dct-decimate=0"
        # The animation tune's deblock 1:1 and psy-rd 0.4 smear CGI texture.
        if [[ "$ANIME" == "1" ]]; then
            preset="slower"
            tune_opt=""
            tier_opts=":bframes=8:aq-mode=3:aq-strength=0.8:psy-rd=0.8,0:deblock=-1,-1"
        fi

        OPTIONS="$OPTIONS --encoder x264 $tune_opt --multi-pass --turbo --x264-preset $preset"
        OPTIONS="$OPTIONS --encopts vbv-maxrate=${BUFFER}:vbv-bufsize=${BUFFER}${tier_opts}"
        OPTIONS="$OPTIONS --h264-profile high --h264-level 4.1"
        OPTIONS="$OPTIONS --vb $BITRATE"
    fi
}

# Succeed when the output exists, keeps the source's duration within 5 %, its
# HDR formats and, if the source has audio, an audio track: what must still
# hold after ENCODE_CLEAN_COMMAND, which may drop tracks.
check_output_media() {
    local source="$1"
    local output="$2"

    if [[ ! -f "$output" ]]; then
        echo "ERROR: Output file does not exist: $output" >&2
        return 1
    fi
    if [[ -z $(audio_info "$output") && -n $(audio_info "$source") ]]; then
        echo "ERROR: Output has no audio track: $output" >&2
        return 1
    fi

    local src_duration out_duration
    src_duration=$("$MEDIAINFO" --Inform="General;%Duration%" "$source")
    out_duration=$("$MEDIAINFO" --Inform="General;%Duration%" "$output")
    src_duration=${src_duration%%.*}
    out_duration=${out_duration%%.*}

    if [[ ! $src_duration =~ ^[1-9][0-9]*$ || ! $out_duration =~ ^[1-9][0-9]*$ ]]; then
        echo "ERROR: Source or output has no valid duration" >&2
        return 1
    fi

    local diff=$(( src_duration - out_duration ))
    if [[ $diff -lt 0 ]]; then
        diff=$(( -diff ))
    fi
    local tolerance=$(( src_duration / 20 ))
    if [[ $diff -gt $tolerance ]]; then
        echo "WARNING: Duration mismatch — source: ${src_duration}ms, output: ${out_duration}ms" >&2
        return 1
    fi

    # HandBrake without libdovi drops Dolby Vision and still exits 0.
    local src_hdr out_hdr format
    src_hdr=$(hdr_format "$source")
    out_hdr=$(hdr_format "$output")
    for format in "Dolby Vision" "SMPTE ST 2086" "SMPTE ST 2094"; do
        [[ $format != "Dolby Vision" || ${ENCODE_ALLOW_DV_LOSS:-} != 1 ]] || continue
        if [[ $src_hdr == *"$format"* && $out_hdr != *"$format"* ]]; then
            echo "ERROR: Output lacks the source's $format metadata" >&2
            [[ $format != "Dolby Vision" ]] \
                || echo "Dolby Vision needs a HandBrakeCLI built with libdovi" >&2
            return 1
        fi
    done
}

validate_output() {
    local source="$1" output="$2" want have
    if [[ -f "$output" ]]; then
        want=$(audio_languages "$source" "$(kept_audio_tracks "$source")")
        have=$(audio_languages "$output")
        if [[ "$want" != "$have" ]]; then
            echo "ERROR: Audio tracks: kept languages '$want', output has '$have'" >&2
            return 1
        fi
    fi
    check_output_media "$source" "$output"
}

# Print the first video stream's HDR formats, "/"-separated.
hdr_format() {
    local formats
    formats=$("$MEDIAINFO" --Inform="Video;%HDR_Format%\n" "$1")
    echo "${formats%%$'\n'*}"
}

# Fail before a long encode when this HandBrakeCLI drops Dolby Vision. No
# version or option shows libdovi (Homebrew's 1.11.2 lacks it), so a 2 s
# encode of the source tests it; ENCODE_ALLOW_DV_LOSS=1 makes it a warning.
check_dv_support() {
    local file="$1" probe="$TMP_ROOT/encode-dvprobe.$$.mkv"
    local log="$LOGDIR/encode-dvprobe.log"
    [[ $(hdr_format "$file") == *"Dolby Vision"* ]] || return 0
    [[ $DV_SUPPORTED -eq 0 ]] || return 0
    echo "Testing Dolby Vision passthrough; log: $log"
    if "$HANDBRAKE" --input "$(to_win_path "$file")" --output "$(to_win_path "$probe")" \
            --encoder x265_10bit --encoder-preset ultrafast -q 30 \
            --stop-at seconds:2 --audio none --subtitle none > "$log" 2>&1 < /dev/null \
            && [[ $(hdr_format "$probe") == *"Dolby Vision"* ]]; then
        DV_SUPPORTED=1
    fi
    rm -f "$probe"
    [[ $DV_SUPPORTED -eq 0 ]] || return 0
    if [[ ${ENCODE_ALLOW_DV_LOSS:-} == 1 ]]; then
        echo "WARNING: $HANDBRAKE drops Dolby Vision; the output keeps HDR10 only" >&2
        return 0
    fi
    echo "ERROR: $HANDBRAKE drops Dolby Vision; keeping $file" >&2
    echo "Use HandBrakeCLI 1.7.0 or later built with libdovi, such as an official" \
        "release build, or set ENCODE_ALLOW_DV_LOSS=1 to encode HDR10 only" >&2
    return 1
}

# Print each subtitle track as "StreamOrder:Language:Default:Forced", flags
# Yes or No.
subtitle_info() {
    "$MEDIAINFO" --Inform="Text;%StreamOrder%:%Language%:%Default%:%Forced%:%Title%\n" "$1" \
        | grep -v '^$' || true
}

# Print the positions of the subtitle tracks to keep, comma-separated: every
# English or untagged track that is not a commentary.
pick_subtitle_tracks() {
    awk -F: 'NF == 0 { next } { n++; t = $0; sub(/^[^:]*:[^:]*:[^:]*:[^:]*:?/, "", t) }
        ($2 == "" || $2 ~ /^en/) && tolower(t) !~ /comment/ { keep = keep sep n; sep = "," }
        END { print keep }' <<< "$1"
}

# Print the StreamOrder of the foreign audio scan's hit from an encode log.
scan_hit() {
    local id
    id=$(sed -n 's/.*Found a subtitle candidate with id 0x\([0-9a-fA-F][0-9a-fA-F]*\).*/\1/p' \
        "$1" 2>/dev/null | head -n 1)
    [[ -z "$id" ]] || echo $(( 16#$id ))
}

# HandBrake drops subtitle default and forced flags; copy the source's back.
# Kept tracks match in order, after any foreign audio scan hit.
copy_subtitle_flags() {
    local source="$1" output="$2" log="$3" info src out src_count out_count offset hit
    info=$(subtitle_info "$source")
    src=$(awk -F: -v keep=",$(pick_subtitle_tracks "$info")," \
        'index(keep, "," NR ",") { print $1 ":" $3 ":" $4 }' <<< "$info")
    out=$(subtitle_info "$output")
    src_count=$(grep -c . <<< "$src" || true)
    out_count=$(grep -c . <<< "$out" || true)
    [[ $src_count -gt 0 ]] || return 0
    offset=$(( out_count - src_count ))
    if [[ $offset -ne 0 ]] && { [[ $offset -ne 1 ]] || ! first_audio_english "$source"; }; then
        echo "ERROR: Subtitle tracks: source has $src_count, output has $out_count" >&2
        return 1
    fi
    hit=$(scan_hit "$log")
    # A hit whose listed copy HandBrake removed leads in that copy's place.
    if [[ $offset -eq 0 && -n "$hit" ]]; then
        src=$(awk -F: -v hit="$hit" '$1 == hit { print; next } { rest = rest $0 "\n" }
            END { printf "%s", rest }' <<< "$src")
    fi

    local args=() n=0 def forced
    # A hit beside its listed copy shows only forced events: default and forced.
    if [[ $offset -eq 1 ]]; then
        args+=(--edit track:s1 --set flag-default=1 --set flag-forced=1)
    fi
    while IFS=: read -r _ def forced; do
        n=$(( n + 1 ))
        args+=(--edit "track:s$(( n + offset ))"
            --set "flag-default=$([[ $def == Yes ]] && echo 1 || echo 0)"
            --set "flag-forced=$([[ $forced == Yes ]] && echo 1 || echo 0)")
    done <<< "$src"
    "$MKVPROPEDIT" -q "$output" "${args[@]}" || {
        echo "ERROR: mkvpropedit could not set subtitle flags on $output" >&2
        return 1
    }
}

# Flag the kept original-language track, so a later clean keeps it although
# English comes first.
mark_original_audio() {
    [[ $ORIGINAL_AUDIO -gt 0 ]] || return 0
    "$MKVPROPEDIT" -q "$1" --edit "track:a$ORIGINAL_AUDIO" --set flag-original=1 || {
        echo "ERROR: mkvpropedit could not flag the original audio on $1" >&2
        return 1
    }
}

# Each step checks its own status: callers run this under ||, where set -e is
# off, and a missed failure would delete the only good copy.
# ENCODE_CLEAN_COMMAND is shell words, like ENCODE_WRAPPER, run with the
# output path before it replaces the source; its failure, or an output that
# no longer passes check_output_media, keeps the source.
clean_output() {
    [[ -n "${ENCODE_CLEAN_COMMAND:-}" ]] || return 0
    echo "Cleaning: $1"
    # shellcheck disable=SC2086
    $ENCODE_CLEAN_COMMAND "$1" >> "$2" 2>&1
}

encode_file() {
    local infile="$1"
    validate_input_file "$infile" || return 1

    local infile_abs src_dir file_basename
    src_dir="$(cd "$(dirname "$infile")" && pwd)" || return 1
    file_basename="$(basename "$infile")"
    infile_abs="${src_dir}/${file_basename}"
    local stem="${file_basename%.*}"

    build_encoder_options "$infile_abs" || return 1
    check_dv_support "$infile_abs" || return 1

    local work_infile="$infile_abs"
    local final="${src_dir}/${stem}-${CODEC_TAG}.mkv"
    local outfile="$final"
    local logfile="${LOGDIR}/encode-${stem}.log"
    local scratch="" failure="" rc=0

    if [[ -n "$ENCODE_DIR" ]]; then
        scratch="$(cd "$ENCODE_DIR" && pwd)" || return 1
        # -ef sees one directory behind a symlink or a second mount path.
        [[ ! "$scratch" -ef "$src_dir" ]] || scratch=""
    fi
    if [[ -n "$scratch" ]]; then
        work_infile="${scratch}/${file_basename}"
        outfile="${scratch}/${stem}-${CODEC_TAG}.mkv"
        echo "Copying to encode directory: ${scratch}/"
        cp "$infile_abs" "$work_infile" \
            || failure="ERROR: Copy to ${scratch} failed; keeping the original"
    fi

    if [[ -z "$failure" ]]; then
        local rate="bitrate=${BITRATE}"
        if [[ $CODEC_TAG == x265 ]]; then
            rate="quality=${QUALITY}"
        fi
        echo "Encoding: $file_basename (${SRC_WIDTH}x${SRC_HEIGHT}, ${CODEC_TAG}, ${rate}, buffer=${BUFFER})"
        echo "Log: $logfile"
        echo "Encode command: $HANDBRAKE $OPTIONS --input \"$(to_win_path "$work_infile")\" --output \"$(to_win_path "$outfile")\""

        # The scan's line leads the log, so a wrong recipe can be traced.
        # shellcheck disable=SC2086
        {
            [[ -z "$GRAIN_NOTE" ]] || echo "$GRAIN_NOTE"
            $HANDBRAKE $OPTIONS --input "$(to_win_path "$work_infile")" --output "$(to_win_path "$outfile")"
        } > "$logfile" 2>&1 || rc=$?

        if [[ $rc -ne 0 ]] || ! validate_output "$work_infile" "$outfile" \
                || ! copy_subtitle_flags "$work_infile" "$outfile" "$logfile" \
                || ! mark_original_audio "$outfile"; then
            failure="ENCODE FAILED: keeping original — $infile_abs"
            rm -f "$outfile"
        elif ! clean_output "$outfile" "$logfile"; then
            failure="CLEAN FAILED: keeping original — $infile_abs (log: $logfile)"
            rm -f "$outfile"
        elif [[ -n "${ENCODE_CLEAN_COMMAND:-}" ]] \
                && ! check_output_media "$work_infile" "$outfile"; then
            failure="CLEAN FAILED: output no longer verifies; keeping original — $infile_abs"
            rm -f "$outfile"
        elif [[ -n "$scratch" ]] && ! mv "$outfile" "$final"; then
            failure="ERROR: Move failed; original kept, output left at $outfile"
        fi
    fi

    # The only place the scratch copy goes; a hard link to the source stays.
    if [[ -n "$scratch" && ! "$work_infile" -ef "$infile_abs" ]]; then
        rm -f "$work_infile"
    fi
    if [[ -n "$failure" ]]; then
        echo "$failure" >&2
        return 1
    fi
    rm -f "$infile_abs"
    echo "SUCCESS: $final"
}

# The lock appears with its holder's marker already inside, so no waiter
# sees it without one: mkdir a private directory, then rename it into place.
publish_lock() {
    local mine="$LOCK_DIR.$$"
    [[ ! -e "$LOCK_DIR" ]] || return 1
    rm -rf "$mine"
    mkdir "$mine" || return 1
    : > "$mine/pid.$$" || return 1
    mv "$mine" "$LOCK_DIR" 2>/dev/null
    [[ ! -e "$LOCK_DIR/pid.$$" ]] || return 0
    # mv moves into a lock that appeared meanwhile; take the directory back.
    rm -rf "$mine" "${LOCK_DIR:?}/${mine##*/}"
    return 1
}

# Take a dead holder's lock by renaming its marker to ours. rename is atomic,
# so of the waiters that saw one dead pid a single one wins, and the lock
# never vanishes for a second waiter to delete the first's fresh one.
reclaim_lock() {
    local marker stray
    LOCK_HOLDER=""
    # pid.<PID> is the marker; older copies wrote a pid file holding the PID.
    for marker in "$LOCK_DIR"/pid.[0-9]* "$LOCK_DIR/pid"; do
        [[ -f "$marker" ]] || continue
        LOCK_HOLDER=${marker##*/pid.}
        if [[ "$marker" == "$LOCK_DIR/pid" ]]; then
            LOCK_HOLDER=$(cat "$marker" 2>/dev/null) || LOCK_HOLDER=""
        fi
        # A marker naming this PID is a dead predecessor's: PIDs are reused.
        if [[ $LOCK_HOLDER =~ ^[1-9][0-9]*$ && $LOCK_HOLDER != "$$" ]] \
                && kill -0 "$LOCK_HOLDER" 2>/dev/null; then
            return 1
        fi
        [[ "$marker" == "$LOCK_DIR/pid.$$" ]] || mv -f "$marker" "$LOCK_DIR/pid.$$" 2>/dev/null
        return
    done
    # A publisher killed after its mv landed inside a lock leaves its private
    # directory here; a live one removes its own, so only dead PIDs' go.
    for stray in "$LOCK_DIR/${LOCK_DIR##*/}".[0-9]*; do
        [[ -d "$stray" ]] || continue
        if [[ ${stray##*.} == "$$" ]] || ! kill -0 "${stray##*.}" 2>/dev/null; then
            rm -rf "$stray"
        fi
    done
    # No marker means no holder; rmdir removes only an empty directory.
    rmdir "$LOCK_DIR" 2>/dev/null && publish_lock
}

# mkdir is atomic on every platform; flock is absent on macOS.
acquire_lock() {
    until publish_lock || reclaim_lock; do
        echo "Another encode is running (PID ${LOCK_HOLDER:-unknown}). Waiting..." >&2
        sleep 30
    done
    trap release_lock EXIT
}

release_lock() {
    [[ ! -e "$LOCK_DIR/pid.$$" ]] || rm -rf "$LOCK_DIR"
}

build_relaunch_args() {
    local args=("--_internal")
    [[ "$ANIME" == "1" ]] && args+=("-a")
    [[ "$GRAIN" == "1" ]] && args+=("-g")
    [[ "$GRAIN_AUTO" == "1" ]] && args+=("-G")
    [[ -n "$ORIGINAL_LANG" ]] && args+=("-O" "$ORIGINAL_LANG")
    [[ -n "$ENCODE_DIR" ]] && args+=("-e" "$ENCODE_DIR")
    [[ -n "$INFILE" ]] && args+=("-f" "$INFILE")
    [[ -n "$DIR" ]] && args+=("-d" "$DIR")

    local quoted_args=""
    for arg in "${args[@]}"; do
        quoted_args+="$(printf ' %q' "$arg")"
    done
    echo "$quoted_args"
}

encode_directory() {
    local file failed=0
    # fd 3 keeps the list away from HandBrakeCLI, which reads stdin.
    while IFS= read -r -d '' file <&3; do
        echo "--- Processing: $file ---"
        encode_file "$file" || { failed=1; echo "Skipping failed file: $file" >&2; }
    done 3< <(find "$DIR" -type f -iname '*.mkv' ! -iname '*-x264.mkv' ! -iname '*-x265.mkv' -print0)
    return "$failed"
}

main() {
    [[ $# -gt 0 ]] || usage 0

    if [[ "${1:-}" == "--_internal" ]]; then
        INTERNAL=1
        shift
    fi

    while getopts ":hf:d:agGO:e:" option; do
        case "${option}" in
            a) ANIME=1 ;;
            g) GRAIN=1 ;;
            G) GRAIN_AUTO=1 ;;
            d) DIR="${OPTARG}" ;;
            e) ENCODE_DIR="${OPTARG}" ;;
            f) INFILE="${OPTARG}" ;;
            O) ORIGINAL_LANG=$(tr '[:upper:]' '[:lower:]' <<< "${OPTARG}")
               [[ $ORIGINAL_LANG =~ ^[a-z]{2,3}(,[a-z]{2,3})*$ ]] || usage 1 >&2 ;;
            h) usage 0 ;;
            *) usage 1 >&2 ;;
        esac
    done

    if [[ -z "$INFILE" && -z "$DIR" ]]; then
        usage 1 >&2
    fi
    if [[ "$ANIME" == "1" && "$GRAIN" == "1" ]]; then
        echo "ERROR: -a and -g cannot be combined" >&2
        exit 1
    fi

    check_deps

    if [[ -n "$ENCODE_DIR" && ! -d "$ENCODE_DIR" ]]; then
        echo "WARNING: Scratch directory '$ENCODE_DIR' does not exist — encoding alongside source instead." >&2
        ENCODE_DIR=""
    fi

    if [[ -n "$INFILE" ]]; then
        validate_input_file "$INFILE"
        # The detached worker's errors vanish with its screen session.
        [[ $INTERNAL -eq 1 ]] || check_dv_support "$INFILE" || exit 1
    fi

    if [[ -n "$DIR" && ! -d "$DIR" ]]; then
        echo "ERROR: Directory not found: $DIR" >&2
        exit 1
    fi

    if [[ $INTERNAL -eq 0 ]]; then
        local script_path
        script_path="$(cd "$(dirname "$0")" && pwd)/$(basename "$0")"
        local relaunch_args
        relaunch_args="$(build_relaunch_args)"

        local launch_cmd
        # ENCODE_WRAPPER is shell words, like GIT_SSH_COMMAND: a job lease
        # such as flock must hold the whole worker, not one HandBrake run.
        launch_cmd="PATH=$(printf '%q' "$PATH"); export PATH; exec ${ENCODE_WRAPPER:-} $(printf '%q' "$script_path")$relaunch_args"

        screen -S "encoding" -dm bash -c "$launch_cmd"
        echo "Encode launched in screen session 'encoding'."
        echo "Attach with: screen -r encoding"
        exit 0
    fi

    acquire_lock

    if [[ -n "$DIR" ]]; then
        encode_directory
    else
        encode_file "$INFILE"
    fi
}

main "$@"
