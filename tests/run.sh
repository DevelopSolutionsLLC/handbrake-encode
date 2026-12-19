#!/bin/bash
# Gate: syntax, shellcheck, then encode.sh against stubbed encoder tools.
set -euo pipefail

repo=$(cd "$(dirname "$0")/.." && pwd)
script=${ENCODE_SCRIPT:-$repo/encode.sh}
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
failures=0
real_ffmpeg=""

info(){ echo "  ✓ $*"; }
err(){  echo "  ✗ $*" >&2; failures=$((failures + 1)); }

make_stubs() {
    mkdir -p "$work/bin"
    cat > "$work/bin/mediainfo" <<'EOF'
#!/bin/bash
# File names select variants: *1080* is 1080p, a *short* output is half length.
name=$(basename "$2")
case ${1#--Inform=}:$name in
    'Video;%Width%'*:*1080*) echo 1920 ;;
    'Video;%Height%'*:*1080*) echo 1080 ;;
    'Video;%Width%'*) echo 3840 ;;
    'Video;%Height%'*) echo 2160 ;;
    'Audio;'*) cat "$STUB_AUDIO/$name" 2>/dev/null || echo '1:AC-3:en' ;;
    'Video;%transfer_characteristics%'*) cat "$STUB_META/$name.transfer" 2>/dev/null || true ;;
    'Video;%BitDepth%'*) cat "$STUB_META/$name.depth" 2>/dev/null || echo 10 ;;
    'Video;%HDR_Format%'*:encode-dvprobe*) cat "$STUB_META/probe.hdr" 2>/dev/null || true ;;
    'Video;%HDR_Format%'*) cat "$STUB_META/$name.hdr" 2>/dev/null || true ;;
    'Text;'*) cat "$STUB_META/$name.subs" 2>/dev/null || true ;;
    'General;%Duration%'*:*short-x26*) echo 500 ;;
    'General;%Duration%'*:*-x26*) [ ! -s "$2" ] || echo 1000 ;;
    'General;%Duration%'*) echo 1000 ;;
esac
EOF
    # The real CLI reads stdin for key commands (HandBrake test/test.c).
    cat > "$work/bin/HandBrakeCLI" <<'EOF'
#!/bin/bash
printf '%s\n' "$*" >> "$STUB_LOG"
while [ $# -gt 0 ]; do
    case $1 in --input) in=$2; shift ;; --output) out=$2; shift ;; esac
    shift
done
cat > /dev/null
case ${in##*/} in *fail*) exit 1 ;; esac
[ ! -f "$STUB_META/${in##*/}.hit" ] \
    || echo "[00:00:01] Found a subtitle candidate with id 0x$(cat "$STUB_META/${in##*/}.hit")"
printf x > "$out"
EOF
    cat > "$work/bin/mkvpropedit" <<'EOF'
#!/bin/sh
printf '%s\n' "$*" >> "$MKV_LOG"
EOF
    # screen -S NAME -dm CMD…: run the worker in the foreground.
    cat > "$work/bin/screen" <<'EOF'
#!/bin/sh
shift 3
exec "$@"
EOF
    cat > "$work/bin/wrap" <<'EOF'
#!/bin/sh
printf '%s\n' "$*" >> "$WRAP_LOG"
shift
exec "$@"
EOF
    # clean FILE logs its path and fails on a name with "dirty"; on "wipe" it
    # removes the file and on "trunc" empties it, and still exits 0.
    cat > "$work/bin/clean" <<'EOF'
#!/bin/sh
printf '%s\n' "$1" >> "$CLEAN_LOG"
case $1 in *dirty*) exit 1 ;; *wipe*) rm -f "$1" ;; *trunc*) : > "$1" ;; esac
EOF
    # The grain scan runs the real ffmpeg on synthetic clips; calls are logged.
    real_ffmpeg=$(command -v ffmpeg) || true
    if [[ -n "$real_ffmpeg" ]]; then
        cat > "$work/bin/ffmpeg" <<EOF
#!/bin/sh
echo x >> "\$STUB_LOG.ffmpeg"
exec "$real_ffmpeg" "\$@"
EOF
    fi
    chmod +x "$work/bin/"*
}

# Write a 1 s 480x270 10-bit clip, which the stub mediainfo reports as 2160p:
# $2 is the luma expression, $3 an optional filter applied after it.
make_clip() {
    "$real_ffmpeg" -nostdin -v error -f lavfi -i "color=gray:s=480x270:r=24:d=1,format=yuv420p10le" \
        -vf "geq=lum='$2':cb=512:cr=512${3:+,$3}" -c:v ffv1 -y "$1"
}

reset() {
    rm -rf "${work:?}/lib" "$work/scratch" "$work/tmp" "$work/audio" "$work/meta"
    mkdir -p "$work/lib" "$work/scratch" "$work/tmp" "$work/audio" "$work/meta"
    : > "$work/calls"
    : > "$work/mkv"
    rm -f "$work/calls.ffmpeg"
    rm -f "$work/hdr-out" "$work/dv-out"
}

# Run encode.sh in its own process group; kill the group after 10 s, or
# after $max_ticks fifths of a second when the caller sets it.
run_encode() {
    set -m
    TMPDIR="$work/tmp" PATH="$work/bin:$PATH" STUB_LOG="$work/calls" \
        STUB_AUDIO="$work/audio" \
        STUB_META="$work/meta" MKV_LOG="$work/mkv" "$script" "$@" > "$work/out" 2>&1 < /dev/null &
    local pid=$! ticks=0
    set +m
    while kill -0 "$pid" 2>/dev/null; do
        if [[ $ticks -ge ${max_ticks:-50} ]]; then
            kill -TERM -- "-$pid" 2>/dev/null || true
            wait "$pid" 2>/dev/null || true
            return 124
        fi
        sleep 0.2
        ticks=$((ticks + 1))
    done
    wait "$pid"
}

test_static() {
    command -v shellcheck > /dev/null || { err "shellcheck is not installed"; return; }
    if bash -n "$script" && bash -n "$repo/tests/run.sh" \
            && shellcheck "$script" "$repo/tests/run.sh"; then
        info "bash -n and shellcheck are clean"
    else err "bash -n or shellcheck failed"; fi
}

test_usage() {
    reset
    local rc=0
    run_encode || rc=$?
    if [[ $rc -eq 0 ]] && grep -q Usage "$work/out"; then
        info "a bare command prints usage and exits 0"
    else err "bare command exited $rc"; fi
}

test_directory() {
    reset
    touch "$work/lib/a.mkv" "$work/lib/b-fail.mkv" "$work/lib/old-x265.mkv"
    local rc=0
    run_encode --_internal -e "$work/scratch" -d "$work/lib" || rc=$?
    if [[ $rc -eq 1 && $(wc -l < "$work/calls") -eq 2 && -f "$work/lib/a-x265.mkv" \
          && ! -e "$work/lib/a.mkv" && -f "$work/lib/b-fail.mkv" \
          && ! -e "$work/lib/b-fail-x265.mkv" && -f "$work/lib/old-x265.mkv" \
          && -z "$(ls -A "$work/scratch")" ]]; then
        info "directory mode encodes each source once, keeps failures, skips outputs"
    else err "directory mode: exit $rc, $(wc -l < "$work/calls" | tr -d ' ') encodes"; fi
}

test_audio() {
    reset
    touch "$work/lib/atmos.mkv" "$work/lib/dts.mkv" "$work/lib/nocompat.mkv" \
        "$work/lib/dub.mkv" "$work/lib/plain.mkv" "$work/lib/foreign.mkv" \
        "$work/lib/hindi.mkv" "$work/lib/hindionly.mkv"
    printf '1:MLP FBA:en:Atmos\n2:AC-3:en:DD 5.1\n3:AC-3:en:Commentary\n' > "$work/audio/atmos.mkv"
    printf '1:DTS:en:\n2:AC-3:en:\n3:DTS:hi:\n' > "$work/audio/dts.mkv"
    printf '1:MLP FBA:en:\n2:AC-3:en:Commentary\n' > "$work/audio/nocompat.mkv"
    printf '1:DTS:ja-JP:\n2:AC-3:ja:\n3:MLP FBA:en:\n4:E-AC-3:en:\n' > "$work/audio/dub.mkv"
    printf '1:AC-3:en:Director: commentary\n2:AAC:en:\n' > "$work/audio/plain.mkv"
    printf '1:DTS:ja:\n2:AC-3:ja:\n3:AC-3:fr:\n' > "$work/audio/foreign.mkv"
    printf '1:E-AC-3:hi:\n2:MLP FBA:en:\n3:AC-3:en:\n' > "$work/audio/hindi.mkv"
    printf '1:DTS:hi:\n2:AC-3:hi:\n' > "$work/audio/hindionly.mkv"
    # Outputs carry the picked languages, so validation passes and the
    # original-language flag is set.
    local name langs
    for name in atmos:en,en dts:en,en nocompat:en,en dub:en,en,ja plain:en foreign:ja \
            hindi:en,en,hi hindionly:hi; do
        langs=${name#*:}
        tr ',' '\n' <<< "$langs" | awk '{ print NR ":AC-3:" $0 ":" }' > "$work/audio/${name%%:*}-x265.mkv"
    done
    for name in atmos dts nocompat dub plain foreign hindi hindionly; do
        run_encode --_internal -e "$work/scratch" -f "$work/lib/$name.mkv" || true
    done
    if grep -q -- '-a 1,2 -E copy,copy --' <<< "$(sed -n 1p "$work/calls")" \
          && grep -q -- '-a 1,2 -E copy,copy --' <<< "$(sed -n 2p "$work/calls")" \
          && grep -q -- '-a 1,1 -E copy,ac3 --.* -B 640,640 -6 5point1,5point1' <<< "$(sed -n 3p "$work/calls")" \
          && grep -q -- '-a 3,4,1 -E copy,copy,copy --' <<< "$(sed -n 4p "$work/calls")" \
          && grep -q -- '-a 2 -E copy --' <<< "$(sed -n 5p "$work/calls")" \
          && grep -q -- '-a 1 -E copy --' <<< "$(sed -n 6p "$work/calls")" \
          && grep -q -- '-a 2,3,1 -E copy,copy,copy --' <<< "$(sed -n 7p "$work/calls")" \
          && grep -q -- '-a 1 -E copy --' <<< "$(sed -n 8p "$work/calls")" \
          && [[ $(grep -o 'track:a[0-9]* --set flag-original=1' "$work/mkv" | tr '\n' ' ') \
                == "track:a3 --set flag-original=1 track:a1 --set flag-original=1 track:a3 --set flag-original=1 track:a1 --set flag-original=1 " ]]; then
        info "audio keeps English DTS or TrueHD with AC-3 first, then a non-English first track flagged original, never commentary"
    else err "audio selection: $(cut -c1-160 "$work/calls" | grep -o -- '-a [0-9,]* -E [a-z0-9,]*' | tr '\n' ' ')"; fi
}

test_x264_tier() {
    reset
    touch "$work/lib/hd1080.mkv"
    local rc=0
    run_encode --_internal -e "$work/scratch" -f "$work/lib/hd1080.mkv" || rc=$?
    if [[ $rc -eq 0 && -f "$work/lib/hd1080-x264.mkv" && ! -e "$work/lib/hd1080.mkv" \
          && $(wc -l < "$work/calls") -eq 1 ]] \
          && grep -q -- '--encoder x264 --encoder-tune film --multi-pass --turbo --x264-preset veryslow --encopts vbv-maxrate=30000:vbv-bufsize=30000:deblock=-3,-3:fast-pskip=0:dct-decimate=0 .* --vb 14020' "$work/calls" \
          && ! grep -q x265 "$work/calls"; then
        info "a 1080p source encodes with x264 at the 1080p bitrate"
    else err "x264 tier: exit $rc, $(grep -o -- '--encoder [a-z0-9_]*\|bitrate=[0-9]*' "$work/calls" | tr '\n' ' ')"; fi
}

# -O names the original language: English drops a dub listed first, another
# language keeps its own track (not the first one) flagged original.
test_original_language() {
    reset
    touch "$work/lib/dualen.mkv" "$work/lib/dubja.mkv" "$work/lib/dubjaen.mkv" \
        "$work/lib/twodubs.mkv" "$work/lib/nomatch.mkv" "$work/lib/bad.mkv"
    printf '1:AC-3:hi:\n2:DTS:en:\n3:AC-3:en:\n' > "$work/audio/dualen.mkv"
    printf '1:DTS:ja-JP:\n2:MLP FBA:en:\n3:E-AC-3:en:\n' > "$work/audio/dubja.mkv"
    cp "$work/audio/dubja.mkv" "$work/audio/dubjaen.mkv"
    printf '1:AC-3:hi:\n2:DTS:en:\n3:AC-3:en:\n4:DTS:ko:\n' > "$work/audio/twodubs.mkv"
    printf '1:DTS:zh:\n2:AC-3:en:\n' > "$work/audio/nomatch.mkv"
    local name langs
    for name in dualen:en,en dubja:en,en,ja dubjaen:en,en twodubs:en,en,ko \
            nomatch:en,zh; do
        langs=${name#*:}
        tr ',' '\n' <<< "$langs" | awk '{ print NR ":AC-3:" $0 ":" }' > "$work/audio/${name%%:*}-x265.mkv"
    done
    run_encode --_internal -O en -e "$work/scratch" -f "$work/lib/dualen.mkv" || true
    run_encode --_internal -O JA -e "$work/scratch" -f "$work/lib/dubja.mkv" || true
    run_encode --_internal -O en,ja -e "$work/scratch" -f "$work/lib/dubjaen.mkv" || true
    run_encode --_internal -O ko -e "$work/scratch" -f "$work/lib/twodubs.mkv" || true
    run_encode --_internal -O yue -e "$work/scratch" -f "$work/lib/nomatch.mkv" || true
    local rc=0
    run_encode --_internal -O 'en;x' -e "$work/scratch" -f "$work/lib/bad.mkv" || rc=$?
    if grep -q -- '-a 2,3 -E copy,copy --' <<< "$(sed -n 1p "$work/calls")" \
          && grep -q -- '-a 2,3,1 -E copy,copy,copy --' <<< "$(sed -n 2p "$work/calls")" \
          && grep -q -- '-a 2,3 -E copy,copy --' <<< "$(sed -n 3p "$work/calls")" \
          && grep -q -- '-a 2,3,4 -E copy,copy,copy --' <<< "$(sed -n 4p "$work/calls")" \
          && grep -q -- '-a 2,1 -E copy,copy --' <<< "$(sed -n 5p "$work/calls")" \
          && [[ $(wc -l < "$work/calls") -eq 5 && $rc -eq 1 && -f "$work/lib/bad.mkv" ]] \
          && [[ $(grep -o 'track:a[0-9]* --set flag-original=1' "$work/mkv" | tr '\n' ' ') \
                == "track:a3 --set flag-original=1 track:a3 --set flag-original=1 track:a2 --set flag-original=1 " ]]; then
        info "-O drops a dub beside an English original, keeps a named original flagged, else the first non-English track"
    else err "original language: rc $rc, $(cut -c1-160 "$work/calls" | grep -o -- '-a [0-9,]* -E [a-z0-9,]*' | tr '\n' ' ')$(grep -o 'track:a[0-9]* --set flag-original=1' "$work/mkv" | tr '\n' ' ')"; fi
}

# 2160p is CRF by mode under the High-tier VBV cap; -a adds its tweaks.
test_encoder_settings() {
    reset
    touch "$work/lib/uhd.mkv" "$work/lib/uhd-anime.mkv" "$work/lib/hd1080-anime.mkv"
    local rc=0 film anime hd
    run_encode --_internal -e "$work/scratch" -f "$work/lib/uhd.mkv" || rc=$?
    grep -q 'x265, quality=16, buffer=100000' "$work/out" || rc=2
    run_encode --_internal -a -e "$work/scratch" -f "$work/lib/uhd-anime.mkv" || rc=$?
    grep -q 'x265, quality=19, buffer=100000' "$work/out" || rc=3
    run_encode --_internal -a -e "$work/scratch" -f "$work/lib/hd1080-anime.mkv" || rc=$?
    film=$(sed -n 1p "$work/calls") anime=$(sed -n 2p "$work/calls") hd=$(sed -n 3p "$work/calls")
    local cap=':no-sao:deblock=-1,-1:vbv-maxrate=100000:vbv-bufsize=100000:psy-rdoq=2.0:limit-refs=3:no-open-gop'
    if [[ $rc -eq 0 && $(wc -l < "$work/calls") -eq 3 \
            && $film =~ "-q 16 --encoder-preset slower --encopts pools="[0-9]+"$cap --" \
            && $anime =~ "-q 19 --encoder-preset slower --encopts pools="[0-9]+"$cap:psy-rd=1.5:no-strong-intra-smoothing --" \
            && $hd == *"--encoder x264 --multi-pass --turbo --x264-preset slower --encopts vbv-maxrate=30000:vbv-bufsize=30000:bframes=8:aq-mode=3:aq-strength=0.8:psy-rd=0.8,0:deblock=-1,-1 "*"--vb 4920"* \
            ]] && ! grep -q -- 'encoder-tune animation\|hdr10\|bitrate=' "$work/calls"; then
        info "2160p encodes at CRF 16, or 19 with -a, under a 100000 cap; -a adds its tweaks"
    else err "encoder settings: exit $rc, $(cut -c1-400 "$work/calls")"; fi
}

# -g swaps 2160p film to CRF 22 without cutree or AQ, refuses -a and
# warns on a source below 2160p, which keeps the x264 tier.
test_grain() {
    reset
    touch "$work/lib/uhd.mkv"
    local rc=0 bad=0 hd=0 call hdcall
    run_encode --_internal -g -e "$work/scratch" -f "$work/lib/uhd.mkv" || rc=$?
    grep -q 'x265, quality=22, buffer=100000' "$work/out" || rc=2
    call=$(sed -n 1p "$work/calls")
    local opts=':no-sao:deblock=-1,-1:vbv-maxrate=100000:vbv-bufsize=100000:psy-rdoq=2.0:limit-refs=3:no-open-gop:no-cutree:ipratio=1.1:pbratio=1.0:aq-mode=0'
    reset
    touch "$work/lib/hd1080.mkv"
    run_encode --_internal -g -e "$work/scratch" -f "$work/lib/hd1080.mkv" || hd=$?
    grep -q 'WARNING: -g applies to 2160p only; hd1080.mkv is 1080p' "$work/out" || hd=2
    hdcall=$(sed -n 1p "$work/calls")
    reset
    touch "$work/lib/uhd.mkv"
    run_encode --_internal -a -g -e "$work/scratch" -f "$work/lib/uhd.mkv" || bad=$?
    if [[ $rc -eq 0 && $call =~ "-q 22 --encoder-preset slower --encopts pools="[0-9]+"$opts --" \
            && $hd -eq 0 && $hdcall == *"--encoder x264 "*"--vb 14020"* && $hdcall != *no-cutree* \
            && $bad -eq 1 && ! -s "$work/calls" ]] && grep -q 'cannot be combined' "$work/out"; then
        info "-g encodes 2160p at CRF 22 without cutree or AQ, warns below 2160p and refuses -a"
    else err "grain mode: exit $rc/$hd/$bad, $(cut -c1-400 "$work/calls" 2>/dev/null)"; fi
}

# -G scans a 2160p film: per-frame noise is grain, a clean picture and a
# texture that stays put between frames are not, and black bars are not read.
test_grain_scan() {
    [[ -n "$real_ffmpeg" ]] || { err "ffmpeg is not installed"; return; }
    reset
    local noise="512+40*(random(0)-0.5)" name rc=0 calls="" notes=""
    make_clip "$work/lib/grainy.mkv" "$noise"
    make_clip "$work/lib/clean.mkv" "300+X/2"
    make_clip "$work/lib/texture.mkv" "512+40*(mod(sin(X*12.9898+Y*78.233)*43758.5453,1)-0.5)"
    make_clip "$work/lib/bars.mkv" "$noise" "drawbox=y=0:h=90:c=black:t=fill,drawbox=y=180:h=90:c=black:t=fill"
    for name in grainy clean texture bars; do
        run_encode --_internal -G -e "$work/scratch" -f "$work/lib/$name.mkv" || rc=$?
        calls+="$(grep -c no-cutree <<< "$(sed -n '$p' "$work/calls")" || true)"
        notes+="$(grep -c "^Grain scan: spatial=.* grain_mode=[01]\$" "$work/tmp/encode-$name.log" || true)"
    done
    if [[ $rc -eq 0 && $calls == 1001 && $notes == 1111 && $(wc -l < "$work/calls") -eq 4 ]] \
            && grep -q -- '-q 22 ' <<< "$(sed -n 1p "$work/calls")" \
            && grep -q -- '-q 16 ' <<< "$(sed -n 2p "$work/calls")"; then
        info "-G takes grain mode for per-frame noise, also between black bars, not for a clean or static picture"
    else err "grain scan: exit $rc, grain mode $calls, log lines $notes, $(grep -h 'Grain scan' "$work"/tmp/encode-*.log | tr '\n' ' ')"; fi
}

# -G reads noise on the PQ scale: the same code values are grain in a PQ
# source and not in a BT.709, untagged or HLG one, where they are less light.
test_grain_scan_transfer() {
    [[ -n "$real_ffmpeg" ]] || { err "ffmpeg is not installed"; return; }
    reset
    local name rc=0 calls="" notes=""
    for name in pq sdr untagged hlg; do
        make_clip "$work/lib/$name.mkv" "512+10*(random(0)-0.5)"
    done
    echo PQ > "$work/meta/pq.mkv.transfer"
    echo BT.709 > "$work/meta/sdr.mkv.transfer"
    echo HLG > "$work/meta/hlg.mkv.transfer"
    for name in pq sdr untagged hlg; do
        run_encode --_internal -G -e "$work/scratch" -f "$work/lib/$name.mkv" || rc=$?
        calls+="$(grep -c no-cutree <<< "$(sed -n '$p' "$work/calls")" || true)"
        notes+="$(sed -n 's/^Grain scan: .* \(floor=[^ ]* transfer=[^ ]* curve=[^ ]*\) .*/\1 /p' "$work/tmp/encode-$name.log")"
    done
    if [[ $rc -eq 0 && $calls == 1000 && $(wc -l < "$work/calls") -eq 4 \
            && $notes == "floor=1.0 transfer=PQ curve=pq floor=0.8 transfer=BT.709 curve=gamma floor=0.8 transfer=unknown curve=gamma floor=1.0 transfer=HLG curve=hlg " ]]; then
        info "-G converts BT.709, untagged and HLG luma to the PQ scale: noise that is grain in PQ is not grain there"
    else err "grain scan transfer: exit $rc, grain mode $calls, $(grep -h 'Grain scan' "$work"/tmp/encode-*.log | tr '\n' ' ')"; fi
}

# -G scans nothing below 2160p, under -a or under -g, and a film it cannot
# measure keeps its source.
test_grain_scan_scope() {
    [[ -n "$real_ffmpeg" ]] || { err "ffmpeg is not installed"; return; }
    reset
    local noise="512+40*(random(0)-0.5)" rc=0 bad=0 hd anime forced
    make_clip "$work/lib/hd1080.mkv" "$noise"
    make_clip "$work/lib/anime.mkv" "$noise"
    make_clip "$work/lib/forced.mkv" "300+X/2"
    touch "$work/lib/empty.mkv"
    run_encode --_internal -G -e "$work/scratch" -f "$work/lib/hd1080.mkv" || rc=$?
    ! grep -q 'WARNING' "$work/out" || rc=2
    run_encode --_internal -a -G -e "$work/scratch" -f "$work/lib/anime.mkv" || rc=$?
    run_encode --_internal -g -G -e "$work/scratch" -f "$work/lib/forced.mkv" || rc=$?
    hd=$(sed -n 1p "$work/calls") anime=$(sed -n 2p "$work/calls") forced=$(sed -n 3p "$work/calls")
    [[ ! -e "$work/calls.ffmpeg" ]] || rc=3
    run_encode --_internal -G -e "$work/scratch" -f "$work/lib/empty.mkv" || bad=$?
    if [[ $rc -eq 0 && $hd == *"--encoder x264 "*"--vb 14020"* && $hd != *no-cutree* \
            && $anime == *"-q 19 "*psy-rd=1.5* && $anime != *no-cutree* \
            && $forced == *"-q 22 "*no-cutree* \
            && $bad -eq 1 && -f "$work/lib/empty.mkv" && $(wc -l < "$work/calls") -eq 3 ]] \
            && grep -q 'ERROR: Grain scan measured 0 of 40 frame pairs' "$work/out"; then
        info "-G scans nothing below 2160p, under -a or -g; an unmeasured film keeps its source"
    else err "grain scan scope: exit $rc/$bad, $(cut -c1-300 "$work/calls" 2>/dev/null)"; fi
}

test_duration() {
    reset
    touch "$work/lib/short.mkv"
    local rc=0
    run_encode --_internal -e "$work/scratch" -f "$work/lib/short.mkv" || rc=$?
    if [[ $rc -eq 1 && $(wc -l < "$work/calls") -eq 1 && -f "$work/lib/short.mkv" \
          && ! -e "$work/lib/short-x265.mkv" && -z "$(ls -A "$work/scratch")" ]] \
          && grep -q 'Duration mismatch' "$work/out"; then
        info "an output of the wrong duration is removed and the source kept"
    else err "duration mismatch: exit $rc, kept: $(cd "$work/lib" && echo *)"; fi
}

# Source flags are copied in order; a scan hit shifts them by one track.
test_subtitle_flags() {
    reset
    touch "$work/lib/forced.mkv" "$work/lib/scanhit.mkv" "$work/lib/lost.mkv" \
        "$work/lib/select.mkv"
    printf '2:en:Yes:Yes\n3:en:No:No\n4:en:No:No\n' > "$work/meta/forced.mkv.subs"
    printf '1:en:No:No\n2:en:No:No\n3:en:No:No\n' > "$work/meta/forced-x265.mkv.subs"
    printf '2:en:Yes:Yes\n3:en:No:No\n' > "$work/meta/scanhit.mkv.subs"
    printf '1:en:No:No\n2:en:No:No\n3:en:No:No\n' > "$work/meta/scanhit-x265.mkv.subs"
    printf '2:en:Yes:Yes\n3:en:No:No\n4:en:No:No\n' > "$work/meta/lost.mkv.subs"
    printf '1:en:No:No\n' > "$work/meta/lost-x265.mkv.subs"
    # Kept: English and untagged; flagged foreign tracks and commentary go.
    printf '2:fr:No:No\n3:en:No:No\n4:de:No:Yes\n5::No:No\n6:es:Yes:No\n7:en-US:No:No\n8:it:No:No\n9:en:No:No:Commentary\n' \
        > "$work/meta/select.mkv.subs"
    printf '1:en:No:No\n2::No:No\n3:en:No:No\n' > "$work/meta/select-x265.mkv.subs"
    local rc_forced=0 rc_scan=0 rc_lost=0 rc_select=0 name
    for name in forced scanhit select lost; do
        local rc=0
        run_encode --_internal -e "$work/scratch" -f "$work/lib/$name.mkv" || rc=$?
        eval "rc_${name%hit}=$rc"
    done
    local s1='track:s1 --set flag-default=1 --set flag-forced=1'
    local plain='--set flag-default=0 --set flag-forced=0'
    if [[ $rc_forced -eq 0 && $rc_scan -eq 0 && $rc_lost -eq 1 && $rc_select -eq 0 \
            && $(wc -l < "$work/mkv") -eq 3 \
            && $(sed -n 1p "$work/mkv") == *"forced-x265.mkv --edit $s1 --edit track:s2 $plain --edit track:s3 $plain" \
            && $(sed -n 2p "$work/mkv") == *"scanhit-x265.mkv --edit $s1 --edit track:s2 --set flag-default=1 --set flag-forced=1 --edit track:s3 $plain" \
            && $(sed -n 3p "$work/mkv") == *"select-x265.mkv --edit track:s1 $plain --edit track:s2 $plain --edit track:s3 $plain" \
            && ! -e "$work/lib/forced.mkv" && -f "$work/lib/lost.mkv" \
            && ! -e "$work/lib/lost-x265.mkv" ]] \
            && grep -q 'source has 3, output has 1' "$work/out" \
            && grep -q -- '--subtitle scan,1,2,3 --subtitle-default scan --subtitle-forced scan' \
                "$work/calls" \
            && grep -q -- '--subtitle scan,2,4,6 --subtitle-default' "$work/calls"; then
        info "subtitles keep English and untagged tracks but no commentary; flags copy in order, shift after a scan hit, and a count mismatch keeps the source"
    else err "subtitle flags: exits $rc_forced/$rc_scan/$rc_lost/$rc_select; $(grep -o -- "--subtitle [^ ]*" "$work/calls" | tr "\n" " "); $(tr '\n' '|' < "$work/mkv")"; fi
}

# A scan hit that replaced its listed copy leads the output: its flags move
# with it. Under non-English audio no scan runs and no subtitle is added.
test_scan_rules() {
    reset
    touch "$work/lib/moved.mkv" "$work/lib/foreign.mkv" "$work/lib/extra.mkv"
    printf '4:en:Yes:No\n5:en:No:No\n6:es:No:No\n7:en:No:No\n' > "$work/meta/moved.mkv.subs"
    printf '1:en:No:No\n2:en:No:No\n3:en:No:No\n' > "$work/meta/moved-x265.mkv.subs"
    printf '5\n' > "$work/meta/moved.mkv.hit"
    printf '1:DTS:ja\n2:AC-3:ja\n' > "$work/audio/foreign.mkv"
    printf '1:DTS:ja\n' > "$work/audio/foreign-x265.mkv"
    printf '2:en:No:No\n3:ja:No:No\n' > "$work/meta/foreign.mkv.subs"
    printf '1:en:No:No\n' > "$work/meta/foreign-x265.mkv.subs"
    printf '1:DTS:ja\n' > "$work/audio/extra.mkv"
    printf '1:DTS:ja\n' > "$work/audio/extra-x265.mkv"
    printf '2:en:No:No\n' > "$work/meta/extra.mkv.subs"
    printf '1:en:No:No\n2:en:No:No\n' > "$work/meta/extra-x265.mkv.subs"
    local rc_moved=0 rc_foreign=0 rc_extra=0 name
    for name in moved foreign extra; do
        local rc=0
        run_encode --_internal -e "$work/scratch" -f "$work/lib/$name.mkv" || rc=$?
        eval "rc_${name}=$rc"
    done
    local plain='--set flag-default=0 --set flag-forced=0'
    if [[ $rc_moved -eq 0 && $rc_foreign -eq 0 && $rc_extra -eq 1 \
            && $(sed -n 1p "$work/mkv") == *"moved-x265.mkv --edit track:s1 $plain --edit track:s2 --set flag-default=1 --set flag-forced=0 --edit track:s3 $plain" \
            && $(sed -n 2p "$work/calls") == *"--subtitle 1 "* \
            && $(sed -n 2p "$work/calls") != *native-language* ]] \
            && grep -q 'source has 1, output has 2' "$work/out"; then
        info "a scan hit's flags lead the output; non-English audio runs no scan and adds no subtitle"
    else err "scan rules: exits $rc_moved/$rc_foreign/$rc_extra; $(tr '\n' '|' < "$work/mkv")"; fi
}

# Every copyable codec passes through, the fallback is lossless, and an
# output whose audio languages differ from the kept tracks keeps the source.
test_audio_output() {
    reset
    touch "$work/lib/match.mkv" "$work/lib/short.mkv"
    printf '1:PCM:en\n2:AC-3:en\n3:AC-3:fr\n' > "$work/audio/match.mkv"
    printf '1:PCM:en-US\n' > "$work/audio/match-x265.mkv"
    printf '1:DTS:en\n2:AC-3:en\n' > "$work/audio/short.mkv"
    printf '1:FLAC:en\n' > "$work/audio/short-x265.mkv"
    local rc_match=0 rc_short=0
    run_encode --_internal -e "$work/scratch" -f "$work/lib/match.mkv" || rc_match=$?
    run_encode --_internal -e "$work/scratch" -f "$work/lib/short.mkv" || rc_short=$?
    if [[ $rc_match -eq 0 && $rc_short -eq 1 && -f "$work/lib/short.mkv" \
            && ! -e "$work/lib/short-x265.mkv" ]] \
            && grep -q -- '--audio-copy-mask aac,ac3,eac3,truehd,dts,dtshd,mp2,mp3,opus,vorbis,flac,alac,pcm --audio-fallback flac24' \
                "$work/calls" \
            && grep -q "kept languages 'en,en', output has 'en'" "$work/out"; then
        info "audio copies every codec, falls back to FLAC, and a lost track keeps the source"
    else err "audio output: exits $rc_match/$rc_short; $(grep -o 'ERROR.*' "$work/out" | head -1)"; fi
}

# An output that lost Dolby Vision or HDR10 is removed and the source kept.
test_hdr_guard() {
    reset
    touch "$work/lib/dv.mkv" "$work/lib/hdr10.mkv" "$work/lib/kept.mkv" "$work/lib/sdr.mkv"
    echo 'Dolby Vision / SMPTE ST 2086' > "$work/meta/dv.mkv.hdr"
    echo 'SMPTE ST 2086' > "$work/meta/dv-x265.mkv.hdr"
    echo 'SMPTE ST 2086' > "$work/meta/hdr10.mkv.hdr"
    echo 'Dolby Vision / SMPTE ST 2086' > "$work/meta/kept.mkv.hdr"
    echo 'Dolby Vision / SMPTE ST 2086 / SMPTE ST 2086' > "$work/meta/kept-x265.mkv.hdr"
    echo 'Dolby Vision / SMPTE ST 2086' > "$work/meta/probe.hdr"
    local rc_dv=0 rc_hdr10=0 rc_kept=0 rc_sdr=0 name
    for name in dv hdr10 kept sdr; do
        local rc=0
        run_encode --_internal -e "$work/scratch" -f "$work/lib/$name.mkv" || rc=$?
        eval "rc_$name=$rc"
        cat "$work/out" >> "$work/hdr-out"
    done
    if [[ $rc_dv -eq 1 && $rc_hdr10 -eq 1 && $rc_kept -eq 0 && $rc_sdr -eq 0 \
            && -f "$work/lib/dv.mkv" && ! -e "$work/lib/dv-x265.mkv" \
            && -f "$work/lib/hdr10.mkv" && ! -e "$work/lib/hdr10-x265.mkv" \
            && ! -e "$work/lib/kept.mkv" && -f "$work/lib/kept-x265.mkv" \
            && ! -e "$work/lib/sdr.mkv" && -z "$(ls -A "$work/scratch")" ]] \
            && grep -q "lacks the source's Dolby Vision" "$work/hdr-out" \
            && grep -q 'libdovi' "$work/hdr-out"; then
        info "an output that lost Dolby Vision or HDR10 keeps the source"
    else err "hdr guard: exits $rc_dv/$rc_hdr10/$rc_kept/$rc_sdr"; fi
}

# A HandBrakeCLI that drops Dolby Vision fails before the encode, unless
# ENCODE_ALLOW_DV_LOSS=1 turns it into a warning.
test_dv_probe() {
    reset
    touch "$work/lib/nodv.mkv" "$work/lib/allow.mkv" "$work/lib/launch.mkv"
    local name
    for name in nodv allow launch; do
        echo 'Dolby Vision / SMPTE ST 2086' > "$work/meta/$name.mkv.hdr"
    done
    echo 'SMPTE ST 2086' > "$work/meta/allow-x265.mkv.hdr"
    local rc_nodv=0 rc_allow=0 rc_launch=0 calls_nodv calls_launch
    run_encode --_internal -e "$work/scratch" -f "$work/lib/nodv.mkv" || rc_nodv=$?
    calls_nodv=$(wc -l < "$work/calls")
    cat "$work/out" > "$work/dv-out"
    ENCODE_ALLOW_DV_LOSS=1 run_encode --_internal -e "$work/scratch" \
        -f "$work/lib/allow.mkv" || rc_allow=$?
    cat "$work/out" >> "$work/dv-out"
    : > "$work/calls"
    run_encode -e "$work/scratch" -f "$work/lib/launch.mkv" || rc_launch=$?
    calls_launch=$(wc -l < "$work/calls")
    if [[ $rc_nodv -eq 1 && $calls_nodv -eq 1 && $rc_allow -eq 0 \
            && $rc_launch -eq 1 && $calls_launch -eq 1 \
            && -f "$work/lib/nodv.mkv" && -f "$work/lib/launch.mkv" \
            && ! -e "$work/lib/allow.mkv" && -f "$work/lib/allow-x265.mkv" ]] \
            && grep -q -- '--stop-at seconds:2' "$work/calls" \
            && grep -q 'drops Dolby Vision; keeping' "$work/dv-out" \
            && grep -q 'WARNING: .*HDR10 only' "$work/dv-out" \
            && ! grep -q 'Encode launched' "$work/out"; then
        info "a HandBrakeCLI that drops Dolby Vision stops before encoding, or warns when allowed"
    else err "dv probe: exits $rc_nodv/$rc_allow/$rc_launch, calls $calls_nodv/$calls_launch"; fi
}

test_stale_lock() {
    reset
    touch "$work/lib/a.mkv"
    mkdir "$work/tmp/encode.lock"
    echo 999999 > "$work/tmp/encode.lock/pid"
    local rc=0
    run_encode --_internal -e "$work/scratch" -f "$work/lib/a.mkv" || rc=$?
    if [[ $rc -eq 0 && -f "$work/lib/a-x265.mkv" && ! -e "$work/tmp/encode.lock" ]]; then
        info "a dead holder's lock is reclaimed and released"
    else err "stale lock: exit $rc"; fi
}

test_scratch_alias() {
    reset
    touch "$work/lib/a.mkv" "$work/lib/b-fail.mkv"
    ln -s "$work/lib" "$work/scratch/alias"
    local ok=0 failed=0
    run_encode --_internal -e "$work/scratch/alias" -f "$work/lib/a.mkv" || ok=$?
    run_encode --_internal -e "$work/scratch/alias" -f "$work/lib/b-fail.mkv" || failed=$?
    if [[ $ok -eq 0 && -f "$work/lib/a-x265.mkv" && ! -e "$work/lib/a.mkv" \
          && $failed -eq 1 && -f "$work/lib/b-fail.mkv" ]]; then
        info "a scratch path that is the source directory encodes in place"
    else err "scratch alias: exits $ok and $failed, kept: $(cd "$work/lib" && echo *)"; fi
}

test_orphan_lock() {
    reset
    touch "$work/lib/a.mkv"
    mkdir "$work/tmp/encode.lock"
    local rc=0
    run_encode --_internal -e "$work/scratch" -f "$work/lib/a.mkv" || rc=$?
    if [[ $rc -eq 0 && -f "$work/lib/a-x265.mkv" && ! -e "$work/tmp/encode.lock" ]]; then
        info "a lock left without a holder's marker is reclaimed"
    else err "orphan lock: exit $rc"; fi
}

test_nested_orphan() {
    reset
    touch "$work/lib/a.mkv"
    mkdir -p "$work/tmp/encode.lock/encode.lock.999999"
    : > "$work/tmp/encode.lock/encode.lock.999999/pid.999999"
    local rc=0
    run_encode --_internal -e "$work/scratch" -f "$work/lib/a.mkv" || rc=$?
    if [[ $rc -eq 0 && $(wc -l < "$work/calls") -eq 1 && -f "$work/lib/a-x265.mkv" \
          && ! -e "$work/tmp/encode.lock" ]]; then
        info "a dead publisher's directory stranded in the lock is cleared"
    else err "nested orphan: exit $rc"; fi
}

# A stub plays a second waiter that wins between this run's read of the dead
# pid and its takeover; the run must then wait, not displace the new holder.
lock_race() {
    local tool=$1 marker=$2 rc=0 max_ticks=10
    reset
    touch "$work/lib/a.mkv"
    mkdir "$work/tmp/encode.lock"
    echo 999999 > "$work/tmp/encode.lock/$marker"
    cat > "$work/bin/$tool" <<EOF
#!/bin/bash
real=$(command -v "$tool")
if [[ \${*: -1} == */encode.lock/$marker && $tool == cat && ! -e "$work/raced" ]]; then
    : > "$work/raced"
    "\$real" "\$@"
    mv "\${*: -1}" "$work/tmp/encode.lock/pid.$$"
elif [[ \${*: -2:1} == */encode.lock/$marker && $tool == mv ]]; then
    : > "$work/raced"
    "\$real" "\${*: -2:1}" "$work/tmp/encode.lock/pid.$$"
    "\$real" "\$@"
else
    "\$real" "\$@"
fi
EOF
    chmod +x "$work/bin/$tool"
    run_encode --_internal -e "$work/scratch" -f "$work/lib/a.mkv" || rc=$?
    rm -f "$work/bin/$tool"
    [[ $rc -eq 124 && -e "$work/raced" && ! -s "$work/calls" && -f "$work/lib/a.mkv" \
        && -e "$work/tmp/encode.lock/pid.$$" ]]
}

test_lock_race() {
    if lock_race cat pid && lock_race mv pid.999999; then
        info "a waiter that saw a dead pid leaves a newer holder's lock alone"
    else err "lock race: $(wc -l < "$work/calls" | tr -d ' ') encodes beside a live holder"; fi
}

# exec keeps the PID, so the lock names the very process that then waits.
test_own_pid_lock() {
    reset
    touch "$work/lib/a.mkv"
    cat > "$work/bin/relock" <<'EOF'
#!/bin/bash
mkdir "$TMPDIR/encode.lock"
echo $$ > "$TMPDIR/encode.lock/pid"
exec "$RELOCK_SCRIPT" "$@"
EOF
    chmod +x "$work/bin/relock"
    export RELOCK_SCRIPT=$script
    local rc=0 script="$work/bin/relock"
    run_encode --_internal -e "$work/scratch" -f "$work/lib/a.mkv" || rc=$?
    if [[ $rc -eq 0 && -f "$work/lib/a-x265.mkv" && ! -e "$work/tmp/encode.lock" ]]; then
        info "a dead holder's lock that names this run's reused PID is reclaimed"
    else err "own-pid lock: exit $rc"; fi
}

# The launcher runs the worker under ENCODE_WRAPPER's words, else directly.
test_wrapper() {
    reset
    touch "$work/lib/a.mkv" "$work/lib/b.mkv"
    local wrapped=0 plain=0
    WRAP_LOG="$work/wrap" ENCODE_WRAPPER="$work/bin/wrap --lease" \
        run_encode -e "$work/scratch" -f "$work/lib/a.mkv" || wrapped=$?
    WRAP_LOG="$work/wrap" run_encode -e "$work/scratch" -f "$work/lib/b.mkv" || plain=$?
    local log
    log=$(cat "$work/wrap" 2>/dev/null) || true
    if [[ $wrapped -eq 0 && $plain -eq 0 && -f "$work/lib/a-x265.mkv" \
            && -f "$work/lib/b-x265.mkv" \
            && $log == "--lease $script --_internal -e $work/scratch -f $work/lib/a.mkv" ]]; then
        info "ENCODE_WRAPPER wraps the detached worker; unset, the worker runs bare"
    else err "wrapper: exits $wrapped/$plain, log '$log'"; fi
}

test_clean_hook() {
    reset
    touch "$work/lib/a.mkv" "$work/lib/dirty.mkv"
    local ok=0 bad=0
    CLEAN_LOG="$work/clean" ENCODE_CLEAN_COMMAND="$work/bin/clean" \
        run_encode --_internal -e "$work/scratch" -f "$work/lib/a.mkv" || ok=$?
    CLEAN_LOG="$work/clean" ENCODE_CLEAN_COMMAND="$work/bin/clean" \
        run_encode --_internal -e "$work/scratch" -f "$work/lib/dirty.mkv" || bad=$?
    local log
    log=$(cat "$work/clean" 2>/dev/null) || true
    if [[ $ok -eq 0 && $bad -eq 1 && -f "$work/lib/a-x265.mkv" && ! -e "$work/lib/a.mkv" \
            && -f "$work/lib/dirty.mkv" && ! -e "$work/lib/dirty-x265.mkv" \
            && -z "$(ls -A "$work/scratch")" \
            && $log == "$work/scratch/a-x265.mkv"$'\n'"$work/scratch/dirty-x265.mkv" ]] \
            && grep -q 'CLEAN FAILED' "$work/out"; then
        info "ENCODE_CLEAN_COMMAND runs on the scratch output; its failure keeps the source"
    else err "clean hook: exits $ok/$bad, log '$log'"; fi
}

# Codes match in either ISO 639 form, a "Director's Cut" title is not a
# commentary, and an English-tagged track beats an untagged one (#36).
test_audio_tags() {
    reset
    touch "$work/lib/kor.mkv" "$work/lib/cut.mkv" "$work/lib/untagged.mkv" "$work/lib/thd.mkv"
    printf '1:DTS:en:\n2:AC-3:en:\n3:DTS:ko:\n' > "$work/audio/kor.mkv"
    printf "1:DTS:en:Director's Cut DTS-HD MA 7.1\n2:AAC:en:Stereo\n" > "$work/audio/cut.mkv"
    printf '1:AAC::\n2:AAC:en:\n' > "$work/audio/untagged.mkv"
    printf '1:MLP FBA::\n2:AC-3:en:\n' > "$work/audio/thd.mkv"
    local name langs
    for name in kor:en,en,ko cut:en untagged:en thd:,en; do
        langs=${name#*:}
        tr ',' '\n' <<< "$langs" | awk '{ print NR ":AC-3:" $0 ":" }' > "$work/audio/${name%%:*}-x265.mkv"
    done
    run_encode --_internal -O kor -e "$work/scratch" -f "$work/lib/kor.mkv" || true
    for name in cut untagged thd; do
        run_encode --_internal -e "$work/scratch" -f "$work/lib/$name.mkv" || true
    done
    if grep -q -- '-a 1,2,3 -E copy,copy,copy --' <<< "$(sed -n 1p "$work/calls")" \
          && grep -q -- '-a 1 -E copy --' <<< "$(sed -n 2p "$work/calls")" \
          && grep -q -- '-a 2 -E copy --' <<< "$(sed -n 3p "$work/calls")" \
          && grep -q -- '-a 1,2 -E copy,copy --' <<< "$(sed -n 4p "$work/calls")" \
          && [[ $(grep -o 'track:a[0-9]* --set flag-original=1' "$work/mkv") == "track:a3 --set flag-original=1" ]]; then
        info "-O takes ISO 639-2 codes, a Director's Cut track stays, English-tagged beats untagged"
    else err "audio tags: $(cut -c1-160 "$work/calls" | grep -o -- '-a [0-9,]* -E [a-z0-9,]*' | tr '\n' ' ')"; fi
}

# A hook that exits 0 after removing or emptying the output keeps the source,
# with or without a scratch directory (#36).
test_clean_hook_recheck() {
    reset
    touch "$work/lib/wipe.mkv" "$work/lib/trunc.mkv" "$work/lib/wipe2.mkv"
    local a=0 b=0 c=0
    CLEAN_LOG="$work/clean" ENCODE_CLEAN_COMMAND="$work/bin/clean" \
        run_encode --_internal -e "$work/scratch" -f "$work/lib/wipe.mkv" || a=$?
    CLEAN_LOG="$work/clean" ENCODE_CLEAN_COMMAND="$work/bin/clean" \
        run_encode --_internal -e "$work/scratch" -f "$work/lib/trunc.mkv" || b=$?
    CLEAN_LOG="$work/clean" ENCODE_CLEAN_COMMAND="$work/bin/clean" \
        run_encode --_internal -e "$work/lib" -f "$work/lib/wipe2.mkv" || c=$?
    if [[ $a -eq 1 && $b -eq 1 && $c -eq 1 && -f "$work/lib/wipe.mkv" && -f "$work/lib/trunc.mkv" \
            && -f "$work/lib/wipe2.mkv" && ! -e "$work/lib/trunc-x265.mkv" \
            && -z "$(ls -A "$work/scratch")" ]] \
            && grep -q 'CLEAN FAILED: output no longer verifies' "$work/out"; then
        info "a clean hook that removes or empties the output keeps the source"
    else err "clean hook recheck: exits $a/$b/$c, $(find "$work/lib" -type f | tr '\n' ' ')"; fi
}

# -G keeps an 8-bit source and Dolby Vision without a PQ or HLG tag: the
# scan is not calibrated for them (#35, #36).
test_grain_scan_unmeasured() {
    [[ -n "$real_ffmpeg" ]] || { err "ffmpeg is not installed"; return; }
    reset
    touch "$work/lib/eight.mkv" "$work/lib/dv5.mkv"
    echo 8 > "$work/meta/eight.mkv.depth"
    echo "Dolby Vision" > "$work/meta/dv5.mkv.hdr"
    local a=0 b=0 out
    run_encode --_internal -G -e "$work/scratch" -f "$work/lib/eight.mkv" || a=$?
    out=$(cat "$work/out")
    run_encode --_internal -G -e "$work/scratch" -f "$work/lib/dv5.mkv" || b=$?
    out+=$(cat "$work/out")
    if [[ $a -eq 1 && $b -eq 1 && -f "$work/lib/eight.mkv" && -f "$work/lib/dv5.mkv" \
            && ! -s "$work/calls" && ! -e "$work/calls.ffmpeg" ]] \
            && grep -q 'Grain scan: 8-bit .* is not calibrated' <<< "$out" \
            && grep -q 'Grain scan: Dolby Vision without a PQ or HLG transfer' <<< "$out"; then
        info "-G keeps 8-bit and untagged Dolby Vision sources unscanned"
    else err "grain scan unmeasured: exits $a/$b, $(cut -c1-200 "$work/calls")"; fi
}

make_stubs
for check in test_static test_usage test_directory test_audio test_original_language test_x264_tier test_encoder_settings test_grain test_grain_scan test_grain_scan_transfer test_grain_scan_scope test_grain_scan_unmeasured test_audio_tags \
        test_duration test_subtitle_flags test_scan_rules test_audio_output test_hdr_guard test_dv_probe \
        test_stale_lock \
        test_scratch_alias test_orphan_lock test_nested_orphan test_lock_race \
        test_own_pid_lock test_wrapper test_clean_hook test_clean_hook_recheck; do
    start=$SECONDS
    "$check"
    echo "    ($((SECONDS - start)) s)"
done
[[ $failures -eq 0 ]] || { echo "$failures check(s) failed" >&2; exit 1; }
