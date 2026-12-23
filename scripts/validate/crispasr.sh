#!/usr/bin/env bash
# CrispASR runtime validation.
set -euo pipefail

TEST_TYPE=run
MODEL_TIER=smoke
TARGET_MODEL=
REF=
RUN_BUILD=1
SCRIPT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
# shellcheck source=../lib.sh
. "$SCRIPT_DIR/../lib.sh"
parse_validate_cli "$@"

TOOL=$(basename "$0" .sh)
CRISPASR_CLI=$BIN_DIR/crispasr
THREADS=${THREADS:-$(ncpu)}
# TTS output is transcribed back with this model (TTS_CHECK_ASR_FILE in manifest_cli.py)
TTS_CHECK_REPO=ggerganov/whisper.cpp
TTS_CHECK_FILE=ggml-base.en.bin




run_cli() {
    local label=$1 model=$2 backend=$3 expected=$4 sample=${5:-$SAMPLE} extra=${6:-}
    local args=(-m "$model" -f "$sample" -nt -t "$THREADS")
    [ -z "$backend" ] || args=(--backend "$backend" "${args[@]}")
    case "$backend" in
        cohere) args+=(-sl en) ;;
        qwen3) args+=(-tp 0) ;;
        *) ;;
    esac
    # shellcheck disable=SC2206 # extra holds space-separated CLI flags
    [ -z "$extra" ] || args+=( $extra )

    detail "run | ${label} (${backend:-auto}, threads=${THREADS})"
    describe_test "transcribe $(basename "$sample") (${label}, ${backend:-auto})" "transcript contains: ${expected}"
    local out_log err_log rc=0
    out_log=$(_mktmp)
    err_log=$(_mktmp)
    echo_cmd "$CRISPASR_CLI" "${args[@]}"
    "$CRISPASR_CLI" "${args[@]}" >"$out_log" 2>"$err_log" </dev/null || rc=$?
    if [ "$rc" -ne 0 ]; then
        [ ! -s "$err_log" ] || cat "$err_log" >&2
        return 1
    fi
    RUN_OUTPUT=$(cat "$out_log")
    keywords_present "$RUN_OUTPUT" "$expected"
}

# Synthesize text into TTS_WAV.
tts_speak() {
    local label=$1 model=$2 backend=$3 text=$4 voice=$5 codec=$6 extra=$7
    # fixed seed: sampled speech must transcribe back the same way on every run
    local wav args=(--backend "$backend" -m "$model" --tts "$text" -l en -t "$THREADS" --seed 42)
    [ -z "$voice" ] || args+=(--voice "$voice")
    [ -z "$codec" ] || args+=(--codec-model "$codec")
    # shellcheck disable=SC2206 # extra holds space-separated CLI flags
    [ -z "$extra" ] || args+=( $extra )
    wav="$(_mktmp).wav"
    _TMPFILES+=("$wav")
    args+=(--tts-output "$wav")

    detail "run | ${label} (${backend}, threads=${THREADS})"
    local err_log rc=0
    err_log=$(_mktmp)
    echo_cmd "$CRISPASR_CLI" "${args[@]}"
    "$CRISPASR_CLI" "${args[@]}" >"$err_log" 2>&1 </dev/null || rc=$?
    if [ "$rc" -ne 0 ] || [ ! -s "$wav" ]; then
        cat "$err_log" >&2
        return 1
    fi
    detail "run | wav $(harness_file_size "$wav")"
    TTS_WAV=$wav
}

# Speak, then transcribe the WAV with the check model: noise or silence from a
# broken backend fails the keyword check.
run_tts() {
    local label=$1 model=$2 backend=$3 text=$4 expected=$5 voice=$6 codec=$7 check=$8 extra=$9
    describe_test "speak (${label}, ${backend})" "WAV transcribes to: ${expected}"
    tts_speak "$label" "$model" "$backend" "$text" "$voice" "$codec" "$extra" || return 1
    run_cli "${label} roundtrip" "$check" "" "$expected" "$TTS_WAV"
}

run_crispasr() {
    local name repo file expected backend tts voice_repo voice_file codec_repo codec_file extra voice codec check
    harness_reset
    harness_preamble "$TOOL" "$MODEL_TIER" "$RUN_BUILD"
    if [ ! -x "$CRISPASR_CLI" ] && [ -x "$BUILD_DIR/bin/crispasr" ]; then
        CRISPASR_CLI="$BUILD_DIR/bin/crispasr"
    fi
    [ -x "$CRISPASR_CLI" ] || die "crispasr not found at $CRISPASR_CLI"

    if [ -n "${BIN_DIR:-}" ] && [ "${RUN_BUILD:-1}" = 0 ] && [ ! -f "${SRC_DIR:-}/samples/jfk.wav" ]; then
        SRC_DIR=$(ensure_source_tree "$TOOL" "$REF")
        export SRC_DIR
    fi

    SAMPLE=${SAMPLE:-$SRC_DIR/samples/jfk.wav}
    detail "crispasr | sample ${SAMPLE}"
    [ -f "$SAMPLE" ] || die "sample not found: $SAMPLE (set SAMPLE= or clone source)"

    # empty fields must keep their place, and TAB is an IFS whitespace character that read collapses
    while IFS=$'\037' read -r name repo file expected backend tts voice_repo voice_file codec_repo codec_file extra companion_repo companion_file; do
        [ -n "$name" ] || continue
        [ -z "$TARGET_MODEL" ] || [ "$TARGET_MODEL" = "$name" ] || continue
        phase "Model: ${name}"
        detail "model | ${repo}/${file}"
        if [ -n "$tts" ]; then
            voice="" codec=""
            if [ -n "$voice_file" ] && hf_fetch "$voice_repo" "$voice_file"; then voice=$HF_FILE; fi
            if [ -n "$codec_file" ] && hf_fetch "$codec_repo" "$codec_file"; then codec=$HF_FILE; fi
            if { [ -n "$voice_file" ] && [ -z "$voice" ]; } || { [ -n "$codec_file" ] && [ -z "$codec" ]; } ||
                ! hf_fetch "$TTS_CHECK_REPO" "$TTS_CHECK_FILE"; then
                harness_record fail "${name} (download)"
                continue
            fi
            check=$HF_FILE
            if ! hf_fetch "$repo" "$file"; then
                harness_record fail "${name} (download)"
                continue
            fi
            if run_tts "$name" "$HF_FILE" "$backend" "$tts" "$expected" "$voice" "$codec" "$check" "$extra"; then
                harness_record pass "${name}"
            else
                harness_record fail "${name} (speak)"
            fi
            continue
        fi
        if [ -n "$companion_file" ]; then
            if ! hf_fetch "$companion_repo" "$companion_file"; then
                harness_record fail "${name} (download)"
                continue
            fi
            extra=${extra//\{companion\}/$HF_FILE}
        fi
        if ! hf_fetch "$repo" "$file"; then
            harness_record fail "${name} (download)"
            continue
        fi
        if run_cli "$name" "$HF_FILE" "$backend" "$expected" "$SAMPLE" "$extra"; then
            harness_record pass "${name}"
        else
            harness_record fail "${name} (transcribe)"
        fi
    done < <(manifest_models "$TOOL" "$MODEL_TIER" | tr '\t' '\037')

    harness_summary
}

# Enable each backend's verbose named-stage timing instrumentation (the
# *_bench: lines). The CLI's -v flag only covers some backends, so set the
# per-backend env vars explicitly; unset backends keep the legacy whisper
# path, which always prints its own named timings.
bench_crispasr_env() {
    local backend=$1
    case "$backend" in
        parakeet) export CRISPASR_PARAKEET_BENCH=1 ;;
        cohere) export CRISPASR_COHERE_BENCH=1 ;;
        qwen3) export CRISPASR_QWEN3_ASR_BENCH=1 ;;
        *) ;;
    esac
}

# Parse native warm metrics from crispasr output. Emits
# "METRIC<TAB>VALUE<TAB>UNIT" lines to stdout:
#   realtime: "crispasr: transcribed 9.7s audio in 1.23s (7.9x realtime)"
#   stages:   "whisper_print_timings:   encode time =  123.45 ms ..."
#             "  parakeet_bench: mel                  123.45 ms"
parse_crispasr_warm() {
    printf '%s\n' "$RUN_OUTPUT" | awk '
        /\([0-9]+(\.[0-9]+)?x realtime\)/ {
            if (match($0, /\([0-9]+(\.[0-9]+)?x realtime\)/)) {
                v = substr($0, RSTART + 1, RLENGTH - 2)
                sub(/x realtime/, "", v)
                print "realtime\t" v "\tx"
            }
        }
        / ms([[:space:]]|$)/ && /_bench:|_timings:/ {
            for (i = 2; i <= NF; i++) {
                if ($i == "ms" && $(i - 1) ~ /^[0-9]+(\.[0-9]+)?$/) {
                    val = $(i - 1)
                    break
                }
            }
            if (val == "") next
            line = $0
            sub(/^[[:space:]]*/, "", line)
            label = substr(line, index(line, ":") + 1)
            sub(/^[[:space:]]*/, "", label)
            sub(/^=+[[:space:]]*/, "", label)
            pos = index(label, " " val " ms")
            if (pos > 0) label = substr(label, 1, pos - 1)
            gsub(/[[:space:]]*=[[:space:]]*$/, "", label)
            gsub(/[[:space:]]+$/, "", label)
            print "stage:" label "\t" val "\tms"
        }
    '
}

# Record one model's benchmark observations. Warm mode parses the CLI's native
# named-stage/realtime output (mode is passed explicitly so a cold run is never
# labeled warm); cold mode times each fresh process with monotonic wall time.
bench_crispasr_model() {
    local name=$1 model=$2 backend=$3 extra=${4:-} mode runs warmups i
    local args=(-m "$model" -f "$SAMPLE" -nt -t "$THREADS")
    local start end elapsed metric value unit
    [ -z "$backend" ] || args=(--backend "$backend" "${args[@]}")
    case "$backend" in
        cohere) args+=(-sl en) ;;
        qwen3) args+=(-tp 0) ;;
        *) ;;
    esac
    # shellcheck disable=SC2206 # extra holds space-separated CLI flags
    [ -z "$extra" ] || args+=( $extra )
    bench_crispasr_env "$backend"

    mode=${BENCH_MODE:-cold}
    runs=${BENCH_RUNS:-1}
    warmups=${BENCH_WARMUPS:-0}
    for ((i = 0; i < warmups; i++)); do
        run_capture "$CRISPASR_CLI" "${args[@]}" </dev/null || true
    done
    if [ "$mode" = warm ]; then
        for ((i = 0; i < runs; i++)); do
            if ! run_capture "$CRISPASR_CLI" "${args[@]}" </dev/null; then
                bench_warn "${name}: crispasr run failed"
                bench_row "$name" "realtime" "n/a" x warm
                continue
            fi
            while IFS=$'\t' read -r metric value unit; do
                [ -n "$metric" ] || continue
                bench_row "$name" "$metric" "$value" "$unit" warm
            done < <(parse_crispasr_warm)
        done
    else
        for ((i = 0; i < runs; i++)); do
            start=$(benchmark_now)
            if ! run_capture "$CRISPASR_CLI" "${args[@]}" </dev/null; then
                bench_warn "${name}: crispasr run failed"
                bench_row "$name" "wall" "n/a" s cold
                continue
            fi
            end=$(benchmark_now)
            elapsed=$(awk -v s="$start" -v e="$end" 'BEGIN { printf "%.6f", e - s }')
            bench_row "$name" "wall" "$elapsed" s cold
        done
    fi
}

# TTS entries (fields from the bench_crispasr loop): wall time of one synthesis per sample,
# always cold, without the transcription check.
bench_crispasr_tts() {
    local voice="" codec="" model i start end
    if [ -n "$voice_file" ] && hf_fetch "$voice_repo" "$voice_file"; then voice=$HF_FILE; fi
    if [ -n "$codec_file" ] && hf_fetch "$codec_repo" "$codec_file"; then codec=$HF_FILE; fi
    if { [ -n "$voice_file" ] && [ -z "$voice" ]; } || { [ -n "$codec_file" ] && [ -z "$codec" ]; } ||
        ! hf_fetch "$repo" "$file"; then
        bench_warn "${name}: model download failed"
        bench_row "$name" "wall" "n/a" s cold
        return 0
    fi
    model=$HF_FILE
    for ((i = 0; i < ${BENCH_WARMUPS:-0}; i++)); do
        tts_speak "$name" "$model" "$backend" "$tts" "$voice" "$codec" "$extra" || true
    done
    for ((i = 0; i < ${BENCH_RUNS:-1}; i++)); do
        start=$(benchmark_now)
        if ! tts_speak "$name" "$model" "$backend" "$tts" "$voice" "$codec" "$extra"; then
            bench_warn "${name}: crispasr synthesis failed"
            bench_row "$name" "wall" "n/a" s cold
            continue
        fi
        end=$(benchmark_now)
        bench_row "$name" "wall" "$(awk -v s="$start" -v e="$end" 'BEGIN { printf "%.6f", e - s }')" s cold
    done
}

bench_crispasr() {
    local name repo file expected backend tts voice_repo voice_file codec_repo codec_file extra companion_repo companion_file repo_ref
    bench_reset
    bench_preamble "$TOOL" "$RUN_BUILD"
    if [ ! -x "$CRISPASR_CLI" ] && [ -x "$BUILD_DIR/bin/crispasr" ]; then
        CRISPASR_CLI="$BUILD_DIR/bin/crispasr"
    fi
    [ -x "$CRISPASR_CLI" ] || die "crispasr not found at $CRISPASR_CLI"

    if [ -n "${BIN_DIR:-}" ] && [ "${RUN_BUILD:-1}" = 0 ] && [ ! -f "${SRC_DIR:-}/samples/jfk.wav" ]; then
        SRC_DIR=$(ensure_source_tree "$TOOL" "$REF")
        export SRC_DIR
    fi

    SAMPLE=${SAMPLE:-$SRC_DIR/samples/jfk.wav}
    detail "crispasr | sample ${SAMPLE}"
    [ -f "$SAMPLE" ] || die "sample not found: $SAMPLE (set SAMPLE= or clone source)"

    while IFS=$'\037' read -r name repo file expected backend tts voice_repo voice_file codec_repo codec_file extra companion_repo companion_file; do
        [ -n "$name" ] || continue
        [ -z "$TARGET_MODEL" ] || [ "$TARGET_MODEL" = "$name" ] || continue
        phase "Bench: ${name}"
        detail "model | ${repo}/${file}"
        if [ -n "$tts" ]; then
            bench_crispasr_tts
            continue
        fi
        if [ -n "$companion_file" ]; then
            if ! hf_fetch "$companion_repo" "$companion_file"; then
                bench_warn "${name}: companion download failed"
                bench_row "$name" "wall" "n/a"
                continue
            fi
            extra=${extra//\{companion\}/$HF_FILE}
        fi
        if ! hf_fetch "$repo" "$file"; then
            bench_warn "${name}: model download failed"
            bench_row "$name" "realtime" "n/a"
            continue
        fi
        bench_crispasr_model "$name" "$HF_FILE" "$backend" "$extra"
    done < <(manifest_models "$TOOL" "$MODEL_TIER" | tr '\t' '\037')

    repo_ref=$(tool_source_ref "$TOOL" "$REF")
    bench_emit "$TOOL" "$repo_ref"
}

if [ "$TEST_TYPE" = performance ]; then
    bench_crispasr "$@"
elif [ "$TEST_TYPE" = integration ]; then
    run_crispasr "$@"
elif [ "$TEST_TYPE" = run ]; then
    run_crispasr "$@"
elif [ "$TEST_TYPE" = compile ]; then
    harness_preamble "$TOOL" "$MODEL_TIER" "$RUN_BUILD"
    detail "compile | ${TOOL} compiled successfully"
else
    detail "${TEST_TYPE} | skipped for ${TOOL}"
fi
