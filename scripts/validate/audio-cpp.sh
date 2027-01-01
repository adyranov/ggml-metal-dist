#!/usr/bin/env bash
# audio.cpp runtime validation and benchmarking: ASR, diarization, TTS and
# music generation through audiocpp_cli on the Metal backend.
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
AUDIOCPP_CLI=$BIN_DIR/audiocpp_cli
THREADS=${THREADS:-$(ncpu)}
# TTS output is transcribed back with this model (AUDIOCPP_TTS_CHECK in manifest_cli.py)
TTS_CHECK_REPO="audio-cpp/audio.cpp-gguf"
TTS_CHECK_FILE=Cohere-Transcribe-2-GGUF/cohere-transcribe-2.0-nano-q8_0.gguf

# Resolve a manifest "media" path (relative to the audio.cpp source tree) to a
# 16 kHz mono WAV: the diarization models take only their training rate.
media_16k() {
    local media=$1 out
    out="$(tool_work_dir "$TOOL")/media/$(basename "${media%.*}")-16k.wav"
    if [ ! -s "$out" ]; then
        mkdir -p "$(dirname "$out")"
        afconvert -f WAVE -d LEI16@16000 -c 1 "$SRC_DIR/$media" "$out" >&2 || return 1
    fi
    printf '%s' "$out"
}

# Run audiocpp_cli on Metal; output lands in RUN_OUTPUT.
run_audiocpp() {
    local label=$1
    shift
    local log rc=0
    log=$(_mktmp)
    detail "run | ${label} (threads=${THREADS})"
    echo_cmd "$AUDIOCPP_CLI" --backend metal --threads "$THREADS" "$@"
    "$AUDIOCPP_CLI" --backend metal --threads "$THREADS" "$@" >"$log" 2>&1 </dev/null || rc=$?
    RUN_OUTPUT=$(cat "$log")
    if [ "$rc" -ne 0 ]; then
        cat "$log" >&2
        if grep -q 'Could not load eSpeak-ng' "$log"; then
            detail "${label} | eSpeak-ng is loaded at runtime: brew install espeak-ng, or set AUDIOCPP_ESPEAK_LIBRARY"
        fi
        return 1
    fi
    grep -q 'ggml_metal_device_init: GPU name: *MTL' "$log" || {
        detail "${label} | no Metal device in output"
        return 1
    }
}

transcribe() {
    local label=$1 model=$2 family=$3 audio=$4 expected=$5
    local text
    text=$(_mktmp)
    describe_test "transcribe $(basename "$audio") (${label}, ${family})" "transcript contains: ${expected}"
    run_audiocpp "$label" --task asr --family "$family" --model "$model" --audio "$audio" --text-out "$text" || return 1
    keywords_present "$(cat "$text")" "$expected"
}

diarize() {
    local label=$1 model=$2 family=$3 audio=$4 speakers=$5
    local turns found
    turns=$(_mktmp)
    describe_test "diarize $(basename "$audio") (${label}, ${family})" "at least ${speakers} speakers"
    run_audiocpp "$label" --task diar --family "$family" --model "$model" --audio "$audio" --turns-out "$turns" || return 1
    found=$(grep -o '"speaker_id":"[^"]*"' "$turns" | sort -u | wc -l | tr -d ' ')
    detail "diar | ${found} speakers"
    [ "$found" -ge "$speakers" ]
}

# Speak, then transcribe the WAV with the check model: noise or silence from a
# broken backend fails the keyword check.
speak() {
    local label=$1 model=$2 family=$3 text=$4 expected=$5 voice=$6 ref_text=$7 extra=$8
    local wav args=(--seed 42 --task tts --family "$family" --model "$model" --text "$text")
    [ -z "$voice" ] || args+=(--voice-ref "$SRC_DIR/$voice")
    [ -z "$ref_text" ] || args+=(--reference-text "$ref_text")
    # shellcheck disable=SC2206 # extra holds space-separated CLI flags
    [ -z "$extra" ] || args+=( $extra )
    wav="$ARTIFACTS_DIR/${label}.wav"
    describe_test "speak (${label}, ${family})" "WAV transcribes to: ${expected}"
    run_audiocpp "$label" "${args[@]}" --out "$wav" || return 1
    assert_wav "$wav" || return 1
    # benchmarks time the synthesis alone
    [ "${SKIP_ROUNDTRIP:-0}" = 0 ] || return 0
    hf_fetch "$TTS_CHECK_REPO" "$TTS_CHECK_FILE" || return 1
    transcribe "${label} roundtrip" "$HF_FILE" cohere_asr2 "$wav" "$expected"
}

generate() {
    local label=$1 model=$2 family=$3 text=$4 extra=$5
    local wav args=(--seed 42 --task gen --family "$family" --model "$model" --text "$text")
    # shellcheck disable=SC2206 # extra holds space-separated CLI flags
    [ -z "$extra" ] || args+=( $extra )
    wav="$ARTIFACTS_DIR/${label}.wav"
    describe_test "generate (${label}, ${family})" "valid WAV, duration > 1 s, non-silent"
    run_audiocpp "$label" "${args[@]}" --out "$wav" || return 1
    assert_wav "$wav" 1
}

run_model() {
    local name=$1 model=$2 task=$3 family=$4 expected=$5 media=$6 text=$7 ref_text=$8 extra=$9
    local audio
    case "$task" in
        asr)
            audio=$(media_16k "$media") || return 1
            transcribe "$name" "$model" "$family" "$audio" "$expected"
            ;;
        diar)
            audio=$(media_16k "$media") || return 1
            diarize "$name" "$model" "$family" "$audio" "$expected"
            ;;
        tts) speak "$name" "$model" "$family" "$text" "$expected" "$media" "$ref_text" "$extra" ;;
        gen) generate "$name" "$model" "$family" "$text" "$extra" ;;
        *) die "unknown audio-cpp task '${task}' for ${name}" ;;
    esac
}

# The manifest "media" paths point into the audio.cpp source tree.
require_source_tree() {
    if [ ! -d "${SRC_DIR:-}/assets" ]; then
        SRC_DIR=$(ensure_source_tree "$TOOL" "$REF")
        export SRC_DIR
    fi
}

run_audio_cpp() {
    local name repo file task family expected media text ref_text extra
    harness_reset
    harness_preamble "$TOOL" "$MODEL_TIER" "$RUN_BUILD"
    [ -x "$AUDIOCPP_CLI" ] || die "audiocpp_cli not found at $AUDIOCPP_CLI"
    require_source_tree
    mkdir -p "$ARTIFACTS_DIR"

    # empty fields must keep their place, and TAB is an IFS whitespace character that read collapses
    while IFS=$'\037' read -r name repo file task family expected media text ref_text extra; do
        [ -n "$name" ] || continue
        [ -z "$TARGET_MODEL" ] || [ "$TARGET_MODEL" = "$name" ] || continue
        phase "Model: ${name}"
        detail "model | ${repo}/${file}"
        if ! hf_fetch "$repo" "$file"; then
            harness_record fail "${name} (download)"
            continue
        fi
        if run_model "$name" "$HF_FILE" "$task" "$family" "$expected" "$media" "$text" "$ref_text" "$extra"; then
            harness_record pass "${name}"
        else
            harness_record fail "${name} (${task})"
        fi
    done < <(manifest_models "$TOOL" "$MODEL_TIER" | tr '\t' '\037')

    harness_summary
}

# Performance capture: wall time of each fresh process (load + run), one
# observation per run. The CLI is one-shot, so warm is reported as unsupported.
bench_audio_cpp() {
    local repo_ref name repo file task family expected media text ref_text extra
    local i start end elapsed model
    bench_reset
    bench_preamble "$TOOL" "$RUN_BUILD"
    [ -x "$AUDIOCPP_CLI" ] || die "audiocpp_cli not found at $AUDIOCPP_CLI"
    require_source_tree
    mkdir -p "$ARTIFACTS_DIR"
    repo_ref=$(tool_source_ref "$TOOL" "$REF")
    bench_warn "${TOOL}: audiocpp_cli loads the model per process; warm = unsupported"

    while IFS=$'\037' read -r name repo file task family expected media text ref_text extra; do
        [ -n "$name" ] || continue
        [ -z "$TARGET_MODEL" ] || [ "$TARGET_MODEL" = "$name" ] || continue
        phase "Bench: ${name}"
        if ! hf_fetch "$repo" "$file"; then
            bench_warn "${name}: model download failed"
            bench_row "$name" "s/run" "n/a"
            continue
        fi
        # a TTS round trip fetches the check model into HF_FILE
        model=$HF_FILE
        for ((i = 0; i < ${BENCH_WARMUPS:-0}; i++)); do
            run_model "$name" "$model" "$task" "$family" "$expected" "$media" "$text" "$ref_text" "$extra" >/dev/null 2>&1 || true
        done
        for ((i = 0; i < ${BENCH_RUNS:-1}; i++)); do
            start=$(benchmark_now)
            if ! SKIP_ROUNDTRIP=1 run_model "$name" "$model" "$task" "$family" "$expected" "$media" "$text" "$ref_text" "$extra" >/dev/null 2>&1; then
                bench_warn "${name}: run ${i} failed"
                bench_row "$name" "s/run" "n/a"
                continue
            fi
            end=$(benchmark_now)
            elapsed=$(awk -v a="$start" -v b="$end" 'BEGIN { printf "%.6f", b - a }')
            bench_row "$name" "s/run" "$elapsed" "s" "cold"
        done
        bench_row "$name" "s/run warm" "n/a" "s" "warm"
    done < <(manifest_models "$TOOL" "$MODEL_TIER" | tr '\t' '\037')

    bench_emit "$TOOL" "$repo_ref"
}

if [ "$TEST_TYPE" = performance ]; then
    bench_audio_cpp "$@"
elif [ "$TEST_TYPE" = integration ] || [ "$TEST_TYPE" = run ]; then
    run_audio_cpp "$@"
elif [ "$TEST_TYPE" = compile ]; then
    harness_preamble "$TOOL" "$MODEL_TIER" "$RUN_BUILD"
    detail "compile | ${TOOL} compiled successfully"
else
    detail "${TEST_TYPE} | skipped for ${TOOL}"
fi
